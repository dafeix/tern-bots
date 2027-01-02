--!strict
-- Persona bots beside Carly: left sidebar toggle, live bot tracking, chrome tab titles & widget,
-- workspace launch, quick ask, memory tidy-up, and Carly delegation.

local bots = require("./lib/bots")
local state = require("./lib/window-state")
local session_state = require("./lib/session_state")
local intercom = require("./lib/intercom")
local handoff = require("./lib/handoff")
local delegate = require("./blocks/delegate-window")
local keys = session_state.keys
local folder_tail = session_state.folder_tail

local ic_store = intercom.new_store()
local ic_prune_timer: any = nil
local ic_reserved: { [number]: { token: string, saw_busy: boolean, timed_out: boolean } } = {}
local ic_steering: { [number]: string } = {}
local sync_reserved: { [number]: string } = {}
local STEER_POLL_MS = 150
local STEER_WAIT_TIMEOUT_MS = 5000
local STEER_JOB_TTL_SEC = 8
local ic_keep_parked: { [number]: number } = {}
local dispatch_parked_intent: { [number]: boolean } = {}

local KIND = "tern-bots.panel"
local SIDEBAR_RATIO = 0.24
local prev_focus: { [number]: number } = {}
local last_written: { [string]: any } = {}
local pane_state_cache: { [number]: { state: string, ts: number } } = {}
local unread_state: { [number]: "done" | "failed" } = {}
local widget_cache = state.new_widget_cache()
local function update_widget_failure(tsid: number?, fail: { [string]: any }?): boolean
	local valid_fail = if bots.is_recent_failure(fail) then fail else nil
	local watcher = if valid_fail then bots.watcher_bot() else nil
	return state.widget_set_failure(widget_cache, tsid, valid_fail, watcher, bots.is_recent_failure)
end
local function patch_widget_live_state(
	pane: number,
	new_state: string?,
	unread: ("done" | "failed")?,
	clear_unread: boolean
): boolean
	return state.widget_patch_pane(widget_cache, pane, new_state, unread, clear_unread, bots.is_recent_failure)
end
local git_cache: { [string]: { at: number, pending: boolean?, data: { branch: string, files: number, adds: number, dels: number }? } } =
	{}
local GIT_CACHE_TTL = 8
local pending_git_sync: ((WindowCx) -> ())? = nil
local policy = require("./lib/team_policy")
local jobs = require("./blocks/team-jobs")
local activity = require("./blocks/activity-window")
local update_activity: ((WindowCx, any, { PaneInfo }) -> ())? = nil
local reconcile_folds: ((WindowCx, { PaneInfo }?, { TabInfo }?) -> boolean)? = nil
local init_tab_sidebar: ((WindowCx, number, number?) -> ())? = nil
local sync_host_rails: ((WindowCx, string, any, { PaneInfo }, { TabInfo }, boolean, boolean) -> ())? = nil
local EPOCH_PROBE_MS = 5000
local host_tracker = activity.new_host_tracker()
local host_epochs: { [string]: string } = host_tracker.epochs
local team_actions = require("./blocks/team-actions")
local dispatch_close: { [number]: any } = {}
local owners: { [number]: any } = {}
local reserved: { [number]: boolean } = {}
local function release_ic_lock(pane: number, token: string)
	local lock = ic_reserved[pane]
	if lock and lock.token == token then
		ic_reserved[pane] = nil
		if not sync_reserved[pane] then reserved[pane] = nil end
	end
end
local function release_sync_lock(pane: number, token: string)
	if sync_reserved[pane] == token then
		sync_reserved[pane] = nil
		if not ic_reserved[pane] then reserved[pane] = nil end
	end
end
local function owner(pane: number): any
	if owners[pane] then return owners[pane] end
	local ok, raw = pcall(tern.kv.get, "team-pane:" .. pane)
	if ok and type(raw) == "table" then
		owners[pane] = raw
		return raw
	end
	return nil
end
local function save_owner(pane: number, item: any): boolean
	local ok = pcall(tern.kv.set, "team-pane:" .. pane, item)
	if ok then owners[pane] = item end
	return ok
end
local function cancel_auto_close(pane: number)
	dispatch_close[pane] = nil
	local meta = owner(pane)
	if meta and meta.auto_close then
		local updated = table.clone(meta)
		updated.auto_close, updated.auto_close_keep_file, updated.auto_close_deadline = nil, nil, nil
		save_owner(pane, updated)
	end
end
local function sum_git_stat(stat: { number }?): (number, number)
	if type(stat) ~= "table" then return 0, 0 end
	return tonumber(stat[1]) or 0, tonumber(stat[2]) or 0
end

local function summarize_git_status(
	branch: string?,
	st: any
): { branch: string, files: number, adds: number, dels: number }
	local seen: { [string]: boolean } = {}
	local adds, dels = 0, 0
	local function scan(list: { any }?)
		if type(list) ~= "table" then return end
		for _, f in list do
			if type(f) == "table" and type(f.path) == "string" then
				seen[f.path] = true
				local a1, d1 = sum_git_stat(f.staged_stat)
				local a2, d2 = sum_git_stat(f.unstaged_stat)
				adds += a1 + a2
				dels += d1 + d2
			end
		end
	end
	scan(st and st.staged)
	scan(st and st.unstaged)
	scan(st and st.conflicts)
	local files = 0
	for _ in seen do
		files += 1
	end
	return { branch = branch or "HEAD", files = files, adds = adds, dels = dels }
end

local function read_git_info(cx: WindowCx, cwd: string): { branch: string, files: number, adds: number, dels: number }?
	if cwd == "" then return nil end
	local now = os.time()
	local cached = git_cache[cwd]
	if cached and (cached.pending or (now - cached.at) < GIT_CACHE_TTL) then return cached.data end
	git_cache[cwd] = { at = now, pending = true, data = if cached then cached.data else nil }
	pcall(function()
		cx.git:repo(cwd):next(function(repo, err, active_cx)
			if not active_cx then
				git_cache[cwd] = { at = os.time(), pending = false, data = if cached then cached.data else nil }
				return
			end
			if err or not repo or type(repo.root) ~= "string" then
				git_cache[cwd] = { at = os.time(), pending = false, data = nil }
				return
			end
			local branch = repo.branch or "HEAD"
			active_cx.git:status(repo):next(function(st, err2, st_cx)
				if err2 or not st then
					git_cache[cwd] = {
						at = os.time(),
						pending = false,
						data = { branch = branch, files = 0, adds = 0, dels = 0 },
					}
				else
					git_cache[cwd] = { at = os.time(), pending = false, data = summarize_git_status(branch, st) }
				end
				if st_cx and pending_git_sync then pending_git_sync(st_cx) end
			end)
		end)
	end)
	return if cached then cached.data else nil
end
-- Shared mutable keys can have another writer (including the host panel).
-- Only the window-owned snapshot may use the last successful write as a cache.
local function kv_set(key: string, value: any, owned: boolean?, verify: boolean?): boolean
	if owned and not verify and state.equal(last_written[key], value) then return false end
	if not owned or verify then
		local ok, current = pcall(tern.kv.get, key)
		if ok and state.equal(current, value) then
			if owned then last_written[key] = value end
			return false
		end
	end
	local ok = pcall(tern.kv.set, key, value)
	if owned then last_written[key] = if ok then value else nil end
	return ok
end

export type LiveBotEntry = {
	pane: number,
	tab: number?,
	bot: string,
	cwd: string,
	state: string,
	state_ts: number?,
	unread: string?,
	git: { branch: string, files: number, adds: number, dels: number }?,
	last_message: string?,
	sid: string?,
}
-- Pane -> bot name (persisted in kv so reloads keep tracking active tabs/panes)
local function read_live_map(): { [string]: string }
	local ok, raw = pcall(tern.kv.get, keys.LIVE_PANES)
	if ok and type(raw) == "table" then
		local out: { [string]: string } = {}
		for k, v in raw do
			if type(k) == "string" and type(v) == "string" then out[k] = v end
		end
		return out
	end
	return {}
end

local function write_live_map(map: { [string]: string }) kv_set(keys.LIVE_PANES, map) end

local function current_session_id(cx: WindowCx): number?
	local ok, cur = pcall(function() return cx.sessions:current() end)
	if ok and type(cur) == "table" and type(cur.id) == "number" then return math.floor(cur.id) end
	local ok2, sess = pcall(function() return cx.session:sessions() end)
	if ok2 and type(sess) == "table" then
		for _, s in sess do
			if s.current and type(s.id) == "number" then return math.floor(s.id) end
		end
	end
	return nil
end

local function panel_sessions(panes: { PaneInfo }, tabs: { TabInfo }): { [string]: number }
	local tab_session: { [number]: number } = {}
	for _, t in tabs do
		tab_session[t.id] = t.session
	end
	local map: { [string]: number } = {}
	for _, p in panes do
		if p.block == KIND and p.tab then map[tostring(p.pane)] = tab_session[p.tab] end
	end
	return map
end

local PARKED_SESSIONS_KV = "parked_sessions"

local function parked_sessions(): { [string]: number }
	local ok, raw = pcall(tern.kv.get, PARKED_SESSIONS_KV)
	return if ok and type(raw) == "table" then raw else {}
end

-- Pane -> session id (omp/pi), so the history list can hide sessions that are open.
local function read_live_sids(): { [string]: string }
	local ok, raw = pcall(tern.kv.get, keys.LIVE_SIDS)
	local out: { [string]: string } = {}
	if ok and type(raw) == "table" then
		for k, v in raw do
			if type(k) == "string" and type(v) == "string" then out[k] = v end
		end
	end
	return out
end

local function read_parent_map(): { [string]: number }
	local ok, raw = pcall(tern.kv.get, keys.PARENT_PANES)
	local out: { [string]: number } = {}
	if ok and type(raw) == "table" then
		for k, v in raw do
			if type(k) == "string" and type(v) == "number" then out[k] = v end
		end
	end
	return out
end

local function register_parent_pane(child: number, parent: number)
	if child == parent then return end
	local map = read_parent_map()
	map[tostring(child)] = parent
	kv_set(keys.PARENT_PANES, map)
end

local function register_live_pane(pane: number, bot: string)
	local map = read_live_map()
	map[tostring(pane)] = bot
	write_live_map(map)
end

local function unregister_live_pane(pane: number)
	local map = read_live_map()
	local k = tostring(pane)
	if map[k] ~= nil then
		map[k] = nil
		write_live_map(map)
	end
	local sids = read_live_sids()
	if sids[k] then
		sids[k] = nil
		kv_set(keys.LIVE_SIDS, sids)
	end
end

local function forget_pane(pane: number)
	if owner(pane) then save_owner(pane, nil) end
	reserved[pane] = nil
	ic_reserved[pane] = nil
	ic_steering[pane] = nil
	sync_reserved[pane] = nil
	ic_keep_parked[pane] = nil
	dispatch_parked_intent[pane] = nil
	dispatch_close[pane] = nil
	pane_state_cache[pane] = nil
	unread_state[pane] = nil
	unregister_live_pane(pane)
	local k = tostring(pane)
	local pmap = read_parent_map()
	local changed = false
	for child, parent in pmap do
		if child == k or parent == pane then
			pmap[child] = nil
			changed = true
		end
	end
	if changed then kv_set(keys.PARENT_PANES, pmap) end
	local parked = parked_sessions()
	if parked[k] then
		parked[k] = nil
		kv_set(PARKED_SESSIONS_KV, parked)
	end
end
local function find_pane(cx: WindowCx, id: number?, all_panes: { PaneInfo }?): PaneInfo?
	if id == nil then return nil end
	for _, p in (all_panes or cx.session:panes()) do
		if p.pane == id then return p end
	end
	return nil
end

local function focused_cwd(cx: WindowCx, all_panes: { PaneInfo }?, focused_override: number?): string?
	local f = if focused_override ~= nil then focused_override else cx.session:focused()
	if not f then return nil end
	local panes = all_panes or cx.session:panes()
	local p = find_pane(cx, f, panes)
	if p and type(p.cwd) == "string" and p.cwd ~= "" and p.block ~= KIND then return p.cwd end
	-- If sidebar is currently focused, check the previous focused pane or active tab's other panes
	local pf = prev_focus[f]
	if pf then
		local pp = find_pane(cx, pf, panes)
		if p and pp and p.tab == pp.tab and type(pp.cwd) == "string" and pp.cwd ~= "" then return pp.cwd end
	end
	local tab = if p then p.tab else nil
	if tab then
		for _, op in panes do
			if op.tab == tab and op.pane ~= f and op.block ~= KIND and type(op.cwd) == "string" and op.cwd ~= "" then
				return op.cwd
			end
		end
	end
	return nil
end

local function collect_live_bots(
	cx: WindowCx,
	target_sid: number?,
	panes: { PaneInfo }?,
	all_tabs: { TabInfo }?,
	all_agents: { AgentBlock }?
): { LiveBotEntry }
	local tsid = if target_sid ~= nil then target_sid else current_session_id(cx)
	local tab_session: { [number]: number } = {}
	for _, t in (all_tabs or cx.session:tabs()) do
		tab_session[t.id] = t.session
	end
	local map = read_live_map()
	local agents = all_agents or cx.agents:list()
	local parked = parked_sessions()
	local pane_tab: { [number]: number } = {}
	local session_panes: { [number]: boolean } = {}
	local is_parked = {}
	for _, p in (panes or cx.session:panes()) do
		local psid = if p.tab then tab_session[p.tab] else parked[tostring(p.pane)]
		if (p.tab or p.parked) and tsid ~= nil and psid == tsid then
			is_parked[p.pane] = p.parked == true
			session_panes[p.pane] = true
			if p.tab then pane_tab[p.pane] = p.tab end
		end
	end
	local out: { LiveBotEntry } = {}
	local sids = read_live_sids()
	for _, a in agents do
		local k = tostring(a.pane)
		if session_panes[a.pane] then
			local bot_name = map[k]
			if not bot_name then
				-- Infer manual launches without enumerating every bot directory.
				bot_name = string.match(a.cwd, "^(.+)/[^/]+$") == bots.ROOT and folder_tail(a.cwd) or nil
			end
			if bot_name and bots.is_bot(bot_name) then
				local meta = owner(a.pane)
				local owned = meta
					and meta.window == cx:window_key()
					and meta.session == tsid
					and meta.bot == bot_name
					and meta.cwd == a.cwd
					and meta.sid == sids[k]
				local entry = dispatch_close[a.pane]
				local st_rec = policy.record_pane_state(pane_state_cache, a.pane, a.state, os.time(), false)
				if a.state == "working" then unread_state[a.pane] = nil end
				local preview = if type(a.last_message) == "string" and a.last_message ~= ""
					then string.gsub(string.sub(a.last_message, 1, 140), "%s+", " ")
					else nil
				table.insert(out, {
					pane = a.pane,
					tab = pane_tab[a.pane],
					bot = bot_name,
					cwd = a.cwd,
					state = a.state,
					state_ts = st_rec.ts,
					unread = unread_state[a.pane],
					git = read_git_info(cx, a.cwd),
					last_message = preview,
					sid = sids[k],
					identity = owned and meta.identity,
					owned = owned == true,
					parked = is_parked[a.pane],
					pinned = meta and meta.pinned == true,
					dispatch = meta and meta.dispatch == true,
					delivery_error = a.delivery_error,
					busy = reserved[a.pane] == true or ic_reserved[a.pane] ~= nil or sync_reserved[a.pane] ~= nil,
					reusable = owned and not meta.dispatch and not meta.resumed and not a.delivery_error,
					saved = entry and entry.saved and entry.finished and (not entry.keep_file or not tern.fs.exists(
						entry.keep_file
					)) and (not entry.deadline or tern.now() < entry.deadline),
					model = a.model,
					launched_model = meta and meta.launched_model,
					launched_thinking = meta and meta.launched_thinking,
					agent = meta and meta.policy and meta.policy.agent,
					profile_id = meta and meta.profile_id,
					read_only_enforcement = meta and meta.read_only_enforcement,
				})
			end
		end
	end

	table.sort(out, function(a, b) return a.pane < b.pane end)
	return out
end

local function live_entry(cx: WindowCx, pane: number): any
	for _, e in collect_live_bots(cx) do
		if e.pane == pane then return e end
	end
	return nil
end

local function close_dispatch_when_ready(pane: number)
	local entry = dispatch_close[pane]
	if not entry or not entry.finished or not entry.saved or entry.queued then return end
	entry.queued = true
	tern.timer(350, function(cx)
		if dispatch_close[pane] ~= entry or not cx then return end
		entry.queued = false
		local live = live_entry(cx, pane)
		local kept = entry.keep_file and tern.fs.exists(entry.keep_file)
		if not policy.can_close(entry, live, tern.now(), cx.session:focused(), kept == true) then return end
		entry.queued = true
		local ok = pcall(function() cx.layout:close(pane) end)
		if not ok then
			entry.queued = false
			entry.failures = (entry.failures or 0) + 1
			if entry.failures >= 3 then cancel_auto_close(pane) end
			if entry.failures == 1 then cx:toast("error", "自动关闭失败，仍保留分块", tostring(pane)) end
		end
	end)
end

local IDLE_GC_SEC = policy.IDLE_GC_SEC

local function dispatch_result_saved(pane: number, saved: boolean)
	local entry = dispatch_close[pane]
	if not entry and saved then
		local meta = owner(pane)
		if meta and meta.auto_close == true then
			local restored = table.clone(meta)
			restored.pane = pane
			restored.finished = true
			restored.saved = true
			restored.deadline = meta.auto_close_deadline
			restored.keep_file = meta.auto_close_keep_file
			dispatch_close[pane] = restored
			entry = restored
		end
	end
	if not entry then return end
	if not saved then
		cancel_auto_close(pane)
		return
	end
	entry.saved = true
	close_dispatch_when_ready(pane)
end

local function reusable(cx: WindowCx, name: string, cwd: string?): any
	local e = policy.reusable(collect_live_bots(cx), name, cwd or bots.dir(name), reserved)
	if not e then return nil end
	local config, err = bots.read_json(name)
	if err then error(err) end
	local meta = owner(e.pane)
	if
		not state.equal(meta.policy, {
			agent = config.agent or "omp",
			readOnly = config.readOnly,
			mcps = config.mcps,
			skills = config.skills,
			addDirs = config.addDirs,
			model = config.model,
		})
	then
		return nil
	end
	return e
end

local function submit(cx: WindowCx, pane: number, text: string)
	cx.agents:ask(pane, text)
	reserved[pane] = true
	policy.record_pane_state(
		pane_state_cache,
		pane,
		if pane_state_cache[pane] then pane_state_cache[pane].state else "idle",
		os.time(),
		true
	)
end

local function collect_window_nav(
	tsid: number?,
	panes: { PaneInfo },
	tabs: { TabInfo },
	agents: { AgentBlock },
	focused: number?,
	feishu_by_pane: { [number]: boolean }
): { any }
	local tabs_out: { any } = {}
	local by_tab: { [number]: { any } } = {}
	local active_tab: number? = nil
	for _, p in panes do
		if p.pane == focused then
			active_tab = p.tab
			break
		end
	end
	for _, t in tabs do
		if tsid == nil or t.session == tsid then
			local item = { id = t.id, title = t.title, active = t.id == active_tab, panes = {} }
			by_tab[t.id] = item.panes
			table.insert(tabs_out, item)
		end
	end

	local map = read_live_map()
	local pmap = read_parent_map()
	local parked = parked_sessions()
	local agent_by_pane: { [number]: AgentBlock } = {}
	for _, a in agents do
		agent_by_pane[a.pane] = a
	end

	local parked_panes: { any } = {}
	for _, p in panes do
		local tid = p.tab
		local parked_session = parked[tostring(p.pane)]
		local bucket = if tid
			then by_tab[tid]
			elseif p.parked and (not parked_session or not tsid or parked_session == tsid) then parked_panes
			else nil
		if bucket and p.block ~= KIND and not feishu_by_pane[p.pane] then
			local ag = agent_by_pane[p.pane]
			local k = tostring(p.pane)
			local bot_name = map[k]
			if not bot_name and ag and string.match(ag.cwd, "^(.+)/[^/]+$") == bots.ROOT then
				local name = folder_tail(ag.cwd)
				if bots.is_bot(name) then bot_name = name end
			end
			local preview = if ag
					and type(ag.last_message) == "string"
					and ag.last_message ~= ""
				then string.gsub(string.sub(ag.last_message, 1, 90), "%s+", " ")
				else nil
			table.insert(bucket, {
				pane = p.pane,
				title = if type(p.title) == "string" then p.title else "",
				cwd = if type(p.cwd) == "string" then p.cwd else "",
				block = p.block,
				bot = bot_name,
				parent = pmap[k],
				parked = p.parked == true,
				state = if ag and type(ag.state) == "string" then ag.state else nil,
				last_message = preview,
			})
		end
	end

	local non_empty: { any } = {}
	for _, item in tabs_out do
		if #item.panes > 0 then table.insert(non_empty, item) end
	end
	if #parked_panes > 0 then
		table.insert(non_empty, {
			id = -1,
			title = "后台停靠",
			active = false,
			parked = true,
			panes = parked_panes,
		})
	end
	return non_empty
end

local FEISHU_AGENT_ID = "tern-feishu"

local function valid_feishu_sid(sid: string): boolean return #sid == 32 and string.match(sid, "^[a-f0-9]+$") ~= nil end

local function tracked_feishu_panes(): { [string]: number }
	local ok, stored = pcall(tern.kv.get, keys.FEISHU_PANES)
	return if ok and type(stored) == "table" then stored else {}
end

local function feishu_sid(line: string): string?
	local plain = string.gsub(line, "['\"]", "")
	local sid = string.match(plain, "^%s*tern acp tern%-feishu %-%-resume ([a-f0-9]+)%s*$")
		or string.match(plain, "^%s*tern acp %-%-resume tern%-feishu:([a-f0-9]+)%s*$")
	return if sid and valid_feishu_sid(sid) then sid else nil
end

local function feishu_panes(panes: { PaneInfo }, agents: { AgentBlock }, tracked: { [string]: number }): any
	local by_pane, fallback, result = {}, {}, {}
	for _, agent in agents do
		by_pane[agent.pane] = agent
	end
	for sid, pane in tracked do
		if valid_feishu_sid(sid) then fallback[pane] = sid end
	end
	for _, pane in panes do
		local agent = by_pane[pane.pane]
		local command = if agent and type(agent.command) == "string" then agent.command else ""
		local line = if pane.running then pane.running.line else ""
		local sid = feishu_sid(line) or feishu_sid(command)
		if
			not sid
			and line == ""
			and pane.cwd == tern.plugin.data
			and (agent ~= nil or pane.kind == "agent")
			and not pane.at_prompt
		then
			sid = fallback[pane.pane]
		end
		if sid and pane.exited == nil and not pane.error and (not agent or agent.state ~= "exited") then
			result[sid] = {
				pane = pane.pane,
				parked = pane.parked == true,
				working = pane.busy == true or (agent and agent.state == "working") == true,
			}
		end
	end
	return result
end

local snapshot_timer: TimerHandle? = nil
local window_key: string? = nil

-- Where each pane last sat in a tab, and the session a parked pane left from.
local pane_home: { [number]: { session: number, tab: number } } = {}
local parked_home: { [number]: number } = {}

-- Clicking a parked pane's agent notification makes Tern deal it into the current
-- tab, even from another session. Put such a pane back in the session it was parked
-- from and show it there; the deck itself only unparks within its own session.
local function return_strays(cx: WindowCx, panes: { PaneInfo }, tabs: { TabInfo }): boolean
	local tab_session: { [number]: number } = {}
	local first_tab: { [number]: number } = {}
	for _, t in tabs do
		tab_session[t.id] = t.session
		if first_tab[t.session] == nil then first_tab[t.session] = t.id end
	end
	local recorded: { [string]: number }? = nil
	local moved = false
	for _, p in panes do
		if p.parked then
			if parked_home[p.pane] == nil then
				recorded = recorded or parked_sessions()
				local key = tostring(p.pane)
				local last = pane_home[p.pane]
				local home = recorded[key] or (if last then last.session else nil)
				parked_home[p.pane] = home
				if home and recorded[key] == nil then
					recorded[key] = home
					kv_set(PARKED_SESSIONS_KV, recorded)
				end
			end
		elseif p.tab then
			local session = tab_session[p.tab]
			local home = parked_home[p.pane]
			parked_home[p.pane] = nil
			if home and session and home ~= session and first_tab[home] then
				local last = pane_home[p.pane]
				local target = if last and tab_session[last.tab] == home then last.tab else first_tab[home]
				if cx.layout:move_to_tab(p.pane, target) then
					cx.sessions:switch(home)
					cx.layout:focus(p.pane)
					session = home
					moved = true
				end
			end
			if session then
				local tab = if session == tab_session[p.tab] then p.tab else (cx.session:tab_of(p.pane) or p.tab)
				pane_home[p.pane] = { session = session, tab = tab }
			end
		end
	end
	return moved
end

-- A new-session payload's launch choice: the backup, or a one-off Agent/model picked from the menu.
local function new_launch(payload: { [string]: any }): { [string]: any }
	local agent = if type(payload.agent) == "string" and bots.AGENT_LABELS[payload.agent] then payload.agent else nil
	local model = if type(payload.model) == "string" and string.find(payload.model, "%S") then payload.model else nil
	return { use_backup = payload.backup == true, agent = agent, model = model }
end

-- Only one-off picks go into the Bot's recent list; primary and backup already have their own entries.
local function remember_pick(payload: { [string]: any })
	local launch = new_launch(payload)
	if payload.pick == true and launch.agent then bots.remember_launch(payload.bot, launch.agent, launch.model) end
end

local function sync_live_snapshot(cx: WindowCx, verify: boolean?, skip_reconcile: boolean?, allow_probe: boolean?)
	if snapshot_timer then
		snapshot_timer:cancel()
		snapshot_timer = nil
	end
	local window = cx:window_key()
	window_key = window
	local panes, tabs, agents = cx.session:panes(), cx.session:tabs(), cx.agents:list()
	if return_strays(cx, panes, tabs) then
		panes, tabs = cx.session:panes(), cx.session:tabs()
	end
	local tsid = current_session_id(cx)
	local focused = cx.session:focused()
	local agent_state: { [number]: string } = {}
	for _, a in agents do
		agent_state[a.pane] = a.state
	end
	for pane_id, lock in ic_reserved do
		local st = agent_state[pane_id]
		if st == "working" or st == "waiting_input" then
			lock.saw_busy = true
		elseif st == nil or st == "exited" or (lock.timed_out and lock.saw_busy and st == "idle") then
			release_ic_lock(pane_id, lock.token)
		end
	end
	for _, pane in panes do
		if not pane.parked then cancel_auto_close(pane.pane) end
	end
	local feishu = feishu_panes(panes, agents, tracked_feishu_panes())
	local feishu_by_pane: { [number]: boolean } = {}
	for _, info in feishu do
		feishu_by_pane[info.pane] = true
	end
	local live_entries = collect_live_bots(cx, tsid, panes, tabs, agents)
	-- Clone live entries so snapshot writes (last_written) and widget_cache never share mutable tables.
	local snapshot_live = state.clone_entries(live_entries)
	local snapshot = {
		session = tsid,
		panels = panel_sessions(panes, tabs),
		activity_rail = activity.enabled(),
		window_os = tern.runtime.os,
		live = tern.json.array(snapshot_live),
		intercom = ic_store.snapshot(tern.now(), tsid),
		nav = tern.json.array(collect_window_nav(tsid, panes, tabs, agents, focused, feishu_by_pane)),
		feishu = feishu,
		focused_pane = focused,
		focused_cwd = focused_cwd(cx, panes, focused),
	}
	local widget_changed = state.widget_set_live(widget_cache, tsid, live_entries, true, bots.is_recent_failure)
	local ok_f, raw_f = pcall(tern.kv.get, state.failure_key(window, tsid))
	if ok_f then widget_changed = update_widget_failure(tsid, raw_f) or widget_changed end
	local key = state.key(window)
	local previous = last_written[key]
	local changed_panel_state = not previous
		or previous.activity_rail ~= snapshot.activity_rail
		or previous.window_os ~= snapshot.window_os
		or not state.equal(previous.feishu, feishu)
	local wrote_snapshot = kv_set(key, snapshot, true, verify)
	if wrote_snapshot or widget_changed then tern.chrome.refresh() end
	if not skip_reconcile and reconcile_folds then reconcile_folds(cx, panes, tabs) end
	if update_activity then update_activity(cx, snapshot, panes) end
	if sync_host_rails then
		sync_host_rails(
			cx,
			window,
			snapshot,
			panes,
			tabs,
			wrote_snapshot and changed_panel_state,
			if allow_probe ~= nil then allow_probe else verify == true
		)
	end
end
local function queue_snapshot(cx: WindowCx)
	local snapshot = last_written[state.key(cx:window_key())]
	if not snapshot or snapshot.session ~= current_session_id(cx) then
		sync_live_snapshot(cx)
	elseif not snapshot_timer then
		snapshot_timer = tern.timer(50, function(now_cx)
			snapshot_timer = nil
			if now_cx then sync_live_snapshot(now_cx) end
		end)
	end
end

pending_git_sync = function(cx: WindowCx) queue_snapshot(cx) end
local function read_last_failure(cx: WindowCx): { [string]: any }?
	local ok, raw = pcall(tern.kv.get, state.failure_key(cx:window_key(), current_session_id(cx)))
	return if ok and bots.is_recent_failure(raw) then raw else nil
end
local find_watcher_bot = bots.watcher_bot

local function ensure_auto_tidy_schedule()
	local any_auto = false
	for _, m in bots.list() do
		if m.auto_tidy then
			any_auto = true
			break
		end
	end
	local ok_id, saved_id = pcall(tern.kv.get, keys.AUTO_TIDY_TASK_ID)
	local existing_id = if ok_id and type(saved_id) == "number" then saved_id else nil

	if not any_auto then
		if existing_id then
			pcall(tern.carly.cancel, existing_id)
			kv_set(keys.AUTO_TIDY_TASK_ID, nil)
		end
		return
	end

	if existing_id then
		for _, t in tern.carly.tasks() do
			if t.id == existing_id then return end
		end
	end

	local ok_sched, new_id = pcall(tern.carly.schedule, {
		title = "Bots daily memory tidy-up",
		when = "daily 23:30",
		once = false,
		prompt = 'Check plugins["tern-bots"].list_bots() and run plugins["tern-bots"].tidy_auto_bots() to summarize recent memories for bots that opted into auto-tidy.',
	})
	if ok_sched and type(new_id) == "number" then kv_set(keys.AUTO_TIDY_TASK_ID, new_id) end
end

-- The pane new bot sessions split off: the focused pane, or when the Bots panel
-- itself has focus, the pane that had focus before it (else any other pane in its tab).
local function anchor_pane(cx: WindowCx): number?
	local f = cx.session:focused()
	if not f then return nil end
	local p = find_pane(cx, f)
	if p and p.block ~= KIND then return f end
	local pf = prev_focus[f]
	local pp = find_pane(cx, pf)
	if p and pp and pp.tab == p.tab and pp.block ~= KIND then return pf end
	if p and p.tab then
		for _, op in cx.session:panes() do
			if op.tab == p.tab and op.pane ~= f and op.block ~= KIND then return op.pane end
		end
	end
	return nil
end

-- Keep the sidebar and existing layout intact. Prefer growing the Bot area
-- over repeatedly shrinking the dispatcher's pane.
local function bot_split(cx: WindowCx, anchor: number): (number?, ("right" | "down")?)
	local tab = cx.session:tab_of(anchor)
	local layout = if tab then cx.session:layout(tab) else nil
	if not layout or not layout.root then return nil, nil end
	local live = read_live_map()
	local sidebar: { [number]: boolean } = {}
	for _, p in cx.session:panes() do
		if p.tab == tab and p.block == KIND then sidebar[p.pane] = true end
	end
	local best: number? = nil
	local direction: ("right" | "down")? = nil
	local best_rank, best_area = 0, 0
	local function visit(node: any, width: number, height: number)
		if node.pane then
			if sidebar[node.pane] then return end
			local right = width >= 0.44 and height >= 0.24
			local down = width >= 0.22 and height >= 0.48
			if not right and not down then return end
			local rank = if live[tostring(node.pane)] then 3 elseif node.pane == anchor then 2 else 1
			local area = width * height
			if rank > best_rank or (rank == best_rank and area > best_area) then
				best, best_rank, best_area = node.pane, rank, area
				-- Shares are normalized to the tab; bias a wide workspace toward columns.
				direction = if right and (not down or width * 1.8 >= height) then "right" else "down"
			end
			return
		end
		local ratio = node.ratio
		if node.split == "right" then
			visit(node[1], width * ratio, height)
			visit(node[2], width * (1 - ratio), height)
		else
			visit(node[1], width, height * ratio)
			visit(node[2], width, height * (1 - ratio))
		end
	end
	visit(layout.root, 1, 1)
	return best, direction
end

-- Splits a suitable pane in the current tab by default (via `split_anchor` or `anchor_pane(cx)`),
-- falling back to a new tab only when no pane in the tab can accommodate a split.
-- `prompt` is the first message; `session_id` resumes sidebar history.
local background_tabs: { [number]: boolean } = {}
local spawning_background_tab = false

local function start_bot(
	cx: WindowCx,
	name: string,
	prompt: string,
	cwd_override: string?,
	session_id: string?,
	split_anchor: number?,
	reply_file: string?,
	resume_agent: string?,
	background: boolean?,
	launch: any?,
	tracker: any?
): (number, string, string?)
	if not bots.is_bot(name) then error("no bot named " .. name) end
	local tsid = current_session_id(cx)
	local target_cwd = if type(cwd_override) == "string" and cwd_override ~= "" then cwd_override else bots.dir(name)
	local config: { [string]: any }, err: string?, raw_config: { [string]: any }, eff_profile_id: string?
	if launch and launch.config_override then
		config, err, raw_config, eff_profile_id =
			launch.config_override, nil, launch.raw_config or launch.config_override, launch.profile_id
	else
		config, err, raw_config, eff_profile_id = bots.read_json_for_profile(name, launch and launch.route_profile)
	end
	if err then error(err) end
	local route_override = if launch then launch.route else nil
	local effective_session_id: string? = if type(session_id) == "string" and session_id ~= ""
		then session_id
		elseif launch and type(launch.reopen_sid) == "string" and launch.reopen_sid ~= "" then launch.reopen_sid
		else nil
	local eff_route = route_override
		or bots.resolve_route(config, raw_config, launch, launch and launch.use_backup == true, eff_profile_id)
	local effective_resume_agent: string? = if resume_agent ~= nil
		then resume_agent
		elseif effective_session_id ~= nil then eff_route.agent
		else nil
	local cmd, sid, agent, launched_model, launched_thinking = bots.build_command(
		name,
		effective_session_id,
		prompt,
		reply_file,
		tsid,
		effective_resume_agent,
		target_cwd,
		launch and launch.model,
		launch and launch.use_backup,
		launch and launch.agent,
		if launch and (launch.config_override or launch.route_profile) then config else nil,
		route_override,
		launch and (launch.explicit_thinking or launch.thinking)
	)
	local pane: number? = nil
	local anchor = split_anchor or anchor_pane(cx)
	local reveal = if background then { focus = false } else nil
	-- A layout call can launch the command even if later bookkeeping throws.
	if tracker then tracker.attempted = true end
	if anchor and not (launch and launch.new_tab) then
		local target, direction = bot_split(cx, anchor)
		if target and direction then
			pane = cx.layout:split(target, direction, { cwd = target_cwd, command = cmd }, reveal)
		end
	end
	local new_tab = pane == nil
	if new_tab then
		spawning_background_tab = background == true
		local ok, result = pcall(function() return cx.layout:new_tab({ cwd = target_cwd, command = cmd }, reveal) end)
		spawning_background_tab = false
		if not ok then error(result) end
		pane = result
	end
	if pane == nil then pane = cx.layout:new_tab({ cwd = target_cwd, command = cmd }) end
	if pane == nil then error("无法打开新会话") end
	if tracker then tracker.pane = pane end
	if new_tab and background then
		local tab = cx.session:tab_of(pane)
		if tab then background_tabs[tab] = true end
	end
	register_live_pane(pane, name)
	local meta = {
		identity = if launch and launch.identity then launch.identity else bots.new_session_id(),
		window = cx:window_key(),
		session = tsid,
		bot = name,
		cwd = target_cwd,
		sid = sid,
		dispatch = background == true,
		resumed = effective_session_id ~= nil,
		reopened = launch ~= nil and launch.reopened == true,
		reopened_from = launch and launch.reopened_from,
		job_id = launch and launch.job_id,
		launched_model = launched_model,
		launched_thinking = launched_thinking,
		profile_id = eff_profile_id,
		read_only_enforcement = eff_route.read_only_enforcement,
		effective_mcp_policy = eff_route.effective_mcp_policy,
		effective_tools = eff_route.effective_tools,
		auto_fallback_enabled = eff_route.auto_fallback_enabled,
		auto_chain = eff_route.auto_chain,
		task_type = launch and launch.task_type,
		version = launch and launch.version,
		review_of = launch and launch.review_of,
		verify_of = launch and launch.verify_of,
		ancestors = tracker and tracker.ancestors,
		depth = tracker and tracker.depth,
		policy = {
			agent = agent,
			readOnly = config.readOnly,
			mcps = config.mcps,
			skills = config.skills,
			addDirs = config.addDirs,
			model = config.model,
		},
	}
	if not save_owner(pane, meta) then cx:toast("error", "无法持久记录分块归属", name) end
	if prompt ~= "" then reserved[pane] = true end
	if sid then
		local sids = read_live_sids()
		sids[tostring(pane)] = sid
		kv_set(keys.LIVE_SIDS, sids)
	end
	if background then
		if tsid then
			local parked = parked_sessions()
			parked[tostring(pane)] = tsid
			kv_set(PARKED_SESSIONS_KV, parked)
		end
	else
		sync_live_snapshot(cx)
	end
	return pane, agent, sid
end

-- Calls done(reply, err) once with the bot's reply. Launch-time prompts can arrive after the
-- pane first reports idle, so an empty reply keeps waiting until the deadline. Pi launches
-- publish through reply_file instead. `alive` returning false abandons the wait silently.
local function await_reply(
	cx: WindowCx,
	pane: number,
	reply_file: string?,
	timeout_ms: number,
	alive: (() -> boolean)?,
	on_done: (reply: string?, err: string?) -> ()
)
	local deadline = tern.now() + timeout_ms
	local finished = false
	local function done(reply: string?, err: string?)
		if finished or (alive and not alive()) then return end
		finished = true
		on_done(reply, err)
	end
	if reply_file then
		-- After giving up, keep sweeping for a late write so replies/ never accumulates.
		local function sweep(left: number)
			if tern.fs.exists(reply_file) then
				pcall(tern.fs.remove, reply_file)
			elseif left > 0 then
				tern.timer(5000, function() sweep(left - 1) end)
			end
		end
		local function poll()
			-- For botctl, a missing request means its owner is cleaning the
			-- entire directory; the Pi writer will not recreate it.
			if alive and not alive() then return end
			if tern.fs.exists(reply_file) then
				local ok, reply = pcall(function() return tern.json.decode(tern.fs.read(reply_file, 1048576)) end)
				pcall(tern.fs.remove, reply_file)
				local text = if ok
						and type(reply) == "table"
						and type(reply.reply) == "string"
						and reply.reply ~= ""
					then reply.reply
					else nil
				local err = if ok
						and type(reply) == "table"
						and type(reply.error) == "string"
						and reply.error ~= ""
					then reply.error
					else nil
				if text or err then
					done(text, err)
				else
					done(nil, "Pi 回复文件无效：缺少 reply 或 error")
				end
			elseif tern.now() >= deadline then
				done(nil, "等待 Pi 首轮回复超时；请检查分块")
				sweep(120)
			else
				tern.timer(300, poll)
			end
		end
		tern.timer(300, poll)
		return
	end
	local function wait(active_cx: WindowCx?)
		if finished or (alive and not alive()) then return end
		local remaining_ms = math.floor(deadline - tern.now())
		if not active_cx or remaining_ms <= 0 then
			done(nil, "等待 Bot 回复超时；请检查分块和产物")
			return
		end
		-- A closed pane makes wait() throw synchronously; report it instead of losing done().
		local ok, failure = pcall(function()
			active_cx.agents:wait(pane, { timeout = remaining_ms }):next(function(text, err)
				if not err and (not text or text == "") then
					tern.timer(500, wait)
				else
					done(text, err)
				end
			end)
		end)
		if not ok then done(nil, "等待 Bot 回复失败：" .. tostring(failure)) end
	end
	wait(cx)
end

-- Starts a bot on `prompt` and reports its first reply.
local function start_and_await(
	cx: WindowCx,
	name: string,
	prompt: string,
	cwd: string?,
	timeout_ms: number,
	done: (pane: number, reply: string?, err: string?) -> (),
	background: boolean?
)
	local reply_file = bots.new_reply_file()
	local pane, agent = start_bot(cx, name, prompt, cwd, nil, nil, reply_file, nil, background)
	await_reply(
		cx,
		pane,
		if agent == "pi" then reply_file else nil,
		timeout_ms,
		nil,
		function(reply, err) done(pane, reply, err) end
	)
end

-- The bot running in `pane`, tracked or inferred from its ~/bots/<name> folder.
local function bot_of_pane(cx: WindowCx, pane: number): string?
	local tracked = read_live_map()[tostring(pane)]
	if tracked then return tracked end
	local info = find_pane(cx, pane)
	if info and type(info.cwd) == "string" then
		-- May be an alias spelling (case, NFC/NFD) of the folder; dispatch compares identities.
		local prefix = bots.ROOT .. "/"
		local tail = if string.sub(info.cwd, 1, #prefix) == prefix then string.sub(info.cwd, #prefix + 1) else nil
		if tail and bots.is_bot(tail) then return tail end
	end
	return nil
end

local function dispatch_ancestors(cx: WindowCx, pane: number?): ({ string }, number)
	if pane == nil then return {}, 0 end
	local pmap = read_parent_map()
	local seen: { [number]: boolean } = { [pane] = true }
	local out: { string } = {}
	local depth = 0
	local prior = owner(pane)
	if prior and prior.depth then return prior.ancestors or {}, prior.depth end
	local cur: number? = pmap[tostring(pane)]
	while cur ~= nil and not seen[cur] and depth < 16 do
		seen[cur] = true
		depth += 1
		local b = bot_of_pane(cx, cur)
		if b then table.insert(out, b) end
		cur = pmap[tostring(cur)]
	end
	return out, depth
end

-- Fixed-length tag for a bot name (FNV-1a 32-bit), for widget action ids capped at 64 chars.
local function name_tag(name: string): string
	local h = 2166136261
	for i = 1, #name do
		h = bit32.bxor(h, string.byte(name, i))
		h = (bit32.lshift(h, 24) + h * 403) % 4294967296 -- h * (2^24 + 403), exact in doubles
	end
	return string.format("%08x", h)
end
local function enforce_keep_parked(cx: WindowCx, pane: number, expected_token: number)
	if ic_keep_parked[pane] ~= expected_token then return end
	local info = find_pane(cx, pane)
	if not info then
		ic_keep_parked[pane] = nil
		return
	end
	if not info.parked then pcall(function() cx.layout:park(pane) end) end
end

local function preserve_parked_after_ask(cx: WindowCx, pane: number)
	local token = (ic_keep_parked[pane] or 0) + 1
	ic_keep_parked[pane] = token
	enforce_keep_parked(cx, pane, token)
	for _, delay_ms in { 150, 500, 1200 } do
		tern.timer(delay_ms, function(now_cx) enforce_keep_parked((now_cx or cx) :: WindowCx, pane, token) end)
	end
end

local function gc_idle_dispatches(cx: WindowCx, idle_sec: number, bot_filter: string?): { number }
	local closed: { number } = {}
	local now_sec = os.time()
	local focused = cx.session:focused()
	for _, e in collect_live_bots(cx) do
		local meta = owner(e.pane)
		if not jobs.has_active(e.pane) and policy.can_gc_idle(e, meta, now_sec, idle_sec, focused, bot_filter) then
			if pcall(function() cx.layout:close(e.pane) end) then table.insert(closed, e.pane) end
		end
	end
	if #closed > 0 then sync_live_snapshot(cx) end
	return closed
end

local function reuse_bot(
	cx: WindowCx,
	pane: number,
	name: string,
	prompt: string,
	cwd_override: string?,
	split_anchor: number?,
	launch: any?,
	tracker: any?
): (number, string, string?)
	if not bots.is_bot(name) then error("no bot named " .. name, 0) end
	local target_cwd = if type(cwd_override) == "string" and cwd_override ~= "" then cwd_override else bots.dir(name)
	local config, err, raw_config, eff_profile_id = bots.read_json_for_profile(name, launch and launch.route_profile)
	if err then error(err, 0) end
	local eff_route = (launch and launch.route) or bots.resolve_route(config, raw_config, launch, false, eff_profile_id)
	local agent = eff_route.agent
	if jobs.has_active(pane) then
		error("目标分块 #" .. tostring(pane) .. " 仍有未完成的任务，无法复用", 0)
	end
	local live = live_entry(cx, pane)
	local meta = owner(pane)
	local ok_reuse, why = policy.can_reuse_pane(live, meta, {
		bot = name,
		cwd = target_cwd,
		agent = agent,
		readOnly = config.readOnly == true,
		require_hard_readonly = launch and launch.require_hard_readonly == true,
		profile_id = eff_profile_id,
		expected_model = eff_route.model,
		model = launch and launch.explicit_model,
		expected_thinking = eff_route.thinking,
		thinking = launch and launch.explicit_thinking,
		auto_fallback_enabled = eff_route.auto_fallback_enabled,
		auto_chain = eff_route.auto_chain,
		effective_mcp_policy = eff_route.effective_mcp_policy,
		reserved = reserved[pane] == true or ic_reserved[pane] ~= nil or sync_reserved[pane] ~= nil,
	})
	if not ok_reuse then error(why or "目标分块不可复用", 0) end
	local expected_policy = {
		agent = agent,
		readOnly = config.readOnly,
		mcps = config.mcps,
		skills = config.skills,
		addDirs = config.addDirs,
		model = config.model,
	}
	if not state.equal(meta.policy, expected_policy) then
		error("目标分块配置策略已变更（MCP/技能/目录/默认模型不同），请省略 pane 新开", 0)
	end
	local was_parked = (live and live.parked == true) or dispatch_parked_intent[pane] == true
	if tracker then
		tracker.attempted = true
		tracker.pane = pane
	end
	reserved[pane] = true
	local ask_ok, ask_err = pcall(function() cx.agents:ask(pane, prompt) end)
	if not ask_ok then
		reserved[pane] = nil
		error("向复用分块投递任务失败：" .. tostring(ask_err), 0)
	end
	if was_parked then preserve_parked_after_ask(cx, pane) end
	policy.record_pane_state(
		pane_state_cache,
		pane,
		if live and live.state then live.state else "idle",
		os.time(),
		true
	)
	dispatch_close[pane] = nil
	local next_meta = table.clone(meta)
	next_meta.identity = if launch and launch.identity then launch.identity else bots.new_session_id()
	next_meta.job_id = launch and launch.job_id
	next_meta.dispatch = true
	next_meta.ancestors = if tracker and tracker.ancestors then tracker.ancestors else next_meta.ancestors
	next_meta.depth = if tracker and tracker.depth then tracker.depth else next_meta.depth
	next_meta.auto_close = nil
	next_meta.auto_close_keep_file = nil
	next_meta.auto_close_deadline = nil
	if not save_owner(pane, next_meta) then cx:toast("error", "无法持久记录分块归属", name) end
	if split_anchor then register_parent_pane(pane, split_anchor) end
	return pane, agent, next_meta.sid
end

local function park_dispatch(
	cx: WindowCx,
	pane: number,
	anchor: number?,
	keep: boolean?,
	deadline: number?,
	id: string?,
	preserve_layout: boolean?
)
	if anchor then register_parent_pane(pane, anchor) end
	local meta = owner(pane)
	if not meta then return end
	local info = find_pane(cx, pane)
	local parked = info ~= nil and info.parked == true
	if not preserve_layout and not parked then
		local ok, did_park = pcall(function() return cx.layout:park(pane) end)
		parked = ok and did_park == true
	end
	if parked then dispatch_parked_intent[pane] = true end
	if parked and not keep then
		local keep_file = if id then bots.ROOT .. "/.jobs/" .. id .. ".keep-panes" else nil
		local entry = table.clone(meta)
		entry.pane, entry.finished, entry.saved = pane, false, false
		entry.deadline = deadline
		entry.keep_file = keep_file
		dispatch_close[pane] = entry
		local updated = table.clone(meta)
		updated.auto_close = true
		updated.auto_close_keep_file = keep_file
		updated.auto_close_deadline = deadline
		save_owner(pane, updated)
	elseif meta.auto_close or dispatch_close[pane] then
		cancel_auto_close(pane)
	end
end

local function select_reuse_for_task(
	cx: WindowCx,
	task: any,
	cfg: any,
	route: any,
	eff_profile_id: string?,
	explicit_model: string?,
	preferred_panes: { number }?,
	batch_reserved: { [number]: boolean }?,
	excluded_panes: { [number]: boolean }?,
	linked_job_ids: { [string]: boolean }?,
	preferred_job_by_pane: { [number]: string }?
): policy.ReuseSelection
	local target_cwd = task.cwd or bots.dir(task.bot)
	local expected_policy = {
		agent = route.agent,
		readOnly = cfg.readOnly,
		mcps = cfg.mcps,
		skills = cfg.skills,
		addDirs = cfg.addDirs,
		model = cfg.model,
	}
	local candidates: { policy.ReuseCandidate } = {}
	for _, live in collect_live_bots(cx) do
		local meta = owner(live.pane)
		local p_match = meta ~= nil and state.equal(meta.policy, expected_policy)
		table.insert(candidates, {
			live = live,
			meta = meta,
			reserved = jobs.has_active(live.pane)
				or reserved[live.pane] == true
				or ic_reserved[live.pane] ~= nil
				or sync_reserved[live.pane] ~= nil,
			policy_match = p_match,
			policy_reason = if p_match
				then nil
				else "目标分块配置策略已变更（MCP/技能/目录/默认模型不同），请省略 pane 新开",
		})
	end
	return policy.select_reuse_candidate(task, {
		bot = task.bot,
		cwd = target_cwd,
		agent = route.agent,
		readOnly = cfg.readOnly == true,
		require_hard_readonly = task.require_hard_readonly == true,
		profile_id = eff_profile_id,
		expected_model = route.model,
		model = explicit_model,
		expected_thinking = route.thinking,
		thinking = task.explicit_thinking or task.thinking,
		auto_fallback_enabled = route.auto_fallback_enabled,
		auto_chain = route.auto_chain,
		effective_mcp_policy = route.effective_mcp_policy,
	}, candidates, preferred_panes, batch_reserved, excluded_panes, linked_job_ids, preferred_job_by_pane)
end

local function select_reopen_for_task(
	cx: WindowCx,
	task: any,
	cfg: any,
	route: any,
	eff_profile_id: string?,
	explicit_model: string?,
	reopen_cands: { policy.ReopenCandidate },
	excluded_refs: { [string]: boolean }?
): policy.ReopenSelection
	local target_cwd = task.cwd or bots.dir(task.bot)
	local live_sids: { [string]: boolean } = {}
	for _, e in collect_live_bots(cx) do
		if type(e.sid) == "string" and e.sid ~= "" then live_sids[e.sid] = true end
		local meta = owner(e.pane)
		if type(meta) == "table" and type(meta.sid) == "string" and meta.sid ~= "" then live_sids[meta.sid] = true end
	end
	return policy.select_reopen_candidate(task, {
		bot = task.bot,
		cwd = target_cwd,
		agent = route.agent,
		readOnly = cfg.readOnly == true,
		read_only_intent = route.read_only_intent == true,
		read_only_enforcement = route.read_only_enforcement,
		require_hard_readonly = task.require_hard_readonly == true,
		profile_id = eff_profile_id,
		expected_model = route.model,
		model = explicit_model,
		expected_thinking = route.thinking,
		thinking = task.explicit_thinking or task.thinking,
		auto_fallback_enabled = route.auto_fallback_enabled,
		auto_chain = route.auto_chain,
		effective_mcp_policy = route.effective_mcp_policy,
		task_type = task.task_type,
		review_of = task.review_of,
		verify_of = task.verify_of,
		rework_of = task.rework_of,
		independent_review = task.independent_review,
		active_sids = live_sids,
	}, reopen_cands, excluded_refs)
end

local append_intercom_log: (entry: { [string]: any }) -> ()

jobs.init({
	session = current_session_id,
	sync = sync_live_snapshot,
	anchor = function(cx, anchor) return not anchor or find_pane(cx, anchor) ~= nil end,
	matches = function(tr)
		local meta = owner(tr.pane)
		return meta and meta.identity == tr.identity and meta.bot == tr.bot and meta.job_id == tr.id
	end,
	saved = dispatch_result_saved,
	parent_snapshot = function(cx, pane)
		local info = find_pane(cx, pane)
		if not info then return { alive = false } end
		local agent = nil
		for _, a in cx.agents:list() do
			if a.pane == pane then
				agent = a
				break
			end
		end
		if not agent then return { alive = false } end
		local meta = owner(pane)
		local tsid = current_session_id(cx)
		local sids = read_live_sids()
		local live_sid = sids[tostring(pane)]
		local bot_name = bot_of_pane(cx, pane)
		local is_owned = type(meta) == "table"
			and meta.window == cx:window_key()
			and meta.session == tsid
			and type(bot_name) == "string"
			and meta.bot == bot_name
			and meta.cwd == agent.cwd
			and meta.sid == live_sid
		local is_busy = reserved[pane] == true or ic_reserved[pane] ~= nil or sync_reserved[pane] ~= nil
		return {
			alive = true,
			owned = is_owned,
			bot = bot_name,
			sid = live_sid,
			state = agent.state,
			busy = is_busy,
			parked = info.parked == true or dispatch_parked_intent[pane] == true,
		}
	end,
	send_parent_notify = function(cx, pane, text)
		local info = find_pane(cx, pane)
		if not info then return false, "父分块已关闭" end
		local ok_send, send_err = pcall(function() cx.agents:ask(pane, text) end)
		if not ok_send then return false, tostring(send_err) end
		if info.parked or dispatch_parked_intent[pane] then preserve_parked_after_ask(cx, pane) end
		return true, nil
	end,
	log_notify = function(entry) append_intercom_log(entry) end,
	select_reuse = function(
		cx,
		t,
		launch_cfg,
		preferred_panes,
		batch_reserved,
		excluded_panes,
		linked_job_ids,
		preferred_job_by_pane
	)
		if not launch_cfg then return nil end
		return select_reuse_for_task(
			cx,
			t,
			launch_cfg.config,
			launch_cfg.route,
			launch_cfg.profile_id,
			t.explicit_model,
			preferred_panes,
			batch_reserved,
			excluded_panes,
			linked_job_ids,
			preferred_job_by_pane
		)
	end,
	session_exists = function(bot_name, sid, agent, tsid) return bots.session_exists(bot_name, sid, agent, tsid) end,
	select_reopen = function(cx, t, launch_cfg, reopen_cands, excluded_refs)
		if not launch_cfg then return nil end
		return select_reopen_for_task(
			cx,
			t,
			launch_cfg.config,
			launch_cfg.route,
			launch_cfg.profile_id,
			t.explicit_model,
			reopen_cands,
			excluded_refs
		)
	end,
	start = function(cx, t, prompt, anchor, tr, launch_cfg)
		local pane, sid
		local reused = t.reuse_pane ~= nil
		local reopened = t.reopened == true and type(t.reopen_sid) == "string" and t.reopen_sid ~= ""
		local launch_opts = {
			identity = t.identity,
			model = t.model,
			explicit_model = t.explicit_model,
			thinking = t.thinking,
			explicit_thinking = t.explicit_thinking,
			reopen_sid = if reopened then t.reopen_sid else nil,
			reopened = reopened,
			reopened_from = if reopened then t.reopened_from else nil,
			job_id = tr.id,
			route_profile = t.route_profile,
			profile_id = t.profile_id,
			require_hard_readonly = t.require_hard_readonly,
			task_type = t.task_type,
			version = t.version,
			review_of = t.review_of,
			verify_of = t.verify_of,
			config_override = if launch_cfg then launch_cfg.config else nil,
			raw_config = if launch_cfg then launch_cfg.raw else nil,
			route = if launch_cfg then launch_cfg.route else nil,
		}
		if reused then
			pane, _, sid = reuse_bot(cx, t.reuse_pane, t.bot, prompt, t.cwd, anchor, launch_opts, tr)
		else
			pane, _, sid = start_bot(
				cx,
				t.bot,
				prompt,
				t.cwd,
				nil,
				anchor,
				t.reply_file,
				if reopened then t.agent else nil,
				true,
				launch_opts,
				tr
			)
		end
		park_dispatch(
			cx,
			pane,
			anchor,
			t.keep_pane,
			if tr.deadline then tern.now() + 1000 * (tr.deadline - os.time()) else nil,
			tr.id,
			reused
		)
		return sid
	end,
})

local function schedule_intercom_prune(cx: WindowCx)
	if ic_prune_timer then
		ic_prune_timer:cancel()
		ic_prune_timer = nil
	end
	local now_ms = tern.now()
	local expired = ic_store.prune(now_ms)
	local soonest = ic_store.next_expiry(now_ms)
	if expired then sync_live_snapshot(cx) end
	if not soonest then return end
	local delay = math.max(200, soonest - now_ms + 50)
	ic_prune_timer = tern.timer(delay, function(now_cx)
		ic_prune_timer = nil
		local active_cx = (now_cx or cx) :: WindowCx
		sync_live_snapshot(active_cx)
		schedule_intercom_prune(active_cx)
	end)
end

-- Local CLI bridge. Shared between `tern open` (.dispatch-*) and zero-focus intercom queue (.ic-queue/*).
local IC_QUEUE_DIR = bots.ROOT .. "/.ic-queue"
local IC_LOG_DIR = bots.ROOT .. "/.intercom"
local IC_LOG_FILE = IC_LOG_DIR .. "/log.jsonl"
local IC_LOG_MAX_BYTES = 524288
local ic_alerted: { [string]: boolean } = {}
local ic_queue_timer: TimerHandle? = nil

append_intercom_log = function(entry: { [string]: any })
	pcall(function()
		if not tern.fs.exists(IC_LOG_DIR) then tern.fs.mkdir(IC_LOG_DIR) end
		local existing = ""
		if tern.fs.exists(IC_LOG_FILE) then
			local ok_r, raw = pcall(tern.fs.read, IC_LOG_FILE, IC_LOG_MAX_BYTES)
			if ok_r and type(raw) == "string" then
				existing = raw
			else
				existing = ""
			end
		end
		entry.ts = os.time()
		local line = tern.json.encode(entry) .. "\n"
		local next_data = existing .. line
		if #next_data > IC_LOG_MAX_BYTES then
			local tail = string.sub(next_data, math.floor(#next_data / 2))
			local nl = string.find(tail, "\n", 1, true)
			next_data = if nl then string.sub(tail, nl + 1) else tail
		end
		tern.fs.write(IC_LOG_FILE, next_data)
	end)
end

local function notify_parent_pane(
	cx: WindowCx,
	parent_pane: number?,
	exclude_a: number?,
	exclude_b: number?,
	text: string,
	dedup_key: string?
)
	if not parent_pane or parent_pane == exclude_a or parent_pane == exclude_b then return end
	if dedup_key and ic_alerted[dedup_key] then return end
	local info = find_pane(cx, parent_pane)
	if not info then return end
	for _, a in cx.agents:list() do
		if a.pane == parent_pane then
			if a.state == "waiting_input" then return end
			break
		end
	end
	if dedup_key then ic_alerted[dedup_key] = true end
	local ok_send = pcall(function() cx.agents:ask(parent_pane, text) end)
	if ok_send and (info.parked or dispatch_parked_intent[parent_pane]) then
		preserve_parked_after_ask(cx, parent_pane)
	end
end

local function handle_cli_request(cx: WindowCx, req_dir: string, token: string, require_owner: boolean?)
	local path = req_dir .. "/request.json"
	local result_path = req_dir .. "/result.json"
	local claim_path = req_dir .. "/claimed"
	-- The claim file lives in the request dir, so every window VM and a reloaded plugin see it,
	-- and botctl's cleanup removes it with the request. A reopen never starts the batch twice,
	-- even when writing the result failed.
	if tern.fs.exists(claim_path) or tern.fs.exists(result_path) or not tern.fs.exists(path) then return end
	if require_owner then
		local ok_peek, peek = pcall(function() return tern.json.decode(tern.fs.read(path, 1048576)) end)
		if not ok_peek or type(peek) ~= "table" then return end
		if
			peek.op ~= "peers"
			and peek.op ~= "say"
			and peek.op ~= "ask"
			and peek.op ~= "close"
			and peek.op ~= "gc"
			and peek.op ~= "profile"
			and peek.op ~= "health"
			and peek.op ~= "check_dispatch"
		then
			return
		end
		if type(peek.anchor) == "number" and not find_pane(cx, peek.anchor) then return end
	end
	if not pcall(tern.fs.write, claim_path, cx:window_key()) then return end
	local prefix = req_dir .. "/"
	local function respond(value): boolean
		-- The CLI may have given up and removed its directory meanwhile.
		if not tern.fs.exists(path) then return false end
		local written = pcall(tern.fs.write, result_path, tern.json.encode(value))
		return written
	end
	local ok, problem = pcall(function()
		local request = tern.json.decode(tern.fs.read(path, 1048576))
		if type(request) ~= "table" then error("请求必须是 JSON 对象", 0) end
		if request.op == "list" then
			local entries = {}
			for _, meta in bots.list() do
				local name = meta.name
				table.insert(entries, {
					bot = name,
					about = meta.about,
					agent = meta.agent,
					model = meta.model,
					read_only = meta.read_only and bots.capabilities(meta.agent).read_only,
					capabilities = bots.capabilities(meta.agent),
					skills = {
						mode = meta.resolved_skills.mode,
						names = tern.json.array(meta.resolved_skills.names),
						missing = tern.json.array(meta.resolved_skills.missing),
					},
				})
			end
			respond({ bots = tern.json.array(entries) })
			return
		end
		if request.op == "peers" then
			local anchor = request.anchor
			local anchor_info = if type(anchor) == "number" then find_pane(cx, anchor) else nil
			if type(anchor) == "number" and dispatch_parked_intent[anchor] then
				preserve_parked_after_ask(cx, anchor)
			end
			local anchor_tab = if anchor_info then anchor_info.tab else nil
			local pmap = read_parent_map()
			local anchor_parent = if type(anchor) == "number" then pmap[tostring(anchor)] else nil
			local include_all = request.all == true
			if not include_all and anchor_tab == nil and anchor_parent == nil then
				error(
					"缺少发起分块的标签页信息，无法列出同标签对讲对象；查看全窗口请加 --all",
					0
				)
			end
			local list = {}
			for _, e in collect_live_bots(cx) do
				local parent_id = pmap[tostring(e.pane)]
				local cand: intercom.PeerCandidate = {
					pane = e.pane,
					tab = e.tab,
					parent = parent_id,
					bot = e.bot,
					parked = e.parked,
					dispatch = e.dispatch,
				}
				local same_family = intercom.is_family(anchor, anchor_parent, cand)
				local same_tab = not e.parked and not e.dispatch and anchor_tab ~= nil and e.tab == anchor_tab
				local is_self = anchor ~= nil and e.pane == anchor
				if include_all or is_self or same_family or same_tab then
					local meta = bots.read_json(e.bot)
					table.insert(list, {
						pane = e.pane,
						tab = e.tab,
						parent = parent_id,
						bot = e.bot,
						agent = if meta and type(meta.agent) == "string" then meta.agent else "omp",
						model = e.model or e.launched_model,
						state = e.state,
						parked = e.parked == true,
						dispatch = e.dispatch == true,
						busy = e.busy == true,
						cwd = e.cwd,
						is_self = is_self,
					})
				end
			end
			respond({
				anchor = anchor,
				tab = anchor_tab,
				peers = tern.json.array(list),
			})
			return
		end
		if request.op == "say" or request.op == "ask" then
			local is_ask = request.op == "ask"
			if request.interrupt ~= nil and type(request.interrupt) ~= "boolean" then
				error("interrupt 须为布尔值", 0)
			end
			local want_interrupt = request.interrupt == true
			if is_ask and want_interrupt then
				error("ask 不支持 --interrupt；实时纠偏请用 say --interrupt", 0)
			end
			local allow_cross_tab = request.cross_tab == true
			local anchor = request.anchor
			if anchor ~= nil and (type(anchor) ~= "number" or not find_pane(cx, anchor)) then
				error("找不到发起对讲的 Tern 分块", 0)
			end
			local anchor_info = if type(anchor) == "number" then find_pane(cx, anchor) else nil
			local anchor_tab = if anchor_info then anchor_info.tab else nil
			local from_bot = if type(anchor) == "number" then bot_of_pane(cx, anchor) else nil
			local from_label = from_bot or "终端"
			if type(request.target) ~= "string" then error("缺少目标（Bot 名或分块编号）", 0) end
			if type(request.prompt) ~= "string" or not string.find(request.prompt, "%S") then
				error("对讲消息不能为空", 0)
			end
			local timeout = request.timeout
			if is_ask and timeout ~= nil and (type(timeout) ~= "number" or timeout < 10 or timeout > 600) then
				error("timeout 须为 10–600 秒", 0)
			end
			local pmap = read_parent_map()
			local anchor_parent = if type(anchor) == "number" then pmap[tostring(anchor)] else nil
			local candidates: { intercom.PeerCandidate } = {}
			for _, e in collect_live_bots(cx) do
				table.insert(candidates, {
					pane = e.pane,
					tab = e.tab,
					parent = pmap[tostring(e.pane)],
					bot = e.bot,
					state = e.state,
					parked = e.parked,
					dispatch = e.dispatch,
					busy = e.busy,
					cwd = e.cwd,
					model = e.model or e.launched_model,
				})
			end
			local target, pick_err =
				intercom.pick_target(candidates, request.target, anchor, anchor_tab, allow_cross_tab, anchor_parent)
			if not target then error(pick_err or "找不到目标分块", 0) end
			local sync_locked = ic_reserved[target.pane] ~= nil or sync_reserved[target.pane] ~= nil
			local plan_busy = if want_interrupt then sync_locked else (target.busy == true)
			local plan = intercom.plan_say_delivery(
				is_ask,
				want_interrupt,
				target.state,
				plan_busy,
				ic_steering[target.pane] ~= nil,
				target.bot,
				target.pane
			)
			if plan.action == "reject" then
				local payload: { [string]: any } = {
					error = plan.error,
					state = plan.state,
					pane = target.pane,
					bot = target.bot,
				}
				if want_interrupt and plan.state ~= "waiting_input" then
					payload.ok = false
					payload.interrupted = false
					payload.steered = false
				end
				respond(payload)
				return
			end
			if request.thread ~= nil and type(request.thread) ~= "string" then error("thread 须为字符串", 0) end
			local now_ms = tern.now()
			local tsid = current_session_id(cx)
			local parent_pane = anchor_parent or pmap[tostring(target.pane)]
			local hop_ok, thread_id, hop, hop_err =
				ic_store.check_hop(request.thread, from_label, target.bot, anchor, target.pane, now_ms)
			if not hop_ok or not thread_id or not hop then
				local reason = hop_err or "已达到对讲跳数上限"
				append_intercom_log({
					event = "blocked",
					thread = request.thread,
					from = from_label,
					from_pane = anchor,
					to = target.bot,
					to_pane = target.pane,
					parent = parent_pane,
					session = tsid,
					tab = target.tab,
					text = intercom.preview(request.prompt, 240),
					error = reason,
				})
				local alert_key = (
					if type(request.thread) == "string" and request.thread ~= ""
						then request.thread
						else (tostring(anchor or 0) .. "->" .. tostring(target.pane))
				)
					.. ":"
					.. reason
				notify_parent_pane(
					cx,
					parent_pane,
					anchor,
					target.pane,
					string.format(
						"[对讲告警 · 需介入] %s → %s 被护栏拦截：%s（用 botctl.sh log 查看流水）",
						from_label,
						target.bot,
						reason
					),
					alert_key
				)
				error(reason, 0)
			end
			local same_family = intercom.is_family(anchor, anchor_parent, target)
			local is_cross = not same_family and (anchor_tab == nil or target.tab ~= anchor_tab)
			local formatted = intercom.format_message(
				from_label,
				anchor,
				thread_id,
				hop,
				intercom.MAX_HOPS,
				request.prompt,
				is_ask,
				is_cross
			)
			local wait_ms = math.floor((timeout or 120) * 1000)
			local ttl = if is_ask then wait_ms else intercom.ACTIVITY_TTL_MS
			local req_id = ic_store.next_req_id()
			local function finalize_say_delivery(active_cx: WindowCx, prev_state: string?, did_interrupt: boolean)
				local info_now = find_pane(active_cx, target.pane)
				if (info_now and info_now.parked) or target.parked or dispatch_parked_intent[target.pane] then
					preserve_parked_after_ask(active_cx, target.pane)
				end
				policy.record_pane_state(pane_state_cache, target.pane, prev_state or target.state, os.time(), true)
				if type(anchor) == "number" and dispatch_parked_intent[anchor] then
					preserve_parked_after_ask(active_cx, anchor)
				end
				append_intercom_log({
					event = if is_ask then "ask" else "say",
					thread = thread_id,
					hop = hop,
					max_hops = intercom.MAX_HOPS,
					from = from_label,
					from_pane = anchor,
					to = target.bot,
					to_pane = target.pane,
					parent = parent_pane,
					session = tsid,
					tab = target.tab,
					cc_parent = request.cc_parent == true,
					interrupted = did_interrupt,
					text = intercom.preview(request.prompt, 480),
				})
				if request.cc_parent == true then
					notify_parent_pane(
						active_cx,
						parent_pane,
						anchor,
						target.pane,
						string.format(
							"[对讲抄送 · #%s · %d/%d] %s → %s：%s",
							thread_id,
							hop,
							intercom.MAX_HOPS,
							from_label,
							target.bot,
							intercom.preview(request.prompt, 240)
						),
						nil
					)
				end
				ic_store.record({
					req_id = req_id,
					session = tsid,
					tab = target.tab,
					from_bot = from_bot,
					from_pane = anchor,
					to_bot = target.bot,
					to_pane = target.pane,
					thread_id = thread_id,
					hop = hop,
					text = request.prompt,
					now_ms = tern.now(),
					ttl_ms = ttl,
				})
				sync_live_snapshot(active_cx)
				schedule_intercom_prune(active_cx)
			end
			if plan.action == "interrupt" then
				local pane = target.pane
				local steer_token = "steer-" .. bots.new_session_id()
				local has_job = jobs.has_active(pane)
				if has_job then
					local bs_ok, bs_err = jobs.begin_steer(pane, steer_token, STEER_JOB_TTL_SEC)
					if not bs_ok then
						respond({
							ok = false,
							interrupted = false,
							steered = false,
							error = bs_err or "无法注册纠偏保护窗口",
							state = target.state,
							pane = pane,
							bot = target.bot,
						})
						return
					end
				end
				ic_steering[pane] = steer_token
				local injected = false
				local responded = false
				local function release_steer_lock()
					if ic_steering[pane] == steer_token then ic_steering[pane] = nil end
				end
				local function safe_respond(value: { [string]: any })
					if responded then return end
					responded = true
					pcall(function()
						if tern.fs.exists(path) then respond(value) end
					end)
				end
				local function complete_steer_once()
					release_steer_lock()
					if has_job then pcall(jobs.complete_steer, pane, steer_token) end
				end
				local function abort_steer(
					active_cx: WindowCx?,
					did_interrupt: boolean,
					err_msg: string,
					fail_state: string?,
					force_job_fail: boolean
				)
					release_steer_lock()
					if has_job then pcall(jobs.cancel_steer, pane, steer_token, active_cx, err_msg, force_job_fail) end
					pcall(append_intercom_log, {
						event = "say",
						thread = thread_id,
						hop = hop,
						max_hops = intercom.MAX_HOPS,
						from = from_label,
						from_pane = anchor,
						to = target.bot,
						to_pane = pane,
						parent = parent_pane,
						session = tsid,
						tab = target.tab,
						cc_parent = request.cc_parent == true,
						interrupted = did_interrupt,
						error = err_msg,
						text = intercom.preview(request.prompt, 480),
					})
					if active_cx then pcall(sync_live_snapshot, active_cx) end
					safe_respond({
						ok = false,
						interrupted = did_interrupt,
						steered = false,
						error = err_msg,
						state = fail_state,
						thread = thread_id,
						hop = hop,
						max_hops = intercom.MAX_HOPS,
						from = from_label,
						to = target.bot,
						pane = pane,
						bot = target.bot,
					})
				end
				local int_ok, int_err = pcall(function() cx.agents:interrupt(pane) end)
				if not int_ok then
					abort_steer(cx, false, "发送中断 (Ctrl-C) 失败：" .. tostring(int_err), target.state, false)
					return
				end
				local now_ok, now_val = pcall(tern.now)
				if not now_ok then
					abort_steer(cx, true, "获取当前时间失败：" .. tostring(now_val), target.state, true)
					return
				end
				local deadline_ms = now_val + STEER_WAIT_TIMEOUT_MS
				local function poll_after_interrupt()
					local sched_ok, sched_err = pcall(tern.timer, STEER_POLL_MS, function(now_cx)
						local step_ok, step_err = pcall(function()
							if not now_cx then
								abort_steer(
									nil,
									true,
									"等待目标退出运行态时宿主上下文失效",
									nil,
									false
								)
								return
							end
							local active_cx = now_cx :: WindowCx
							local info = find_pane(active_cx, pane)
							local agent: any = nil
							for _, a in active_cx.agents:list() do
								if a.pane == pane then
									agent = a
									break
								end
							end
							if not info or not agent or agent.state == "exited" or agent.state == "closed" then
								abort_steer(
									active_cx,
									true,
									"中断后目标分块已关闭或退出，未注入纠偏消息",
									if agent then agent.state else "closed",
									true
								)
								return
							end
							if agent.state == "waiting_input" then
								abort_steer(
									active_cx,
									true,
									"目标分块已进入等待人工确认状态，未强行注入纠偏消息",
									"waiting_input",
									false
								)
								return
							end
							if ic_reserved[pane] ~= nil or sync_reserved[pane] ~= nil then
								abort_steer(
									active_cx,
									true,
									"等待期间目标分块被同步 ask/dispatch 占用，为避免截断回复已取消注入",
									"busy",
									false
								)
								return
							end
							if agent.state == "working" then
								if tern.now() >= deadline_ms then
									abort_steer(
										active_cx,
										true,
										"等待目标退出运行态超时（5s），未注入纠偏消息",
										"working",
										false
									)
									return
								end
								poll_after_interrupt()
								return
							end
							local ask_ok, ask_err = pcall(function() active_cx.agents:ask(pane, formatted) end)
							if not ask_ok then
								abort_steer(
									active_cx,
									true,
									"中断后注入纠偏消息失败：" .. tostring(ask_err),
									agent.state,
									true
								)
								return
							end
							injected = true
							complete_steer_once()
							finalize_say_delivery(active_cx, agent.state, true)
							safe_respond({
								ok = true,
								interrupted = true,
								steered = true,
								thread = thread_id,
								hop = hop,
								max_hops = intercom.MAX_HOPS,
								from = from_label,
								to = target.bot,
								pane = pane,
							})
						end)
						if not step_ok then
							if injected then
								complete_steer_once()
								safe_respond({
									ok = true,
									interrupted = true,
									steered = true,
									warning = "实时纠偏已注入，但后处理异常：" .. tostring(step_err),
									thread = thread_id,
									hop = hop,
									max_hops = intercom.MAX_HOPS,
									from = from_label,
									to = target.bot,
									pane = pane,
								})
							else
								abort_steer(now_cx, true, "实时纠偏异常：" .. tostring(step_err), nil, true)
							end
						end
					end)
					if not sched_ok then
						abort_steer(nil, true, "调度纠偏轮询定时器失败：" .. tostring(sched_err), nil, true)
					end
				end
				poll_after_interrupt()
				return
			end
			if is_ask then
				reserved[target.pane] = true
				ic_reserved[target.pane] = { token = req_id, saw_busy = false, timed_out = false }
			end
			local ask_ok, ask_err = pcall(function() cx.agents:ask(target.pane, formatted) end)
			if not ask_ok then
				if is_ask then release_ic_lock(target.pane, req_id) end
				error(tostring(ask_err), 0)
			end
			finalize_say_delivery(cx, target.state, false)
			if not is_ask then
				local reply_payload: { [string]: any } = {
					ok = true,
					thread = thread_id,
					hop = hop,
					max_hops = intercom.MAX_HOPS,
					from = from_label,
					to = target.bot,
					pane = target.pane,
				}
				if want_interrupt then
					reply_payload.interrupted = false
					reply_payload.steered = false
				end
				respond(reply_payload)
				return
			end
			local settled = false
			local function finish_ask(wcx: WindowCx?, reply: string?, wait_err: any?)
				if settled then return end
				settled = true
				local active_cx = (wcx or cx) :: WindowCx
				local done_ms = tern.now()
				ic_store.clear_request(req_id)
				if type(reply) == "string" and string.find(reply, "%S") then
					release_ic_lock(target.pane, req_id)
					local r_ok, r_tid, r_hop =
						ic_store.check_hop(thread_id, target.bot, from_label, target.pane, anchor or 0, done_ms)
					if r_ok and r_tid and r_hop then
						ic_store.record({
							session = tsid,
							tab = target.tab,
							from_bot = target.bot,
							from_pane = target.pane,
							to_bot = from_bot or "终端",
							to_pane = anchor or 0,
							thread_id = r_tid,
							hop = r_hop,
							text = reply,
							now_ms = done_ms,
							ttl_ms = intercom.ACTIVITY_TTL_MS,
						})
					end
					append_intercom_log({
						event = "reply",
						thread = thread_id,
						hop = r_hop or hop,
						max_hops = intercom.MAX_HOPS,
						from = target.bot,
						from_pane = target.pane,
						to = from_label,
						to_pane = anchor,
						parent = parent_pane,
						session = tsid,
						tab = target.tab,
						text = intercom.preview(reply, 480),
					})
					sync_live_snapshot(active_cx)
					schedule_intercom_prune(active_cx)
					if tern.fs.exists(path) then
						respond({
							ok = true,
							thread = thread_id,
							hop = hop,
							max_hops = intercom.MAX_HOPS,
							from = from_label,
							to = target.bot,
							pane = target.pane,
							reply = reply,
						})
					end
				else
					-- Mark timed out; keep token-owned lock if still busy until sync_live_snapshot sees idle.
					local lock = ic_reserved[target.pane]
					local still_busy = false
					for _, a in active_cx.agents:list() do
						if a.pane == target.pane and (a.state == "working" or a.state == "waiting_input") then
							still_busy = true
							break
						end
					end
					if lock and lock.token == req_id then
						if still_busy then
							lock.saw_busy = true
							lock.timed_out = true
						else
							release_ic_lock(target.pane, req_id)
						end
					end
					sync_live_snapshot(active_cx)
					schedule_intercom_prune(active_cx)
					if tern.fs.exists(path) then
						respond({
							error = if wait_err then tostring(wait_err) else "等待对讲回复超时",
							thread = thread_id,
							hop = hop,
							pane = target.pane,
							bot = target.bot,
						})
					end
				end
			end
			local wait_started, wait_sync_err = pcall(function()
				cx.agents
					:wait(target.pane, { timeout = wait_ms })
					:next(function(reply, wait_err, wcx) finish_ask(wcx :: WindowCx?, reply, wait_err) end)
			end)
			if not wait_started then finish_ask(cx, nil, wait_sync_err) end
			return
		end
		if request.op == "close" then
			local panes_req = request.panes
			if type(panes_req) ~= "table" or #panes_req == 0 then error("close 须提供至少一个分块 ID", 0) end
			local force = request.force == true
			local focused = cx.session:focused()
			local closed = {}
			local skipped = {}
			local seen: { [number]: boolean } = {}
			for _, pid in panes_req do
				if type(pid) ~= "number" or math.floor(pid) ~= pid or pid <= 0 then
					table.insert(skipped, { pane = pid, error = "无效分块 ID" })
				elseif not seen[pid] then
					seen[pid] = true
					local live = live_entry(cx, pid)
					local meta = owner(pid)
					if not force and jobs.has_active(pid) then
						table.insert(
							skipped,
							{ pane = pid, error = "分块仍有未完成任务（强制关闭请加 --force）" }
						)
					else
						local ok_close, why = policy.can_explicit_close(live, meta, focused, force)
						if not ok_close then
							table.insert(skipped, { pane = pid, error = why or "不允许关闭该分块" })
						else
							local ok_run, close_err = pcall(function() cx.layout:close(pid) end)
							if ok_run then
								table.insert(closed, pid)
							else
								table.insert(skipped, { pane = pid, error = tostring(close_err) })
							end
						end
					end
				end
			end
			if #closed > 0 then sync_live_snapshot(cx) end
			respond({
				ok = #skipped == 0,
				closed = tern.json.array(closed),
				skipped = tern.json.array(skipped),
			})
			return
		end
		if request.op == "gc" then
			local idle_sec = if request.idle_sec == nil then 0 else request.idle_sec
			if type(idle_sec) ~= "number" or idle_sec < 0 or math.floor(idle_sec) ~= idle_sec then
				error("idle_sec 须为非负整数", 0)
			end
			local bot_filter = if type(request.bot) == "string" and request.bot ~= "" then request.bot else nil
			local closed = gc_idle_dispatches(cx, idle_sec, bot_filter)
			respond({
				ok = true,
				closed = tern.json.array(closed),
				count = #closed,
			})
			return
		end
		if request.op == "health" then
			local diag = bots.diagnose_profiles(collect_live_bots(cx))
			respond({
				ok = true,
				active_id = diag.active_id,
				active_name = diag.active_name,
				active_review_available = diag.active_review_available,
				active_status_label = diag.active_status_label,
				recommended_profile_id = diag.recommended_profile_id,
				recommended_profile_name = diag.recommended_profile_name,
				errors = tern.json.array(diag.errors),
				stale_sessions = tern.json.array(diag.stale_sessions),
				profiles = tern.json.array(diag.profiles),
			})
			return
		end
		if request.op == "check_dispatch" then
			local check_tasks = request.tasks
			if type(check_tasks) ~= "table" or #check_tasks == 0 or #check_tasks > 8 then
				error("check_dispatch 须提供 1–8 项任务", 0)
			end
			local check_anchor = request.anchor
			if check_anchor ~= nil and (type(check_anchor) ~= "number" or not find_pane(cx, check_anchor)) then
				error("找不到发起预检的 Tern 分块", 0)
			end
			local check_dispatcher = if check_anchor ~= nil then bot_of_pane(cx, check_anchor) else nil
			local check_ancestors, check_depth = dispatch_ancestors(cx, check_anchor)
			local dispatcher_cfg = nil
			if check_dispatcher then
				local dcfg, derr = bots.read_json(check_dispatcher)
				if derr then error(derr, 0) end
				dispatcher_cfg = dcfg
			end
			local checks = {}
			local all_allowed = true
			for i, task in check_tasks do
				if type(task) ~= "table" or type(task.bot) ~= "string" or not bots.is_bot(task.bot) then
					error("任务须指定已存在的 Bot", 0)
				end
				if type(task.prompt) ~= "string" or not string.find(task.prompt, "%S") then
					error("任务 prompt 不能为空：" .. task.bot, 0)
				end
				if not policy.thinking(task.thinking) then
					error(
						"thinking 无效，仅允许 off/minimal/low/medium/high/xhigh/max/auto："
							.. tostring(task.thinking),
						0
					)
				end
				if task.resume_of ~= nil then
					local ok_ref, ref_err = policy.is_valid_task_ref(task.resume_of)
					if not ok_ref then error("resume_of 无效：" .. tostring(ref_err), 0) end
					if task.pane ~= nil then error("不能同时指定 pane 与 resume_of：" .. task.bot, 0) end
				end
				if
					task.cwd ~= nil
					and (
						type(task.cwd) ~= "string"
						or string.sub(task.cwd, 1, 1) ~= "/"
						or not pcall(tern.fs.list, task.cwd)
					)
				then
					error("cwd 须为存在的绝对目录：" .. tostring(task.cwd), 0)
				end
				local req_profile = task.route_profile or request.route_profile
				local cfg, cerr, raw_cfg, eff_pid = bots.read_json_for_profile(task.bot, req_profile)
				if cerr then error(cerr, 0) end
				local pf, cands, route = jobs.preflight_task(task, request, cfg, raw_cfg, eff_pid)
				local reasons: { string } = table.clone(pf.reasons)
				local allowed = pf.allowed
				local code = pf.code
				if check_dispatcher then
					local d_ok, d_why =
						bots.check_dispatch(check_dispatcher, task.bot, check_ancestors, check_depth, dispatcher_cfg)
					if not d_ok then
						allowed = false
						if code == nil then code = "DISPATCH_PERMISSION_DENIED" end
						table.insert(reasons, d_why or "无权派单")
					end
				end
				if task.pane ~= nil then
					local live = live_entry(cx, task.pane)
					local meta = owner(task.pane)
					local r_ok, r_why = policy.can_reuse_pane(live, meta, {
						bot = task.bot,
						cwd = task.cwd or bots.dir(task.bot),
						agent = route.agent,
						readOnly = cfg.readOnly == true,
						require_hard_readonly = task.require_hard_readonly == true,
						profile_id = eff_pid,
						expected_model = route.model,
						model = task.model,
						expected_thinking = route.thinking,
						thinking = task.thinking,
						auto_fallback_enabled = route.auto_fallback_enabled,
						auto_chain = route.auto_chain,
						effective_mcp_policy = route.effective_mcp_policy,
						reserved = reserved[task.pane] == true
							or ic_reserved[task.pane] ~= nil
							or sync_reserved[task.pane] ~= nil,
					})
					if not r_ok then
						allowed = false
						if code == nil then code = "REUSE_REJECTED" end
						table.insert(reasons, r_why or "目标分块不可复用")
					end
				end
				local pref_panes, excl_panes, linked_jobs, pref_job_by_pane = jobs._resolve_linked_panes(task)
				local sel = select_reuse_for_task(
					cx,
					task,
					cfg,
					route,
					eff_pid,
					task.model,
					pref_panes,
					nil,
					excl_panes,
					linked_jobs,
					pref_job_by_pane
				)
				local check_task_ctx = table.clone(task)
				check_task_ctx.agent = route.agent
				check_task_ctx.cwd = task.cwd or bots.dir(task.bot)
				local reopen_cands, excluded_refs =
					jobs._resolve_reopen_candidates(check_task_ctx, current_session_id(cx), nil)
				local reopen_sel = select_reopen_for_task(
					cx,
					check_task_ctx,
					cfg,
					route,
					eff_pid,
					task.model,
					reopen_cands,
					excluded_refs
				)
				if task.resume_of ~= nil and not reopen_sel.reopen then
					allowed = false
					if code == nil then code = "REOPEN_REJECTED" end
					table.insert(reasons, reopen_sel.reason or "目标历史会话不可原地续聊")
				end
				if not allowed then all_allowed = false end
				table.insert(checks, {
					index = i,
					bot = task.bot,
					profile_id = eff_pid,
					allowed = allowed,
					status = if allowed then pf.status else "blocked",
					code = code,
					reasons = tern.json.array(reasons),
					conditions = tern.json.array(pf.conditions),
					next_steps = tern.json.array(pf.next_steps),
					read_only_intent = pf.read_only_intent,
					read_only_enforcement = pf.read_only_enforcement,
					require_hard_readonly = pf.require_hard_readonly,
					auto_reuse_eligible = sel.eligible,
					reusable_pane_hint = if #sel.hints > 0 then sel.hints[1].pane else nil,
					reuse_candidates = tern.json.array(sel.hints),
					reuse_fallback_reason = sel.reason,
					reopen_eligible = reopen_sel.eligible,
					reopen_candidate = if reopen_sel.reopened_from
						then {
							job_id = reopen_sel.reopened_from.job_id,
							index = reopen_sel.reopened_from.index,
							sid = reopen_sel.reopened_from.sid,
							source = reopen_sel.source,
						}
						else nil,
					reopen_fallback_reason = reopen_sel.reason,
					candidate_routes = tern.json.array(cands),
				})
			end
			respond({
				ok = all_allowed,
				allowed = all_allowed,
				checks = tern.json.array(checks),
			})
			return
		end
		if request.op == "profile" then
			local sub = request.sub
			if sub == "list" then
				local items, active_p, perr = bots.profile_list_detail()
				if perr then error(perr, 0) end
				local out_list = {}
				for _, item in items do
					local p = item.summary
					table.insert(out_list, {
						id = p.id,
						name = p.name,
						note = p.note,
						active = p.active,
						soft_readonly = tern.json.array(item.soft_readonly),
					})
				end
				respond({
					ok = true,
					active = if active_p then active_p.id else nil,
					active_name = if active_p then active_p.name else nil,
					profiles = tern.json.array(out_list),
				})
				return
			elseif sub == "use" then
				if type(request.id) ~= "string" or request.id == "" then
					error("use 须提供预设 ID，或传入 none 停用预设", 0)
				end
				local target_id = if string.lower(request.id) == "none" then nil else request.id
				bots.use_profile(target_id, function(res, err, next_cx)
					if err or not res then
						respond({ error = tostring(err or "切换预设失败") })
						return
					end
					local post_ok, post_err = pcall(function()
						if next_cx then sync_live_snapshot(next_cx :: WindowCx) end
						tern.chrome.refresh()
						respond({
							ok = true,
							active = if res.active then res.active.id else nil,
							active_name = if res.active then res.active.name else nil,
							soft_readonly = tern.json.array(res.soft_readonly),
						})
					end)
					if not post_ok then respond({ error = tostring(post_err) }) end
				end)
				return
			elseif sub == "save" then
				local pname = if type(request.name) == "string" then request.name else ""
				local pid = if type(request.id) == "string" and request.id ~= "" then request.id else nil
				local pnote = if type(request.note) == "string" and request.note ~= "" then request.note else nil
				local activate = request.activate ~= false
				bots.save_profile(pid, pname, pnote, activate, function(saved_id, active_p, soft, err, next_cx)
					if err or not saved_id then
						respond({ error = tostring(err or "保存预设失败") })
						return
					end
					local post_ok, post_err = pcall(function()
						if next_cx then sync_live_snapshot(next_cx :: WindowCx) end
						tern.chrome.refresh()
						respond({
							ok = true,
							id = saved_id,
							active = if active_p then active_p.id else nil,
							active_name = if active_p then active_p.name else nil,
							soft_readonly = tern.json.array(soft or {}),
						})
					end)
					if not post_ok then respond({ error = tostring(post_err) }) end
				end)
				return
			elseif sub == "delete" then
				if type(request.id) ~= "string" or request.id == "" then error("delete 须提供预设 ID", 0) end
				bots.delete_profile(request.id, function(_st, err, next_cx)
					if err then
						respond({ error = tostring(err) })
						return
					end
					local post_ok, post_err = pcall(function()
						if next_cx then sync_live_snapshot(next_cx :: WindowCx) end
						tern.chrome.refresh()
						respond({
							ok = true,
							deleted = request.id,
						})
					end)
					if not post_ok then respond({ error = tostring(post_err) }) end
				end)
				return
			else
				error("未知 profile 子命令：" .. tostring(sub), 0)
			end
		end
		local tasks = request.tasks
		if request.op ~= "dispatch" or type(tasks) ~= "table" or #tasks == 0 or #tasks > 8 then
			error("每批必须提供 1–8 项任务", 0)
		end
		local timeout = request.timeout
		if timeout ~= nil and (type(timeout) ~= "number" or timeout < 10 or timeout > 3600) then
			error("timeout 须为 10–3600 秒", 0)
		end
		local timeout_ms = math.floor((timeout or 115) * 1000)
		local anchor = request.anchor
		if anchor ~= nil and (type(anchor) ~= "number" or not find_pane(cx, anchor)) then
			error("找不到发起派单的 Tern 分块", 0)
		end
		local dispatcher = if anchor ~= nil then bot_of_pane(cx, anchor) else nil
		local parent_sid = if anchor ~= nil then read_live_sids()[tostring(anchor)] else nil
		if request.notify_parent ~= nil and type(request.notify_parent) ~= "boolean" then
			error("notify_parent 须为布尔值", 0)
		end
		local seen_reuse_panes: { [number]: boolean } = {}
		local seen_resume_refs: { [string]: boolean } = {}
		for _, task in tasks do
			if type(task) ~= "table" or type(task.bot) ~= "string" or not bots.is_bot(task.bot) then
				error("任务须指定已存在的 Bot：" .. tostring(type(task) == "table" and task.bot or task), 0)
			end
			if type(task.prompt) ~= "string" or not string.find(task.prompt, "%S") then
				error("任务 prompt 不能为空：" .. task.bot, 0)
			end
			if not policy.thinking(task.thinking) then
				error(
					"thinking 无效，仅允许 off/minimal/low/medium/high/xhigh/max/auto："
						.. tostring(task.thinking),
					0
				)
			end
			if task.keep_pane ~= nil and type(task.keep_pane) ~= "boolean" then
				error("任务 keep_pane 须为布尔值：" .. task.bot, 0)
			end
			if task.resume_of ~= nil then
				local ok_ref, ref_err = policy.is_valid_task_ref(task.resume_of)
				if not ok_ref then error("resume_of 无效：" .. tostring(ref_err), 0) end
				if task.pane ~= nil then error("不能同时指定 pane 与 resume_of：" .. task.bot, 0) end
				local rkey = policy.task_ref_key(task.resume_of.job_id, task.resume_of.index)
				if seen_resume_refs[rkey] then
					error("同一批次不能将多个任务续聊到同一个历史任务 " .. rkey, 0)
				end
				seen_resume_refs[rkey] = true
			end
			if task.pane ~= nil then
				if type(task.pane) ~= "number" or math.floor(task.pane) ~= task.pane or task.pane <= 0 then
					error("任务 pane 须为正整数分块 ID：" .. task.bot, 0)
				end
				if seen_reuse_panes[task.pane] then
					error("同一批次不能将多个任务复用到同一个分块 #" .. tostring(task.pane), 0)
				end
				seen_reuse_panes[task.pane] = true
			end
			if
				task.cwd ~= nil
				and (
					type(task.cwd) ~= "string"
					or string.sub(task.cwd, 1, 1) ~= "/"
					or not pcall(tern.fs.list, task.cwd)
				)
			then
				error("cwd 须为存在的绝对目录：" .. tostring(task.cwd), 0)
			end
		end
		local function launch_all(lcx: WindowCx)
			local function alive() return tern.fs.exists(path) end
			if request.async == true then
				request.retry_of = nil
				request.parent_sid = parent_sid
				jobs.launch(lcx, request, dispatcher, token, alive, respond)
				return
			end
			local results = {}
			local remaining = #tasks
			local deadline = tern.now() + timeout_ms
			local function finish(i, result, lock_pane: number?, lock_token: string?)
				if lock_pane and lock_token then release_sync_lock(lock_pane, lock_token) end
				if results[i] then return end
				results[i] = result
				remaining -= 1
				if remaining > 0 then return end
				local written = respond({ results = results })
				for _, r in results do
					if r.pane then
						dispatch_result_saved(
							r.pane,
							written and not r.error and type(r.reply) == "string" and r.reply:find("%S") ~= nil
						)
					end
				end
			end
			local sync_batch_reserved: { [number]: boolean } = {}
			for _, task_item in tasks do
				if type(task_item.pane) == "number" then sync_batch_reserved[task_item.pane] = true end
			end
			for i, task in tasks do
				if not alive() then return end
				local result: any = { bot = task.bot, reused = false }
				local sync_token = token .. ":" .. tostring(i)
				local locked_pane: number? = nil
				local started, err = pcall(function()
					if not policy.model(task.model) or task.fallback_model then
						error("同步任务仅支持单次 model；备用模型请用异步派单")
					end
					if task.resume_of ~= nil then
						result.code = "SYNC_RESUME_UNSUPPORTED"
						error(
							"resume_of 原地续聊须使用 --async 走可信任务账本，同步模式不保存可续聊的会话记录",
							0
						)
					end
					if
						task.task_type == "review"
						or task.task_type == "verify"
						or task.independent_review == true
						or task.review_of ~= nil
						or task.verify_of ~= nil
					then
						result.code = "SYNC_REVIEW_UNSUPPORTED"
						error(
							"独立送审/实测验收须使用 --async 走可信任务账本，同步模式不生成可关联的任务与模型证据",
							0
						)
					end
					local req_profile = task.route_profile or request.route_profile
					local cfg, cerr, raw_cfg, eff_pid = bots.read_json_for_profile(task.bot, req_profile)
					if cerr then error(cerr, 0) end
					local pf, cands, route = jobs.preflight_task(task, request, cfg, raw_cfg, eff_pid)
					if not pf.allowed then
						local cand_json: { any } = {}
						for _, c in cands do
							table.insert(cand_json, {
								profile_id = c.profile_id,
								profile_name = c.profile_name,
								impl_bot = c.impl_bot,
								review_bot = c.review_bot,
								impl_model = c.impl_model,
								review_model = c.review_model,
								read_only_enforcement = c.read_only_enforcement,
								active = c.active,
							})
						end
						result.code = pf.code
						result.reasons = tern.json.array(pf.reasons)
						result.conditions = tern.json.array(pf.conditions)
						result.next_steps = tern.json.array(pf.next_steps)
						result.candidate_routes = tern.json.array(cand_json)
						error(table.concat(pf.reasons, "；"), 0)
					end
					local file = prefix .. "pi-" .. i .. ".json"
					local selected_pane: number? = task.pane
					local auto_reuse = false
					local fallback_reason: string? = nil
					if selected_pane == nil then
						local pref_panes, excl_panes, linked_jobs, pref_job_by_pane = jobs._resolve_linked_panes(task)
						local sel = select_reuse_for_task(
							lcx,
							task,
							cfg,
							route,
							eff_pid,
							task.model,
							pref_panes,
							sync_batch_reserved,
							excl_panes,
							linked_jobs,
							pref_job_by_pane
						)
						if sel.eligible and type(sel.pane) == "number" then
							selected_pane = sel.pane
							auto_reuse = true
							sync_batch_reserved[sel.pane] = true
						elseif type(sel.reason) == "string" and sel.reason ~= "" then
							fallback_reason = sel.reason
						end
					end
					local function make_sync_prompt(is_reused: boolean): string
						return policy.format_dispatch_prompt(task.prompt, {
							reused = is_reused,
							read_only_intent = pf.read_only_intent,
							sync = true,
						})
					end
					local pane, agent
					local reused = false
					if selected_pane ~= nil then
						local sync_tracker: any = { attempted = false }
						local ok_reuse, r_pane, r_agent = pcall(
							function()
								return reuse_bot(
									lcx,
									selected_pane,
									task.bot,
									make_sync_prompt(true),
									task.cwd,
									anchor,
									{
										explicit_model = task.model,
										model = task.model,
										explicit_thinking = task.thinking,
										route_profile = req_profile,
										require_hard_readonly = task.require_hard_readonly,
										route = route,
									},
									sync_tracker
								)
							end
						)
						if ok_reuse then
							pane, agent = r_pane, r_agent
							reused = true
						elseif auto_reuse and not sync_tracker.attempted then
							sync_batch_reserved[selected_pane] = nil
							fallback_reason = tostring(r_pane)
							pane, agent = start_bot(
								lcx,
								task.bot,
								make_sync_prompt(false),
								task.cwd,
								nil,
								anchor,
								file,
								nil,
								true,
								{
									model = task.model,
									explicit_thinking = task.thinking,
									route_profile = req_profile,
									profile_id = eff_pid,
									config_override = cfg,
									raw_config = raw_cfg,
									route = route,
								}
							)
						else
							error(r_pane, 0)
						end
					else
						pane, agent =
							start_bot(lcx, task.bot, make_sync_prompt(false), task.cwd, nil, anchor, file, nil, true, {
								model = task.model,
								explicit_thinking = task.thinking,
								route_profile = req_profile,
								profile_id = eff_pid,
								config_override = cfg,
								raw_config = raw_cfg,
								route = route,
							})
					end
					locked_pane = pane
					sync_reserved[pane] = sync_token
					reserved[pane] = true
					result.pane = pane
					result.reused = reused
					if fallback_reason then result.reuse_fallback_reason = fallback_reason end
					park_dispatch(lcx, pane, anchor, task.keep_pane, deadline, nil, reused)
					await_reply(lcx, pane, if agent == "pi" then file else nil, timeout_ms, function()
						if alive() then return true end
						release_sync_lock(pane, sync_token)
						return false
					end, function(reply, problem2)
						result.reply, result.error = reply, problem2
						finish(i, result, pane, sync_token)
					end)
				end)
				if not started then
					result.error = tostring(err)
					finish(i, result, locked_pane, sync_token)
				end
			end
			sync_live_snapshot(lcx)
		end
		-- Resolve every name to its listed folder by device:inode (macOS folds case and NFC/NFD),
		-- so a bot cannot dispatch to itself (endless recursion) under an alias spelling.
		local names = bots.list_names()
		local paths: { string } = {}
		for _, n in names do
			table.insert(paths, bots.dir(n))
		end
		local raw_ancestors, dispatch_depth = dispatch_ancestors(cx, anchor)
		if dispatcher then table.insert(paths, bots.dir(dispatcher)) end
		for _, anc in raw_ancestors do
			if bots.is_bot(anc) then table.insert(paths, bots.dir(anc)) end
		end
		local dispatcher_json = nil
		if dispatcher then
			local config, err = bots.read_json(dispatcher)
			if err then error(err) end
			dispatcher_json = config
		end
		if dispatcher_json and type(dispatcher_json.dispatchAllow) == "table" then
			for _, allowed_name in dispatcher_json.dispatchAllow do
				if type(allowed_name) == "string" and bots.is_bot(allowed_name) then
					table.insert(paths, bots.dir(allowed_name))
				end
			end
		end
		for _, task in tasks do
			table.insert(paths, bots.dir(task.bot))
		end
		bots.dir_identities(paths, function(ids, id_err, now_cx)
			-- The CLI gave up while identities were resolved: start nothing.
			if not tern.fs.exists(path) then return end
			local launched_ok, launch_problem = pcall(function()
				if not ids or not now_cx then
					error("无法确认 Bot 目录身份，已拒绝派单：" .. tostring(id_err), 0)
				end
				if anchor ~= nil and not find_pane(now_cx :: WindowCx, anchor) then
					error("找不到发起派单的 Tern 分块", 0)
				end
				-- Several listed names on one folder (symlinks): the first by sorted name owns it.
				local by_id: { [string]: string } = {}
				for _, n in names do
					local id = ids[bots.dir(n)]
					if by_id[id] == nil then by_id[id] = n end
				end
				local function resolve_optional(name: string): string?
					local id = ids[bots.dir(name)]
					return if id then by_id[id] else nil
				end
				local function listed(name: string): string
					local n = resolve_optional(name)
					if not n then error("无法确认 Bot 目录身份，已拒绝派单：" .. name, 0) end
					return n
				end
				local self_name = if dispatcher then listed(dispatcher) else nil
				local canonical_ancestors: { string } = {}
				for _, anc in raw_ancestors do
					table.insert(canonical_ancestors, resolve_optional(anc) or anc)
				end
				local self_json = nil
				if self_name then
					local cfg, err = bots.read_json(self_name)
					if err then error(err) end
					self_json = cfg
				end
				for _, task in tasks do
					task.bot = listed(task.bot)
					if self_name then
						local allowed, why = bots.check_dispatch(
							self_name,
							task.bot,
							canonical_ancestors,
							dispatch_depth,
							self_json,
							resolve_optional
						)
						if not allowed then error(why or ("禁止派单给 " .. task.bot), 0) end
					end
				end
				request.depth, request.ancestors = dispatch_depth, tern.json.array(canonical_ancestors)
				launch_all(now_cx :: WindowCx)
			end)
			if not launched_ok then respond({ error = tostring(launch_problem) }) end
		end)
	end)
	if not ok then respond({ error = tostring(problem) }) end
end

tern.route.open(function(req, cx)
	local path = req.path
	local prefix = bots.ROOT .. "/.dispatch-"
	if req.origin ~= "cli" or string.sub(path, 1, #prefix) ~= prefix then return nil end
	local token = string.match(string.sub(path, #prefix + 1), "^([A-Za-z0-9]+)/request%.json$")
	if not token then return nil end
	handle_cli_request(cx, prefix .. token, token, false)
	return { handled = true }
end)

local IC_QUEUE_BASE_MS = 180
local IC_QUEUE_MAX_IDLE_MS = 720
local ic_queue_delay_ms = IC_QUEUE_BASE_MS

local function poll_ic_queue()
	ic_queue_timer = tern.timer(ic_queue_delay_ms, function(now_cx)
		ic_queue_timer = nil
		local handled_any = false
		if now_cx then
			local ok_list, entries = pcall(tern.fs.list, IC_QUEUE_DIR)
			if ok_list and type(entries) == "table" then
				for _, name in entries do
					if type(name) == "string" and string.match(name, "^[A-Za-z0-9_-]+$") then
						local dir = IC_QUEUE_DIR .. "/" .. name
						if
							tern.fs.exists(dir .. "/request.json")
							and not tern.fs.exists(dir .. "/claimed")
							and not tern.fs.exists(dir .. "/result.json")
						then
							handled_any = true
							handle_cli_request(now_cx :: WindowCx, dir, name, true)
						end
					end
				end
			end
		end
		if handled_any then
			ic_queue_delay_ms = IC_QUEUE_BASE_MS
		else
			ic_queue_delay_ms = math.min(IC_QUEUE_MAX_IDLE_MS, ic_queue_delay_ms * 2)
		end
		poll_ic_queue()
	end)
end
poll_ic_queue()

local function focus_bot_pane(cx: WindowCx, pane: number): (boolean, string?)
	for _, p in cx.session:panes() do
		if p.pane == pane then
			if p.parked then
				if parked_sessions()[tostring(pane)] ~= current_session_id(cx) then
					return false, "该会话不属于当前工作区"
				end
				local ok, err = cx.layout:unpark(pane)
				if not ok then
					return false,
						if err ~= nil and tostring(err) ~= "" then tostring(err) else "无法恢复停靠分块"
				end
			end
			if unread_state[pane] ~= nil then
				unread_state[pane] = nil
				if patch_widget_live_state(pane, nil, nil, true) then tern.chrome.refresh() end
			end
			cancel_auto_close(pane)
			ic_keep_parked[pane] = nil
			dispatch_parked_intent[pane] = nil
			cx.layout:focus(pane)
			return true, nil
		end
	end
	return false, "该 Bot 会话已不在窗口内"
end

local function open_feishu(cx: WindowCx, sid: string, name: string, action: string, live_pane: number?)
	if not valid_feishu_sid(sid) then return end
	if cx.hosts:current().kind ~= "local" then
		cx:toast("error", "飞书智能体", "请在本机 Tern 会话中打开。")
		return
	end
	local tracked = tracked_feishu_panes()
	local dialogs = feishu_panes(cx.session:panes(), cx.agents:list(), tracked)
	local current = dialogs[sid]
	if action == "close" or action == "park" then
		if not current then return end
		if action == "close" then
			cx.layout:close(current.pane)
		elseif not current.parked then
			local active_session = current_session_id(cx)
			local ok, problem = cx.layout:park(current.pane)
			if not ok then error(problem or "无法停靠分块") end
			if active_session then
				local parked = parked_sessions()
				parked[tostring(current.pane)] = active_session
				kv_set(PARKED_SESSIONS_KV, parked)
			end
		end
		sync_live_snapshot(cx)
		return
	end

	local anchor = anchor_pane(cx)
	local target: number? = nil
	local direction: ("right" | "down")? = nil
	if action == "split" and anchor and (not current or anchor ~= current.pane) then
		target, direction = bot_split(cx, anchor)
		if current and target == current.pane then
			target, direction = anchor, "right"
		end
	end
	if current then
		if current.parked then
			ic_keep_parked[current.pane] = nil
			dispatch_parked_intent[current.pane] = nil
			local ok, problem = cx.layout:unpark(current.pane)
			if not ok then error(problem or "无法恢复停靠分块") end
		end
		if action == "split" and target and direction and target ~= current.pane then
			if not cx.layout:move(current.pane, target, direction) then error("无法移动到分屏") end
		end
		cx.layout:focus(current.pane)
		tracked[sid] = current.pane
		kv_set(keys.FEISHU_PANES, tracked)
		sync_live_snapshot(cx)
		return
	end
	-- The host verified this pane is still running; the window can only
	-- focus panes in its own layout. Stale tracked ids do not block a reopen.
	if live_pane and live_pane == tracked[sid] and not find_pane(cx, live_pane) then
		error("此单聊已在另一个 Tern 窗口打开。")
	end
	-- A stale Restore action still points to the same Feishu chat even if
	-- the old Tern process was lost. Open a new block with the same ACP id.
	local launch = { cwd = tern.plugin.data, command = "tern acp " .. FEISHU_AGENT_ID .. " --resume " .. sid }
	local pane = if target and direction then cx.layout:split(target, direction, launch) else cx.layout:new_tab(launch)
	if not pane then error("Tern 无法打开 ACP 分块。") end
	tracked[sid] = pane
	kv_set(keys.FEISHU_PANES, tracked)
	if not target then
		local tab = cx.session:tab_of(pane)
		if tab and name ~= "" then cx.layout:name_tab(tab, name) end
	end
	sync_live_snapshot(cx)
end

local function send_mixed_team(cx: WindowCx, payload: any)
	local panel = find_pane(cx, payload.panel)
	if not panel or panel.block ~= KIND then return end
	local cwd = focused_cwd(cx)
	local window = cx:window_key()
	for _, name in payload.bots do
		if type(name) ~= "string" then continue end
		local function report(status: string, message: string?, reply: string?)
			local value = tern.json.encode({
				id = payload.id,
				name = name,
				status = status,
				message = message,
				reply = reply,
			})
			-- A reply can arrive after the launch route's window context has expired.
			tern.timer(0, function(now_cx)
				if not now_cx or now_cx:window_key() ~= window or not find_pane(now_cx, payload.panel) then return end
				now_cx.session:event(payload.panel, { ev = "action", id = "main", act = "mixed-result", value = value })
			end)
		end
		local function received(reply: string?, problem: string?)
			report(if reply and reply ~= "" then "replied" else "no_reply", problem, reply)
		end
		local started, problem = pcall(function()
			if not bots.is_bot(name) then error("所选团队成员已不可用。") end
			local entry = reusable(cx, name, cwd)
			if entry then
				submit(cx, entry.pane, payload.prompt)
				await_reply(cx, entry.pane, nil, 120000, nil, received)
				return true
			end
			start_and_await(
				cx,
				name,
				payload.prompt,
				cwd,
				120000,
				function(_, reply, err) received(reply, err) end,
				true
			)
			return true
		end)
		if not started then report("unsent", tostring(problem), nil) end
	end
end

local function read_sessions_and_hosts(cx: WindowCx): ({ any }?, { any }?)
	local ok_s, sessions = pcall(function() return cx.sessions:list() end)
	local ok_h, hosts = pcall(function() return cx.hosts:list() end)
	return if ok_s and type(sessions) == "table" then sessions else nil,
		if ok_h and type(hosts) == "table" then hosts else nil
end

local function fanout_panel_events(
	cx: WindowCx,
	window: string,
	rail_key: string,
	panes: { PaneInfo },
	target_panes: { [number]: boolean }?
)
	for _, pane in panes do
		if pane.block == KIND and (target_panes == nil or target_panes[pane.pane]) then
			if not host_tracker:panel_synced(pane.pane, rail_key) then
				local ok = pcall(
					function()
						cx.session:event(
							pane.pane,
							{ ev = "action", id = "main", act = "window-state-changed", value = window }
						)
					end
				)
				if ok then host_tracker:mark_panel_synced(pane.pane, rail_key) end
			end
		end
	end
end

local function ensure_host_epoch(
	cx: WindowCx,
	host_id: number,
	host_key: string,
	window: string,
	need_rail: boolean,
	rail_key: string,
	allow_probe: boolean
)
	local now = tern.now()
	if not host_tracker:should_probe(host_key, now, allow_probe) then return end
	local gen = host_tracker:begin_epoch(host_key, now, EPOCH_PROBE_MS)
	if not gen then return end
	local ok = pcall(function()
		cx.hosts
			:send(host_id, { op = "rail_epoch", window = window }, { timeout_ms = 5000 })
			:next(function(reply, err, next_cx)
				local res = host_tracker:finish_epoch(
					host_key,
					host_id,
					gen,
					reply,
					err,
					tern.now(),
					EPOCH_PROBE_MS,
					need_rail,
					rail_key
				)
				if res.stale then return end
				local w = if next_cx then next_cx:window_key() else (window_key or window)
				if res.epoch_updated and type(reply) == "table" and type(reply.epoch) == "string" then
					activity.stamp_host_epoch(host_key, reply.epoch, w)
				end
				if next_cx and (res.changed_epoch or res.epoch_updated or res.need_rail_resync) then
					if reconcile_folds then reconcile_folds(next_cx) end
					sync_live_snapshot(next_cx)
				end
			end)
	end)
	if not ok then host_tracker:abort_epoch(host_key, gen) end
end

sync_host_rails = function(
	cx: WindowCx,
	window: string,
	snapshot: any,
	panes: { PaneInfo },
	tabs: { TabInfo },
	force_fanout: boolean,
	allow_probe: boolean
)
	local sessions, hosts = read_sessions_and_hosts(cx)
	local rail_key = window .. "\0" .. tostring(snapshot.activity_rail) .. "\0" .. tostring(snapshot.window_os)
	if type(hosts) ~= "table" then
		if force_fanout then fanout_panel_events(cx, window, rail_key, panes, nil) end
		return
	end
	local _invalidated, demoted = host_tracker:sync_hosts(hosts)
	if demoted and update_activity then update_activity(cx, snapshot, panes) end
	local tab_session: { [number]: number } = {}
	for _, t in tabs do
		tab_session[t.id] = t.session
	end
	local session_host: { [number]: number } = {}
	if type(sessions) == "table" then
		for _, s in sessions do
			if type(s) == "table" and type(s.id) == "number" and type(s.host) == "number" then
				session_host[s.id] = s.host
			end
		end
	end
	local host_by_id: { [number]: any } = {}
	for _, h in hosts do
		if type(h) == "table" and type(h.id) == "number" and h.state == "connected" then host_by_id[h.id] = h end
	end
	local needed_hosts: { [number]: boolean } = {}
	local panels_by_host: { [number]: { [number]: boolean } } = {}
	for _, pane in panes do
		if pane.block == KIND then
			local sid = if pane.tab then tab_session[pane.tab] else nil
			local hid = if sid ~= nil then session_host[sid] else nil
			if hid ~= nil and host_by_id[hid] then
				needed_hosts[hid] = true
				host_tracker:record_panel(hid, pane.pane)
				local bucket = panels_by_host[hid]
				if not bucket then
					bucket = {}
					panels_by_host[hid] = bucket
				end
				bucket[pane.pane] = true
			elseif force_fanout then
				fanout_panel_events(cx, window, rail_key, panes, { [pane.pane] = true })
			end
		end
	end
	for hid, h in host_by_id do
		local hk = activity.host_key_of(h)
		if hk then
			local need_rail = needed_hosts[hid] == true
			if host_epochs[hk] == nil or (allow_probe and (need_rail or activity.has_host_folds(hk))) then
				ensure_host_epoch(cx, hid, hk, window, need_rail, rail_key, allow_probe)
			end
		end
	end
	for hid in needed_hosts do
		local host_panels = panels_by_host[hid]
		if host_tracker:rail_synced(hid, rail_key) then
			fanout_panel_events(cx, window, rail_key, panes, host_panels)
		else
			local gen = host_tracker:begin_rail(hid, rail_key)
			if gen then
				local hk = activity.host_key_of(host_by_id[hid])
				local sent_ok = pcall(function()
					cx.hosts
						:send(hid, {
							op = "window_rail",
							window = window,
							enabled = snapshot.activity_rail,
							os = snapshot.window_os,
						}, { timeout_ms = 5000 })
						:next(function(reply, err, next_cx)
							local res = host_tracker:finish_rail(hid, hk, gen, rail_key, reply, err)
							if res.stale or not res.ok then return end
							local w = if next_cx then next_cx:window_key() else (window_key or window)
							if
								res.epoch_updated
								and hk
								and type(reply) == "table"
								and type(reply.epoch) == "string"
							then
								activity.stamp_host_epoch(hk, reply.epoch, w)
							end
							if next_cx then
								if res.changed_epoch or res.epoch_updated then
									local fold_changed = if reconcile_folds then reconcile_folds(next_cx) else false
									fanout_panel_events(next_cx, window, rail_key, next_cx.session:panes(), host_panels)
									if res.changed_epoch or fold_changed then sync_live_snapshot(next_cx) end
								else
									fanout_panel_events(next_cx, window, rail_key, next_cx.session:panes(), host_panels)
								end
							end
						end)
				end)
				if not sent_ok then host_tracker:abort_rail(hid, gen, rail_key) end
			end
		end
	end
end

-- Only a confirmed close of a sidebar with a surviving tab becomes a fold.
local function close_sidebar(cx: WindowCx, pane: number, page: string, name: string?, fold_only: boolean)
	local enabled = activity.enabled()
	if fold_only and not enabled then
		sync_live_snapshot(cx)
		return
	end
	local info = find_pane(cx, pane)
	if not info or info.block ~= KIND then return end
	local tab = info.tab
	local pf = if cx.session:focused() == pane then prev_focus[pane] else nil
	cx.layout:close(pane)
	local panes = cx.session:panes()
	if find_pane(cx, pane, panes) then return end
	if pf then
		local prior = find_pane(cx, pf, panes)
		if prior and prior.tab == tab then cx.layout:focus(pf) end
	end
	if tab and enabled then
		for _, other in panes do
			if other.tab == tab then
				local sessions, hosts = read_sessions_and_hosts(cx)
				local meta = activity.capture_tab(tab, cx.session:tabs(), panes, sessions, hosts, host_epochs)
				activity.set_folded(tab, page, name, meta, cx:window_key())
				break
			end
		end
	end
	queue_snapshot(cx)
end

local function open_sidebar(cx: WindowCx, anchor: number, automatic: boolean, page: string?, name: string?): number?
	local info = find_pane(cx, anchor)
	if not info or not info.tab then return nil end
	local tab = info.tab
	local window = cx:window_key()
	local expected_sid: number? = nil
	for _, t in cx.session:tabs() do
		if t.id == tab and type(t.session) == "number" then
			expected_sid = t.session
			break
		end
	end
	local folded = activity.folded(tab)
	if page == nil and folded then
		page, name = folded.page, folded.bot
	end
	if activity.is_mounted(tab) then activity.unmount() end
	local pane = cx:new_block(
		KIND,
		{ window, page or "", name or "", if expected_sid ~= nil then tostring(expected_sid) else "" },
		"split",
		{
			target = anchor,
			dir = "left",
			ratio = SIDEBAR_RATIO,
			focus = not automatic,
		}
	)
	if pane ~= nil then
		if folded then activity.set_folded(tab, nil, nil, nil, window) end
		prev_focus[pane] = anchor
		-- Write the new pane->session mapping immediately without re-entering reconcile_folds.
		sync_live_snapshot(cx, nil, true)
		pcall(
			function()
				cx.session:event(pane, { ev = "action", id = "main", act = "window-state-changed", value = window })
			end
		)
	end
	queue_snapshot(cx)
	return pane
end

local function sidebar_in_tab(panes: { PaneInfo }, tab: number?): number?
	if not tab then return nil end
	for _, p in panes do
		if p.block == KIND and p.tab == tab then return p.pane end
	end
	return nil
end

local function request_sidebar_close(cx: WindowCx, pane: number, fold_only: boolean)
	local focused = cx.session:focused()
	if focused and focused ~= pane then
		prev_focus[pane] = focused
		cx.layout:focus(pane)
	end
	-- The block owns confirmation and acknowledges only after drafts are cleared.
	cx.session:event(pane, {
		ev = "action",
		id = "main",
		act = if fold_only then "request-fold-sidebar" else "request-close-sidebar",
		value = cx:window_key(),
	})
end

local function toggle_sidebar(cx: WindowCx)
	local f = cx.session:focused()
	local panes = cx.session:panes()
	local fi = find_pane(cx, f, panes)
	if not fi or not fi.tab or not f then return end
	local existing = sidebar_in_tab(panes, fi.tab)
	if existing ~= nil then
		local enabled = activity.enabled()
		if f == existing or enabled then
			request_sidebar_close(cx, existing, enabled)
			return
		end
		cx.layout:focus(existing)
		if f ~= nil then prev_focus[existing] = f end
		return
	end

	if open_sidebar(cx, f, false) == nil then
		cx:toast("error", "Bots sidebar unavailable", "Run tern plugin reload tern-bots")
	end
end

local function pick_bot(cx: WindowCx, placeholder: string, cb: (name: string, cx: WindowCx) -> ())
	local names = bots.list_names()
	if #names == 0 then
		cx:toast("error", "No bots", "Create ~/bots/<name>/SOUL.md or open the Bots sidebar.")
		return
	end
	local items: { PickItem } = {}
	for _, n in names do
		table.insert(items, { label = n, detail = bots.first_line(n), icon = "sparkle" })
	end
	cx:pick({ items = items, placeholder = placeholder, icon = "sparkle" }):next(function(item, _, picked_cx)
		if item and picked_cx then cb(item.label, picked_cx) end
	end)
end

local function run_tidy_up(cx: WindowCx, bot_name: string)
	if not bots.is_bot(bot_name) then
		cx:toast("error", "整理记忆失败", "Bot 不存在: " .. bot_name)
		return
	end

	-- Gather recent transcripts from live panes of this bot (if any)
	local excerpts: { string } = {}
	for _, entry in collect_live_bots(cx) do
		if entry.bot == bot_name then
			local ok, msgs = pcall(function() return cx.agents:transcript(entry.pane, { last = 20 }) end)
			if ok and type(msgs) == "table" and #msgs > 0 then
				table.insert(excerpts, "### 活跃会话 (" .. folder_tail(entry.cwd) .. ")")
				for _, m in msgs do
					local text = string.sub(m.text or "", 1, 500)
					if text ~= "" then
						table.insert(excerpts, "- " .. m.role .. ": " .. string.gsub(text, "\n", " "))
					end
				end
			end
		end
	end

	local mem = bots.read_memory(bot_name)
	local topics = bots.list_memory_topics(bot_name)
	local topics_str = if #topics > 0 then table.concat(topics, ", ") else "(无)"
	local chat_dump = if #excerpts > 0
		then table.concat(excerpts, "\n")
		else "(当前无活跃会话记录；请梳理并精简现有 MEMORY.md，去重合并并归档过长细节到 memory/<topic>.md)"

	local prompt = table.concat({
		"整理记忆任务：请维护你作为「" .. bot_name .. "」的长期记忆。",
		"要求：",
		"1. 保持 "
			.. bots.dir(bot_name)
			.. "/MEMORY.md 精炼（建议不超过 60 行）：每条事实一行、以 `- ` 开头、最新在前、带日期 YYYY-MM-DD、绝不记录密钥/Token。",
		"2. 把长篇技术细节、项目上下文或过时流水归档到 `"
			.. bots.dir(bot_name)
			.. "/memory/<topic>.md`，并在 MEMORY.md 中保留简短索引。",
		"3. 从下面近期活跃对话中提取值得长期记住的事实（主人偏好、项目约定、关键结论）写入 MEMORY.md。",
		"4. 完成后只回复一句简短整理摘要。",
		"",
		"现有 memory/ 主题文件：" .. topics_str,
		"",
		"近期对话摘录：",
		chat_dump,
		"",
		"当前 MEMORY.md：",
		mem,
	}, "\n")

	cx:toast("info", "开始整理记忆", bot_name .. " 正在梳理 MEMORY.md…")
	local today = os.date("%Y-%m-%d %H:%M")
	start_and_await(cx, bot_name, prompt, bots.dir(bot_name), 600000, function(_pane, text, err)
		local ok_reply = not err and text and text ~= ""
		local saved, save_err = true, nil
		if ok_reply then
			saved, save_err = pcall(bots.write_json, bot_name, { lastTidy = today })
		end
		-- The launching cx is dead by now; toast through a fresh one.
		tern.timer(0, function(now_cx)
			if not now_cx then return end
			if ok_reply and not saved then
				now_cx:toast("error", bot_name .. " 记忆已整理，但整理时间写入失败", tostring(save_err))
			elseif ok_reply then
				now_cx:toast("success", bot_name .. " 记忆已整理", string.sub(text :: string, 1, 120))
			else
				now_cx:toast("error", bot_name .. " 整理记忆失败", tostring(err or "Bot 没有回复"))
			end
		end)
	end)
end

-- Chrome: tab titles show "🤖 <bot> · <folder>" for bot tabs
tern.chrome.tab_title(function(tab: TabInfo): string?
	if tab.name then return nil end
	local map = read_live_map()
	local bot = map[tostring(tab.pane)]
	if not bot then return nil end
	local tail = folder_tail(tab.cwd)
	if tail == "" or tail == bot then return bot end
	return bot .. " · " .. tail
end)

-- Chrome: footer widget showing live bot status & quick jump card.
-- Reads strictly from in-memory caches (zero KV / FS reads) to stay under the 4ms render budget.
tern.chrome.widget("bots", {
	name = "Bots",
	description = "Live persona bots status & jump card",
	icon = "sparkle",
	styles = { "text" },
	render = function(_pane)
		local view = state.widget_view(widget_cache, nil, bots.is_recent_failure)
		local list: { LiveBotEntry } = view.live
		local fail: { [string]: any }? = view.fail
		local watcher = view.watcher
		local card: { WidgetCardRow } = delegate.rows()
		local has_replies = #card > 0
		if #list == 0 and not watcher and not has_replies then
			return {
				text = "Bots",
				tone = "muted",
				title = "No running bots · click to toggle sidebar",
				command = "plugin.tern-bots.sidebar",
			}
		end

		local working = 0
		local waiting = 0
		local unread_done = 0
		local unread_failed = 0
		for _, e in list do
			local st_label = "空闲"
			local tone = "muted"
			if e.state == "working" then
				working += 1
				st_label = "运行中"
				tone = "accent"
			elseif e.state == "waiting_input" then
				waiting += 1
				st_label = "等你确认"
				tone = "warn"
			elseif e.state == "exited" then
				st_label = "已退出"
				tone = "error"
			elseif e.unread == "failed" then
				unread_failed += 1
				st_label = "失败未读"
				tone = "error"
			elseif e.unread == "done" then
				unread_done += 1
				st_label = "完成未读"
				tone = "ok"
			end
			local tail = folder_tail(e.cwd)
			local label_text = e.bot .. (if tail ~= "" and tail ~= e.bot then " · " .. tail else "")
			table.insert(card, {
				id = "pane:" .. tostring(e.pane),
				label = label_text,
				text = st_label,
				tone = tone,
				actions = {
					{ id = "jump", label = "切换" },
					if e.state == "working" then { id = "interrupt", label = "中断" } else nil,
				},
			})
		end

		if fail and watcher and working == 0 and waiting == 0 then
			table.insert(card, {
				id = "diagnose-last",
				label = "最近失败 (exit " .. tostring(fail.status or 1) .. ")",
				text = string.sub(fail.line or "", 1, 60),
				tone = "error",
				actions = {
					{ id = "diagnose=" .. name_tag(watcher), label = "让 " .. watcher .. " 诊断" },
				},
			})
		end

		local summary = ""
		local tone = "muted"
		if waiting > 0 then
			summary = tostring(waiting) .. " 待确认"
			if working > 0 then
				summary ..= " · " .. tostring(working) .. " 运行"
			end
			tone = "warn"
		elseif unread_failed > 0 then
			summary = tostring(unread_failed) .. " 失败未读"
			tone = "error"
		elseif unread_done > 0 then
			summary = tostring(unread_done) .. " 新完成"
			if working > 0 then
				summary ..= " · " .. tostring(working) .. " 运行"
			end
			tone = "ok"
		elseif working > 0 then
			summary = tostring(working) .. " 运行中"
			tone = "accent"
		elseif watcher then
			summary = "命令失败 · 点此诊断"
			tone = "error"
		else
			summary = tostring(#list) .. " 在线"
		end

		if has_replies then
			summary = if #list == 0 and not watcher
				then "大飞分身 · 待回复"
				else summary .. " · 飞书待回复"
		end
		return {
			text = summary,
			tone = if has_replies and tone == "muted" then "accent" else tone,
			command = if has_replies then "plugin.tern-bots.feishu-replies" else "plugin.tern-bots.sidebar",
			card = card,
		}
	end,
})

local function build_failure_prompt(cx: WindowCx, fail: { [string]: any }): string
	local excerpt = ""
	if type(fail.pane) == "number" then
		local ok, read_res = pcall(
			function() return cx.session:read(fail.pane, { as = "text", lines = 50, scrollback = true }) end
		)
		if ok and type(read_res) == "string" then excerpt = read_res end
	end
	if excerpt == "" and type(fail.excerpt) == "string" then excerpt = fail.excerpt end
	return table.concat({
		"终端命令失败，请直接分析根因并给出最小修复建议：",
		"- 目录：" .. tostring(fail.cwd or ""),
		"- 命令：`" .. tostring(fail.line or "") .. "`",
		"- 退出码：" .. tostring(fail.status or 1),
		"",
		"最近终端输出：",
		"```",
		string.sub(excerpt, -4000),
		"```",
	}, "\n")
end

local function diagnose_failure(cx: WindowCx, bot_name: string, fail: { [string]: any }): boolean
	local prompt = build_failure_prompt(cx, fail)
	local cwd = if type(fail.cwd) == "string" and fail.cwd ~= "" then fail.cwd else focused_cwd(cx)
	local ok, err = pcall(function() start_bot(cx, bot_name, prompt, cwd) end)
	if not ok then cx:toast("error", "启动诊断失败", tostring(err)) end
	return ok
end

local function interrupt_pane(cx: WindowCx, pane: number)
	local ok, err = pcall(function() cx.agents:interrupt(pane) end)
	if ok then
		cx:toast("info", "已发送中断 (Ctrl-C)")
	else
		cx:toast("error", "中断失败", tostring(err))
	end
	sync_live_snapshot(cx)
end

local function try_start(cx: WindowCx, name: string, prompt: string, cwd: string?)
	local ok, err = pcall(function() start_bot(cx, name, prompt, cwd) end)
	if not ok then cx:toast("error", "启动失败", tostring(err)) end
end

local function show_activity_page(cx: WindowCx, anchor: number, page: string?, name: string?)
	if not open_sidebar(cx, anchor, false, page, name) then cx:toast("error", "无法恢复 Bots 主栏") end
end

local function restore_folded_sidebar(cx: WindowCx)
	local panes = cx.session:panes()
	local focused = cx.session:focused()
	local info = find_pane(cx, focused, panes)
	if focused and info and info.tab and not sidebar_in_tab(panes, info.tab) and activity.folded(info.tab) then
		show_activity_page(cx, focused)
	end
end

local function activity_event(ev: any, cx: WindowCx)
	if ev.ev ~= "select" or not activity.enabled() then return end
	local panes = cx.session:panes()
	local focused = cx.session:focused()
	local info = find_pane(cx, focused, panes)
	if
		not focused
		or not info
		or not info.tab
		or not activity.is_mounted(info.tab)
		or sidebar_in_tab(panes, info.tab)
	then
		return
	end
	if ev.key == "restore" then
		show_activity_page(cx, focused)
		return
	end
	local page = ev.key:match("^page:(%a+)$")
	if page == "team" or page == "feishu" or page == "tasks" then
		show_activity_page(cx, focused, page)
		return
	end
	local bot = ev.key:match("^bot:(.+)$")
	if not bot or not bots.is_bot(bot) then return end
	if ev.value == "details" then
		show_activity_page(cx, focused, "team", bot)
	elseif ev.value == "launch" then
		try_start(cx, bot, "", focused_cwd(cx))
	else
		local pane = tonumber(ev.value)
		for _, entry in collect_live_bots(cx) do
			if entry.pane == pane and entry.bot == bot then
				local ok, why = focus_bot_pane(cx, entry.pane)
				if not ok then cx:toast("error", "无法切换到 Bot 会话", why) end
				sync_live_snapshot(cx)
				return
			end
		end
		cx:toast("info", "该 Bot 会话已关闭，请重新选择")
		sync_live_snapshot(cx)
	end
end

update_activity = function(cx, snapshot, panes)
	local info = find_pane(cx, snapshot.focused_pane, panes)
	local tab = if info then info.tab else nil
	if snapshot.activity_rail and tab and not sidebar_in_tab(panes, tab) and activity.folded(tab) then
		activity.render(tab, snapshot, activity_event, restore_folded_sidebar)
	else
		activity.unmount()
	end
end

tern.command({
	id = "activity-rail",
	title = "Bots: 切换 56px 活动栏（实验）",
	available = function() return tern.runtime.os == "macos" end,
	run = function(cx)
		local enabled = not activity.enabled()
		activity.set_enabled(enabled)
		if not enabled then restore_folded_sidebar(cx) end
		sync_live_snapshot(cx)
	end,
})

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "bots" then return nil end
	if ev.row == "feishu-inbox" and ev.act == "open-feishu-inbox" then
		delegate.open(cx)
		return true
	end
	local shown = string.match(ev.act, "^diagnose=(%x+)$")
	if ev.row == "diagnose-last" and shown then
		local fail = read_last_failure(cx)
		local target = find_watcher_bot()
		if fail and (target == nil or name_tag(target) ~= shown) then
			cx:toast("info", "诊断 Bot 已变更，请重新点击")
			tern.chrome.refresh()
			return true
		end
		if fail and target then
			if diagnose_failure(cx, target, fail) then
				local tsid = current_session_id(cx)
				kv_set(state.failure_key(cx:window_key(), tsid), nil)
				if update_widget_failure(tsid, nil) then tern.chrome.refresh() end
			end
			return true
		end
		return false
	end
	local pane_str = string.match(ev.row, "^pane:(%d+)$")
	if not pane_str then return nil end
	local pane = tonumber(pane_str)
	if ev.act == "jump" then
		if pane then
			local ok, why = focus_bot_pane(cx, pane)
			if ok then return true end
			cx:toast("error", "无法切换到 Bot 会话", why or "Bot 会话已关闭")
		else
			cx:toast("error", "Bot 会话已关闭")
		end
		sync_live_snapshot(cx)
		return true
	elseif ev.act == "interrupt" and pane then
		interrupt_pane(cx, pane)
		return true
	end
	return nil
end)
tern.command({
	id = "sidebar",
	title = "Bots: Toggle Sidebar",
	icon = "sparkle",
	keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+b" else "ctrl+alt+shift+b" },
	run = function(cx) toggle_sidebar(cx) end,
})

local function jump_next_attention(cx: WindowCx)
	local list = collect_live_bots(cx)
	local focused = cx.session:focused()
	local target, reason = state.pick_attention_target(list, focused)
	if not target then
		if reason == "current" then
			cx:toast("info", "Bots", "已在当前待关注的 Bot，没有其他待关注项")
		else
			cx:toast("info", "Bots", "当前没有待关注的 Bot")
		end
		return
	end
	local ok, why = focus_bot_pane(cx, target.pane)
	if not ok then cx:toast("error", "Bots", why or "目标 Bot 会话无法切换") end
	sync_live_snapshot(cx)
end

-- No global hotkey bound to avoid colliding with workspaces-sidebar.
tern.command({
	id = "jump-attention",
	title = "Bots: 跳到下一个待关注 Bot",
	icon = "bell",
	run = function(cx) jump_next_attention(cx) end,
})

-- Prevent split_right from vertically splitting the Bots sidebar when it has focus.
tern.override("split_right", function(cx: WindowCx): boolean?
	local focused = cx.session:focused()
	if not focused then return nil end
	local panes = cx.session:panes()
	local fpane: PaneInfo? = nil
	for _, p in panes do
		if p.pane == focused then
			fpane = p
			break
		end
	end
	if not fpane or fpane.block ~= KIND or not fpane.tab then return nil end
	local main_pane: number? = nil
	local pf = prev_focus[focused]
	if pf then
		for _, p in panes do
			if p.pane == pf and p.tab == fpane.tab and p.block ~= KIND then
				main_pane = p.pane
				break
			end
		end
	end
	if not main_pane then
		for _, p in panes do
			if p.tab == fpane.tab and p.pane ~= focused and p.block ~= KIND then
				main_pane = p.pane
				break
			end
		end
	end
	if not main_pane then
		cx:toast("info", "Bots", "侧栏不支持横向分屏")
		return true
	end
	local new_pane = cx.layout:split(main_pane, "right")
	if type(new_pane) ~= "number" then cx:toast("error", "Bots", "无法向右分屏") end
	return true
end)

tern.command({
	id = "feishu-replies",
	title = "飞书 · 大飞分身回复建议",
	icon = "user",
	run = function(cx) delegate.open(cx) end,
})
delegate.start()

tern.command({
	id = "talk",
	title = "Talk to a bot…",
	icon = "sparkle",
	run = function(cx)
		pick_bot(cx, "Which bot?", function(name, picked_cx) try_start(picked_cx, name, "") end)
	end,
})

tern.command({
	id = "talk-here",
	title = "Talk to a bot in current directory…",
	icon = "folder",
	run = function(cx)
		local cwd = focused_cwd(cx)
		pick_bot(
			cx,
			"Which bot in " .. (folder_tail(cwd) ~= "" and folder_tail(cwd) or "current dir") .. "?",
			function(name, picked_cx) try_start(picked_cx, name, "", cwd) end
		)
	end,
})

tern.command({
	id = "new",
	title = "New bot…",
	icon = "plus",
	run = function(cx)
		cx:prompt({ placeholder = "Bot name (becomes the folder name)", action = "create" })
			:next(function(name, _err, now_cx)
				if not name or not now_cx then return end
				if not bots.valid_name(name) then
					now_cx:toast("error", "Bot 名称无效", "不能为空、以 . 开头，或包含 / \\ : 换行")
					return
				end
				local ok, err = bots.create(name)
				if not ok then
					now_cx:toast("error", "Bot not created", err or "")
					return
				end
				now_cx:open(bots.dir(name) .. "/SOUL.md", "beside")
			end)
	end,
})

tern.command({
	id = "edit-soul",
	title = "Edit a bot's SOUL.md…",
	icon = "file",
	run = function(cx)
		pick_bot(
			cx,
			"Edit which bot?",
			function(name, picked_cx) picked_cx:open(bots.dir(name) .. "/SOUL.md", "beside") end
		)
	end,
})

-- Remember existing tabs so revisiting one does not undo a manual sidebar close.
local known_tabs: { [number]: boolean } = {}
local tabs_seeded = false
local folds_initialized = false
local reconciling_folds = false
reconcile_folds = function(cx: WindowCx, panes: { PaneInfo }?, tabs: { TabInfo }?): boolean
	if reconciling_folds then return false end
	if not activity.has_pending() and not activity.has_active() then return false end
	reconciling_folds = true
	local live_panes = panes or cx.session:panes()
	local live_tabs = tabs or cx.session:tabs()
	local ok, changed, rejected_tabs = pcall(function(): (boolean, { number })
		local sessions, hosts = read_sessions_and_hosts(cx)
		return activity.reconcile(live_tabs, live_panes, sessions, hosts, cx:window_key(), host_epochs)
	end)
	reconciling_folds = false
	if not ok then return false end
	if changed then
		for _, tab in live_tabs do
			if activity.folded(tab.id) then known_tabs[tab.id] = true end
		end
	end
	if folds_initialized and init_tab_sidebar and #rejected_tabs > 0 then
		local live_set: { [number]: boolean } = {}
		for _, tab in live_tabs do
			live_set[tab.id] = true
		end
		for _, tab_id in rejected_tabs do
			if live_set[tab_id] and not background_tabs[tab_id] and not spawning_background_tab then
				known_tabs[tab_id] = nil
				init_tab_sidebar(cx, tab_id)
			end
		end
	end
	return changed
end
tern.timer(0, function(cx)
	if not cx then return end
	local tabs = cx.session:tabs()
	for _, tab in tabs do
		known_tabs[tab.id] = true
	end
	tabs_seeded = true
	-- window_start is not sent again on a plugin reload.
	if not folds_initialized then
		activity.take_folds(cx:window_key(), true)
		folds_initialized = true
		if reconcile_folds then reconcile_folds(cx, nil, tabs) end
		sync_live_snapshot(cx, true)
	end
end)

init_tab_sidebar = function(cx: WindowCx, tab: number, preferred: number?)
	if not folds_initialized then return end
	if activity.has_pending() and reconcile_folds then reconcile_folds(cx) end
	if activity.enabled() and activity.folded(tab) then
		known_tabs[tab] = true
		return
	end
	if activity.has_pending_for(tab) then return end
	local anchor: number? = nil
	for _, pane in cx.session:panes() do
		if pane.tab == tab then
			if pane.block == KIND then
				known_tabs[tab] = true
				return
			end
			if anchor == nil or pane.pane == preferred then anchor = pane.pane end
		end
	end
	if anchor then
		known_tabs[tab] = true
		open_sidebar(cx, anchor, true)
	end
end

local function cleanup_expired_state()
	for _, key in state.stored_keys() do
		local nonce = string.match(key, "^launch:(.+)$")
		if nonce and not state.launch_is_recent(nonce) then
			kv_set(key, nil)
		elseif string.match(key, "^last_failure:") then
			local ok, failure = pcall(tern.kv.get, key)
			if ok and failure ~= nil and not bots.is_recent_failure(failure) then
				kv_set(key, nil)
				local win, sid_str = string.match(key, "^last_failure:([^:]*):(.+)$")
				if win ~= nil and (window_key == nil or win == window_key) then
					local sid_val: number? = if sid_str == "default" then nil else tonumber(sid_str)
					if update_widget_failure(sid_val, nil) then tern.chrome.refresh() end
				end
			end
		end
	end
end

local function cleanup_dead_panes(cx: WindowCx)
	-- Window-local panes()/agents:list() cannot prove global death. Only use
	-- complete host membership; don't interpret a disconnected host as empty.
	local ok, hosts = pcall(function() return cx.hosts:list() end)
	if not ok or #hosts == 0 then return end
	local live: { [string]: boolean } = {}
	for _, host in hosts do
		if host.state ~= "connected" then return end
		for _, id in host.panes do
			live[tostring(id)] = true
		end
	end
	for _, info in cx.session:panes() do
		live[tostring(info.pane)] = true
	end
	for _, key in { keys.LIVE_PANES, keys.LIVE_SIDS, keys.PARENT_PANES, PARKED_SESSIONS_KV } do
		local read_ok, map = pcall(tern.kv.get, key)
		if read_ok and type(map) == "table" then
			local changed = false
			for pane, parent in map do
				if not live[pane] or (key == keys.PARENT_PANES and not live[tostring(parent)]) then
					map[pane] = nil
					changed = true
				end
			end
			if changed then kv_set(key, map) end
		end
	end
end

-- Live tracking events
tern.on("window_start", function(cx: WindowCx)
	activity.take_folds(cx:window_key(), false)
	folds_initialized = true
	if reconcile_folds then reconcile_folds(cx) end
	sync_live_snapshot(cx, true)
	tern.timer(0, function(now_cx)
		if now_cx then cleanup_dead_panes(now_cx) end
		cleanup_expired_state()
		bots.cleanup_launch_files()
	end)
	ensure_auto_tidy_schedule()
end)

tern.timer(0, function(cx)
	if cx then jobs.recover(cx) end
end)
local function refresh_snapshot()
	tern.timer(2500, function(cx)
		if cx then
			jobs.reconcile(cx)
			for pane in dispatch_close do
				close_dispatch_when_ready(pane)
			end
			sync_live_snapshot(cx, false, false, true)
		end
		refresh_snapshot()
	end)
end
refresh_snapshot()

local function sweep_launches()
	tern.timer(60000, function(cx)
		cleanup_expired_state()
		bots.cleanup_launch_files()
		if cx then gc_idle_dispatches(cx, IDLE_GC_SEC, nil) end
		sweep_launches()
	end)
end
sweep_launches()

tern.on("unload", function(cx: WindowCx?)
	if ic_queue_timer then
		ic_queue_timer:cancel()
		ic_queue_timer = nil
	end
	if cx then
		if snapshot_timer then sync_live_snapshot(cx, true) end
		local window = cx:window_key()
		if activity.has_active() then
			local sessions, hosts = read_sessions_and_hosts(cx)
			activity.refresh_folds(cx.session:tabs(), cx.session:panes(), sessions, hosts, window, host_epochs)
		end
		activity.save_folds(window)
	end
end)

tern.on("focus", function(ev: { pane: number, tab: number }, cx: WindowCx)
	activity.leave_tab(ev.tab)
	if unread_state[ev.pane] ~= nil then
		unread_state[ev.pane] = nil
		if patch_widget_live_state(ev.pane, nil, nil, true) then tern.chrome.refresh() end
	end
	cancel_auto_close(ev.pane)
	if parked_home[ev.pane] and return_strays(cx, cx.session:panes(), cx.session:tabs()) then
		queue_snapshot(cx)
		return
	end
	-- Daemon-created tabs, including a new session's first tab, may not emit tab_created.
	if
		tabs_seeded
		and init_tab_sidebar
		and not known_tabs[ev.tab]
		and not background_tabs[ev.tab]
		and not spawning_background_tab
	then
		init_tab_sidebar(cx, ev.tab, ev.pane)
	end
	queue_snapshot(cx)
end)

tern.on("tab_created", function(ev: { tab: number }, cx: WindowCx)
	if not folds_initialized then return end
	if init_tab_sidebar and not known_tabs[ev.tab] and not background_tabs[ev.tab] and not spawning_background_tab then
		init_tab_sidebar(cx, ev.tab, cx.session:focused())
	end
end)

tern.on("tab_closed", function(ev: { tab: number }, cx: WindowCx)
	known_tabs[ev.tab] = nil
	background_tabs[ev.tab] = nil
	if activity.is_mounted(ev.tab) then activity.unmount() end
	if activity.folded(ev.tab) or activity.has_pending() then
		activity.set_folded(ev.tab, nil, nil, nil, cx:window_key())
	end
end)

tern.on("pane_created", function(_ev: PaneEvent, cx: WindowCx)
	if activity.has_active() then
		local sessions, hosts = read_sessions_and_hosts(cx)
		activity.refresh_folds(cx.session:tabs(), cx.session:panes(), sessions, hosts, cx:window_key(), host_epochs)
	end
	queue_snapshot(cx)
end)

tern.on("command_finished", function(ev: CommandFinishedEvent, cx: WindowCx)
	if ev.status == 0 or not ev.line or ev.line == "" then return end
	-- Ignore interactive TUIs/editors exiting or user Ctrl-C (130)
	if ev.status == 130 or ev.status == 143 then return end
	local map = read_live_map()
	if map[tostring(ev.pane)] then return end
	local pinfo = find_pane(cx, ev.pane)
	local cwd = if pinfo and type(pinfo.cwd) == "string" then pinfo.cwd else focused_cwd(cx)
	local excerpt = ""
	local ok, read_res = pcall(
		function() return cx.session:read(ev.pane, { as = "text", lines = 45, scrollback = true }) end
	)
	if ok and type(read_res) == "string" then excerpt = string.sub(read_res, -4000) end
	local fail = {
		pane = ev.pane,
		line = ev.line,
		status = ev.status,
		cwd = cwd,
		excerpt = excerpt,
		at = os.time(),
	}
	if not pinfo then return end
	local tsid: number? = nil
	for _, tab in cx.session:tabs() do
		if tab.id == pinfo.tab then
			tsid = tab.session
			break
		end
	end
	tsid = tsid or parked_sessions()[tostring(ev.pane)]
	local eff_tsid = tsid or current_session_id(cx)
	kv_set(state.failure_key(cx:window_key(), eff_tsid), fail)
	if update_widget_failure(eff_tsid, fail) then tern.chrome.refresh() end
	local watcher = find_watcher_bot()
	if watcher then
		pcall(
			function()
				cx:toast(
					"error",
					"命令失败 (exit " .. tostring(ev.status) .. ")",
					string.sub(ev.line, 1, 50) .. " · 可点底部 Bots 让 " .. watcher .. " 诊断"
				)
			end
		)
	end
end)

local function last_message_preview(cx: WindowCx, pane: number, fallback: string): string
	local ok, msgs = pcall(function() return cx.agents:transcript(pane, { last = 1 }) end)
	if ok and type(msgs) == "table" and #msgs > 0 then
		local txt = string.gsub(msgs[#msgs].text or "", "%s+", " ")
		if txt ~= "" then
			local len = utf8.len(txt)
			if len and len > 40 then
				local off = utf8.offset(txt, 41)
				if off then return string.sub(txt, 1, off - 1) .. "…" end
			elseif len then
				return txt
			end
		end
	end
	return fallback
end

tern.on("agent_state", function(ev: AgentStateEvent, cx: WindowCx)
	if type(ev.new) == "string" and (pane_state_cache[ev.pane] ~= nil or owner(ev.pane) ~= nil) then
		policy.record_pane_state(pane_state_cache, ev.pane, ev.new, os.time(), false)
	end
	local entry = dispatch_close[ev.pane]
	local ameta = owner(ev.pane)
	if
		(entry or (ameta and ameta.auto_close))
		and (ev.new == "waiting_input" or ev.new == "exited" or (ev.new == "working" and entry and entry.finished))
	then
		cancel_auto_close(ev.pane)
	end
	jobs.event(cx, ev.pane, ev.new)
	if ev.new == "idle" then close_dispatch_when_ready(ev.pane) end
	if ev.new == "waiting_input" and ev.old ~= "waiting_input" and cx.session:focused() ~= ev.pane then
		local bot = read_live_map()[tostring(ev.pane)]
		if bot then
			local preview = last_message_preview(cx, ev.pane, "点左侧 Bots 卡片切过去处理")
			pcall(function() cx:toast("info", bot .. " 等你确认", preview) end)
		end
	end
	if ev.new == "working" then unread_state[ev.pane] = nil end
	if patch_widget_live_state(ev.pane, ev.new, nil, ev.new == "working") then tern.chrome.refresh() end
	queue_snapshot(cx)
end)

tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	local map = read_live_map()
	local bot = map[tostring(ev.pane)]
	if not ic_reserved[ev.pane] and not sync_reserved[ev.pane] then reserved[ev.pane] = nil end
	if pane_state_cache[ev.pane] ~= nil or owner(ev.pane) ~= nil then
		policy.record_pane_state(
			pane_state_cache,
			ev.pane,
			if ev.result == "exited" then "exited" else "idle",
			os.time(),
			true
		)
	end
	local managed = jobs.event(cx, ev.pane, ev.result)
	local entry = dispatch_close[ev.pane]
	if ev.result == "done" and entry then
		entry.finished = true
		close_dispatch_when_ready(ev.pane)
	elseif ev.result ~= "done" then
		cancel_auto_close(ev.pane)
	end
	local focused = cx.session:focused()
	if bot and focused ~= ev.pane then
		if ev.result == "done" then
			unread_state[ev.pane] = "done"
			patch_widget_live_state(ev.pane, "idle", "done", false)
			if not managed then
				local preview = last_message_preview(cx, ev.pane, "点状态栏或侧栏查看")
				pcall(function() cx:toast("info", bot .. " 已完成回复", preview) end)
			end
		elseif ev.result == "failed" or ev.result == "exited" then
			unread_state[ev.pane] = "failed"
			patch_widget_live_state(ev.pane, if ev.result == "exited" then "exited" else "idle", "failed", false)
		end
	end
	sync_live_snapshot(cx)
end)

tern.on("pane_closed", function(ev: any, cx: WindowCx)
	host_tracker:forget_pane(ev.pane)
	jobs.event(cx, ev.pane, "closed")
	prev_focus[ev.pane] = nil
	pane_home[ev.pane], parked_home[ev.pane] = nil, nil
	forget_pane(ev.pane)
	local feishu = tracked_feishu_panes()
	for sid, pane in feishu do
		if pane == ev.pane then
			feishu[sid] = nil
			kv_set(keys.FEISHU_PANES, feishu)
			break
		end
	end
	if activity.has_active() then
		local sessions, hosts = read_sessions_and_hosts(cx)
		activity.refresh_folds(cx.session:tabs(), cx.session:panes(), sessions, hosts, cx:window_key(), host_epochs)
	end
	if state.widget_evict_pane(widget_cache, ev.pane, bots.is_recent_failure) then tern.chrome.refresh() end
	sync_live_snapshot(cx)
end)
tern.on("session_ended", function(ev: SessionEndedEvent, cx: WindowCx)
	local ended_id = ev.session
	activity.clear_session(ended_id, cx:window_key())
	kv_set(state.failure_key(cx:window_key(), ended_id), nil)
	if state.widget_evict_session(widget_cache, ended_id, bots.is_recent_failure) then tern.chrome.refresh() end
	sync_live_snapshot(cx)
end)
team_actions.init({
	owner = owner,
	save = save_owner,
	live = live_entry,
	session = current_session_id,
	cwd = focused_cwd,
	start = start_bot,
	focus = focus_bot_pane,
	sync = sync_live_snapshot,
	entries = collect_live_bots,
	disarm = cancel_auto_close,
	mark = function(pane, session)
		local parked = parked_sessions()
		parked[tostring(pane)] = session
		if not kv_set(PARKED_SESSIONS_KV, parked) and parked_sessions()[tostring(pane)] ~= session then
			error("无法登记停靠会话")
		end
	end,
})

local function send_ack(cx: WindowCx, p: any, ok: boolean)
	if not p.receipt or not p.panel then return end
	pcall(
		function()
			cx.session:event(
				p.panel,
				{ ev = "action", id = "main", act = "team-sent", value = tern.json.encode({ id = p.receipt, ok = ok }) }
			)
		end
	)
end

local function take_link_action(q: string, cx: WindowCx): any
	local key = keys.LAUNCH_PREFIX .. q
	local ok, raw = pcall(tern.kv.get, key)
	if not ok or type(raw) ~= "string" then return end
	if not state.launch_is_recent(q) then
		kv_set(key, nil)
		return
	end

	local ok2, payload = pcall(tern.json.decode, raw)
	if not ok2 or type(payload) ~= "table" then
		kv_set(key, nil)
		return
	end
	if payload.window ~= nil and payload.window ~= cx:window_key() then return end
	if not kv_set(key, nil) then return end
	return payload
end

local function run_link_action(payload: any, cx: WindowCx)
	if payload.receipt and (payload.session ~= current_session_id(cx) or payload.cwd ~= focused_cwd(cx)) then
		send_ack(cx, payload, false)
		cx:toast("error", "项目已变化，未发送")
		return
	end
	if
		payload.op == "task_action"
		or payload.op == "team_batch"
		or payload.op == "team_pane"
		or payload.op == "record_delivery"
		or payload.op == "dispatch_rework"
		or payload.op == "dispatch_review"
	then
		team_actions.run(cx, payload)
	elseif payload.op == "feishu_open" and type(payload.session) == "string" and type(payload.name) == "string" then
		local action = if type(payload.action) == "string" then payload.action else "open"
		local live_pane = if type(payload.live_pane) == "number" then payload.live_pane else nil
		local opened, problem = pcall(function()
			open_feishu(cx, payload.session, payload.name, action, live_pane)
			return true
		end)
		if not opened then cx:toast("error", "飞书智能体", tostring(problem)) end
	elseif
		payload.op == "mixed_team"
		and type(payload.panel) == "number"
		and type(payload.id) == "string"
		and type(payload.bots) == "table"
		and type(payload.prompt) == "string"
	then
		send_mixed_team(cx, payload)
	elseif payload.op == "resume" and type(payload.bot) == "string" and type(payload.sid) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else nil
			local agent = if type(payload.agent) == "string" and payload.agent ~= "" then payload.agent else nil
			start_bot(cx, payload.bot, "", cwd, payload.sid, nil, nil, agent)
		end)
		if not ok3 then cx:toast("error", "恢复会话失败", tostring(err3)) end
	elseif payload.op == "chat" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else nil
			local prompt = if type(payload.prompt) == "string" then payload.prompt else ""
			start_bot(cx, payload.bot, prompt, cwd, nil, nil, nil, nil, nil, new_launch(payload))
			remember_pick(payload)
		end)
		if not ok3 then cx:toast("error", "启动失败", tostring(err3)) end
	elseif payload.op == "quick_ask" and type(payload.bot) == "string" and type(payload.text) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = focused_cwd(cx)
			local target = reusable(cx, payload.bot, cwd)
			if target then
				submit(cx, target.pane, payload.text)
			else
				start_bot(cx, payload.bot, payload.text, cwd)
			end
		end)
		send_ack(cx, payload, ok3)
		if not ok3 then cx:toast("error", "发送失败", tostring(err3)) end
	elseif payload.op == "chat_here" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = focused_cwd(cx)
			if cwd then bots.add_workspace(payload.bot, cwd) end
			start_bot(cx, payload.bot, "", cwd, nil, nil, nil, nil, nil, new_launch(payload))
			remember_pick(payload)
		end)
		if not ok3 then cx:toast("error", "启动失败", tostring(err3)) end
	elseif payload.op == "switch_model" and type(payload.pane) == "number" then
		-- Resume the same conversation on the Bot's other model; the old pane closes only after the new one opens.
		local ok3, err3 = pcall(function()
			local e = live_entry(cx, payload.pane)
			local meta = owner(payload.pane)
			if not e or not meta or e.pinned or (payload.item and not policy.matches(payload.item, e)) then
				error("会话已变化或已固定", 0)
			end
			local config, err = bots.read_json(e.bot)
			if err then error(err, 0) end
			local backup = bots.fallback_model(config)
			if not backup then error("未配置备用模型", 0) end
			local agent = meta.policy and meta.policy.agent or config.agent or "omp"
			local primary_agent = config.agent or "omp"
			local backup_agent = bots.fallback_agent(config)
			local to_backup_agent = backup_agent ~= primary_agent and agent ~= backup_agent
			local target_agent = if to_backup_agent then backup_agent else primary_agent
			local target_model = if backup_agent ~= primary_agent
				then (if to_backup_agent then backup else config.model)
				else (if (meta.launched_model or config.model) == backup then config.model else backup)
			local raw_cfg = bots.read_raw_json(e.bot)
			-- Re-run full policy preflight (both read-only AND independence if active review task!).
			if meta.review_of ~= nil or meta.task_type == "review" then
				local pf = jobs.preflight_task({
					bot = e.bot,
					agent = target_agent,
					model = target_model,
					cwd = e.cwd,
					task_type = "review",
					independent_review = true,
					review_of = meta.review_of,
					version = meta.version,
					require_hard_readonly = meta.read_only_enforcement == "tool_restricted",
				}, { version = meta.version }, config, raw_cfg, meta.profile_id)
				if not pf.allowed then error(table.concat(pf.reasons, "；"), 0) end
			else
				local target_route = bots.resolve_route(
					config,
					raw_cfg,
					{ agent = target_agent, model = target_model },
					false,
					meta.profile_id
				)
				if
					meta.read_only_enforcement == "tool_restricted"
					and target_route.read_only_enforcement ~= "tool_restricted"
				then
					error(
						target_route.enforcement_note
							or "目标备用 Agent 不满足工具只读限制，已拒绝切换",
						0
					)
				end
			end
			if backup_agent ~= primary_agent then
				jobs.mark_manual_switch(payload.pane)
				-- Cross-agent: a new conversation on the other agent, seeded with recent turns; the old pane stays.
				local to_backup = agent ~= backup_agent
				local lines: { string } = {
					"【切换模型继续】原会话（"
						.. (bots.AGENT_LABELS[agent] or agent)
						.. "）中断，以下是最近对话摘录，请接着处理未完成的工作：",
				}
				local ok_t, turns = pcall(function() return cx.agents:transcript(payload.pane, { last = 6 }) end)
				if ok_t and type(turns) == "table" then
					for _, t in turns do
						local text = if type(t.text) == "string" then t.text else ""
						local cut = utf8.offset(text, 1501)
						if cut and cut <= #text then text = string.sub(text, 1, cut - 1) .. "…" end
						if text ~= "" then table.insert(lines, "[" .. tostring(t.role) .. "] " .. text) end
					end
				end
				if #lines == 1 then
					table.insert(lines, "（未能读取原会话记录，请先询问飞哥当前进展）")
				end
				start_bot(
					cx,
					e.bot,
					table.concat(lines, "\n\n"),
					e.cwd,
					nil,
					nil,
					nil,
					nil,
					nil,
					{ use_backup = to_backup }
				)
				cx:toast(
					"info",
					"已切换模型",
					e.bot
						.. " → "
						.. (
							if to_backup
								then backup_agent .. " · " .. backup
								else primary_agent .. " · " .. (config.model or "默认")
						)
				)
				return
			end
			if not e.sid then error("没有可恢复的会话记录", 0) end
			jobs.mark_manual_switch(payload.pane)
			local current = meta.launched_model or config.model
			local target = if current == backup then config.model else backup
			start_bot(cx, e.bot, "", e.cwd, e.sid, nil, nil, agent, nil, { model = target })
			cx.layout:close(payload.pane)
			cx:toast("info", "已切换模型", e.bot .. " → " .. target)
		end)
		if not ok3 then cx:toast("error", "切换模型失败", tostring(err3)) end
	elseif
		payload.op == "squad_ask"
		and type(payload.lead) == "string"
		and type(payload.members) == "table"
		and type(payload.prompt) == "string"
	then
		local ok3, err3 = pcall(function()
			if not bots.is_bot(payload.lead) then error("找不到统筹 Bot：" .. payload.lead) end
			local member_descs: { string } = {}
			for _, m in payload.members do
				if type(m) == "string" and m ~= payload.lead and bots.is_bot(m) then
					local meta = bots.get_meta(m)
					local desc = if meta.about ~= "" then (m .. "（" .. meta.about .. "）") else m
					table.insert(member_descs, desc)
				end
			end
			if #member_descs == 0 then error("小队成员为空") end
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else focused_cwd(cx)
			local lines: { string } = {
				"【小队任务】请作为统筹，仅使用以下指定小队成员协作完成任务，不要自行拉入小队外成员：",
				"- 指定成员：" .. table.concat(member_descs, "；"),
			}
			if cwd and cwd ~= "" then table.insert(lines, "- 当前工作目录：" .. cwd) end
			table.insert(lines, "")
			table.insert(lines, "任务目标：")
			table.insert(lines, payload.prompt)
			local full_prompt = table.concat(lines, "\n")

			local target = reusable(cx, payload.lead, cwd)
			if target then
				submit(cx, target.pane, full_prompt)
				focus_bot_pane(cx, target.pane)
				cx:toast("info", "已派发小队任务给 " .. payload.lead, string.sub(payload.prompt, 1, 60))
			else
				local pane = start_bot(cx, payload.lead, full_prompt, cwd)
				focus_bot_pane(cx, pane)
				cx:toast("info", "已启动 " .. payload.lead .. " 带队执行", string.sub(payload.prompt, 1, 60))
			end
		end)
		send_ack(cx, payload, ok3)
		if not ok3 then cx:toast("error", "小队派发失败", tostring(err3)) end
	elseif payload.op == "broadcast" and type(payload.bots) == "table" and type(payload.prompt) == "string" then
		local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else focused_cwd(cx)
		local valid_bots: { string } = {}
		for _, b in payload.bots do
			if type(b) == "string" and bots.is_bot(b) then table.insert(valid_bots, b) end
		end
		local sent, failed = 0, {}
		local group_anchor: number? = nil
		local use_new_tab = #valid_bots > 2
		for _, b in valid_bots do
			local ok3, err3 = pcall(function()
				local target = reusable(cx, b, cwd)
				if target then
					submit(cx, target.pane, payload.prompt)
					return
				end
				local pane = start_bot(
					cx,
					b,
					payload.prompt,
					cwd,
					nil,
					group_anchor,
					nil,
					nil,
					false,
					{ new_tab = use_new_tab and not group_anchor }
				)
				if use_new_tab and not group_anchor then group_anchor = pane end
			end)
			if ok3 then
				sent += 1
			else
				table.insert(failed, b .. "：" .. tostring(err3))
			end
		end
		send_ack(cx, payload, sent == #payload.bots and sent > 0)
		if sent > 0 then
			cx:toast("info", "已群发给 " .. tostring(sent) .. " 个 Bot", string.sub(payload.prompt, 1, 60))
		end
		if #failed > 0 then
			cx:toast("error", "群发失败 " .. tostring(#failed) .. " 个", table.concat(failed, "\n"))
		end
	elseif payload.op == "diagnose" and type(payload.bot) == "string" then
		local tsid = current_session_id(cx)
		if payload.session ~= nil and payload.session ~= tsid then return end
		local fail = read_last_failure(cx)
		-- The panel only offers this for the watcher; re-check in case settings changed since.
		if fail and payload.bot ~= find_watcher_bot() then
			cx:toast("info", "诊断 Bot 已变更，请重新点击")
		elseif fail then
			if diagnose_failure(cx, payload.bot, fail) then
				kv_set(state.failure_key(cx:window_key(), tsid), nil)
				if update_widget_failure(tsid, nil) then tern.chrome.refresh() end
			end
		else
			cx:toast("info", "最近没有失败的终端命令")
		end
	elseif payload.op == "dismiss_fail" then
		local tsid = if type(payload.session) == "number" then payload.session else current_session_id(cx)
		kv_set(state.failure_key(cx:window_key(), tsid), nil)
		if update_widget_failure(tsid, nil) then tern.chrome.refresh() end
	elseif payload.op == "open_inbox" then
		delegate.open(cx, if type(payload.id) == "string" and payload.id ~= "" then payload.id else nil)
	elseif payload.op == "close_sidebar" and type(payload.pane) == "number" then
		local page = if payload.page == "tasks" or payload.page == "feishu" then payload.page else "team"
		local name = if type(payload.bot) == "string" and bots.is_bot(payload.bot) then payload.bot else nil
		close_sidebar(cx, payload.pane, page, name, payload.fold_only == true)
	elseif payload.op == "focus_pane" and type(payload.pane) == "number" then
		local focused_ok, why = focus_bot_pane(cx, payload.pane)
		if not focused_ok then
			cx:toast("error", "无法切换到 Bot 会话", why or "该 Bot 会话已不在窗口内")
			sync_live_snapshot(cx)
		end
	elseif payload.op == "close_pane" and type(payload.pane) == "number" then
		if find_pane(cx, payload.pane) then cx.layout:close(payload.pane) end
		-- pane_closed removes tracking, rather than forgetting a failed close.
	elseif payload.op == "interrupt_pane" and type(payload.pane) == "number" then
		interrupt_pane(cx, payload.pane)
	elseif payload.op == "stop_pane" and type(payload.pane) == "number" then
		local e = live_entry(cx, payload.pane)
		if not e or e.pinned or (payload.item and not policy.matches(payload.item, e)) then
			cx:toast("error", "会话已变化或已固定，未关闭")
		else
			local stopped = pcall(function() cx.layout:close(payload.pane) end)
			if not stopped then cx:toast("error", "关闭失败，保留分块") end
		end
	elseif payload.op == "open_diff" and type(payload.cwd) == "string" and payload.cwd ~= "" then
		local ok3, err3 = pcall(function()
			cx.git:open(payload.cwd, { how = "beside" }):next(function(_, err, _ncx)
				if err then cx:toast("error", "打开 Git Diff 失败", tostring(err)) end
			end)
		end)
		if not ok3 then cx:toast("error", "打开 Git Diff 失败", tostring(err3)) end
	elseif payload.op == "tidy" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function() run_tidy_up(cx, payload.bot) end)
		if not ok3 then cx:toast("error", "整理记忆失败", tostring(err3)) end
	elseif payload.op == "sync_schedule" then
		ensure_auto_tidy_schedule()
	elseif payload.op == "sync_live" then
		sync_live_snapshot(cx)
	elseif payload.op == "bind_here" and type(payload.bot) == "string" then
		local cwd = focused_cwd(cx)
		if cwd then
			local bound, err = pcall(bots.add_workspace, payload.bot, cwd)
			if bound and err then
				cx:toast("success", "已绑定工作区", payload.bot .. " → " .. folder_tail(cwd))
			else
				cx:toast("error", "绑定失败", tostring(err))
			end
		else
			cx:toast("error", "未检测到当前目录")
		end
	elseif payload.op == "open" and type(payload.path) == "string" then
		cx:open(payload.path, "beside")
	elseif payload.op == "matter" and type(payload.sub) == "string" then
		local allowed_sub: { [string]: boolean } = {
			create = true,
			link = true,
			unlink = true,
			archive = true,
			restore = true,
			criterion = true,
			dep = true,
		}
		if not allowed_sub[payload.sub] then
			cx:toast("error", "事项操作无效", tostring(payload.sub))
		else
			local sub = payload.sub
			local body_json = tern.json.encode(if type(payload.body) == "table" then payload.body else {})
			local ok_run, run_err = pcall(function()
				tern.process
					.run(
						{ "python3", "-I", tern.plugin.dir .. "/lib/matter_store.py", "json", sub },
						{ stdin = body_json, timeout_ms = 12000 }
					)
					:next(function(res, _, ncx)
						local decoded, value = pcall(tern.json.decode, if res then res.stdout else "")
						if not decoded or type(value) ~= "table" or not res or res.status ~= 0 or value.error then
							local msg = if decoded
									and type(value) == "table"
									and value.error
								then tostring(value.error)
								else tostring(if res then res.stderr else "事项写入失败")
							ncx:toast("error", "事项操作失败", msg)
						else
							local title = if type(value.matter) == "table"
									and type(value.matter.title) == "string"
								then value.matter.title
								else sub
							ncx:toast("success", "事项已更新", title)
						end
					end)
			end)
			if not ok_run then cx:toast("error", "事项操作失败", tostring(run_err)) end
		end
	elseif payload.op == "handoff" then
		local ok3, err3 = pcall(function()
			local pane_id = payload.target_pane
			local job_id = payload.job_id
			local index = tonumber(payload.index)
			local raw_text = payload.text
			if type(pane_id) ~= "number" then error("缺少目标分块编号", 0) end
			if type(job_id) ~= "string" or not string.match(job_id, "^[A-Za-z0-9_%-]+$") then
				error("任务编号无效", 0)
			end
			if not index or index < 1 or math.floor(index) ~= index then error("任务序号无效", 0) end
			if type(raw_text) ~= "string" or not string.find(raw_text, "%S") then error("交接内容为空", 0) end
			local src_proj = handoff.normalize_project_path(payload.project)
			if not src_proj then error("交接包缺少有效的源项目路径", 0) end
			local e = live_entry(cx, pane_id)
			if not e then error("找不到目标会话分块 #" .. tostring(pane_id), 0) end
			local target: handoff.TargetCandidate = {
				pane = e.pane,
				bot = e.bot,
				cwd = e.cwd,
				state = e.state,
				busy = e.busy == true,
				parked = e.parked == true,
				dispatch = e.dispatch == true,
				tab = e.tab,
				model = e.model or e.launched_model,
				agent = e.agent,
			}
			local t_check = handoff.check_target({ project = src_proj } :: any, target)
			if not t_check.ok then error(t_check.reason or "目标会话不可接收交接", 0) end
			local snap: any = if type(payload.snapshot) == "table" then payload.snapshot else nil
			if snap then
				local job_path = bots.ROOT .. "/.jobs/" .. job_id .. ".json"
				local latest_task: any = nil
				if tern.fs.exists(job_path) then
					local ok_j, decoded = pcall(
						function() return tern.json.decode(tern.fs.read(job_path, 16777216)) end
					)
					if ok_j and type(decoded) == "table" and type(decoded.tasks) == "table" then
						local rt = decoded.tasks[index]
						if type(rt) == "table" then
							latest_task = table.clone(rt)
							latest_task.job_id = job_id
							latest_task.index = index
							if type(rt.output_file) == "string" and rt.output_file ~= "" then
								latest_task.artifact_exists = tern.fs.exists(rt.output_file)
							end
						end
					end
				end
				-- Re-run freshness check against current disk job record before sending; never auto-rewrite content.
				local fresh = handoff.recheck_freshness(
					{ project = src_proj, snapshot = snap } :: any,
					latest_task,
					nil,
					{ disk_only = true }
				)
				if fresh.needs_recheck then
					local confirmed = payload.recheck_confirmed == true
						and type(payload.expected_freshness_fp) == "string"
						and payload.expected_freshness_fp == fresh.fingerprint
					if not confirmed then
						error(
							"任务状态已变化或缺少证据，请返回重新核对后再发送："
								.. table.concat(fresh.reasons, "；"),
							0
						)
					end
				end
			end
			local now_ms = tern.now()
			local hop_ok, thread_id, hop, hop_err =
				ic_store.check_hop(nil, "面板", target.bot, nil, target.pane, now_ms)
			if not hop_ok or not thread_id or not hop then
				error(hop_err or "对讲护栏拦截，未发送交接包", 0)
			end
			local formatted =
				intercom.format_message("面板", nil, thread_id, hop, intercom.MAX_HOPS, raw_text, false, false)
			local ask_ok, ask_err = pcall(function() cx.agents:ask(target.pane, formatted) end)
			if not ask_ok then error(tostring(ask_err), 0) end
			local tsid = current_session_id(cx)
			local pmap = read_parent_map()
			local parent_pane = pmap[tostring(target.pane)]
			local log_entry = handoff.build_log_entry(
				{
					job_id = job_id,
					index = index,
					project = src_proj,
					snapshot = snap or { version = if type(payload.version) == "string" then payload.version else nil },
					fields = {},
				} :: any,
				{
					thread_id = thread_id,
					hop = hop,
					max_hops = intercom.MAX_HOPS,
					from_label = "面板",
					from_pane = nil,
					to_bot = target.bot,
					to_pane = target.pane,
					parent_pane = parent_pane,
					session = tsid,
					tab = target.tab,
					recheck_confirmed = payload.recheck_confirmed == true,
				}
			)
			if type(payload.fields_count) == "number" then log_entry.fields_count = payload.fields_count end
			append_intercom_log(log_entry)
			ic_store.record({
				req_id = ic_store.next_req_id(),
				session = tsid,
				tab = target.tab,
				from_bot = nil,
				from_pane = nil,
				to_bot = target.bot,
				to_pane = target.pane,
				thread_id = thread_id,
				hop = hop,
				text = tostring(log_entry.text),
				now_ms = now_ms,
				ttl_ms = intercom.ACTIVITY_TTL_MS,
			})
			sync_live_snapshot(cx)
			schedule_intercom_prune(cx)
			cx:toast(
				"success",
				"已发送交接包",
				target.bot .. " #" .. tostring(target.pane) .. "（正文未写入流水）"
			)
		end)
		if not ok3 then cx:toast("error", "交接包未发送", tostring(err3)) end
	end
end

tern.route.link(function(link: LinkRequest, cx: WindowCx)
	local q = string.match(link.url, "^tern%-bots://action%?n=([^&]+)$")
	if not q then return nil end
	local window = cx:window_key()
	-- Claim the URL before any KV access, launch preparation, or daemon calls.
	tern.timer(0, function(fresh_cx)
		if not fresh_cx or fresh_cx:window_key() ~= window then return end
		local payload = take_link_action(q, fresh_cx)
		if not payload then return end
		local name = payload.bot
		local op = payload.op
		if op == "switch_model" and type(payload.pane) == "number" then
			local meta = owner(payload.pane)
			name = meta and meta.bot
		end
		if
			type(name) ~= "string"
			or not (op == "chat" or op == "chat_here" or op == "resume" or op == "quick_ask" or op == "switch_model")
		then
			run_link_action(payload, fresh_cx)
			return
		end
		local session = current_session_id(fresh_cx)
		local cwd = focused_cwd(fresh_cx)
		local deadline = 0
		-- Only the parser may yield. Tern invalidates WindowCx after each callback.
		local thread = coroutine.create(function()
			bots.prepare_launch_memory(name, function()
				if os.clock() >= deadline then coroutine.yield() end
			end)
		end)
		local function advance(now_cx: WindowCx?)
			if not now_cx or now_cx:window_key() ~= window then return end
			if current_session_id(now_cx) ~= session or focused_cwd(now_cx) ~= cwd then
				send_ack(now_cx, payload, false)
				now_cx:toast("error", "项目已变化，未启动 Bot")
				return
			end
			-- Leave headroom for launch, pane layout and snapshot work after selection.
			deadline = os.clock() + 0.008
			local ok, err = coroutine.resume(thread)
			if not ok then
				send_ack(now_cx, payload, false)
				now_cx:toast("error", "Bot 记忆准备失败", tostring(err))
			elseif coroutine.status(thread) ~= "dead" then
				tern.timer(1, advance)
			else
				run_link_action(payload, now_cx)
			end
		end
		advance(fresh_cx)
	end)
	return { handled = true }
end)

tern.carly.export("list_bots", {
	sig = "() -> {{name: string, about: string, live: {{pane: number, cwd: string, state: string}}}}",
	doc = "The persona bots under ~/bots with their SOUL.md first line and any currently running panes.",
}, function(cx: any)
	local out: { any } = {}
	local snap = if cx then collect_live_bots(cx) else {}
	local live_by_bot: { [string]: { any } } = {}
	if type(snap) == "table" then
		for _, e in snap do
			if type(e.bot) == "string" then
				live_by_bot[e.bot] = live_by_bot[e.bot] or {}
				table.insert(live_by_bot[e.bot], { pane = e.pane, cwd = e.cwd, state = e.state })
			end
		end
	end
	for _, n in bots.list_names() do
		table.insert(out, {
			name = n,
			about = bots.first_line(n),
			live = tern.json.array(live_by_bot[n] or {}),
		})
	end
	return tern.json.array(out)
end)

tern.carly.export("ask_bot", {
	sig = "(bot: string, prompt: string, cwd?: string) -> string",
	doc = "Runs one task as persona bot `bot` (reuses an idle live pane if present, otherwise opens a new tab in `cwd` or ~/bots/<bot>) and returns its last reply.",
}, function(bot: string, prompt: string, cwd: string?, cx: WindowCx, call: ExportCall)
	local target = reusable(cx, bot, cwd)
	local target_pane = target and target.pane
	local function reply(_pane: number, text: string?, err: string?)
		if err then
			call:fail(err)
		else
			call:reply(text or "")
		end
	end
	if target_pane then
		local ok, err = pcall(function()
			submit(cx, target_pane, prompt)
			await_reply(
				cx,
				target_pane,
				nil,
				115000,
				nil,
				function(text, err2) reply(target_pane :: number, text, err2) end
			)
		end)
		if not ok then reply(target_pane, nil, tostring(err)) end
	else
		start_and_await(cx, bot, prompt, cwd, 115000, reply)
	end
	return call:wait(120000)
end)

tern.carly.export("broadcast_bots", {
	sig = "(bots: {string}, prompt: string, cwd?: string) -> {{bot: string, pane: number, reply: string?, error: string?}}",
	doc = "Sends `prompt` to multiple persona bots in parallel and returns each bot's reply.",
}, function(bot_names: { string }, prompt: string, cwd: string?, cx: WindowCx, call: ExportCall)
	local list: { string } = {}
	if type(bot_names) == "table" then
		for _, b in bot_names do
			if type(b) == "string" and bots.is_bot(b) then table.insert(list, b) end
		end
	end
	if #list == 0 then
		call:reply(tern.json.array({}))
		return
	end
	local results: { any } = {}
	local remaining = #list
	local function record(i: number, b: string, pane: number?, text: string?, err: string?)
		results[i] = {
			bot = b,
			pane = pane,
			reply = if err then nil else (text or ""),
			error = if err then tostring(err) else nil,
		}
		remaining -= 1
		if remaining == 0 then call:reply(tern.json.array(results)) end
	end
	for i, b in list do
		local ok, err = pcall(function()
			local e = reusable(cx, b, cwd)
			local live = e and e.pane
			if live then
				submit(cx, live, prompt)
				await_reply(cx, live, nil, 115000, nil, function(text, err2) record(i, b, live, text, err2) end)
			else
				start_and_await(
					cx,
					b,
					prompt,
					cwd,
					115000,
					function(pane, text, err2) record(i, b, pane, text, err2) end
				)
			end
		end)
		if not ok then record(i, b, nil, nil, tostring(err)) end
	end
	return call:wait(120000)
end)

tern.carly.export("tidy_auto_bots", {
	sig = "() -> {string}",
	doc = "Runs memory tidy-up for every bot with autoTidy enabled.",
}, function(cx: WindowCx)
	local triggered: { string } = {}
	for _, m in bots.list() do
		if m.auto_tidy and pcall(run_tidy_up, cx, m.name) then table.insert(triggered, m.name) end
	end
	return tern.json.array(triggered)
end)

tern.carly.context(function()
	local names = bots.list_names()
	if #names == 0 then return nil end
	return 'Persona bots you can delegate to with plugins["tern-bots"].ask_bot(name, prompt, cwd?), broadcast_bots(bots, prompt, cwd?), or list_bots(): '
		.. table.concat(names, ", ")
end)
