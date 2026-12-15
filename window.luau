--!strict
-- Persona bots beside Carly: left sidebar toggle, live bot tracking, chrome tab titles & widget,
-- workspace launch, quick ask, memory tidy-up, and Carly delegation.

local bots = require("./lib/bots")
local state = require("./lib/window-state")
local session_state = require("./lib/session_state")
local delegate = require("./blocks/delegate-window")
local keys = session_state.keys
local folder_tail = session_state.folder_tail

local KIND = "tern-bots.panel"
local SIDEBAR_RATIO = 0.24
local prev_focus: { [number]: number } = {}
local last_written: { [string]: any } = {}
local pane_state_cache: { [number]: { state: string, ts: number } } = {}
local git_cache: { [string]: { at: number, pending: boolean?, data: { branch: string, files: number, adds: number, dels: number }? } } =
	{}
local GIT_CACHE_TTL = 8
local pending_git_sync: ((WindowCx) -> ())? = nil
local update_async_job_task: ((cx: WindowCx?, pane: number, new_state: string, reply_override: string?, err_override: string?) -> ())? =
	nil
local JOBS_DIR = bots.ROOT .. "/.jobs"
local ASYNC_JOBS_KV = "async_pane_jobs"
local function read_async_pane_jobs(): {
	[string]: { job_id: string, bot: string, output_file: string, reply_file: string?, agent: string },
}
	local ok, raw = pcall(tern.kv.get, ASYNC_JOBS_KV)
	return if ok and type(raw) == "table" then raw else {}
end
local function write_async_pane_jobs(map: { [string]: any }) pcall(tern.kv.set, ASYNC_JOBS_KV, map) end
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
			local cur_cx = active_cx or cx
			if err or not repo or type(repo.root) ~= "string" then
				git_cache[cwd] = { at = os.time(), pending = false, data = nil }
				return
			end
			local branch = repo.branch or "HEAD"
			cur_cx.git:status(repo):next(function(st, err2, st_cx)
				if err2 or not st then
					git_cache[cwd] = {
						at = os.time(),
						pending = false,
						data = { branch = branch, files = 0, adds = 0, dels = 0 },
					}
				else
					git_cache[cwd] = { at = os.time(), pending = false, data = summarize_git_status(branch, st) }
				end
				local qcx = st_cx or cur_cx
				if qcx and pending_git_sync then pending_git_sync(qcx) end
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
	pane_state_cache[pane] = nil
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
local function find_pane(cx: WindowCx, id: number?): PaneInfo?
	if id == nil then return nil end
	for _, p in cx.session:panes() do
		if p.pane == id then return p end
	end
	return nil
end

local function focused_cwd(cx: WindowCx): string?
	local f = cx.session:focused()
	if not f then return nil end
	local p = find_pane(cx, f)
	if p and type(p.cwd) == "string" and p.cwd ~= "" and p.block ~= KIND then return p.cwd end
	-- If sidebar is currently focused, check the previous focused pane or active tab's other panes
	local pf = prev_focus[f]
	if pf then
		local pp = find_pane(cx, pf)
		if pp and type(pp.cwd) == "string" and pp.cwd ~= "" then return pp.cwd end
	end
	local tab = if p then p.tab else nil
	if tab then
		for _, op in cx.session:panes() do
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
	for _, p in (panes or cx.session:panes()) do
		local psid = if p.tab then tab_session[p.tab] else parked[tostring(p.pane)]
		if (p.tab or p.parked) and (tsid == nil or psid == nil or psid == tsid) then
			session_panes[p.pane] = true
			if p.tab then pane_tab[p.pane] = p.tab end
		end
	end
	local out: { LiveBotEntry } = {}
	local sids = read_live_sids()
	local jobs_map = read_async_pane_jobs()
	for _, a in agents do
		local k = tostring(a.pane)
		if session_panes[a.pane] then
			local bot_name = map[k]
			if not bot_name then
				-- Infer manual launches without enumerating every bot directory.
				bot_name = string.match(a.cwd, "^(.+)/[^/]+$") == bots.ROOT and folder_tail(a.cwd) or nil
			end
			if bot_name and bots.is_bot(bot_name) then
				local st_rec = pane_state_cache[a.pane]
				local now_ts = os.time()
				if not st_rec or st_rec.state ~= a.state then
					st_rec = { state = a.state, ts = now_ts }
					pane_state_cache[a.pane] = st_rec
				end
				local track = jobs_map[k]
				if track and update_async_job_task then
					local pi_done = track.agent == "pi" and track.reply_file and tern.fs.exists(track.reply_file)
					if a.state == "idle" or a.state == "waiting_input" or a.state == "exited" then
						update_async_job_task(cx, a.pane, a.state, a.last_message, nil)
					elseif tern.fs.exists(track.output_file) or pi_done then
						update_async_job_task(cx, a.pane, "idle", a.last_message, nil)
					end
				end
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
					git = read_git_info(cx, a.cwd),
					last_message = preview,
					sid = sids[k],
				})
			end
		end
	end

	table.sort(out, function(a, b) return a.pane < b.pane end)
	return out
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
		local owner = parked[tostring(p.pane)]
		local bucket = if tid
			then by_tab[tid]
			elseif p.parked and (not owner or not tsid or owner == tsid) then parked_panes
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

local function sync_live_snapshot(cx: WindowCx, verify: boolean?)
	if snapshot_timer then
		snapshot_timer:cancel()
		snapshot_timer = nil
	end
	local window, tsid = cx:window_key(), current_session_id(cx)
	window_key = window
	local panes, tabs, agents = cx.session:panes(), cx.session:tabs(), cx.agents:list()
	local focused = cx.session:focused()
	local feishu = feishu_panes(panes, agents, tracked_feishu_panes())
	local feishu_by_pane: { [number]: boolean } = {}
	for _, info in feishu do
		feishu_by_pane[info.pane] = true
	end
	local snapshot = {
		session = tsid,
		panels = panel_sessions(panes, tabs),
		live = tern.json.array(collect_live_bots(cx, tsid, panes, tabs, agents)),
		nav = tern.json.array(collect_window_nav(tsid, panes, tabs, agents, focused, feishu_by_pane)),
		feishu = feishu,
		focused_pane = focused,
		focused_cwd = focused_cwd(cx),
	}
	local key = state.key(window)
	local previous = last_written[key]
	local changed_feishu = not state.equal(if previous then previous.feishu else nil, feishu)
	if kv_set(key, snapshot, true, verify) then
		tern.chrome.refresh()
		if changed_feishu then
			for _, pane in panes do
				if pane.block == KIND then
					-- On restart the layout can contain a restored panel before its
					-- process is ready. Its poller will read the published snapshot.
					pcall(
						function()
							cx.session:event(
								pane.pane,
								{ ev = "action", id = "main", act = "feishu-panes-changed", value = window }
							)
						end
					)
				end
			end
		end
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
	background: boolean?
): (number, string)
	if not bots.is_bot(name) then error("no bot named " .. name) end
	local tsid = current_session_id(cx)
	local target_cwd = if type(cwd_override) == "string" and cwd_override ~= "" then cwd_override else bots.dir(name)
	local cmd, sid, agent = bots.build_command(name, session_id, prompt, reply_file, tsid, resume_agent, target_cwd)
	local pane: number? = nil
	local anchor = split_anchor or anchor_pane(cx)
	local reveal = if background then { focus = false } else nil
	if anchor then
		local target, direction = bot_split(cx, anchor)
		if target and direction then
			pane = cx.layout:split(target, direction, { cwd = target_cwd, command = cmd }, reveal)
		end
	end
	if pane == nil then
		spawning_background_tab = background == true
		local ok, result = pcall(function() return cx.layout:new_tab({ cwd = target_cwd, command = cmd }, reveal) end)
		spawning_background_tab = false
		if not ok then error(result) end
		pane = result
		local tab = if background and pane then cx.session:tab_of(pane) else nil
		if tab then background_tabs[tab] = true end
	end
	if pane == nil then pane = cx.layout:new_tab({ cwd = target_cwd, command = cmd }) end
	if pane == nil then error("无法打开新会话") end
	register_live_pane(pane, name)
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
	return pane, agent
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
local function safe_write_json(path: string, value: any): boolean
	local ok_enc, encoded = pcall(tern.json.encode, value)
	if not ok_enc or type(encoded) ~= "string" then return false end
	local tmp = path .. ".tmp"
	local ok_w = pcall(tern.fs.write, tmp, encoded)
	if not ok_w then return false end
	-- Atomic write via overwrite if rename isn't exposed; tern.fs only exposes write.
	local ok_f = pcall(tern.fs.write, path, encoded)
	pcall(tern.fs.remove, tmp)
	return ok_f
end

local function job_file_path(job_id: string): string return JOBS_DIR .. "/" .. job_id .. ".json" end

local function read_job_record(job_id: string): { [string]: any }?
	local p = job_file_path(job_id)
	if not tern.fs.exists(p) then return nil end
	local ok, raw = pcall(tern.fs.read, p, 2097152)
	if not ok or type(raw) ~= "string" then return nil end
	local ok2, dec = pcall(tern.json.decode, raw)
	if not ok2 or type(dec) ~= "table" then return nil end
	return dec
end

local function apply_task_update(
	cx: WindowCx?,
	t: { [string]: any },
	track: {
		job_id: string,
		bot: string,
		output_file: string,
		reply_file: string?,
		agent: string,
	},
	new_state: string,
	reply_override: string?,
	err_override: string?
): boolean
	local pane = t.pane
	local reply_text = reply_override
	local err_text = err_override
	if
		not reply_text
		and not err_text
		and track.agent == "pi"
		and track.reply_file
		and tern.fs.exists(track.reply_file)
	then
		local ok, raw = pcall(tern.fs.read, track.reply_file, 1048576)
		if ok and type(raw) == "string" then
			local ok2, dec = pcall(tern.json.decode, raw)
			if ok2 and type(dec) == "table" then
				if type(dec.reply) == "string" and dec.reply ~= "" then reply_text = dec.reply end
				if type(dec.error) == "string" and dec.error ~= "" then err_text = dec.error end
			end
		end
	end
	if not reply_text and cx and type(pane) == "number" then
		local ok, msgs = pcall(function() return cx.agents:transcript(pane, { last = 1 }) end)
		if ok and type(msgs) == "table" and #msgs > 0 then
			local txt = msgs[#msgs].text
			if type(txt) == "string" and txt ~= "" then reply_text = txt end
		end
	end

	local artifact_exists = tern.fs.exists(track.output_file)
	local terminal_state = (new_state == "exited" or new_state == "closed")
		or (
			(new_state == "idle" or new_state == "waiting_input")
			and (reply_text ~= nil or err_text ~= nil or artifact_exists)
		)
	if (new_state == "idle" or new_state == "waiting_input") and not terminal_state then return false end

	t.state = new_state
	t.updated_at = os.time()
	t.artifact_exists = artifact_exists
	if reply_text then t.reply = reply_text end
	if err_text then t.error = err_text end
	if terminal_state then t.done = true end
	return terminal_state
end

update_async_job_task = function(
	cx: WindowCx?,
	pane: number,
	new_state: string,
	reply_override: string?,
	err_override: string?
)
	local jobs_map = read_async_pane_jobs()
	local track = jobs_map[tostring(pane)]
	if not track then return end
	local job = read_job_record(track.job_id)
	if not job or type(job.tasks) ~= "table" then
		jobs_map[tostring(pane)] = nil
		write_async_pane_jobs(jobs_map)
		return
	end

	local finished_now = false
	local all_done = true
	for _, t in job.tasks do
		if type(t) == "table" then
			if t.pane == pane then
				finished_now = apply_task_update(cx, t, track, new_state, reply_override, err_override)
			end
			if not t.done then all_done = false end
		end
	end
	if not finished_now then return end

	-- Also sweep sibling tasks of the same job whose artifacts or reply files are already ready.
	all_done = true
	for _, t in job.tasks do
		if type(t) == "table" then
			if not t.done and type(t.pane) == "number" then
				local sib_track = jobs_map[tostring(t.pane)]
				if sib_track then
					local pi_ok = sib_track.agent == "pi"
						and sib_track.reply_file
						and tern.fs.exists(sib_track.reply_file)
					if tern.fs.exists(sib_track.output_file) or pi_ok then
						if apply_task_update(cx, t, sib_track, "idle", nil, nil) then
							jobs_map[tostring(t.pane)] = nil
						end
					end
				end
			end
			if not t.done then all_done = false end
		end
	end

	job.updated_at = os.time()
	job.done = all_done
	safe_write_json(job_file_path(track.job_id), job)
	if all_done then pcall(tern.fs.write, JOBS_DIR .. "/" .. track.job_id .. ".done", tostring(os.time())) end
	jobs_map[tostring(pane)] = nil
	write_async_pane_jobs(jobs_map)
end

-- Local CLI bridge. Only claim explicit opens of private dispatch request files.
tern.route.open(function(req, cx)
	local path = req.path
	local prefix = bots.ROOT .. "/.dispatch-"
	if req.origin ~= "cli" or string.sub(path, 1, #prefix) ~= prefix then return nil end
	local token = string.match(string.sub(path, #prefix + 1), "^([A-Za-z0-9]+)/request%.json$")
	if not token then return nil end
	local result_path = prefix .. token .. "/result.json"
	local claim_path = prefix .. token .. "/claimed"
	-- The claim file lives in the request dir, so every window VM and a reloaded plugin see it,
	-- and botctl's cleanup removes it with the request. A reopen never starts the batch twice,
	-- even when writing the result failed.
	if tern.fs.exists(claim_path) or tern.fs.exists(result_path) or not tern.fs.exists(path) then
		return { handled = true }
	end
	if not pcall(tern.fs.write, claim_path, cx:window_key()) then return { handled = true } end
	local function respond(value)
		-- The CLI may have given up and removed its directory meanwhile.
		if tern.fs.exists(path) then pcall(tern.fs.write, result_path, tern.json.encode(value)) end
	end
	local ok, problem = pcall(function()
		local request = tern.json.decode(tern.fs.read(path, 1048576))
		if type(request) ~= "table" then error("请求必须是 JSON 对象", 0) end
		if request.op == "list" then
			local entries = {}
			for _, name in bots.list_names() do
				local meta = bots.get_meta(name)
				table.insert(entries, {
					bot = name,
					about = meta.about,
					agent = meta.agent,
					model = meta.model,
					read_only = meta.read_only,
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
		for _, task in tasks do
			if type(task) ~= "table" or type(task.bot) ~= "string" or not bots.is_bot(task.bot) then
				error("任务须指定已存在的 Bot：" .. tostring(type(task) == "table" and task.bot or task), 0)
			end
			if type(task.prompt) ~= "string" or not string.find(task.prompt, "%S") then
				error("任务 prompt 不能为空：" .. task.bot, 0)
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
		local is_async = request.async == true
		local job_id = if type(request.job_id) == "string" and string.match(request.job_id, "^[A-Za-z0-9_-]+$")
			then request.job_id
			else token
		local function launch_all(lcx: WindowCx)
			if is_async then pcall(tern.fs.mkdir, JOBS_DIR) end
			local results = {}
			local remaining = #tasks
			local origin_anchor = anchor
			local batch_tracks: { [string]: any } = {}
			local function finish(index, result)
				results[index] = result
				remaining -= 1
				if remaining == 0 and not is_async then respond({ results = results }) end
			end
			for index, task in tasks do
				-- The CLI gave up (request removed) mid-batch: start no further bots.
				if not tern.fs.exists(path) then return end
				local task_read_only = bots.read_json(task.bot).readOnly == true
				local output_file = if is_async
					then (JOBS_DIR .. "/" .. job_id .. "-" .. tostring(index) .. "-" .. task.bot .. ".md")
					else nil
				local effective_prompt = task.prompt
				if output_file then
					if task_read_only then
						effective_prompt = effective_prompt
							.. "\n\n---\n【异步产物约定】你当前为只读模式，无需落盘文件，请直接在最终回复中给出完整结论与明细。"
					else
						effective_prompt = effective_prompt
							.. "\n\n---\n【异步产物约定】请将最终完整结论与交付内容写入 `"
							.. output_file
							.. "`（使用 write 工具落盘），并在最后回复中简明给出结论摘要与文件路径。"
					end
				end
				local result: { [string]: any } = { bot = task.bot }
				if output_file then result.output_file = output_file end
				local launched, failure = pcall(function()
					local reply_file = if is_async
						then (JOBS_DIR .. "/" .. job_id .. "-pi-" .. tostring(index) .. ".json")
						else (prefix .. token .. "/pi-" .. tostring(index) .. ".json")
					local pane, agent =
						start_bot(lcx, task.bot, effective_prompt, task.cwd, nil, anchor, reply_file, nil, true)
					if origin_anchor ~= nil then register_parent_pane(pane, origin_anchor) end
					pcall(function() lcx.layout:park(pane) end)
					result.pane = pane
					if is_async then
						result.state = "working"
						result.done = false
						batch_tracks[tostring(pane)] = {
							job_id = job_id,
							bot = task.bot,
							output_file = output_file :: string,
							reply_file = if agent == "pi" then reply_file else nil,
							agent = agent,
						}
						finish(index, result)
					else
						sync_live_snapshot(lcx)
						await_reply(
							lcx,
							pane,
							if agent == "pi" then reply_file else nil,
							timeout_ms,
							function() return tern.fs.exists(path) end,
							function(reply, err)
								result.reply = reply
								result.error = err
								finish(index, result)
							end
						)
					end
				end)
				if not launched then
					result.error = tostring(failure)
					if is_async then result.done = true end
					finish(index, result)
				end
			end
			if is_async then
				local all_done = true
				for _, r in results do
					if not r.done then
						all_done = false
						break
					end
				end
				local job_rec = {
					job_id = job_id,
					created_at = os.time(),
					updated_at = os.time(),
					done = all_done,
					tasks = results,
				}
				safe_write_json(job_file_path(job_id), job_rec)
				local jobs_map = read_async_pane_jobs()
				for pk, tv in batch_tracks do
					jobs_map[pk] = tv
				end
				write_async_pane_jobs(jobs_map)
				sync_live_snapshot(lcx)
				if all_done then pcall(tern.fs.write, JOBS_DIR .. "/" .. job_id .. ".done", tostring(os.time())) end
				respond({ job_id = job_id, async = true, results = results })
			end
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
		local dispatcher_json = if dispatcher then bots.read_json(dispatcher) else nil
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
				local self_json = if self_name then bots.read_json(self_name) else nil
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
				launch_all(now_cx :: WindowCx)
			end)
			if not launched_ok then respond({ error = tostring(launch_problem) }) end
		end)
	end)
	if not ok then respond({ error = tostring(problem) }) end
	return { handled = true }
end)

local function focus_bot_pane(cx: WindowCx, pane: number): boolean
	for _, p in cx.session:panes() do
		if p.pane == pane then
			cx.layout:focus(pane)
			return true
		end
	end
	return false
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
			local owner = current_session_id(cx)
			local ok, problem = cx.layout:park(current.pane)
			if not ok then error(problem or "无法停靠分块") end
			if owner then
				local parked = parked_sessions()
				parked[tostring(current.pane)] = owner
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
	local live = collect_live_bots(cx)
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
			for _, entry in live do
				if entry.bot == name and (entry.state == "idle" or entry.state == "waiting_input") then
					cx.agents:ask(entry.pane, payload.prompt)
					await_reply(cx, entry.pane, nil, 120000, nil, received)
					return true
				end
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

-- Closes the sidebar pane once the panel has cleared its drafts, restoring the prior focus.
local function close_sidebar(cx: WindowCx, pane: number)
	local info = find_pane(cx, pane)
	if not info or info.block ~= KIND then return end
	cx.layout:close(pane)
	local pf = prev_focus[pane]
	if pf ~= nil and find_pane(cx, pf) then cx.layout:focus(pf) end
end

local function open_sidebar(cx: WindowCx, anchor: number, automatic: boolean): number?
	local pane = cx:new_block(KIND, { cx:window_key() }, "split", {
		target = anchor,
		dir = "left",
		ratio = SIDEBAR_RATIO,
		focus = not automatic,
	})
	if pane == nil then return nil end
	prev_focus[pane] = anchor
	queue_snapshot(cx)
	return pane
end

local function toggle_sidebar(cx: WindowCx)
	local f = cx.session:focused()
	local fi = find_pane(cx, f)
	local tab = if fi then fi.tab else nil
	if tab == nil or f == nil then return end

	local existing: number? = nil
	for _, p in cx.session:panes() do
		if p.block == KIND and p.tab == tab then
			existing = p.pane
			break
		end
	end

	if existing ~= nil then
		if f == existing then
			-- The panel confirms unsaved drafts, then posts op "close_sidebar" back to close_sidebar().
			cx.session:event(
				existing,
				{ ev = "action", id = "main", act = "request-close-sidebar", value = cx:window_key() }
			)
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

-- Chrome: footer widget showing live bot status & quick jump card
tern.chrome.widget("bots", {
	name = "Bots",
	description = "Live persona bots status & jump card",
	icon = "sparkle",
	styles = { "text" },
	render = function(pane)
		local snapshot = if window_key then state.read(window_key) else nil
		local tsid = if type(pane) == "table" and type(pane.session) == "number"
			then pane.session
			else snapshot and snapshot.session
		local list: { LiveBotEntry } = if snapshot and snapshot.session == tsid then snapshot.live else {}
		local ok_f, raw_f = pcall(tern.kv.get, state.failure_key(window_key or "", tsid))
		local fail: { [string]: any }? = if ok_f and bots.is_recent_failure(raw_f) then raw_f else nil
		local watcher = if fail then find_watcher_bot() else nil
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

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "bots" then return nil end
	if ev.row == "feishu-inbox" and ev.act == "open-feishu-inbox" then
		delegate.open(cx)
		return true
	end
	local shown = string.match(ev.act, "^diagnose=(%x+)$")
	if ev.row == "diagnose-last" and shown then
		local tsid = current_session_id(cx)
		local fail = read_last_failure(current_session_id(cx))
		local target = find_watcher_bot()
		if fail and (target == nil or name_tag(target) ~= shown) then
			cx:toast("info", "诊断 Bot 已变更，请重新点击")
			tern.chrome.refresh()
			return true
		end
		if fail and target then
			if diagnose_failure(cx, target, fail) then
				kv_set(state.failure_key(cx:window_key(), tsid), nil)
				tern.chrome.refresh()
			end
			return true
		end
		return false
	end
	local pane_str = string.match(ev.row, "^pane:(%d+)$")
	if not pane_str then return nil end
	local pane = tonumber(pane_str)
	if ev.act == "jump" then
		if pane and focus_bot_pane(cx, pane) then return true end
		cx:toast("error", "Bot 会话已关闭")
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
tern.timer(0, function(cx)
	if not cx then return end
	for _, tab in cx.session:tabs() do
		known_tabs[tab.id] = true
	end
	tabs_seeded = true
	-- window_start is not sent again on a plugin reload.
	if not window_key then sync_live_snapshot(cx, true) end
end)

local function init_tab_sidebar(cx: WindowCx, tab: number, preferred: number?)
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
			if ok and failure ~= nil and not bots.is_recent_failure(failure) then kv_set(key, nil) end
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
	sync_live_snapshot(cx, true)
	tern.timer(0, function(now_cx)
		if now_cx then cleanup_dead_panes(now_cx) end
		cleanup_expired_state()
		bots.cleanup_launch_files()
	end)
	ensure_auto_tidy_schedule()
end)

-- Reconcile a snapshot lost to the KV file's cross-VM last-rename-wins race.
local function reconcile_async_jobs(cx: WindowCx)
	local jobs_map = read_async_pane_jobs()
	if next(jobs_map) == nil then return end
	local ok, agents = pcall(function() return cx.agents:list() end)
	local by_pane: { [number]: AgentBlock } = {}
	if ok and type(agents) == "table" then
		for _, a in agents do
			by_pane[a.pane] = a
		end
	end
	local pending_panes: { number } = {}
	for pane_str in jobs_map do
		local pnum = tonumber(pane_str)
		if pnum then table.insert(pending_panes, pnum) end
	end
	for _, pane in pending_panes do
		local track = jobs_map[tostring(pane)]
		if track and update_async_job_task then
			local a = by_pane[pane]
			local pi_done = track.agent == "pi" and track.reply_file and tern.fs.exists(track.reply_file)
			local art_done = tern.fs.exists(track.output_file)
			if a then
				if a.state == "idle" or a.state == "waiting_input" or a.state == "exited" then
					update_async_job_task(cx, pane, a.state, a.last_message, nil)
				elseif art_done or pi_done then
					update_async_job_task(cx, pane, "idle", a.last_message, nil)
				end
			elseif art_done or pi_done then
				update_async_job_task(cx, pane, "idle", nil, nil)
			end
		end
	end
end

local function refresh_snapshot()
	tern.timer(2500, function(cx)
		if cx then
			reconcile_async_jobs(cx)
			sync_live_snapshot(cx, true)
		end
		refresh_snapshot()
	end)
end
refresh_snapshot()

local function sweep_launches()
	tern.timer(60000, function()
		cleanup_expired_state()
		bots.cleanup_launch_files()
		sweep_launches()
	end)
end
sweep_launches()

tern.on("unload", function(cx: WindowCx?)
	if snapshot_timer and cx then sync_live_snapshot(cx, true) end
end)

tern.on("focus", function(ev: { pane: number, tab: number }, cx: WindowCx)
	-- Daemon-created tabs, including a new session's first tab, may not emit tab_created.
	if tabs_seeded and not known_tabs[ev.tab] and not background_tabs[ev.tab] and not spawning_background_tab then
		init_tab_sidebar(cx, ev.tab, ev.pane)
	end
	queue_snapshot(cx)
end)

tern.on("tab_created", function(ev: { tab: number }, cx: WindowCx)
	if not known_tabs[ev.tab] and not background_tabs[ev.tab] and not spawning_background_tab then
		init_tab_sidebar(cx, ev.tab, cx.session:focused())
	end
end)

tern.on("tab_closed", function(ev: { tab: number }, _cx: WindowCx)
	known_tabs[ev.tab] = nil
	background_tabs[ev.tab] = nil
end)

tern.on("pane_created", function(_ev: PaneEvent, cx: WindowCx) queue_snapshot(cx) end)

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
	kv_set(state.failure_key(cx:window_key(), tsid or current_session_id(cx)), fail)
	tern.chrome.refresh()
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
	if ev.new == "idle" or ev.new == "waiting_input" or ev.new == "exited" then
		update_async_job_task(cx, ev.pane, ev.new, nil, nil)
	end
	if ev.new == "waiting_input" and ev.old ~= "waiting_input" and cx.session:focused() ~= ev.pane then
		local bot = read_live_map()[tostring(ev.pane)]
		if bot then
			local preview = last_message_preview(cx, ev.pane, "点左侧 Bots 卡片切过去处理")
			pcall(function() cx:toast("info", bot .. " 等你确认", preview) end)
		end
	end
	queue_snapshot(cx)
end)

tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	local map = read_live_map()
	local bot = map[tostring(ev.pane)]
	if ev.result == "exited" or ev.result == "closed" then
		update_async_job_task(cx, ev.pane, ev.result, nil, "Bot 会话已退出：" .. ev.result)
	elseif ev.result == "done" then
		update_async_job_task(cx, ev.pane, "idle", nil, nil)
	end
	if bot and (ev.result == "exited" or ev.result == "closed") then
		unregister_live_pane(ev.pane)
	elseif bot and ev.result == "done" then
		if cx.session:focused() ~= ev.pane then
			local preview = last_message_preview(cx, ev.pane, "点状态栏或侧栏查看")
			pcall(function() cx:toast("info", bot .. " 已完成回复", preview) end)
		end
	end
	sync_live_snapshot(cx)
end)

tern.on("pane_closed", function(ev: any, cx: WindowCx)
	update_async_job_task(cx, ev.pane, "closed", nil, "分块已关闭")
	prev_focus[ev.pane] = nil
	forget_pane(ev.pane)
	local feishu = tracked_feishu_panes()
	for sid, pane in feishu do
		if pane == ev.pane then
			feishu[sid] = nil
			kv_set(keys.FEISHU_PANES, feishu)
			break
		end
	end
	sync_live_snapshot(cx)
end)
tern.on("session_ended", function(ev: SessionEndedEvent, cx: WindowCx)
	local ended_id = ev.session
	kv_set(state.failure_key(cx:window_key(), ended_id), nil)
	sync_live_snapshot(cx)
end)
tern.route.link(function(link: any, cx: WindowCx)
	local q = string.match(link.url, "^tern%-bots://action%?n=([^&]+)$")
	if not q then return nil end
	local key = keys.LAUNCH_PREFIX .. q
	local ok, raw = pcall(tern.kv.get, key)
	if not ok or type(raw) ~= "string" then return { handled = true } end
	if not state.launch_is_recent(q) then
		kv_set(key, nil)
		return { handled = true }
	end

	local ok2, payload = pcall(tern.json.decode, raw)
	if not ok2 or type(payload) ~= "table" then
		kv_set(key, nil)
		return { handled = true }
	end
	if payload.window ~= nil and payload.window ~= cx:window_key() then return { handled = true } end
	if not kv_set(key, nil) then return { handled = true } end

	if payload.op == "feishu_open" and type(payload.session) == "string" and type(payload.name) == "string" then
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
			start_bot(cx, payload.bot, prompt, cwd)
		end)
		if not ok3 then cx:toast("error", "启动失败", tostring(err3)) end
	elseif payload.op == "quick_ask" and type(payload.bot) == "string" and type(payload.text) == "string" then
		local ok3, err3 = pcall(function()
			local target: LiveBotEntry? = nil
			for _, entry in collect_live_bots(cx) do
				if entry.bot == payload.bot and entry.state ~= "exited" then
					target = entry
					if entry.state == "idle" or entry.state == "waiting_input" then break end
				end
			end
			if target then
				cx.agents:ask(target.pane, payload.text)
				cx:toast("info", "已发送给 " .. payload.bot, string.sub(payload.text, 1, 60))
			else
				start_bot(cx, payload.bot, payload.text, focused_cwd(cx))
			end
		end)
		if not ok3 then cx:toast("error", "发送失败", tostring(err3)) end
	elseif payload.op == "chat_here" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = focused_cwd(cx)
			if cwd then bots.add_workspace(payload.bot, cwd) end
			start_bot(cx, payload.bot, "", cwd)
		end)
		if not ok3 then cx:toast("error", "启动失败", tostring(err3)) end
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

			local target: LiveBotEntry? = nil
			for _, entry in collect_live_bots(cx) do
				if entry.bot == payload.lead and entry.state ~= "exited" then
					target = entry
					if entry.state == "idle" or entry.state == "waiting_input" then break end
				end
			end
			if target then
				cx.agents:ask(target.pane, full_prompt)
				focus_bot_pane(cx, target.pane)
				cx:toast("info", "已派发小队任务给 " .. payload.lead, string.sub(payload.prompt, 1, 60))
			else
				local pane = start_bot(cx, payload.lead, full_prompt, cwd)
				focus_bot_pane(cx, pane)
				cx:toast("info", "已启动 " .. payload.lead .. " 带队执行", string.sub(payload.prompt, 1, 60))
			end
		end)
		if not ok3 then cx:toast("error", "小队派发失败", tostring(err3)) end
	elseif payload.op == "broadcast" and type(payload.bots) == "table" and type(payload.prompt) == "string" then
		local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else focused_cwd(cx)
		local valid_bots: { string } = {}
		for _, b in payload.bots do
			if type(b) == "string" and bots.is_bot(b) then table.insert(valid_bots, b) end
		end
		local live = collect_live_bots(cx)
		local sent, failed = 0, {}
		local group_anchor: number? = nil
		local use_new_tab = #valid_bots > 2
		for _, b in valid_bots do
			local ok3, err3 = pcall(function()
				for _, e in live do
					if e.bot == b and (e.state == "idle" or e.state == "waiting_input") then
						cx.agents:ask(e.pane, payload.prompt)
						return
					end
				end
				if use_new_tab and group_anchor == nil then
					local tsid = current_session_id(cx)
					local cmd, sid, _agent = bots.build_command(b, nil, payload.prompt, nil, tsid, nil)
					local target_cwd = if type(cwd) == "string" and cwd ~= "" then cwd else bots.dir(b)
					local pane = cx.layout:new_tab({ cwd = target_cwd, command = cmd })
					if pane == nil then error("无法打开新标签页") end
					register_live_pane(pane, b)
					if sid then
						local sids = read_live_sids()
						sids[tostring(pane)] = sid
						kv_set(keys.LIVE_SIDS, sids)
					end
					sync_live_snapshot(cx)
					group_anchor = pane
				else
					local pane = start_bot(cx, b, payload.prompt, cwd, nil, group_anchor)
					if use_new_tab and group_anchor == nil then group_anchor = pane end
				end
			end)
			if ok3 then
				sent += 1
			else
				table.insert(failed, b .. "：" .. tostring(err3))
			end
		end
		if sent > 0 then
			cx:toast("info", "已群发给 " .. tostring(sent) .. " 个 Bot", string.sub(payload.prompt, 1, 60))
		end
		if #failed > 0 then
			cx:toast("error", "群发失败 " .. tostring(#failed) .. " 个", table.concat(failed, "\n"))
		end
	elseif payload.op == "diagnose" and type(payload.bot) == "string" then
		local tsid = current_session_id(cx)
		if payload.session ~= nil and payload.session ~= tsid then return { handled = true } end
		local fail = read_last_failure(cx)
		-- The panel only offers this for the watcher; re-check in case settings changed since.
		if fail and payload.bot ~= find_watcher_bot() then
			cx:toast("info", "诊断 Bot 已变更，请重新点击")
		elseif fail then
			if diagnose_failure(cx, payload.bot, fail) then
				kv_set(state.failure_key(cx:window_key(), tsid), nil)
				tern.chrome.refresh()
			end
		else
			cx:toast("info", "最近没有失败的终端命令")
		end
	elseif payload.op == "open_inbox" then
		delegate.open(cx, if type(payload.id) == "string" and payload.id ~= "" then payload.id else nil)
	elseif payload.op == "close_sidebar" and type(payload.pane) == "number" then
		close_sidebar(cx, payload.pane)
	elseif payload.op == "focus_pane" and type(payload.pane) == "number" then
		if not focus_bot_pane(cx, payload.pane) then
			cx:toast("error", "该 Bot 会话已不在窗口内")
			sync_live_snapshot(cx)
		end
	elseif payload.op == "close_pane" and type(payload.pane) == "number" then
		if find_pane(cx, payload.pane) then cx.layout:close(payload.pane) end
		-- pane_closed removes tracking, rather than forgetting a failed close.
	elseif payload.op == "interrupt_pane" and type(payload.pane) == "number" then
		interrupt_pane(cx, payload.pane)
	elseif payload.op == "stop_pane" and type(payload.pane) == "number" then
		pcall(function() cx.agents:stop(payload.pane) end)
		unregister_live_pane(payload.pane)
		sync_live_snapshot(cx)
	elseif payload.op == "stop_all" then
		local stopped = 0
		for _, e in collect_live_bots(cx) do
			if e.state == "working" or e.state == "waiting_input" then
				pcall(function() cx.agents:interrupt(e.pane) end)
				stopped += 1
			end
		end
		if stopped > 0 then cx:toast("info", "已向 " .. tostring(stopped) .. " 个运行中 Bot 发送中断") end
		sync_live_snapshot(cx)
	elseif payload.op == "clear_exited" then
		local closed = 0
		for _, e in collect_live_bots(cx) do
			if e.state == "exited" then
				if find_pane(cx, e.pane) then pcall(function() cx.layout:close(e.pane) end) end
				unregister_live_pane(e.pane)
				closed += 1
			end
		end
		if closed > 0 then cx:toast("info", "已清理 " .. tostring(closed) .. " 个已退出会话") end
		sync_live_snapshot(cx)
	elseif payload.op == "open_diff" and type(payload.cwd) == "string" and payload.cwd ~= "" then
		local ok3, err3 = pcall(function()
			cx.git:open(payload.cwd, { how = "beside" }):next(function(_, err, _ncx)
				if err then cx:toast("error", "打开 Git Diff 失败", tostring(err)) end
			end)
		end)
		if not ok3 then cx:toast("error", "打开 Git Diff 失败", tostring(err3)) end
	elseif payload.op == "ask_live" and type(payload.pane) == "number" and type(payload.text) == "string" then
		local ok3, err3 = pcall(function()
			cx.agents:ask(payload.pane, payload.text)
			cx:toast("info", "已发送给 " .. (payload.bot or "Bot"), string.sub(payload.text, 1, 60))
		end)
		if not ok3 then cx:toast("error", "发送失败", tostring(err3)) end
	elseif payload.op == "tidy" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function() run_tidy_up(cx, payload.bot) end)
		if not ok3 then cx:toast("error", "整理记忆失败", tostring(err3)) end
	elseif payload.op == "sync_schedule" then
		ensure_auto_tidy_schedule()
	elseif payload.op == "bind_here" and type(payload.bot) == "string" then
		local cwd = focused_cwd(cx)
		if cwd then
			bots.add_workspace(payload.bot, cwd)
			cx:toast("success", "已绑定工作区", payload.bot .. " → " .. folder_tail(cwd))
		else
			cx:toast("error", "未检测到当前目录")
		end
	elseif payload.op == "open" and type(payload.path) == "string" then
		cx:open(payload.path, "beside")
	end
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
	local target_pane: number? = nil
	if not cwd or cwd == "" then
		for _, e in collect_live_bots(cx) do
			if e.bot == bot and (e.state == "idle" or e.state == "waiting_input") then
				target_pane = e.pane
				break
			end
		end
	end
	local function reply(_pane: number, text: string?, err: string?)
		if err then
			call:fail(err)
		else
			call:reply(text or "")
		end
	end
	if target_pane then
		local ok, err = pcall(function()
			cx.agents:ask(target_pane, prompt)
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
		local live: number? = nil
		if not cwd or cwd == "" then
			for _, e in collect_live_bots(cx) do
				if e.bot == b and (e.state == "idle" or e.state == "waiting_input") then
					live = e.pane
					break
				end
			end
		end
		local ok, err = pcall(function()
			if live then
				cx.agents:ask(live, prompt)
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
		if not ok then record(i, b, live, nil, tostring(err)) end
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
