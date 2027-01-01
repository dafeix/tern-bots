--!strict
-- Left sidebar block for managing persona bots under ~/bots/<name>/ and setting avatars.

local ui = tern.ui
local bots = require("../lib/bots")
local avatars = require("../lib/avatars")
local templates = require("../lib/templates")
local tf = require("../lib/textfield")
local feishu = require("./feishu")
local delegate = require("./delegate")
local window_state = require("../lib/window-state")
local team_policy = require("../lib/team_policy")
local delivery_lib = require("../lib/delivery")
local task_view = require("../lib/task_view")
local tasks = require("./tasks")
local handoff = require("../lib/handoff")
local runtime = require("./runtime")
local ui_kit = require("../lib/ui_kit")
local session_state = require("../lib/session_state")
local keys = session_state.keys
local folder_tail = session_state.folder_tail

local SEARCH_FIELD = "main.search"
local ASK_FIELD = "dock.ask"
local NEW_NAME_FIELD = "name"
local NEW_SOUL_FIELD = "soul"
local EDIT_SOUL_FIELD = "editsoul"
local EDIT_MEM_FIELD = "editmem"
local NEW_TOPIC_FIELD = "newtopic"
local MODEL_FIELD = "model"
local FALLBACK_FIELD = "fallback"
local MODEL_PAGE_SIZE = 6
local LAUNCH_FIELD = "launchmodel"
local ADD_DIR_FIELD = "adddir"
local MCPS_FIELD = "mcps"
local SKILL_NAME_FIELD = "skillname"
local SKILL_BODY_FIELD = "skillbody"
local PROFILE_NAME_FIELD = "profilename"
local PROFILE_NOTE_FIELD = "profilenote"
local HISTORY_QUERY_FIELD = "histquery"
local DCHECK_PROMPT_FIELD = "dcheckprompt"
local DCHECK_VER_FIELD = "dcheckver"
local HANDOFF_FIELD_PREFIX = "hoff_"
-- No `name:`: Pi then names the skill after its folder, so two new skills never collide.
local NEW_SKILL_TEXT = "---\ndescription: \n---\n\n# Steps\n"
local function is_field(ev_id: string?, suffix: string): boolean
	if not ev_id then return false end
	return ev_id == suffix or string.sub(ev_id, -#suffix - 1) == "." .. suffix
end
local function pane_alive(id: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == id then return true end
	end
	return false
end

local function btn(
	label: string,
	act: string?,
	opts: {
		variant: string?,
		size: string?,
		icon: string?,
		disabled: boolean?,
		title: string?,
		key: string?,
		menu: { { id: string, label: string, icon: string? } }?,
	}?
): any
	local o = opts or {}
	local cls = "tb-btn"
	if o.variant then
		cls ..= " " .. o.variant
	end
	if o.size then
		cls ..= " " .. o.size
	end
	if label == "" and o.icon then
		cls ..= " icon"
	end
	if o.disabled then
		cls ..= " disabled"
	end
	local kids: { any } = {}
	if o.icon then table.insert(kids, ui.node("icon", { name = o.icon })) end
	if label ~= "" then table.insert(kids, ui.el("span", { class = "tb-btn-label", text = label })) end
	local actions: any = nil
	if not o.disabled and (act or o.menu) then actions = { click = act, menu = o.menu } end
	return ui.el("button", {
		key = o.key,
		class = cls,
		title = o.title or label,
		aria = o.title,
		actions = actions,
	}, kids)
end

local function avatar_face(meta: any, size: string, blob_id: string?): any
	local props: any = {
		variant = "square",
		text = meta.name,
		seed = meta.seed or meta.name,
		size = size,
		title = meta.name,
	}
	if blob_id then
		props.blob = blob_id
	elseif meta.icon then
		props.icon = meta.icon
	end
	return ui.node("avatar", props)
end

local function avatar_node(s: any, meta: any, size: string): any
	return avatar_face(meta, size, meta.blob or s.blobs[meta.key or meta.name])
end

local function live_by_bot(entries: { any }): { [string]: { any } }
	local by_bot: { [string]: { any } } = {}
	for _, e in entries do
		if type(e) == "table" and type(e.bot) == "string" then
			by_bot[e.bot] = by_bot[e.bot] or {}
			table.insert(by_bot[e.bot], e)
		end
	end
	return by_bot
end

local function open_sids_for_live(by_bot: { [string]: { any } }): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, entries in by_bot do
		for _, e in entries do
			if type(e.sid) == "string" and e.sid ~= "" then out[e.sid] = true end
		end
	end
	return out
end

local function css_state(st: string?): string return if type(st) == "string" then (string.gsub(st, "_", "-")) else "" end

local function hist_page_key(s: any, name: string): string return name .. "\t" .. tostring(s.tern_session_id or "") end

local function get_hist_page(s: any, name: string): number
	if type(s.hist_page) ~= "table" then return 1 end
	local v = s.hist_page[hist_page_key(s, name)]
	return if type(v) == "number" and v >= 1 then math.floor(v) else 1
end

local function set_hist_page(s: any, name: string, page: number)
	s.hist_page = s.hist_page or {}
	s.hist_page[hist_page_key(s, name)] = math.max(1, math.floor(page))
end

local function reset_hist_pages(s: any) s.hist_page = {} end

-- Cached per selected bot and Tern session; reload_bots() drops the cache so the list stays fresh.
-- Lists all filenames (no file reads) so pagination beyond 150 sessions works accurately,
-- while loading session heads lazily only for the active page.
local function history_for(s: any, name: string): (any, number)
	local tsid = s.tern_session_id
	if tsid == nil then
		return { bot = name, tsid = nil, list = {}, total = 0, loaded = {}, inflight = {}, retry_after = {} }, 0
	end
	local h = s.hist
	if h == nil or h.bot ~= name or h.tsid ~= tsid then
		local list, total = bots.list_sessions(name, math.huge, tsid)
		h = { bot = name, tsid = tsid, list = list, total = total, loaded = {}, inflight = {}, retry_after = {} }
		s.hist = h
	end
	return h, h.total
end

local HEAD_RETRY_COOLDOWN_MS = 30000

local function ensure_page_heads(s: any, h: any, page_items: { any })
	local now = tern.now()
	local missing: { any } = {}
	for _, rec in page_items do
		local path = rec.path
		local cooldown = if path and h.retry_after then h.retry_after[path] else nil
		if path and not h.loaded[path] and not h.inflight[path] and (cooldown == nil or now >= cooldown) then
			h.inflight[path] = true
			table.insert(missing, rec)
		end
	end
	if #missing > 0 then
		bots.load_session_heads(missing, function()
			local done_at = tern.now()
			for _, rec in missing do
				local path = rec.path
				if path then
					h.inflight[path] = nil
					if rec.head_loaded == true then
						h.loaded[path] = true
						h.retry_after[path] = nil
					else
						-- Unread or timed out: keep loaded false and never classify as empty.
						h.retry_after[path] = done_at + HEAD_RETRY_COOLDOWN_MS
					end
				end
			end
			if s.alive then s.cx:render() end
		end)
	end
end

local window_rail: { [string]: { enabled: boolean, os: string? } } = {}

local function activity_rail_enabled(window: string, raw: any): boolean
	local pushed = window_rail[window]
	if pushed ~= nil then
		if type(pushed.os) == "string" and pushed.os ~= "macos" then return false end
		if tern.runtime ~= nil and tern.runtime.os == "macos" then
			local ok, pref = pcall(tern.kv.get, "activity_rail")
			return ok and type(pref) == "table" and pref.enabled == true
		end
		return pushed.enabled == true
	end
	if type(raw) == "table" and type(raw.window_os) == "string" and raw.window_os ~= "macos" then return false end
	if tern.runtime ~= nil and tern.runtime.os == "macos" then
		local ok, pref = pcall(tern.kv.get, "activity_rail")
		return ok and type(pref) == "table" and pref.enabled == true
	end
	-- Remote non-macOS hosts must wait for a live window_rail message instead
	-- of trusting a potentially stale activity_rail boolean in KV.
	return false
end

local function refresh_window(s: any, from_event: string?): boolean
	local window: string = from_event or s.window
	local panel_id = tostring(s.cx.pane)
	local raw = window_state.read(window)
	local sid = if raw and type(raw.panels) == "table" then raw.panels[panel_id] else nil
	if sid ~= nil then
		s.initial_sid = nil
		s.initial_window = nil
	elseif
		s.initial_sid ~= nil
		and s.initial_window ~= nil
		and window == s.initial_window
		and raw ~= nil
		and raw.session == s.initial_sid
	then
		sid = s.initial_sid
	end
	-- Panels restored from older versions have no window argument. Discover a
	-- containing window without falling back to another window's active session.
	if sid == nil and from_event == nil and tern.now() >= s.discover_after then
		s.discover_after = tern.now() + 15000
		for _, key in window_state.stored_keys() do
			local candidate = string.match(key, "^window_state:(.*)$")
			if candidate and candidate ~= window then
				local value = window_state.read(candidate)
				if value and type(value.panels) == "table" and value.panels[panel_id] ~= nil then
					window, raw, sid = candidate, value, value.panels[panel_id]
					s.initial_sid = nil
					s.initial_window = nil
					break
				end
			end
		end
	end
	-- Never let an event from another window rewrite s.window without an authoritative mapping.
	if from_event ~= nil and from_event ~= s.window and sid == nil then return false end
	local visible = raw ~= nil and sid ~= nil and raw.session == sid
	local ok, failure = pcall(tern.kv.get, window_state.failure_key(window, sid))
	local next_state = {
		window = window,
		sid = sid,
		activity_rail = activity_rail_enabled(window, raw),
		live = if visible then raw.live else {},
		intercom = if visible and type(raw.intercom) == "table" then raw.intercom else {},
		nav = if visible then raw.nav else {},
		feishu = if visible then raw.feishu or {} else {},
		pane = if visible then raw.focused_pane else nil,
		cwd = if visible then raw.focused_cwd else nil,
		failure = if sid ~= nil and ok and bots.is_recent_failure(failure) then failure else nil,
	}
	if window_state.equal(next_state, s.window_state) then return false end
	local live = live_by_bot(next_state.live)
	if sid ~= s.tern_session_id then
		s.hist = nil
		reset_hist_pages(s)
	elseif not window_state.equal(open_sids_for_live(live), open_sids_for_live(s.live)) then
		s.hist = nil
	end
	s.window_state = next_state
	s.window, s.tern_session_id = window, sid
	s.live, s.intercom, s.window_nav, s.feishu_panes = live, next_state.intercom, next_state.nav, next_state.feishu
	s.focused_pane, s.focused_cwd, s.last_failure = next_state.pane, next_state.cwd, next_state.failure
	return true
end

local function best_live_entry(entries: { any }?): any?
	if not entries or #entries == 0 then return nil end
	local states: { string } = {}
	for _, e in entries do
		local st = ui_kit.entry_state(e)
		if st then table.insert(states, st) end
	end
	local top = ui_kit.pick_priority_state(states)
	if top then
		for _, e in entries do
			if ui_kit.entry_state(e) == top then return e end
		end
	end
	return entries[1]
end

local function format_duration(sec: number): string
	local s = math.max(0, math.floor(sec))
	if s < 60 then return tostring(s) .. "s" end
	local m = math.floor(s / 60)
	if m < 60 then return tostring(m) .. "m" .. tostring(s % 60) .. "s" end
	local h = math.floor(m / 60)
	return tostring(h) .. "h" .. tostring(m % 60) .. "m"
end

local function state_badge(state: string, state_ts: number?, unread: string?): (string, string)
	local elapsed = if type(state_ts) == "number" and state_ts > 0 then math.max(0, os.time() - state_ts) else nil
	if state == "working" then
		local lbl = if elapsed then ("运行中 " .. format_duration(elapsed)) else "运行中"
		local cls = if elapsed and elapsed >= 300 then "warn" else "live"
		return lbl, cls
	elseif state == "waiting_input" then
		local lbl = if elapsed then ("等你确认 " .. format_duration(elapsed)) else "等你确认"
		return lbl, "warn"
	elseif state == "exited" then
		return "已退出", "err"
	elseif unread == "failed" then
		return "失败未读", "err"
	elseif unread == "done" then
		return "新完成", "ok"
	elseif state == "idle" then
		return "在线", "ok"
	end
	return "已退出", "err"
end
local function avatar_phase_class(name: string): string
	local sum = 0
	for i = 1, #name do
		sum += string.byte(name, i)
	end
	return " av-p" .. tostring(sum % 5)
end

local function expr_blob(s: any, bot_name: string, expr_name: string): string?
	if not s.cx or bot_name == "" or expr_name == "" then return nil end
	local ecache: { [string]: any } = s.expr_cache
	if type(ecache) ~= "table" then
		ecache = {}
		s.expr_cache = ecache
	end
	local key = bot_name .. "::" .. expr_name
	local now = tern.now()
	local hit = ecache[key]
	if hit and now < hit.expires then return hit.blob end
	local path = bots.dir(bot_name) .. "/avatars/" .. expr_name .. ".png"
	if not tern.fs.exists(path) then
		ecache[key] = { blob = nil, expires = now + 30000 }
		return nil
	end
	local loaded = avatars.load_blob(s.cx, { avatar_file = path, avatar_mime = "image/png" })
	local kept = loaded or (if hit then hit.blob else nil)
	ecache[key] = { blob = kept, expires = now + (if loaded then 5 * 60000 else 5000) }
	return kept
end

local function resolve_avatar_frames(s: any, m: any, eff_st: string?, ic: any?): (string?, string?)
	local name = m.name
	if type(name) ~= "string" or name == "" or m.blob then return nil, nil end
	if ic then
		return nil, expr_blob(s, name, "talk")
	elseif eff_st == "working" then
		return expr_blob(s, name, "work-1"), expr_blob(s, name, "work-2")
	elseif eff_st == "waiting_input" then
		return expr_blob(s, name, "wait-1"), expr_blob(s, name, "wait-2")
	elseif eff_st == "unread-done" then
		return expr_blob(s, name, "done-1"), expr_blob(s, name, "done-2")
	elseif eff_st == "exited" or eff_st == "unread-failed" then
		return expr_blob(s, name, "error"), nil
	elseif eff_st == "idle" then
		return nil, expr_blob(s, name, "blink")
	end
	return nil, nil
end

-- Tern 1.0.7 looks up image blobs but misses avatar blobs on daemon replay.
-- Keep the native avatar for sizing and fallback; paint photos via image nodes.
local function avatar_image(name: string, blob: string, key: string): any
	return ui.node("image", { key = key, blob = blob, alt = name })
end

local function render_avatar_stage(s: any, m: any, size: string, eff_st: string?, ic: any?): any
	local still = m.blob or s.blobs[m.key or m.name]
	local frame_a, frame_b = resolve_avatar_frames(s, m, eff_st, ic)
	local kids = { avatar_face(m, size, nil) }
	if still then table.insert(kids, avatar_image(m.name, still, "still")) end
	if frame_a and frame_a ~= still then table.insert(kids, avatar_image(m.name, frame_a, "expression")) end
	if frame_b then
		table.insert(
			kids,
			ui.el("span", { key = "alternate", class = "tb-av-frame-b" }, {
				avatar_image(m.name, frame_b, "expression"),
			})
		)
	end
	return ui.el("span", { class = "tb-av-stage" }, kids)
end

local function render_avatar_wrap(s: any, m: any, live_entry: any?, docked: boolean?, ic: any?): any
	local st = if live_entry then live_entry.state else nil
	local eff_st = if live_entry then (ui_kit.entry_state(live_entry) or live_entry.state) else nil
	local state_cls = if eff_st then (" " .. css_state(eff_st)) else " offline"
	local ic_cls = if ic then (if ic.dir == "out" then " ic-out" else " ic-in") else ""
	local phase_cls = avatar_phase_class(m.key or m.name or "")
	local kids: { any } = { render_avatar_stage(s, m, "md", eff_st, ic) }
	if not docked then
		table.insert(
			kids,
			ui.el("span", {
				key = "da:" .. (m.key or m.name),
				motionKey = "disp-token:" .. (m.key or m.name),
				class = "tb-disp-anchor",
			}, { avatar_node(s, m, "xs") })
		)
	end
	if ic then
		local ic_dir = if ic.dir == "out" then "out" else "in"
		table.insert(
			kids,
			ui.el("span", {
				class = "tb-ic-badge " .. ic_dir,
				title = if ic_dir == "out"
					then ("已向 " .. tostring(ic.peer) .. " 发消息")
					else ("收到 " .. tostring(ic.peer) .. " 的消息"),
			})
		)
	end
	if live_entry then
		local dot_state = css_state(eff_st or live_entry.state)
		local dot_text = if st == "waiting_input"
			then "!"
			elseif st == "exited" or live_entry.unread == "failed" then "×"
			else ""
		table.insert(kids, ui.el("span", { class = "tb-av-dot " .. dot_state, text = dot_text }))
	end
	return ui.el("div", { class = "tb-av-wrap" .. state_cls .. ic_cls .. phase_cls }, kids)
end

local function render_dispatch_stack(
	s: any,
	bots_by_name: { [string]: bots.BotMeta },
	targets: { string },
	counts: { [string]: number }?
): any
	local kids: { any } = {}
	local shown = 0
	local total = 0
	local labels: { string } = {}
	for _, name in targets do
		local n = if counts and counts[name] then counts[name] else 1
		total += n
		table.insert(labels, if n > 1 then (name .. "×" .. tostring(n)) else name)
		if shown < 3 then
			local tm = bots_by_name[name]
			if tm then
				shown += 1
				local tle = best_live_entry(s.live[name] or {})
				local tcls = if tle and tle.state == "waiting_input" then " waiting_input" else " working"
				table.insert(
					kids,
					ui.el("span", {
						key = "da:" .. name,
						motionKey = "disp-token:" .. name,
						class = "tb-disp-mini" .. tcls,
						title = if n > 1 then (name .. " ×" .. tostring(n)) else name,
					}, { avatar_node(s, tm, "xs") })
				)
			end
		end
	end
	if #targets > shown then
		table.insert(
			kids,
			ui.el("span", {
				key = "da:more",
				class = "tb-disp-more",
				text = "+" .. tostring(#targets - shown),
			})
		)
	elseif total > #targets then
		table.insert(
			kids,
			ui.el("span", {
				key = "da:total",
				class = "tb-disp-more",
				text = "×" .. tostring(total),
			})
		)
	end
	return ui.el("span", {
		key = "disp-stack",
		class = "tb-disp-stack",
		title = "正在调度：" .. table.concat(labels, "、"),
	}, kids)
end

local function session_row(p: any): any
	local has_actions = p.extra ~= nil or p.close ~= nil
	return ui.el("div", {
		key = p.key,
		class = "tb-tree-row tb-sess"
			.. (if has_actions then " has-actions" else "")
			.. (p.class or "")
			.. (if p.active then " sel" else ""),
		title = p.title,
		actions = { click = p.click, menu = p.menu },
	}, {
		ui.el("span", { class = "tb-dot" .. (if p.state then " " .. css_state(p.state) else "") }),
		ui.el("div", { class = "tb-row-info" }, {
			ui_kit.middle_text(ui, p.name, { class = "tb-row-name", title = p.title or p.name }),
			if p.sub and p.sub ~= "" then ui.el("span", { class = "tb-row-sub", text = p.sub }) else nil,
		}),
		if p.badge then ui.el("span", { class = p.badge_class, text = p.badge }) else nil,
		p.extra,
		p.close,
	})
end

local function render_member(s: any, m: any, p: any): any
	local key: string = m.key or m.name
	local st = if p.live then p.live.state else nil
	local selected = p.selected and not p.active
	local kids: { any } = {}
	if s.multi_mode then
		table.insert(
			kids,
			if p.locked
				then ui.el("span", { class = "tb-lead-check", text = "队" })
				else ui.el("span", {
					class = "tb-check" .. (if p.checked then " on" else ""),
					text = if p.checked then "✓" else "",
				})
		)
	end
	local ic = p.intercom
	local ic_dir = if ic and ic.dir == "out" then "out" elseif ic then "in" else nil
	local urgent_state = st == "waiting_input" or st == "exited"
	table.insert(kids, render_avatar_wrap(s, m, p.live, p.docked, ic))
	local top: { any } = { ui.el("span", { class = "tb-row-name", text = m.name }) }
	if p.badge then table.insert(top, p.badge) end
	for _, node in (p.tags or {}) :: { any } do
		table.insert(top, node)
	end
	if ic_dir then
		table.insert(
			top,
			ui.el("span", { class = "tb-ic-wave " .. ic_dir }, {
				ui.el("span", { class = "tb-ic-bar b1" }),
				ui.el("span", { class = "tb-ic-bar b2" }),
				ui.el("span", { class = "tb-ic-bar b3" }),
			})
		)
	end
	local sub_node: any? = if ic_dir and not urgent_state
		then ui.el("span", {
			class = "tb-ic-pill " .. ic_dir,
			text = (if ic_dir == "out" then "→ " else "← ")
				.. tostring(ic.peer or "")
				.. (if type(ic.text) == "string" and ic.text ~= "" then ("：" .. ic.text) else ""),
		})
		elseif p.sub_prefix and #p.sub_prefix > 0 then (function()
			local skids: { any } = {}
			for _, node in p.sub_prefix :: { any } do
				table.insert(skids, node)
			end
			if p.sub then table.insert(skids, ui.el("span", { class = p.sub_class or "tb-row-sub", text = p.sub })) end
			return ui.el("div", { class = "tb-row-sub-row" }, skids)
		end)()
		elseif p.sub then ui.el("span", { class = p.sub_class or "tb-row-sub", text = p.sub })
		else nil
	table.insert(
		kids,
		ui.el("div", { class = "tb-row-info" }, {
			ui.el("div", { class = "tb-row-top" }, top),
			sub_node,
		})
	)
	if ic_dir then
		table.insert(
			kids,
			ui.el("span", { class = "tb-ic-rail " .. ic_dir }, {
				ui.el("span", { class = "tb-ic-comet" }),
			})
		)
	end
	if not s.multi_mode then
		if p.switch then table.insert(kids, p.switch) end
		table.insert(
			kids,
			ui.el("button", {
				key = "fold:" .. key,
				class = "tb-fold-btn",
				title = if p.expanded then "收起" else "展开会话",
				actions = { click = p.fold },
			}, { ui.el("span", { text = if p.expanded then "▾" else "▸" }) })
		)
	end
	local cls = "tb-row"
		.. (if p.lead then " lead" else "")
		.. (if selected then " sel" else "")
		.. (if st == "working"
			then " running"
			elseif st == "waiting_input" then " waiting"
			elseif st == "exited" then " exited"
			elseif p.live and p.live.unread == "failed" then " unread-failed"
			elseif p.live and p.live.unread == "done" then " unread-done"
			else "")
		.. (if p.dispatched then " dispatched" else "")
		.. (if ic_dir then (" ic-active ic-" .. ic_dir) else "")
	return ui.el("div", {
		key = "botw:" .. key,
		class = "tb-bot" .. (if p.lead then " lead" else "") .. (if p.selected then " sel" else ""),
	}, {
		ui.el("div", {
			key = "bot:" .. key,
			class = cls,
			title = m.about,
			actions = { click = p.click, menu = p.menu },
		}, kids),
		p.tree,
	})
end

local function render_bot_tree(
	s: any,
	m: bots.BotMeta,
	entries: { any },
	titles: { [number]: string },
	here: boolean,
	active_only: boolean?
): any
	local kids: { any } = {}
	local shown_entries = entries
	if active_only then
		shown_entries = {}
		for _, le in entries do
			if ui_kit.is_active_state(le.state) then table.insert(shown_entries, le) end
		end
		-- A single active session is already summarized on the parent Bot row; only surface collapsed children when 2+ run in parallel.
		if #shown_entries < 2 then return nil end
	end

	for _, le in shown_entries do
		local st_lbl, st_cls = state_badge(le.state, le.state_ts, le.unread)
		local cwd_tail = folder_tail(le.cwd)
		local ttl = titles[le.pane]
		if not ttl or ttl == "" then ttl = cwd_tail end
		local sub = if ttl == cwd_tail then "" else cwd_tail
		if type(le.git) == "table" and type(le.git.branch) == "string" then
			local g = le.git
			local gtext = "⎇ " .. g.branch
			if (g.files or 0) > 0 then
				gtext = gtext .. " +" .. tostring(g.adds or 0) .. " -" .. tostring(g.dels or 0)
			end
			sub = if sub ~= "" then (gtext .. " · " .. sub) else gtext
		end
		if le.last_message then sub = if sub ~= "" then (sub .. " · " .. le.last_message) else le.last_message end
		local is_active = s.focused_pane ~= nil and s.focused_pane == le.pane
		local menu = {}
		local function option(act, label, icon)
			table.insert(menu, { id = act .. "=" .. le.pane, label = label, icon = icon })
		end
		if le.owned then
			option(
				if le.parked then "restore" else "park",
				if le.parked then "恢复分块" else "停靠分块",
				"terminal"
			)
			option("pin", if le.pinned then "取消固定" else "固定分块", "lock")
		end
		if le.state == "working" or le.state == "waiting_input" then
			option("interrupt-pane", "中断 (Ctrl-C)", "stop")
		end
		if le.owned and not le.pinned and m.fallback_model and (le.sid or m.fallback_agent ~= m.agent) then
			option(
				"switch-model",
				if le.launched_model == m.fallback_model then "切回主模型继续" else "切到备用模型继续",
				"redo"
			)
		end
		if not le.pinned then option("stop-pane", "关闭会话", "x") end
		table.insert(
			kids,
			session_row({
				key = "sess:" .. tostring(le.pane),
				title = ttl .. "\n" .. (le.cwd or ""),
				name = (if le.pinned then "[固定] " else "") .. (if le.parked then "[停靠] " else "") .. ttl,
				sub = sub,
				state = ui_kit.entry_state(le) or le.state,
				active = is_active,
				click = "focus-pane=" .. tostring(le.pane),
				menu = menu,
				badge = st_lbl,
				badge_class = "tb-badge " .. st_cls,
				extra = if le.state == "working"
					then btn(
						"",
						"interrupt-pane=" .. tostring(le.pane),
						{ size = "sm", variant = "ghost", icon = "stop", title = "中断 (Ctrl-C)", key = "int" }
					)
					else nil,
				close = if le.pinned
					then nil
					else btn(
						"",
						"stop-pane=" .. tostring(le.pane),
						{ size = "sm", variant = "ghost", icon = "x", title = "关闭会话", key = "stop" }
					),
			})
		)
	end

	if active_only then return ui.el("div", { key = "tree:" .. m.name, class = "tb-tree" }, kids) end

	local h = history_for(s, m.name)
	local open_sids = open_sids_for_live(s.live)
	local hist_count = 0
	for _, rec in h.list do
		if not open_sids[rec.id] and rec.has_msg ~= false then
			hist_count += 1
		end
	end

	local new_title = if here then "在 " .. s.focused_cwd .. " 新建会话" else "在 Bot 目录新建会话"
	local new_act = (if here then "chat-here=" else "chat=") .. m.name
	local function model_tail(model: string?): string
		if not model then return "默认模型" end
		return string.match(model, "([^/]+)$") or model
	end
	local foot: { any } = {}
	do
		local where = if here then "here" else "dir"
		local picking = s.new_pick and s.new_pick[m.name] == true
		local bar_kids: { any } = {
			ui.node("row", { key = "new-split", gap = "none" }, {
				ui.button("新会话 · " .. model_tail(m.model), {
					size = "sm",
					variant = "quiet",
					icon = "plus",
					title = new_title .. "（主模型 " .. (m.model or "") .. "）",
					actions = { click = new_act },
				}),
				ui.button("", {
					size = "sm",
					variant = "quiet",
					icon = "chev",
					on = picking,
					title = "选择主模型、备用模型或其他 Agent 与模型",
					actions = { click = "toggle-new-pick=" .. m.name },
				}),
			}),
		}
		if hist_count > 0 then
			table.insert(
				bar_kids,
				ui.el("button", {
					key = "open-hist:" .. m.name,
					class = "tb-hist-open",
					title = "在居中弹窗中查看并搜索全部 " .. tostring(hist_count) .. " 条历史会话",
					actions = { click = "open-history=" .. m.name },
				}, { ui.el("span", { text = "历史 " .. tostring(hist_count) .. " ↗" }) })
			)
		end
		table.insert(foot, ui.el("div", { key = "foot-bar", class = "tb-tree-foot-bar" }, bar_kids))
		if picking then
			table.insert(
				foot,
				btn(
					"主 · " .. bots.AGENT_LABELS[m.agent] .. " · " .. model_tail(m.model),
					"chat-pick=" .. m.name .. "\tmain\t" .. where,
					{ key = "pick-main", size = "sm", variant = "ghost", icon = "terminal" }
				)
			)
			if m.fallback_model then
				table.insert(
					foot,
					btn(
						"备 · " .. bots.AGENT_LABELS[m.fallback_agent] .. " · " .. model_tail(m.fallback_model),
						"chat-pick=" .. m.name .. "\tbackup\t" .. where,
						{ key = "pick-backup", size = "sm", variant = "ghost", icon = "redo" }
					)
				)
			end
			for idx, item in bots.recent_launches(m.name) do
				table.insert(
					foot,
					btn(
						"近 · " .. bots.AGENT_LABELS[item.agent] .. " · " .. model_tail(item.model),
						"chat-recent=" .. m.name .. "\t" .. tostring(idx) .. "\t" .. where,
						{ key = "pick-recent-" .. tostring(idx), size = "sm", variant = "ghost", icon = "clock" }
					)
				)
			end
			table.insert(
				foot,
				btn(
					"其他 Agent 与模型…",
					"open-launch=" .. m.name .. "\t" .. where,
					{ key = "pick-other", size = "sm", variant = "ghost", icon = "sliders" }
				)
			)
		end
	end
	table.insert(kids, ui.el("div", { key = "tree-foot", class = "tb-tree-foot" }, foot))

	return ui.el("div", { key = "tree:" .. m.name, class = "tb-tree" }, kids)
end

local function feishu_actions(member: any, live: any?): { any }
	local key = member.key
	local items: { any } = {
		{
			id = (if live and live.parked then "feishu-restore=" else "feishu-open=") .. key,
			label = if live and live.parked then "恢复单聊" elseif live then "聚焦单聊" else "打开单聊",
			icon = "terminal",
		},
	}
	if member.chat_id ~= "" then
		table.insert(items, { id = "feishu-split=" .. key, label = "分屏对话", icon = "layers" })
		table.insert(items, { id = "feishu-history=" .. key, label = "查看飞书历史…", icon = "doc" })
	end
	if live then
		if not live.parked then
			table.insert(items, { id = "feishu-park=" .. key, label = "停靠单聊", icon = "bookmark" })
		end
		table.insert(items, { id = "feishu-close=" .. key, label = "关闭 Tern 会话", icon = "x" })
	end
	table.insert(items, { id = "feishu-profile=" .. key, label = "编辑 Tern 资料…", icon = "pen" })
	table.insert(items, { id = "feishu-remove=" .. key, label = "从 Bots 移除…", icon = "trash", danger = true })
	return items
end

local function feishu_row(s: any, member: any): any
	local f = s.feishu
	local key = member.key
	local personal = delegate.member(s) == member
	local live = if member.session then s.feishu_panes[member.session] else nil
	local expanded = f.expanded == key and not s.multi_mode
	local result = s.dispatch_result
	local row = result and result.by_cloud[key]
	local waiting = (live and live.working)
		or (row and result.sending and row.status == "pending" and member.chat_id ~= "")
	local state = if waiting then "working" elseif live then "idle" else nil
	local status = if live and live.parked
		then (if waiting then "已停靠 · 等待回复" else "已停靠")
		elseif waiting then "等待回复"
		elseif live then "已打开"
		elseif member.chat_id ~= "" then "未打开"
		else "未绑定单聊"
	local tags: { any } = {}
	if member.role ~= "" then table.insert(tags, ui.el("span", { class = "tb-row-age", text = member.role })) end
	if not personal or live or waiting then
		table.insert(tags, ui.el("span", { class = "tb-row-age", text = status }))
	end
	local menu = feishu_actions(member, live)
	local available = member.chat_id ~= ""
	local tree = if not expanded
		then nil
		elseif personal then ui.el("div", { key = "tree:" .. key, class = "tb-personal-tree" }, {
			delegate.entry(s),
			ui.el("div", { key = "p2p", class = "tb-personal-actions" }, {
				btn(
					if live and live.parked
						then "恢复飞书单聊"
						elseif live then "聚焦飞书单聊"
						else "打开飞书单聊",
					menu[1].id,
					{ size = "sm", variant = "ghost", menu = menu }
				),
				if available then btn("分屏", "feishu-split=" .. key, { size = "sm", variant = "ghost" }) else nil,
			}),
		})
		else ui.el("div", { key = "tree:" .. key, class = "tb-tree" }, {
			session_row({
				key = "p2p",
				name = "飞书单聊",
				sub = if available then status else "打开可查看绑定提示",
				state = state,
				active = live and s.focused_pane == live.pane,
				click = menu[1].id,
				menu = menu,
				extra = if available
					then btn(
						"",
						"feishu-history=" .. key,
						{ size = "sm", variant = "ghost", icon = "doc", title = "查看飞书历史", key = "history" }
					)
					else nil,
				close = if live
					then btn(
						"",
						"feishu-close=" .. key,
						{ size = "sm", variant = "ghost", icon = "x", title = "关闭 Tern 会话", key = "close" }
					)
					else nil,
			}),
			ui.el("div", { key = "tree-foot", class = "tb-tree-foot" }, {
				btn(menu[1].label, menu[1].id, { size = "sm", variant = "ghost", icon = "terminal" }),
				if available
					then btn("分屏", "feishu-split=" .. key, { size = "sm", variant = "ghost", icon = "layers" })
					else nil,
				if live and not live.parked
					then btn("停靠", "feishu-park=" .. key, { size = "sm", variant = "ghost", icon = "bookmark" })
					else nil,
			}),
		})
	return render_member(s, member, {
		selected = f.sel == key,
		expanded = expanded,
		active = expanded and live and s.focused_pane == live.pane,
		checked = f.selected[key] ~= nil,
		live = if state then { state = state } else nil,
		docked = true,
		switch = if personal then delegate.switch(s) else nil,
		badge = if personal then delegate.unread_badge(s) else nil,
		tags = tags,
		sub = if personal then nil else member.about,
		fold = "feishu-select=" .. key,
		click = (if s.multi_mode then "feishu-multi=" else "feishu-select=") .. key,
		menu = menu,
		tree = tree,
	})
end

local function render_nav_avatar(s: any, m: any, p: any, ic: any?): any
	local st = if type(p.state) == "string" and p.state ~= "" then p.state else nil
	local eff_st = ui_kit.entry_state(p) or st
	local state_cls = if eff_st then (" " .. css_state(eff_st)) else " offline"
	local ic_cls = if ic then (if ic.dir == "out" then " ic-out" else " ic-in") else ""
	local phase_cls = avatar_phase_class(m.key or m.name or "")
	local kids: { any } = { render_avatar_stage(s, m, "sm", eff_st, ic) }
	if eff_st then
		local dot_state = css_state(eff_st)
		local dot_text = if st == "waiting_input"
			then "!"
			elseif st == "exited" or p.unread == "failed" then "×"
			else ""
		table.insert(kids, ui.el("span", { class = "tb-av-dot sm " .. dot_state, text = dot_text }))
	end
	return ui.el("div", { class = "tb-av-wrap tb-wnav-av" .. state_cls .. ic_cls .. phase_cls }, kids)
end

local function render_nav_pane_row(
	s: any,
	p: any,
	depth: number,
	is_last: boolean,
	bots_by_name: { [string]: any },
	ancestor_guides: { string }?,
	stem_tone: string?
): any
	local is_active = s.focused_pane ~= nil and s.focused_pane == p.pane
	local cwd_tail = folder_tail(p.cwd)
	local bot_name = if type(p.bot) == "string" and p.bot ~= "" then p.bot else nil
	local bot_meta = if bot_name then bots_by_name[bot_name] else nil
	local raw_title = if type(p.title) == "string" and p.title ~= "" then p.title else ""
	local short_title = raw_title
	if bot_name and short_title ~= "" then
		local pref = bot_name .. " · "
		if string.sub(short_title, 1, #pref) == pref then short_title = string.sub(short_title, #pref + 1) end
		if short_title == bot_name then short_title = "" end
	end
	if short_title == "" and cwd_tail ~= "" and cwd_tail ~= bot_name then short_title = cwd_tail end
	local primary = bot_name or (if short_title ~= "" then short_title else ("块 #" .. tostring(p.pane)))
	local secondary = if bot_name then short_title else ""
	local full_tip = if secondary ~= "" then (primary .. " · " .. secondary) else primary
	if type(p.cwd) == "string" and p.cwd ~= "" then
		full_tip ..= "\n" .. p.cwd
	end

	local status_node: any? = nil
	if type(p.state) == "string" and p.state ~= "" then
		local st_lbl, st_cls = state_badge(p.state, nil, p.unread)
		status_node = ui.el("span", { class = "tb-wnav-st " .. st_cls, text = st_lbl })
	end
	local ic = if type(s.intercom) == "table" then s.intercom[tostring(p.pane)] else nil
	local dot_cls = if type(p.state) == "string" and p.state ~= "" then ("tb-dot " .. p.state) else "tb-dot"
	local lead_visual = if bot_meta then render_nav_avatar(s, bot_meta, p, ic) else ui.el("span", { class = dot_cls })

	local line_kids: { any } = { ui.el("span", { class = "tb-wnav-name", text = primary }) }
	if secondary ~= "" then table.insert(line_kids, ui.el("span", { class = "tb-wnav-title", text = secondary })) end

	local row = ui.el("div", {
		key = "navp:" .. tostring(p.pane),
		class = "tb-tree-row tb-sess tb-wnav-pane" .. (if is_active then " sel" else ""),
		title = full_tip,
		actions = {
			click = "focus-pane=" .. tostring(p.pane),
			menu = {
				{ id = "focus-pane=" .. tostring(p.pane), label = "聚焦到此块", icon = "eye" },
				{ id = "close-pane=" .. tostring(p.pane), label = "关闭此块", icon = "x", danger = true },
			},
		},
	}, {
		lead_visual,
		ui.el("div", { class = "tb-wnav-line" }, line_kids),
		status_node,
		btn(
			"",
			"close-pane=" .. tostring(p.pane),
			{ size = "sm", variant = "ghost", icon = "x", title = "关闭此块", key = "close" }
		),
	})
	if depth == 0 then return row end
	local flow_cls = if p.state == "working" then " flow" elseif p.state == "waiting_input" then " warn" else ""
	local stem_cls = if stem_tone == "flow" then " stem-flow" elseif stem_tone == "warn" then " stem-warn" else ""
	local guides: { any } = {}
	for i = 1, depth - 1 do
		local g_tone = if ancestor_guides then ancestor_guides[i] else ""
		local g_cls = if g_tone == "flow" then " stem-flow" elseif g_tone == "warn" then " stem-warn" else ""
		table.insert(guides, ui.el("span", { key = "g:" .. tostring(i), class = "tb-wnav-guide" .. g_cls }))
	end
	table.insert(
		guides,
		ui.el("span", {
			key = "arm",
			class = "tb-wnav-arm" .. (if is_last then " last" else "") .. flow_cls .. stem_cls,
		}, {
			ui.el("span", { class = "tb-wnav-pulse" }),
		})
	)
	table.insert(guides, row)
	return ui.el("div", { key = "navw:" .. tostring(p.pane), class = "tb-wnav-branch" }, guides)
end

local function render_window_nav(s: any): any?
	local tabs = s.window_nav
	if type(tabs) ~= "table" or #tabs == 0 then return nil end
	local bots_by_name: { [string]: any } = {}
	for _, b in s.bots or {} do
		bots_by_name[b.name] = b
	end
	local all_panes: { any } = {}
	local by_id: { [number]: any } = {}
	local tab_idx_by_tid: { [number]: number } = {}
	local multi_tab = #tabs > 1
	for idx, tab in tabs do
		tab_idx_by_tid[tab.id] = idx
		for _, p in tab.panes do
			p._tab_id = tab.id
			p._tab_title = tab.title
			p._tab_active = tab.active
			by_id[p.pane] = p
			table.insert(all_panes, p)
		end
	end

	local children_of: { [number]: { any } } = {}
	local roots: { any } = {}
	for _, p in all_panes do
		local pid = if type(p.parent) == "number" then p.parent else nil
		if pid and pid ~= p.pane and by_id[pid] then
			children_of[pid] = children_of[pid] or {}
			table.insert(children_of[pid], p)
		else
			table.insert(roots, p)
		end
	end

	local tone_cache: { [number]: string } = {}
	local tone_visiting: { [number]: boolean } = {}
	local function pick_tone(a: string, b: string): string
		if a == "flow" or b == "flow" then return "flow" end
		if a == "warn" or b == "warn" then return "warn" end
		return ""
	end
	local function subtree_tone(p: any): string
		local cached = tone_cache[p.pane]
		if cached ~= nil then return cached end
		if tone_visiting[p.pane] then return "" end
		tone_visiting[p.pane] = true
		local tone = if p.state == "working" then "flow" elseif p.state == "waiting_input" then "warn" else ""
		local kids = children_of[p.pane]
		if kids then
			for _, k in kids do
				tone = pick_tone(tone, subtree_tone(k))
				if tone == "flow" then break end
			end
		end
		tone_visiting[p.pane] = nil
		tone_cache[p.pane] = tone
		return tone
	end

	local rows: { any } = {}
	local seen: { [number]: boolean } = {}
	local function emit_subtree(p: any, depth: number, is_last: boolean, ancestor_guides: { string }, stem_tone: string)
		if seen[p.pane] then return end
		seen[p.pane] = true
		table.insert(rows, render_nav_pane_row(s, p, depth, is_last, bots_by_name, ancestor_guides, stem_tone))
		local kids = children_of[p.pane]
		if kids then
			local n = #kids
			local suffix_tone: { string } = {}
			suffix_tone[n] = ""
			for i = n - 1, 1, -1 do
				suffix_tone[i] = pick_tone(suffix_tone[i + 1], subtree_tone(kids[i + 1]))
			end
			for i, k in kids do
				local next_guides = table.clone(ancestor_guides)
				if depth > 0 then table.insert(next_guides, stem_tone) end
				emit_subtree(k, depth + 1, i == n, next_guides, suffix_tone[i])
			end
		end
	end

	local has_tree = next(children_of) ~= nil
	if has_tree then
		for _, r in roots do
			emit_subtree(r, 0, true, {}, "")
		end
	elseif multi_tab then
		for idx, tab in tabs do
			local tid = tab.id
			local collapsed = s.nav_collapsed[tid] == true
			local tlabel = "Tab " .. tostring(idx)
			if type(tab.title) == "string" and tab.title ~= "" then
				tlabel ..= " · " .. tab.title
			end
			table.insert(
				rows,
				ui.el("div", {
					key = "navtab:" .. tostring(tid),
					class = "tb-wnav-tab" .. (if tab.active then " active" else ""),
					actions = { click = "toggle-nav-tab=" .. tostring(tid) },
				}, {
					ui.el("span", { class = "tb-wnav-chev", text = if collapsed then "▸" else "▾" }),
					ui.el("span", { class = "tb-wnav-tlabel", text = tlabel }),
					ui.el("span", { class = "tb-wnav-cnt", text = tostring(#tab.panes) }),
				})
			)
			if not collapsed then
				for i, p in tab.panes do
					emit_subtree(p, 0, i == #tab.panes)
				end
			end
		end
	else
		for i, p in all_panes do
			emit_subtree(p, 0, i == #all_panes)
		end
	end

	if #rows == 0 then return nil end
	return ui.el("div", { key = "wnav", class = "tb-wnav" }, {
		ui.node("scroll", { key = "wnav-scroll", gap = "none" }, rows),
	})
end
local function bot_actions(m: bots.BotMeta, live_entry: any?): { any }
	local items: { any } = {}
	if live_entry then
		if live_entry.state == "exited" then
			table.insert(
				items,
				{ id = "chat-here=" .. m.name, label = "重启会话（当前目录）", icon = "redo" }
			)
			table.insert(items, {
				id = "close-pane=" .. tostring(live_entry.pane),
				label = "清理已退出分块",
				icon = "trash",
				danger = true,
			})
		else
			table.insert(
				items,
				{ id = "focus-pane=" .. tostring(live_entry.pane), label = "切到活跃会话", icon = "eye" }
			)
			if live_entry.state == "working" or live_entry.state == "waiting_input" then
				table.insert(
					items,
					{ id = "interrupt-pane=" .. tostring(live_entry.pane), label = "中断 (Ctrl-C)", icon = "stop" }
				)
			end
		end
	end
	table.insert(items, { id = "chat-here=" .. m.name, label = "分屏对话（当前目录）", icon = "folder" })
	table.insert(items, { id = "chat=" .. m.name, label = "在 Bot 目录对话", icon = "terminal" })
	if m.fallback_model then
		table.insert(items, {
			id = "chat-backup=" .. m.name,
			label = "用备用模型新建会话（"
				.. bots.AGENT_LABELS[m.fallback_agent]
				.. " · "
				.. m.fallback_model
				.. "）",
			icon = "plus",
		})
	end
	table.insert(items, { id = "open-history=" .. m.name, label = "历史会话…", icon = "clock" })
	table.insert(items, { id = "avatar=" .. m.name, label = "设置头像…", icon = "user" })
	table.insert(items, { id = "soul=" .. m.name, label = "编辑人设…", icon = "pen" })
	table.insert(items, { id = "mem=" .. m.name, label = "记忆库 & 整理…", icon = "doc" })
	table.insert(items, { id = "skills=" .. m.name, label = "专属技能…", icon = "wand" })
	table.insert(items, { id = "settings=" .. m.name, label = "模型与联动…", icon = "sliders" })
	table.insert(items, { id = "delete=" .. m.name, label = "删除…", icon = "trash", danger = true })
	return items
end

local function apply_bot_order(items: { bots.BotMeta })
	local ok, order = pcall(tern.kv.get, keys.BOT_ORDER)
	if not ok or type(order) ~= "table" then return end
	local rank: { [string]: number } = {}
	for i, name in ipairs(order) do
		if type(name) == "string" then rank[name] = i end
	end
	table.sort(items, function(a, b)
		local ar = rank[a.name] or math.huge
		local br = rank[b.name] or math.huge
		return if ar == br then a.name < b.name else ar < br
	end)
end

local function drag_order(items: { any }, item: string?, index: any): ({ any }?, number?, number?)
	if not item or type(index) ~= "number" or index % 1 ~= 0 or index < 0 or index >= #items then return nil end
	local from
	for i, member in items do
		if is_field(item, "botw:" .. (member.key or member.name)) then
			from = i
			break
		end
	end
	local dest = index + 1
	if not from or from == dest then return nil end
	local ordered = table.clone(items)
	table.insert(ordered, dest, table.remove(ordered, from))
	return ordered, from, dest
end

local function move_bot(s: any, item: string?, index: any)
	if s.multi_mode then return end
	local cloud = s.page == "feishu"
	local items = if cloud then s.feishu.members else s.bots
	local q = if cloud then s.feishu.filter else s.query
	if string.find(q.text, "%S") then return end
	local ordered = drag_order(items, item, index)
	if not ordered then return end
	local order = table.create(#ordered)
	for i, member in ordered do
		order[i] = if cloud then member.open_id else member.name
	end
	if cloud then
		feishu.request(s, { op = "reorder", order = tern.json.array(order) }, function(output)
			if output.status ~= "ready" then s.cx:toast("error", "无法保存顺序", output.message) end
		end)
		return
	end
	local ok, err = pcall(tern.kv.set, keys.BOT_ORDER, tern.json.array(order))
	if not ok then
		s.cx:toast("error", "无法保存 Bot 顺序", tostring(err))
		return
	end
	s.bots = ordered
end

local function reload_bots(s: any, periodic: boolean?, catalog: bots.SkillCatalog?, blob_cx: any?): boolean
	local now = tern.now()
	local next_due = now + 60000
	-- Capture signature before reading files so concurrent changes are picked up on the next tick.
	local prof_sig = bots.profiles_signature()
	local items = bots.list(catalog)
	apply_bot_order(items)
	local watcher: string? = nil
	local cache: { [string]: any } = {}
	local blobs: { [string]: string } = {}
	local cx = blob_cx or s.cx
	for _, m in items do
		if m.watch_failures and (watcher == nil or m.name < watcher) then watcher = m.name end
		if m.avatar_file then
			local prev = s.avatar_cache[m.name]
			local same_file = prev ~= nil and prev.path == m.avatar_file and prev.mime == m.avatar_mime
			local entry = if periodic and same_file then prev else nil
			if not entry or not entry.blob or now >= entry.expires then
				local loaded_blob = avatars.load_blob(cx, m)
				local kept_blob = loaded_blob or (if same_file and prev then prev.blob else nil)
				if not loaded_blob then next_due = math.min(next_due, now + 5000) end
				entry = {
					path = m.avatar_file,
					mime = m.avatar_mime,
					blob = kept_blob,
					expires = now + (if loaded_blob then 5 * 60000 else 5000),
				}
			end
			cache[m.name] = entry
			blobs[m.name] = entry.blob
		end
	end
	s.bots_due = next_due
	s.profiles_sig = prof_sig
	local plist, perr = bots.profile_list()
	local active_p = if perr then nil else select(1, bots.active_profile())
	local changed = not window_state.equal(s.bots, items)
		or not window_state.equal(s.blobs, blobs)
		or not window_state.equal(s.profiles, plist)
		or not window_state.equal(s.active_profile, active_p)
		or s.profile_error ~= perr
	s.bots, s.blobs, s.avatar_cache, s.watcher = items, blobs, cache, watcher
	if not periodic then s.expr_cache = {} end
	s.profiles, s.active_profile, s.profile_error = plist, active_p, perr
	do
		local flat_live: { any } = {}
		for _, entries in (s.live or {}) do
			for _, e in entries do
				table.insert(flat_live, e)
			end
		end
		local prev_sum = s.health_summary
		s.health_diag = bots.diagnose_profiles(flat_live)
		s.health_diag_prof_sig = prof_sig
		s.health_diag_live = window_state.clone_entries(flat_live)
		if not s.tasks or not s.tasks.filters then task_view.init(s) end
		s.health_summary = task_view.board_summary(s, s.health_diag)
		changed = changed or not window_state.equal(prev_sum, s.health_summary)
	end
	if not periodic then
		s.hist = nil
	elseif s.hist then
		local list, total = bots.list_sessions(s.hist.bot, math.huge, s.hist.tsid)
		local history_changed = total ~= s.hist.total or #list ~= #s.hist.list
		for i, rec in list do
			local previous = s.hist.list[i]
			if not previous or previous.path ~= rec.path then
				history_changed = true
				break
			end
		end
		if history_changed then
			s.hist = nil
			changed = true
		end
	end
	if s.sel then
		local found = false
		for _, m in s.bots do
			if m.name == s.sel then
				found = true
				break
			end
		end
		if not found then s.sel = nil end
	end
	if not s.sel and #s.bots > 0 then s.sel = s.bots[1].name end
	return changed
end
local function selected_bot(s: any): bots.BotMeta?
	if not s.sel then return nil end
	for _, m in s.bots do
		if m.name == s.sel then return m end
	end
	return nil
end

local function filter_members(items: { any }, query: string): { any }
	local q = string.lower((string.gsub(query, "^%s*(.-)%s*$", "%1")))
	if q == "" then return items end
	local out = {}
	for _, member in items do
		for _, value in { member.name, member.about, member.remote_name, member.key and member.role } do
			if value and string.find(string.lower(value), q, 1, true) then
				table.insert(out, member)
				break
			end
		end
	end
	return out
end

local function member_query(s: any): tf.Field return if s.page == "feishu" then s.feishu.filter else s.query end

local function dispatch_window(s: any, payload: { [string]: any }, window_key: string?): boolean
	local nonce = tostring(os.time()) .. "-" .. bots.new_session_id()
	payload.window = window_key
	local ok, encoded = pcall(tern.json.encode, payload)
	if not ok or type(encoded) ~= "string" then
		s.cx:toast("error", "Bots", "Failed to encode action")
		return false
	end
	local saved, err = pcall(tern.kv.set, keys.LAUNCH_PREFIX .. nonce, encoded)
	if not saved then
		s.cx:toast("error", "Bots", "Failed to queue action: " .. tostring(err))
		return false
	end
	-- Without an explicit key Tern routes a synchronous key/action handler
	-- back to its originating window; the block's latest view may be elsewhere.
	local opened, problem = pcall(function()
		s.cx:open("tern-bots://action?n=" .. nonce, if window_key then { window = window_key } else nil)
		return true
	end)
	if not opened then
		pcall(tern.kv.set, keys.LAUNCH_PREFIX .. nonce, nil)
		s.cx:toast("error", "Bots", tostring(problem))
	end
	return opened
end

local function set_focus(s: any, field_id: string?)
	s.focus = field_id
	s.focus_req = field_id
	if not field_id then s.cx:frame({ { "focus", (tern.json :: any).null } }) end
end

local function confirm_action(s: any, title: string, detail: string, label: string, run: () -> ())
	s.confirm = { title = title, detail = detail, label = label, run = run, focus = s.focus }
	set_focus(s, nil)
end

local function finish_confirmation(s: any, accepted: boolean)
	local c = s.confirm
	s.confirm = nil
	set_focus(s, c.focus)
	if accepted then c.run() end
end

local function discard_if_dirty(s: any, dirty: boolean, run: () -> ())
	if dirty then
		confirm_action(s, "丢弃未保存的修改？", "继续将丢弃当前草稿。", "丢弃并继续", run)
	else
		run()
	end
end

local function template_icon(tpl: templates.BotTemplate): string? return if tpl.id == "blank" then nil else tpl.icon end

local function new_template_changed(d: any): boolean
	return d.soul.text ~= d.original or d.icon ~= template_icon(templates.find(d.tpl))
end

local function has_unsaved_changes(d: any): boolean
	if not d then return false end
	if d.kind == "feishu-profile" then
		return d.image ~= nil
			or d.reset_avatar == true
			or d.fields["feishu-alias"].text ~= d.member.alias
			or d.fields["feishu-role"].text ~= d.member.role
			or d.fields["feishu-note"].text ~= d.member.note
	end
	if d.kind == "new" then
		return new_template_changed(d) or d.name.text ~= ""
	elseif d.kind == "soul" then
		return d.soul.text ~= d.original
	elseif d.kind == "memory" then
		return d.mem.text ~= d.original or d.new_topic.text ~= ""
	elseif d.kind == "skills" then
		return d.body ~= nil and (d.body.text ~= d.original or (not d.active and d.new_name.text ~= ""))
	elseif d.kind == "profile-save" then
		return d.name.text ~= "" or d.note.text ~= ""
	elseif d.kind == "settings" then
		local original = d.original
		return d.agent ~= original.agent
			or d.model.text ~= (original.model or "")
			or d.fallback.text ~= (d.original_json.fallbackModel or "")
			or d.fallback_agent ~= bots.fallback_agent(d.original_json)
			or d.thinking ~= (original.thinking or "")
			or d.watch_failures ~= original.watch_failures
			or d.auto_tidy ~= original.auto_tidy
			or d.read_only ~= (d.original_json.readOnly == true)
			or d.mcp_mode ~= d.original_mcp_mode
			or (d.mcp_mode == "allowlist" and d.mcps.text ~= d.original_mcps_text)
			or d.dispatch_mode ~= d.original_dispatch_mode
			or (d.dispatch_mode == "list" and not window_state.equal(d.dispatch_targets, d.original_dispatch_targets))
			or d.new_dir.text ~= ""
			or not window_state.equal(d.add_dirs, original.add_dirs)
	end
	return false
end

local function load_editor(s: any, d: any, field_key: string, focus: string): boolean
	local text, err, missing = d.read()
	if err then
		s.cx:toast("error", "无法读取文件", err)
		return false
	end
	d[field_key] = tf.new(text)
	d.original = text
	d.missing = missing
	d.conflict = nil
	s.dialog = d
	set_focus(s, focus)
	return true
end

local function write_document(s: any, write: () -> ...any): (boolean, any)
	local ok, result, err = pcall(write)
	if not ok or result == false then
		s.cx:toast("error", "写入失败", if ok then err else tostring(result))
		return false, nil
	end
	return true, err
end

local function save_editor(s: any, d: any, write: () -> ...any): boolean
	local text, err, missing = d.read()
	if err or text ~= d.original or missing ~= d.missing then
		d.conflict = true
		if err then
			s.cx:toast("error", "无法核对文件，未保存", err)
		else
			s.cx:toast("info", "文件已被修改", "未覆盖磁盘内容。可点击「重新载入」。")
		end
		return false
	end
	return (write_document(s, write))
end

local function open_new_dialog(s: any)
	local tpl = templates.find("blank")
	s.dialog = {
		kind = "new",
		tpl = tpl.id,
		name = tf.new(""),
		soul = tf.new(tpl.soul),
		original = tpl.soul,
		icon = template_icon(tpl),
		err = nil,
	}
	set_focus(s, NEW_NAME_FIELD)
end

local function open_avatar_dialog(s: any, bot_name: string)
	local meta = bots.get_meta(bot_name)
	s.dialog = {
		kind = "avatar",
		bot = bot_name,
		icon = meta.icon,
		picking = false,
		err = nil,
	}
	set_focus(s, nil)
end

local function open_soul_dialog(s: any, bot_name: string)
	load_editor(s, {
		kind = "soul",
		bot = bot_name,
		read = function() return bots.read_soul(bot_name) end,
	}, "soul", EDIT_SOUL_FIELD)
end

local function open_memory_dialog(s: any, bot_name: string, topic: string?)
	load_editor(s, {
		kind = "memory",
		bot = bot_name,
		topic = topic, -- nil = MEMORY.md
		topics = bots.list_memory_topics(bot_name),
		new_topic = tf.new(""),
		read = function()
			if topic then return bots.read_memory_topic(bot_name, topic) end
			return bots.read_memory(bot_name)
		end,
	}, "mem", EDIT_MEM_FIELD)
end

local function save_skill_policy(s: any, d: any, field: string, value: any, detail: string)
	if d.config_error then return end
	confirm_action(s, "变更技能设置？", d.bot .. " · " .. detail, "确认保存", function()
		local policy: any = nil
		local ok = write_document(s, function()
			local json, err = bots.read_json(d.bot)
			if err then return false, err end
			if json.agent ~= d.raw_agent or not window_state.equal(json.skills, d.raw_policy) then
				return false, "技能配置已变化，请重新打开设置后再编辑。"
			end
			policy = if type(json.skills) == "table" then table.clone(json.skills) else {}
			policy[field] = value
			return bots.write_json(d.bot, { skills = policy })
		end)
		if not ok then return end
		d.raw_policy = policy
		d.skill_cfg = bots.read_skill_config({ skills = policy })
		d.resolved = bots.resolve_skills(d.bot, s.focused_cwd, { skills = policy }, d.catalog.shared, d.catalog.packs)
		reload_bots(s, nil, d.catalog)
	end)
end

-- nil selects the first existing skill; "" explicitly opens a new draft.
local function open_skills_dialog(s: any, bot_name: string, skill_name: string?)
	local catalog = bots.scan_skill_catalog()
	local json, config_error = bots.read_json(bot_name)
	local meta = bots.get_meta(bot_name, catalog, json)
	local skills = bots.list_skills(bot_name)
	local active = skill_name or skills[1]
	local d: any = {
		kind = "skills",
		bot = bot_name,
		skills = skills,
		catalog = catalog,
		skill_cfg = meta.skill_config,
		skills_enforced = bots.capabilities(meta.agent).skills,
		config_error = config_error,
		raw_agent = json.agent,
		raw_policy = json.skills,
		resolved = bots.resolve_skills(bot_name, s.focused_cwd, json, catalog.shared, catalog.packs),
	}
	if active and active ~= "" then
		d.active = active
		d.path = bots.skill_path(bot_name, active)
		d.read = function() return bots.read_skill(bot_name, active) end
		if load_editor(s, d, "body", SKILL_BODY_FIELD) or s.dialog then return end
		-- On first open, leave just the tabs. A failed read never produces an editor.
		d.active, d.path, d.read = nil, nil, nil
		s.dialog = d
		set_focus(s, nil)
	else
		d.original = NEW_SKILL_TEXT
		d.body = tf.new(d.original)
		d.new_name = tf.new("")
		s.dialog = d
		set_focus(s, SKILL_NAME_FIELD)
	end
end

local function create_memory_topic(s: any)
	local d = s.dialog
	local topic = string.gsub(d.new_topic.text, "^%s*(.-)%s*$", "%1")
	if topic == "" then
		d.err = "请输入主题文件名"
		return
	end
	if string.sub(topic, -3) ~= ".md" then
		topic ..= ".md"
	end
	discard_if_dirty(s, d.mem.text ~= d.original, function()
		local ok = write_document(
			s,
			function()
				return bots.write_memory_topic(d.bot, topic, "# " .. string.gsub(topic, "%.md$", "") .. "\n\n", true)
			end
		)
		if ok then open_memory_dialog(s, d.bot, topic) end
	end)
end

local function load_settings_models(s: any, d: any, which: string?)
	local agent = which or d.agent
	if d.config_error or d.catalogs[agent] ~= nil then return end
	d.catalogs[agent] = false
	bots.load_models(agent, bots.dir(d.bot), function(models, labels)
		d.model_labels[agent] = labels
		local seen: { [string]: boolean } = {}
		local unique: { string } = {}
		for _, model in models do
			if not seen[model] then
				seen[model] = true
				table.insert(unique, model)
			end
		end
		d.catalogs[agent] = unique
		if s.alive and s.dialog == d then s.cx:render() end
	end)
end

local function dispatch_draft(value: any): (string, { string })
	if value == nil or value == "*" then return "all", {} end
	if type(value) ~= "table" then return "invalid", {} end
	local names: { string } = {}
	for i, name in value do
		if type(i) ~= "number" or i < 1 or i > #value or i % 1 ~= 0 or not bots.valid_name(name) then
			return "invalid", {}
		end
		names[i] = name
	end
	return "list", names
end

local function open_settings_dialog(s: any, bot_name: string)
	local active_p, profile_err = bots.active_profile()
	local json, config_error = bots.read_json(bot_name)
	local meta = bots.get_meta(bot_name, nil, json)
	local dispatch_mode, dispatch_targets = dispatch_draft(json.dispatchAllow)
	local mcp_mode = bots.mcp_policy(meta.agent, meta.mcps)
	if json.mcps ~= nil and mcp_mode == "inherit" then mcp_mode = "legacy" end
	local mcps_text = if meta.mcps then table.concat(meta.mcps, ", ") else ""
	s.dialog = {
		kind = "settings",
		bot = bot_name,
		agent = meta.agent,
		catalogs = {},
		model_labels = {},
		drafts = {},
		model = tf.new(meta.model or ""),
		fallback = tf.new(if type(json.fallbackModel) == "string" then json.fallbackModel else ""),
		fallback_agent = bots.fallback_agent(json),
		model_slot = "model",
		model_page = 1,
		filter_models = false,
		thinking = meta.thinking or "",
		original = meta,
		original_json = json,
		original_profile_id = if profile_err then nil elseif active_p then active_p.id else false,
		config_error = config_error,
		add_dirs = table.clone(meta.add_dirs),
		new_dir = tf.new(""),
		watch_failures = meta.watch_failures,
		auto_tidy = meta.auto_tidy,
		read_only = json.readOnly == true,
		mcp_mode = mcp_mode,
		original_mcp_mode = mcp_mode,
		mcps = tf.new(mcps_text),
		original_mcps_text = mcps_text,
		dispatch_mode = dispatch_mode,
		original_dispatch_mode = dispatch_mode,
		dispatch_targets = table.clone(dispatch_targets),
		original_dispatch_targets = dispatch_targets,
		err = nil,
	}
	set_focus(s, MODEL_FIELD)
	load_settings_models(s, s.dialog)
end

local function set_profile_saving(s: any, d: any?, busy: boolean)
	s.profile_saving = busy
	if d then d.saving = busy end
end

-- One-off Agent/model pick for a new session; bot.json stays untouched.
local function apply_profile_switch(s: any, id: string?, window_arg: string?)
	if s.profile_saving then return end
	set_profile_saving(s, nil, true)
	local started, start_err = pcall(bots.use_profile, id, function(res, err)
		set_profile_saving(s, nil, false)
		if not s.alive then return end
		if err or not res then
			s.cx:toast("error", "切换预设失败", tostring(err))
			s.cx:render()
			return
		end
		reload_bots(s)
		dispatch_window(s, { op = "sync_live" }, window_arg)
		local title = if res.active then "已切换预设 · " .. res.active.name else "已停用预设"
		local detail = if #res.soft_readonly > 0
			then table.concat(res.soft_readonly, "、")
				.. " 在当前 Agent 下为软只读；仅对新会话生效，运行中会话不受影响"
			else "仅对新会话生效，运行中会话不受影响"
		s.cx:toast("info", title, detail)
		s.cx:render()
	end)
	if not started then
		set_profile_saving(s, nil, false)
		s.cx:toast("error", "切换预设失败", tostring(start_err))
		s.cx:render()
	end
end

local function open_profile_save_dialog(s: any)
	reload_bots(s)
	s.dialog = {
		kind = "profile-save",
		name = tf.new(""),
		note = tf.new(""),
		rows = bots.resolve_profile_matrix(nil),
		err = s.profile_error,
	}
	set_focus(s, PROFILE_NAME_FIELD)
end

local function open_history_dialog(s: any, bot_name: string)
	if not bot_name or bot_name == "" then return end
	set_hist_page(s, bot_name, 1)
	s.dialog = {
		kind = "history",
		bot = bot_name,
		query = tf.new(""),
	}
	set_focus(s, HISTORY_QUERY_FIELD)
end

local function flat_live_entries(s: any): { any }
	local out: { any } = {}
	for _, entries in (s.live or {}) do
		for _, e in entries do
			table.insert(out, e)
		end
	end
	return out
end

local function refresh_health_cache(s: any, refresh_tasks: boolean?, periodic: boolean?): boolean
	if not s.tasks or not s.tasks.filters then task_view.init(s) end
	local tasks_changed = if refresh_tasks then tasks.refresh(s) else false
	local flat_live = flat_live_entries(s)
	local cur_prof_sig = s.profiles_sig
	local prev_diag = s.health_diag
	local prev_sum = s.health_summary
	local diag_changed = false
	if
		not periodic
		or not prev_diag
		or s.health_diag_prof_sig ~= cur_prof_sig
		or not window_state.equal(s.health_diag_live, flat_live)
	then
		local next_diag = bots.diagnose_profiles(flat_live)
		diag_changed = not window_state.equal(prev_diag, next_diag)
		s.health_diag = next_diag
		s.health_diag_prof_sig = cur_prof_sig
		s.health_diag_live = window_state.clone_entries(flat_live)
	end
	local sum_changed = false
	if not periodic or tasks_changed or diag_changed or not prev_sum then
		local next_sum = task_view.board_summary(s, s.health_diag)
		sum_changed = not window_state.equal(prev_sum, next_sum)
		s.health_summary = next_sum
	end
	s.health_due = tern.now() + 15000
	return tasks_changed or diag_changed or sum_changed
end

local function evaluate_dispatch_check(d: any)
	if not d then return end
	if d.mode == "rework" then
		d.preflight = nil
		d.candidates = {}
		local impl_bot = d.impl_bot
		if type(impl_bot) == "string" and impl_bot ~= "" and bots.is_bot(impl_bot) then
			local icfg, ierr, iraw, ieff_pid = bots.read_json_for_profile(impl_bot, d.route_profile)
			if ierr then
				d.err = ierr
				d.rework_route = nil
				d.effective_profile_id = ieff_pid
			else
				d.rework_route = bots.resolve_route(icfg, iraw, nil, false, ieff_pid)
				d.effective_profile_id = ieff_pid
			end
			local opts: { any } = {}
			local st, perr = bots.profiles_store()
			if not perr then
				local entries: { { id: string, name: string, active: boolean } } = {
					{ id = "__none__", name = "默认（bot.json）", active = st.active == nil },
				}
				for _, p in (bots.profile_list() or {}) do
					table.insert(entries, { id = p.id, name = p.name, active = p.active })
				end
				for _, e in entries do
					local ecfg, eerr, eraw, eeff = bots.read_json_for_profile(impl_bot, e.id)
					if not eerr then
						local er = bots.resolve_route(ecfg, eraw, nil, false, eeff)
						local mid = team_policy.model_identity(er.model, bots.read_alias_map())
						table.insert(opts, {
							profile_id = e.id,
							profile_name = e.name,
							active = e.active,
							route = er,
							config_no_auto_fallback = mid.known and not er.auto_fallback_enabled,
						})
					end
				end
			end
			d.rework_routes = opts
		else
			d.rework_route = nil
			d.rework_routes = {}
		end
		return
	end
	local rev_bot = d.review_bot
	local impl_bot = d.impl_bot
	if type(rev_bot) ~= "string" or rev_bot == "" or not bots.is_bot(rev_bot) then
		d.preflight = nil
		d.candidates = {}
		return
	end
	local cfg, cerr, raw_cfg, eff_pid = bots.read_json_for_profile(rev_bot, d.route_profile)
	if cerr then
		d.err = cerr
		d.preflight = nil
		d.candidates = {}
		return
	end
	d.err = nil
	local version = if d.version and d.version.text then (string.match(d.version.text, "^%s*(.-)%s*$") or "") else ""
	local task_spec = { require_hard_readonly = d.require_hard_readonly == true }
	local route = bots.resolve_route(cfg, raw_cfg, task_spec, false, eff_pid)
	local impl_model = d.impl_model
	local impl_source = d.impl_model_source or "configured"
	if (not impl_model or impl_model == "") and impl_bot and bots.is_bot(impl_bot) then
		local icfg, ierr, iraw, ieff_pid = bots.read_json_for_profile(impl_bot, d.route_profile)
		if not ierr then
			local iroute = bots.resolve_route(icfg, iraw, nil, false, ieff_pid)
			impl_model = iroute.model
			impl_source = "configured"
		end
	end
	local review_ref = if d.impl_job_id and d.impl_index
		then { job_id = d.impl_job_id, index = d.impl_index, version = if version ~= "" then version else nil }
		else nil
	local alias_map = bots.read_alias_map()
	local pf = team_policy.check_dispatch_preflight(bots.preflight_request_for_route(route, task_spec, {
		task_type = "review",
		independent_review = true,
		skip_ref_check = review_ref == nil,
		review_of = review_ref,
		version = if version ~= "" then version else nil,
		impl_bot = impl_bot,
		impl_model = impl_model,
		impl_model_source = impl_source,
		impl_model_chain = d.impl_model_chain,
		bot = rev_bot,
		alias_map = alias_map,
		profile_id = eff_pid,
	}))
	d.preflight = pf
	d.effective_profile_id = eff_pid
	d.candidates = if impl_bot
		then bots.candidate_routes(impl_bot, rev_bot, {
			review_of = review_ref,
			version = if version ~= "" then version else nil,
			impl_model = impl_model,
			impl_model_source = impl_source,
			impl_model_chain = d.impl_model_chain,
			require_hard_readonly = d.require_hard_readonly == true or route.read_only_intent,
			skip_ref_check = review_ref == nil,
			alias_map = alias_map,
		})
		else {}
end

local function refresh_profiles_if_changed(s: any): boolean
	if bots.profiles_signature() == s.profiles_sig then return false end
	local changed = reload_bots(s, true)
	local d = s.dialog
	if d and d.kind == "profile-manage" then
		local has_selected = false
		if d.selected then
			for _, p in (s.profiles or {}) do
				if p.id == d.selected then
					has_selected = true
					break
				end
			end
		end
		local next_sel = if has_selected
			then d.selected
			elseif s.active_profile then s.active_profile.id
			elseif s.profiles and #s.profiles > 0 then s.profiles[1].id
			else nil
		d.selected = next_sel
		d.rows = if next_sel then bots.resolve_profile_matrix(next_sel) else bots.resolve_profile_matrix("")
		d.err = s.profile_error
		changed = true
	elseif d and d.kind == "health-check" then
		local diag = s.health_diag
		local has_selected = d.selected_profile == "__none__"
		if not has_selected and diag and diag.profiles then
			for _, p in diag.profiles do
				if p.id == d.selected_profile then
					has_selected = true
					break
				end
			end
		end
		if not has_selected then d.selected_profile = if diag and diag.active_id then diag.active_id else "__none__" end
		if d.tab == "dispatch" then evaluate_dispatch_check(d) end
		changed = true
	end
	return changed
end

local function pick_default_pair(s: any): (string?, string?)
	local impl_bot, rev_bot = nil, nil
	for _, m in (s.bots or {}) do
		local rk = delivery_lib.explicit_role({ role = m.role })
		if rk == "implement" and not impl_bot then
			impl_bot = m.name
		elseif rk == "review" and not rev_bot then
			rev_bot = m.name
		end
	end
	if not impl_bot and s.bots and s.bots[1] then impl_bot = s.bots[1].name end
	if not rev_bot and s.bots then
		for _, m in s.bots do
			if m.name ~= impl_bot then
				rev_bot = m.name
				break
			end
		end
	end
	return impl_bot, rev_bot
end

local function open_health_check_dialog(s: any, tab: string?, profile_id: string?)
	refresh_health_cache(s, true)
	local diag = s.health_diag
	local chosen = profile_id or (if diag and diag.active_id then diag.active_id else "__none__")
	local impl_bot, rev_bot = pick_default_pair(s)
	local d: any = {
		kind = "health-check",
		tab = if tab == "dispatch" or tab == "deliveries" then tab else "profiles",
		selected_profile = chosen,
		mode = "review",
		impl_bot = impl_bot,
		review_bot = rev_bot,
		impl_job_id = nil,
		impl_index = nil,
		impl_model = nil,
		impl_model_source = "configured",
		impl_model_chain = nil,
		route_profile = nil,
		require_hard_readonly = true,
		version = tf.new(""),
		prompt = tf.new(""),
	}
	evaluate_dispatch_check(d)
	s.dialog = d
	set_focus(s, nil)
end

local function open_dispatch_check_dialog(s: any, opts: any)
	refresh_health_cache(s, false)
	local def_impl, def_rev = pick_default_pair(s)
	local mode = if opts.mode == "rework" then "rework" else "review"
	local d: any = {
		kind = "dispatch-check",
		mode = mode,
		source_job_id = opts.source_job_id,
		source_index = opts.source_index,
		source_version = opts.source_version,
		impl_job_id = opts.impl_job_id,
		impl_index = opts.impl_index,
		impl_bot = opts.impl_bot or def_impl,
		review_bot = opts.review_bot or def_rev,
		impl_model = opts.impl_model,
		impl_model_source = opts.impl_model_source or "configured",
		impl_model_chain = opts.impl_model_chain,
		cwd = opts.cwd or s.focused_cwd,
		route_profile = opts.route_profile,
		require_hard_readonly = opts.require_hard_readonly ~= false,
		-- Rework starts with a blank target_version so the new artifact version is distinct from source_version.
		version = tf.new(if mode == "rework" then "" else (opts.version or "")),
		prompt = tf.new(opts.prompt or ""),
	}
	evaluate_dispatch_check(d)
	s.dialog = d
	set_focus(s, DCHECK_PROMPT_FIELD)
end

local function collect_handoff_targets(s: any): { handoff.TargetCandidate }
	local out: { handoff.TargetCandidate } = {}
	for name, entries in (s.live or {}) do
		if type(entries) == "table" then
			for _, e in entries do
				if type(e) == "table" and type(e.pane) == "number" then
					table.insert(out, {
						pane = e.pane,
						bot = if type(e.bot) == "string" and e.bot ~= "" then e.bot else name,
						cwd = if type(e.cwd) == "string" then e.cwd else nil,
						state = if type(e.state) == "string" then e.state else nil,
						busy = e.busy == true,
						parked = e.parked == true,
						dispatch = e.dispatch == true,
						tab = if type(e.tab) == "number" then e.tab else nil,
						model = if type(e.model) == "string" then e.model else nil,
						agent = if type(e.agent) == "string" then e.agent else nil,
					})
				end
			end
		end
	end
	return out
end

local function find_git_summary_for_cwd(s: any, cwd: string?): handoff.GitSummary?
	local norm = handoff.normalize_project_path(cwd)
	if not norm then return nil end
	for _, entries in (s.live or {}) do
		if type(entries) == "table" then
			for _, e in entries do
				if type(e) == "table" and handoff.normalize_project_path(e.cwd) == norm and type(e.git) == "table" then
					local g = e.git
					return {
						branch = if type(g.branch) == "string" then g.branch else nil,
						files = tonumber(g.files),
						adds = tonumber(g.adds),
						dels = tonumber(g.dels),
						-- Live git status reflects the working tree, not proven task attribution.
						attribution = "unconfirmed",
					}
				end
			end
		end
	end
	return nil
end

local function find_handoff_target(targets: { handoff.TargetCandidate }, pane: number?): handoff.TargetCandidate?
	if pane == nil then return nil end
	for _, t in targets do
		if t.pane == pane then return t end
	end
	return nil
end

local function sync_handoff_fields(d: any)
	if not d or not d.draft or not d.tf_fields then return end
	for _, f in d.draft.fields do
		local fld = d.tf_fields[f.key]
		if fld then handoff.set_field_value(d.draft, f.key, fld.text) end
	end
end

local function refresh_task_for_handoff(s: any, job_id: string, index: number): any?
	local td = s.tasks
	if td and td.cache then
		local existing = task_view.locate(s, job_id, index)
		if existing and existing.job and existing.job.source and td.cache[existing.job.source] then
			td.cache[existing.job.source].checked_at = nil
		end
		pcall(task_view.refresh, s)
	end
	return task_view.locate(s, job_id, index)
end

local function sort_handoff_targets(draft: handoff.Draft, targets: { handoff.TargetCandidate })
	table.sort(targets, function(a: handoff.TargetCandidate, b: handoff.TargetCandidate)
		local ok_a = handoff.check_target(draft, a).ok
		local ok_b = handoff.check_target(draft, b).ok
		if ok_a ~= ok_b then return ok_a end
		local norm_src = handoff.normalize_project_path(draft.project)
		local same_a = norm_src ~= nil and handoff.normalize_project_path(a.cwd) == norm_src
		local same_b = norm_src ~= nil and handoff.normalize_project_path(b.cwd) == norm_src
		if same_a ~= same_b then return same_a end
		return a.pane < b.pane
	end)
end

local function open_handoff_dialog(s: any, row: any)
	local latest = refresh_task_for_handoff(s, row.job_id, row.index) or row
	local draft = handoff.build_draft(latest, find_git_summary_for_cwd(s, latest.cwd), {
		all_rows_by_key = if s.tasks then s.tasks.by_key else nil,
		now = os.time(),
	})
	local tf_fields: { [string]: tf.Field } = {}
	for _, f in draft.fields do
		tf_fields[f.key] = tf.new(f.value)
	end
	local targets = collect_handoff_targets(s)
	sort_handoff_targets(draft, targets)
	local picked_pane: number? = if #targets > 0 then targets[1].pane else nil
	s.dialog = {
		kind = "handoff",
		draft = draft,
		tf_fields = tf_fields,
		targets = targets,
		target_pane = picked_pane,
		err = nil,
	}
	set_focus(s, nil)
end

local function recheck_handoff_dialog(s: any, d: any)
	sync_handoff_fields(d)
	local latest = refresh_task_for_handoff(s, d.draft.job_id, d.draft.index)
	d.draft.freshness = handoff.recheck_freshness(d.draft, latest, if s.tasks then s.tasks.by_key else nil)
	if d.draft.confirmed_recheck_fp and d.draft.confirmed_recheck_fp ~= d.draft.freshness.fingerprint then
		d.draft.confirmed_recheck_fp = nil
	end
	d.targets = collect_handoff_targets(s)
	sort_handoff_targets(d.draft, d.targets)
	if d.target_pane and not find_handoff_target(d.targets, d.target_pane) then
		d.target_pane = if #d.targets > 0 then d.targets[1].pane else nil
	end
	d.err = nil
end

local function render_health_strip(s: any): any
	local sum = s.health_summary
	if not sum then return nil end
	local tone = sum.shield_tone or "ok"
	local label = sum.review_label or "审查受限"
	local pending = sum.pending_accept or 0
	local blockers = sum.blocker_count or 0
	local blocker_items = sum.open_blocker_items or 0
	local expanded = s.health_expanded == true
	local strip = ui.el("button", {
		key = "health-strip",
		class = "tb-health-strip " .. tone .. (if expanded then " open" else ""),
		title = "展开或收起审查健康状态、风险与待办（"
			.. tostring(blockers)
			.. " 任务 / "
			.. tostring(blocker_items)
			.. " 项未关闭阻塞；不受任务筛选/分页影响）",
		actions = { click = "health-strip-toggle" },
	}, {
		ui.node("icon", { name = "shield" }),
		ui.el("span", { class = "tb-health-label", text = label }),
		ui.el("span", { class = "tb-health-meta", text = "待验 " .. tostring(pending) }),
		ui.el("span", {
			class = "tb-health-meta" .. (if blocker_items > 0 or blockers > 0 then " err" else ""),
			text = "阻塞 " .. tostring(blockers) .. "·" .. tostring(blocker_items) .. "项",
		}),
		ui.el("span", { class = "tb-health-chev", text = if expanded then "▾" else "▸" }),
	})
	if not expanded then return strip end

	local kids: { any } = {}
	local shown_risks = 0
	for i, r in (sum.risks or {}) do
		if shown_risks >= 6 then break end
		shown_risks += 1
		table.insert(
			kids,
			ui.el("button", {
				key = "hrisk:" .. tostring(i),
				class = "tb-health-item " .. r.tone,
				title = r.detail,
				actions = { click = "health-check-open=profiles" },
			}, {
				ui.el("span", { class = "tb-health-item-k", text = r.label }),
				ui.el("span", { class = "tb-health-item-d", text = r.detail }),
			})
		)
	end
	local shown_todos = 0
	for i, t in (sum.todos or {}) do
		if shown_todos >= 6 then break end
		shown_todos += 1
		table.insert(
			kids,
			ui.el("button", {
				key = "htodo:" .. tostring(i),
				class = "tb-health-item " .. t.tone,
				title = t.bot .. " · " .. t.label .. " · " .. t.detail,
				actions = { click = "health-goto-task=" .. t.key },
			}, {
				ui.el("span", { class = "tb-health-item-k", text = t.bot .. " · " .. t.label }),
				ui.el("span", { class = "tb-health-item-d", text = t.detail }),
			})
		)
	end
	if shown_risks == 0 and shown_todos == 0 then
		table.insert(
			kids,
			ui.el("div", { class = "tb-note", text = "当前预设审查可用，无待验收或阻塞项。" })
		)
	end
	table.insert(
		kids,
		ui.el("div", { key = "hfoot", class = "tb-health-foot" }, {
			btn("完整诊断…", "health-check-open=profiles", { size = "sm", variant = "ghost", icon = "shield" }),
			btn("派单预检…", "health-check-open=dispatch", { size = "sm", variant = "ghost", icon = "check" }),
		})
	)
	return ui.el("div", { key = "health-box", class = "tb-health-box" }, {
		strip,
		ui.node("scroll", { key = "health-drawer", class = "tb-health-drawer" }, kids),
	})
end

local function render_preflight_summary(d: any): { any }
	local pf = d.preflight
	local out: { any } = {}
	if d.err then
		table.insert(out, ui.el("div", { class = "tb-err", text = d.err }))
		return out
	end
	if not pf then
		table.insert(
			out,
			ui.el("div", { class = "tb-note", text = "请选择实现与审查 Bot 后查看预检结果。" })
		)
		return out
	end
	local tone = if pf.allowed then "ok" elseif pf.status == "unverified" then "warn" else "err"
	local badge_text = if pf.allowed
		then "通过预检（正常派单静默）"
		elseif pf.status == "unverified" then "待核实（已拒绝独立送审）"
		else "冲突拒绝（不启动执行块）"
	table.insert(
		out,
		ui.el("div", { key = "pf-head", class = "tb-health-verdict " .. tone }, {
			ui.el(
				"span",
				{ class = "tb-label", text = tostring(d.impl_bot or "?") .. " → " .. tostring(d.review_bot or "?") }
			),
			ui.el("span", { class = "tb-badge tb-delivery-badge " .. tone, text = badge_text }),
		})
	)
	if pf.code then
		table.insert(
			out,
			ui.el("div", {
				class = "tb-note tb-wrap",
				text = "拦截码：" .. pf.code .. " · 路线：" .. tostring(pf.profile_id or "默认"),
			})
		)
	end
	table.insert(out, ui.el("div", { class = "tb-note tb-wrap", text = "权限：" .. pf.enforcement_note }))
	for _, reason in (pf.reasons or {}) do
		table.insert(out, ui.el("div", { class = "tb-err", text = "• " .. reason }))
	end
	local cands = d.candidates or {}
	if #cands > 0 then
		table.insert(
			out,
			ui.el("span", {
				class = "tb-label",
				text = "合格一次性候选路线（不修改全局默认，不自动跨账号）",
			})
		)
		local chips: { any } = {}
		for _, c in cands do
			local selected = (d.route_profile == c.profile_id) or (d.route_profile == nil and c.active)
			table.insert(
				chips,
				ui.el("button", {
					key = "droute:" .. c.profile_id,
					class = "tb-tpl-chip" .. (if selected then " on" else ""),
					title = tostring(c.impl_model or "?") .. " → " .. tostring(c.review_model or "?"),
					actions = { click = "dcheck-route=" .. c.profile_id },
				}, {
					ui.el("span", { text = c.profile_name .. (if c.active then " (当前)" else "") }),
				})
			)
		end
		table.insert(out, ui.el("div", { class = "tb-mem-tabs" }, chips))
	elseif not pf.allowed then
		table.insert(
			out,
			ui.el("div", {
				class = "tb-note tb-wrap",
				text = "暂无合格的候选预设路线，请先在管理预设中补齐异模型审查配置。",
			})
		)
	end
	for _, cond in (pf.conditions or {}) do
		table.insert(out, ui.el("div", { class = "tb-note tb-wrap", text = "条件：" .. cond }))
	end
	for _, step in (pf.next_steps or {}) do
		table.insert(out, ui.el("div", { class = "tb-note tb-wrap", text = "建议：" .. step }))
	end
	return out
end

local function open_profile_manage_dialog(s: any, selected_id: string?)
	reload_bots(s)
	local chosen = selected_id
	if not chosen and s.active_profile then chosen = s.active_profile.id end
	if not chosen and s.profiles and #s.profiles > 0 then chosen = s.profiles[1].id end
	s.dialog = {
		kind = "profile-manage",
		selected = chosen,
		rows = if chosen then bots.resolve_profile_matrix(chosen) else bots.resolve_profile_matrix(""),
		err = s.profile_error,
	}
	set_focus(s, nil)
end

local function open_launch_dialog(s: any, bot_name: string, where: string)
	local json, config_error = bots.read_json(bot_name)
	if config_error then
		s.cx:toast("error", "无法读取配置", config_error)
		return
	end
	local meta = bots.get_meta(bot_name, nil, json)
	local blocked: { [string]: string } = {}
	for _, agent in bots.AGENTS do
		local perr = bots.agent_policy_error(json, agent)
		if perr then blocked[agent] = perr end
	end
	s.dialog = {
		kind = "launch",
		bot = bot_name,
		where = where,
		agent = meta.agent,
		blocked = blocked,
		catalogs = {},
		model_labels = {},
		model = tf.new(meta.model or ""),
		model_page = 1,
		filter_models = false,
		err = nil,
	}
	set_focus(s, LAUNCH_FIELD)
	load_settings_models(s, s.dialog)
end

local function close_dialog(s: any)
	s.dialog = nil
	set_focus(s, nil)
end

local function submit_profile_save_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "profile-save" or d.saving or s.profile_saving then return end
	local name = string.gsub(d.name.text, "^%s*(.-)%s*$", "%1")
	local note = string.gsub(d.note.text, "^%s*(.-)%s*$", "%1")
	if name == "" then
		d.err = "请输入预设名称（如：公司 · 备用、个人 · 省流）"
		return
	end
	d.err = nil
	set_profile_saving(s, d, true)
	local started, start_err = pcall(
		bots.save_profile,
		nil,
		name,
		if note ~= "" then note else nil,
		true,
		function(saved_id, active_p, soft, err)
			set_profile_saving(s, d, false)
			if not s.alive then return end
			if err then
				if s.dialog == d then
					d.err = tostring(err)
				else
					s.cx:toast("error", "保存预设失败", tostring(err))
				end
				s.cx:render()
				return
			end
			reload_bots(s)
			dispatch_window(s, { op = "sync_live" }, nil)
			if s.dialog == d then close_dialog(s) end
			local label = if active_p then active_p.name else name
			local detail = if soft and #soft > 0
				then "已保存并启用（" .. table.concat(soft, "、") .. " 为软只读）"
				else "已保存并启用（ID：" .. tostring(saved_id) .. "）"
			s.cx:toast("info", "预设已保存 · " .. label, detail)
			s.cx:render()
		end
	)
	if not started then
		set_profile_saving(s, d, false)
		if s.dialog == d then
			d.err = tostring(start_err)
		else
			s.cx:toast("error", "保存预设失败", tostring(start_err))
		end
		s.cx:render()
	end
end

local function submit_launch_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "launch" then return end
	local model = string.gsub(d.model.text, "^%s*(.-)%s*$", "%1")
	local payload = {
		op = if d.where == "here" then "chat_here" else "chat",
		bot = d.bot,
		agent = d.agent,
		model = if model ~= "" then model else nil,
		pick = true,
	}
	s.sel = d.bot
	close_dialog(s)
	dispatch_window(s, payload, s.window)
end

local function request_close_dialog(s: any, after_close: (() -> ())?)
	discard_if_dirty(s, has_unsaved_changes(s.dialog), function()
		close_dialog(s)
		if after_close then after_close() end
	end)
end

local function delete_document(s: any, target: string, remove: () -> boolean): boolean
	local ok, removed = pcall(remove)
	if not ok or not removed then
		s.cx:toast("error", "删除失败", if ok then target else tostring(removed))
		return false
	end
	s.cx:toast("info", "已删除 " .. target)
	return true
end

local function submit_new_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "new" then return end
	local name = string.gsub(d.name.text, "^%s*(.-)%s*$", "%1")
	local tpl = templates.find(d.tpl)
	local called, ok, err = pcall(bots.create, name, d.soul.text, d.icon, tpl.skills)
	if not called then
		s.cx:toast("error", "写入失败", tostring(ok))
		return
	end
	if not ok then
		d.err = err or "Create failed"
		return
	end
	reload_bots(s)
	s.sel = name
	close_dialog(s)
	s.cx:toast("info", "已创建 " .. name, "~/bots/" .. name)
end

local function submit_soul_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "soul" then return end
	if not save_editor(s, d, function() bots.write_soul(d.bot, d.soul.text) end) then return end
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存人设", d.bot .. "/SOUL.md")
end

local function submit_memory_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "memory" then return end
	local saved = save_editor(s, d, function()
		if d.topic then return bots.write_memory_topic(d.bot, d.topic, d.mem.text) end
		bots.write_memory(d.bot, d.mem.text)
	end)
	if not saved then return end
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存记忆", if d.topic then d.bot .. "/memory/" .. d.topic else d.bot .. "/MEMORY.md")
end

local function submit_skill_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "skills" or not d.body then return end
	if d.active then
		if not save_editor(s, d, function() return bots.write_skill(d.bot, d.active, d.body.text) end) then return end
	else
		if not string.find(d.new_name.text, "%S") then
			d.err = "请输入技能名（例如：code-audit）"
			return
		end
		local ok, name = write_document(s, function() return bots.create_skill(d.bot, d.new_name.text, d.body.text) end)
		if not ok then return end
		d.active = name
		d.path = bots.skill_path(d.bot, name)
		d.read = function() return bots.read_skill(d.bot, name) end
		d.skills = bots.list_skills(d.bot)
	end
	d.original, d.missing, d.conflict, d.err = d.body.text, false, nil, nil
	local catalog = d.catalog
	d.resolved = bots.resolve_skills(d.bot, s.focused_cwd, nil, catalog.shared, catalog.packs)
	set_focus(s, SKILL_BODY_FIELD)
	reload_bots(s, nil, catalog)
	s.cx:toast("info", "已保存技能", d.path)
	-- Saved either way; for Pi bots, Pi's own parser then says whether Pi will load it. Only the
	-- latest save of this file counts, across reopened dialogs.
	local path, text = d.path, d.body.text
	s.skill_check_seq = s.skill_check_seq or {}
	local seq = (s.skill_check_seq[path] or 0) + 1
	s.skill_check_seq[path] = seq
	if bots.get_meta(d.bot, catalog).agent ~= "pi" then return end
	bots.check_skill(text, function(reason)
		if not s.alive or s.skill_check_seq[path] ~= seq then return end
		-- Another panel may have saved this file since; only report on what is still on disk.
		local ok, now = pcall(tern.fs.read, path, math.max(1, #text))
		if not ok or now ~= text then return end
		if reason then s.cx:toast("error", "Pi 不会加载这个技能", reason) end
		if s.dialog ~= d or d.path ~= path then return end
		if reason and d.body.text == text then
			d.err = "Pi 不会加载这个技能："
				.. reason
				.. "。请在开头 --- 区块里把 description 写成非空文字"
		elseif not reason and d.err and string.sub(d.err, 1, #"Pi 不会加载") == "Pi 不会加载" then
			d.err = nil
		end
		s.cx:render()
	end)
end

local PERMISSION_FIELDS = { "agent", "readOnly", "mcps", "addDirs", "dispatchAllow", "skills" }

local function submit_settings_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "settings" or d.config_error or d.saving or s.profile_saving then return end
	d.err = nil
	local original, json = d.original, d.original_json
	local patch: { [string]: any } = {}
	local changes: { string } = {}
	local caps = bots.capabilities(d.agent)
	local model = string.gsub(d.model.text, "^%s*(.-)%s*$", "%1")
	if d.agent ~= original.agent then
		patch.agent = d.agent
		table.insert(
			changes,
			"Agent 由 " .. bots.AGENT_LABELS[original.agent] .. " 切换至 " .. bots.AGENT_LABELS[d.agent]
		)
	end
	if d.model.text ~= (original.model or "") then patch.model = if model ~= "" then model else tern.json.null end
	local fallback = string.gsub(d.fallback.text, "^%s*(.-)%s*$", "%1")
	local cross = d.fallback_agent ~= d.agent
	if fallback ~= "" and fallback == model and not cross then
		d.err = "备用模型不能与默认模型相同。"
		return
	end
	if fallback ~= "" and cross then
		local perr = bots.agent_policy_error(
			{ agent = d.agent, readOnly = d.read_only, mcps = json.mcps, skills = json.skills },
			d.fallback_agent
		)
		if perr then
			d.err = "备用 " .. perr
			return
		end
	end
	local stored_agent = if bots.AGENT_LABELS[json.fallbackAgent] then json.fallbackAgent else nil
	local next_agent = if cross and fallback ~= "" then d.fallback_agent else nil
	if next_agent ~= stored_agent then patch.fallbackAgent = next_agent or tern.json.null end
	if fallback ~= "" and model == "" then
		d.err = "配置备用模型前请先填写默认模型。"
		return
	end
	if d.fallback.text ~= (json.fallbackModel or "") then
		patch.fallbackModel = if fallback ~= "" then fallback else tern.json.null
	end
	if d.agent == "omp" and d.thinking ~= (original.thinking or "") then
		patch.thinking = if d.thinking ~= "" then d.thinking else tern.json.null
	end
	if d.watch_failures ~= original.watch_failures then patch.watchFailures = d.watch_failures end
	if d.auto_tidy ~= original.auto_tidy then patch.autoTidy = d.auto_tidy end
	if not window_state.equal(d.add_dirs, original.add_dirs) then
		patch.addDirs = tern.json.array(d.add_dirs)
		table.insert(
			changes,
			"额外工作区将设为 " .. (if #d.add_dirs == 0 then "无" else table.concat(d.add_dirs, "、"))
		)
	end
	if d.read_only ~= (json.readOnly == true) then
		patch.readOnly = d.read_only
		table.insert(changes, if d.read_only then "开启只读工具限制" else "关闭只读工具限制")
	end
	if d.mcp_mode ~= d.original_mcp_mode or (d.mcp_mode == "allowlist" and d.mcps.text ~= d.original_mcps_text) then
		if d.mcp_mode == "allowlist" then
			local list = bots.read_mcps({ mcps = string.split(d.mcps.text, ",") }) or {}
			if #list == 0 then
				d.err = "请输入至少一个 MCP 名称，或选择继承默认。"
				return
			end
			patch.mcps = tern.json.array(list)
			table.insert(changes, "MCP 白名单将设为 " .. table.concat(list, "、"))
		elseif d.mcp_mode == "disabled" then
			patch.mcps = tern.json.array()
			table.insert(changes, "禁用全部 MCP")
		else
			patch.mcps = tern.json.null
			table.insert(changes, "MCP 将继承 Agent 默认")
		end
	end
	if
		d.dispatch_mode ~= d.original_dispatch_mode
		or (d.dispatch_mode == "list" and not window_state.equal(d.dispatch_targets, d.original_dispatch_targets))
	then
		local label: string
		if d.dispatch_mode == "list" then
			patch.dispatchAllow = tern.json.array(d.dispatch_targets)
			label = if #d.dispatch_targets == 0
				then "禁止转派"
				else "仅允许转派给 " .. table.concat(d.dispatch_targets, "、")
		else
			patch.dispatchAllow = "*"
			label = "允许转派给所有 Bot，仍受自派、循环和层级限制"
		end
		table.insert(changes, label)
	end
	if next(patch) == nil then
		close_dialog(s)
		return
	end
	local projected = table.clone(json)
	for key, value in patch do
		if key ~= "agent" then projected[key] = if value == tern.json.null then nil else value end
	end
	local policy_err = bots.agent_policy_error(projected, d.agent)
	if policy_err then
		d.err = policy_err .. "。请先在支持的 Agent 上调整相关限制。"
		return
	end
	if patch.readOnly == true and not caps.read_only then
		d.err = "当前 Agent 无法应用只读工具限制。"
		return
	end
	if patch.addDirs and #d.add_dirs > 0 and not caps.add_dirs then
		d.err = "当前 Agent 无法使用额外工作区。"
		return
	end
	if patch.mcps ~= nil and patch.mcps ~= tern.json.null and bots.mcp_policy(d.agent, patch.mcps) ~= d.mcp_mode then
		d.err = "当前 Agent 无法应用所选 MCP 策略。"
		return
	end
	if patch.agent then
		if caps.read_only and d.read_only then table.insert(changes, "新 Agent 将使用只读工具限制") end
		if caps.add_dirs and #d.add_dirs > 0 then
			table.insert(changes, "新 Agent 将使用额外工作区 " .. table.concat(d.add_dirs, "、"))
		end
		if d.agent == "agy" and bots.read_skill_config(projected).mode ~= "inherit" then
			table.insert(
				changes,
				"AGY 以 YOLO 启动，技能限制仅作为首条消息里的技能清单，不是硬限制"
			)
		end
		local projected_mcps = bots.read_mcps(projected)
		local mode = bots.mcp_policy(d.agent, projected_mcps)
		if mode == "allowlist" then
			table.insert(changes, "新 Agent 的 MCP 白名单为 " .. table.concat(projected_mcps or {}, "、"))
		elseif mode == "disabled" then
			table.insert(changes, "新 Agent 将禁用全部 MCP")
		end
	end
	local function finish_save()
		if patch.autoTidy ~= nil then dispatch_window(s, { op = "sync_schedule" }, nil) end
		reload_bots(s)
		if s.dialog == d then close_dialog(s) end
		s.cx:toast("info", "已保存配置", d.bot)
	end
	local function validate_before_write(): (boolean, string?)
		if bots.has_model_key(patch) then
			if d.original_profile_id == nil then
				return false, "打开设置时无法确认当前预设，请重新打开设置后再编辑。"
			end
			local cur_p, perr = bots.active_profile()
			if perr then return false, perr end
			local cur_pid: any = if cur_p then cur_p.id else false
			if cur_pid ~= d.original_profile_id then
				return false, "激活的预设已变化，请重新打开设置后再编辑。"
			end
		end
		local current, err = bots.read_json(d.bot)
		if err then return false, err end
		for key in patch do
			if not window_state.equal(current[key], json[key]) then
				return false, "配置已变化，请重新打开设置后再编辑。"
			end
		end
		if #changes > 0 then
			for _, key in PERMISSION_FIELDS do
				if not window_state.equal(current[key], json[key]) then
					return false, "权限配置已变化，请重新打开设置后再确认。"
				end
			end
		end
		return true, nil
	end
	local function save()
		if d.saving or s.profile_saving then return end
		if bots.has_model_key(patch) then
			local valid_ok, valid_pass, valid_err = pcall(validate_before_write)
			if not valid_ok or not valid_pass then
				s.cx:toast("error", "写入失败", if valid_ok then valid_err else tostring(valid_pass))
				return
			end
			set_profile_saving(s, d, true)
			local guard: bots.WriteGuard = {
				expected_profile_id = d.original_profile_id,
				original_json = json,
				permission_fields = if #changes > 0 then PERMISSION_FIELDS else nil,
			}
			local started, start_err = pcall(bots.write_json_async, d.bot, patch, function(saved, werr)
				set_profile_saving(s, d, false)
				if not s.alive then return end
				if not saved then
					s.cx:toast("error", "写入失败", tostring(werr))
					s.cx:render()
					return
				end
				finish_save()
				s.cx:render()
			end, guard)
			if not started then
				set_profile_saving(s, d, false)
				s.cx:toast("error", "写入失败", tostring(start_err))
				s.cx:render()
			end
			return
		end
		local saved = write_document(s, function()
			local ok_v, verr = validate_before_write()
			if not ok_v then return false, verr end
			return bots.write_json(d.bot, patch)
		end)
		if not saved then return end
		finish_save()
	end
	if #changes > 0 then
		confirm_action(s, "确认权限变更？", d.bot .. "\n" .. table.concat(changes, "\n"), "确认保存", save)
	else
		save()
	end
end

local function find_lead_bot(s: any): bots.BotMeta?
	for _, m in s.bots do
		if m.role == "统筹" then return m end
	end
	return nil
end

local function effective_multi_dispatch(s: any): string
	local lead = find_lead_bot(s)
	if lead and s.multi_dispatch ~= "broadcast" and not next(s.feishu.selected) then return "squad" end
	return "broadcast"
end

local function collect_multi_targets(s: any, exclude_name: string?): { string }
	local out: { string } = {}
	for _, m in s.bots do
		if s.multi[m.name] and m.name ~= exclude_name then table.insert(out, m.name) end
	end
	return out
end

local function feishu_error(s: any, title: string, output: any)
	s.cx:toast("error", title, output.message or "请刷新飞书名册后重试。")
end

local function feishu_layout(s: any, member: any, action: string, window_key: string?)
	feishu.request(s, { op = "open", target = feishu.target(member) }, function(output)
		if output.status ~= "ready" then
			feishu_error(s, "飞书单聊", output)
			return
		end
		-- Only the block's host can look up live panes outside this window.
		local tracked = tern.kv.get(keys.FEISHU_PANES)
		local candidate = if type(tracked) == "table" then tracked[output.session] else nil
		local live_pane: number? = nil
		if type(candidate) == "number" then
			for _, pane in tern.pane.list() do
				if pane.pane == candidate and pane.exited == nil then
					live_pane = candidate
					break
				end
			end
		end
		dispatch_window(s, {
			op = "feishu_open",
			session = output.session,
			name = member.name,
			action = action,
			live_pane = live_pane,
		}, window_key or s.window)
	end)
end

local function add_dialog(s: any)
	if not s.feishu.account then
		feishu_error(s, "添加飞书成员", s.feishu)
		feishu.refresh(s)
		return
	end
	s.dialog = { kind = "feishu-add", query = tf.new(""), results = {} }
	set_focus(s, "feishu-find")
end

local function find_feishu(s: any, d: any)
	local query = string.gsub(d.query.text, "^%s*(.-)%s*$", "%1")
	if query == "" or (utf8.len(query) or 51) > 50 then
		d.error = "请输入 1–50 个字符的飞书搜索词。"
		return
	end
	d.busy, d.error, d.results = true, nil, {}
	local revision = {}
	d.search = revision
	feishu.request(s, { op = "search", query = query }, function(output)
		if s.dialog ~= d or d.search ~= revision then return end
		d.busy, d.searched = false, true
		d.error, d.more = output.message, output.has_more
		d.results = output.agents or {}
	end)
end

local function fetch_feishu_history(s: any, d: any)
	if d.busy then return end
	d.busy = true
	feishu.request(s, { op = "history", target = d.target, cursor = d.cursor }, function(output)
		if s.dialog ~= d then return end
		d.busy = false
		d.error = output.message
		if output.status ~= "ready" then return end
		local old_cursor = d.cursor
		d.cursor = if output.cursor ~= "" and output.cursor ~= old_cursor then output.cursor else nil
		local messages = output.history
		for i = #messages, 1, -1 do
			local item = messages[i]
			if not d.seen[item.id] then
				table.insert(d.messages, item)
				d.seen[item.id] = true
			end
		end
	end)
end

local function feishu_member_event(s: any, act: string, key: string, window_key: string?): boolean
	local f = s.feishu
	local member = f.by_key[key]
	if not member then return false end
	if act == "feishu-select" then
		f.sel = key
		f.expanded = if f.expanded == key then nil else key
		set_focus(s, nil)
	elseif act == "feishu-multi" and s.multi_mode then
		f.selected[key] = if f.selected[key] then nil else feishu.target(member)
	elseif act == "feishu-profile" then
		s.dialog = {
			kind = "feishu-profile",
			member = member,
			fields = {
				["feishu-alias"] = tf.new(member.alias),
				["feishu-role"] = tf.new(member.role),
				["feishu-note"] = tf.new(member.note),
			},
			icon = member.icon or "",
		}
		set_focus(s, "feishu-alias")
	elseif act == "feishu-remove" then
		local account = f.account
		confirm_action(
			s,
			"从 Bots 移除飞书成员",
			member.name
				.. " · "
				.. member.open_id
				.. "\n当前飞书账号 "
				.. f.identity
				.. "\n飞书单聊及消息记录会保留。",
			"移除",
			function()
				if f.account ~= account then return end
				feishu.request(s, { op = "remove", target = feishu.target(member) }, function(output)
					if output.status ~= "ready" then feishu_error(s, "移除失败", output) end
				end)
			end
		)
	elseif act == "feishu-history" then
		local d = { kind = "feishu-history", member = member, target = feishu.target(member), messages = {}, seen = {} }
		s.dialog = d
		fetch_feishu_history(s, d)
	elseif
		act == "feishu-open"
		or act == "feishu-split"
		or act == "feishu-park"
		or act == "feishu-restore"
		or act == "feishu-close"
	then
		feishu_layout(s, member, string.sub(act, #"feishu-" + 1), window_key)
	else
		return false
	end
	return true
end

local DELIVERY_LABELS: { [string]: string } = {
	replied = "成功 · 已收到回复",
	unsent = "未发送",
	no_reply = "已发送 · 未收到回复",
	unknown = "发送结果待确认",
	pending = "等待结果",
}

local function mixed_send(s: any, text: string, window_key: string?)
	local previous = s.dispatch_result
	if previous then
		for _, row in previous.rows do
			if row.status == "pending" then
				s.dialog = { kind = "feishu-results", result = previous }
				return
			end
		end
	end
	local f = s.feishu
	local cloud = feishu.selected(s)
	if #cloud == 0 then return end
	local account, identity = f.account, f.identity
	local targets, local_names, results, lines = {}, {}, {}, {}
	for _, member in cloud do
		local label = member.name .. (if member.alias ~= "" then "（" .. member.remote_name .. "）" else "")
		table.insert(targets, feishu.target(member))
		table.insert(results, { source = "飞书", name = label, status = "pending" })
		table.insert(
			lines,
			"飞书 · "
				.. label
				.. " · "
				.. member.open_id
				.. (if member.chat_id == "" then "（未绑定单聊，未发送）" else "")
		)
	end
	for _, name in collect_multi_targets(s) do
		table.insert(local_names, name)
		table.insert(results, { source = "团队", name = name, status = "pending" })
		table.insert(lines, "团队 · " .. name)
	end
	local preview = { op = "preview", targets = tern.json.array(targets) }
	local checking = { kind = "feishu-check" }
	s.dialog = checking
	feishu.request(s, preview, function(output)
		if s.dialog ~= checking then return end
		s.dialog = nil
		if output.status ~= "ready" then
			feishu_error(s, "无法确认派单", output)
			return
		end
		identity = output.identity
		confirm_action(
			s,
			"确认直接派单",
			"飞书发送身份（当前用户） "
				.. identity
				.. "\n"
				.. table.concat(lines, "\n")
				.. "\n\n消息内容\n"
				.. text,
			"确认发送",
			function()
				local result =
					{ id = bots.new_session_id(), account = account, rows = results, by_local = {}, by_cloud = {} }
				for i, name in local_names do
					result.by_local[name] = results[#targets + i]
				end
				for i, member in cloud do
					result.by_cloud[member.key] = results[i]
				end
				s.dispatch_result = result
				s.dialog = { kind = "feishu-results", result = result }
				local function mark_unsent(message: string?)
					for _, row in results do
						row.status, row.message = "unsent", message
					end
				end
				if f.account ~= account then
					mark_unsent("飞书账号已切换。请重新选择成员。")
					return
				end
				-- Revalidate the whole selection before starting the team path. Each
				-- cloud turn also checks its binding and identity under the chat lock.
				feishu.request(s, preview, function(checked)
					if checked.status ~= "ready" then
						mark_unsent(checked.message)
						return
					end
					tf.set(s.ask, "")
					s.multi, f.selected, s.multi_mode = {}, {}, false
					if #local_names > 0 then
						local queued = dispatch_window(
							s,
							{ op = "mixed_team", panel = s.cx.pane, id = result.id, bots = local_names, prompt = text },
							window_key or s.window
						)
						if not queued then
							for _, row in result.by_local do
								row.status, row.message = "unsent", "Tern 无法投递团队请求。"
							end
						end
					end
					result.sending = true
					feishu.run(
						s,
						{ op = "dispatch", account = account, targets = preview.targets, text = text },
						function(sent)
							result.sending = false
							local invalid = sent.status == "account_changed" or sent.status == "signed_out"
							for i = 1, #targets do
								local row = results[i]
								local delivery = sent.deliveries and sent.deliveries[i]
								row.status = if delivery
									then delivery.delivery
									elseif sent.status == "bridge_error" then "unknown"
									else "unsent"
								row.message = if delivery then delivery.message else sent.message
								row.reply = if delivery then delivery.reply else nil
								if
									delivery
									and (delivery.status == "account_changed" or delivery.status == "signed_out")
								then
									invalid = true
								end
							end
							if invalid then feishu.refresh(s) end
						end,
						20000 + 215000 * math.ceil(#targets / 4)
					)
				end)
			end
		)
	end)
end

local function send_team(s: any, p: any, window: string?)
	if s.pending_send then
		s.cx:toast("info", "等待上次发送回执")
		return
	end
	p.receipt, p.panel, p.session, p.cwd = bots.new_session_id(), s.cx.pane, s.tern_session_id, s.focused_cwd
	local pending = { id = p.receipt, text = s.ask.text, targets = table.clone(s.multi) }
	s.pending_send = pending
	if not p.session or not dispatch_window(s, p, window or s.window) then
		s.pending_send = nil
		s.cx:toast("error", "未发送，已保留草稿")
		return
	end
	tern.timer(15000, function()
		if s.alive and s.pending_send == pending then
			s.pending_send = nil
			s.cx:toast("error", "未收到回执，已保留草稿", "请核对会话后再发送，避免重复")
		end
	end)
end

local function team_entry(s: any, pane: number?): any
	for _, entries in s.live do
		for _, entry in entries do
			if entry.pane == pane then return entry end
		end
	end
	return nil
end

local function team_batch(s: any, act: string)
	local items, labels = {}, {}
	local p = {
		op = "team_batch",
		items = items,
		action = act,
		session = s.tern_session_id,
		cwd = s.focused_cwd,
		keep = s.sel,
	}
	local window = s.window
	for name, entries in s.live do
		for _, e in entries do
			if team_policy.batch(act, e, p.cwd, p.keep) and e.pane ~= s.focused_pane then
				table.insert(items, e)
				table.insert(labels, name .. " #" .. e.pane)
			end
		end
	end
	if #items == 0 then
		s.cx:toast("info", "当前项目无符合条件的分块")
		return
	end
	local verb = if act == "stop-all" then "中断" else "关闭"
	confirm_action(
		s,
		verb .. #items .. " 个分块？",
		p.cwd .. "\n" .. table.concat(labels, "、"),
		verb,
		function() dispatch_window(s, p, window) end
	)
end

local function send_quick_ask(s: any, bot_name: string?, window_key: string?)
	local text = string.gsub(s.ask.text, "^%s*(.-)%s*$", "%1")
	if text == "" then return end
	if s.multi_mode and s.feishu.selection_stale then
		s.cx:toast(
			"error",
			"飞书选择已失效",
			"账号或绑定已变化，请清空选择后重新选择成员。"
		)
		return
	end
	if next(s.feishu.selected) then
		mixed_send(s, text, window_key or s.window)
		return
	end
	if not bot_name then return end

	local lead = find_lead_bot(s)
	local mode = effective_multi_dispatch(s)
	local exclude = if s.multi_mode and mode == "squad" and lead then lead.name else nil
	local targets = if next(s.multi) ~= nil then collect_multi_targets(s, exclude) else {}

	local rest = text
	local has_explicit_mention = false
	while true do
		local mention, after = string.match(rest, "^@(%S+)%s*(.*)$")
		if mention and bots.is_bot(mention) then
			has_explicit_mention = true
			local exists = false
			for _, t in targets do
				if t == mention then
					exists = true
					break
				end
			end
			if not exists and mention ~= exclude then table.insert(targets, mention) end
			rest = after
		else
			break
		end
	end

	local prompt = if rest ~= "" then rest else text
	if s.multi_mode and mode == "squad" and lead and #targets >= 2 and not has_explicit_mention then
		send_team(s, { op = "squad_ask", lead = lead.name, members = targets, prompt = prompt }, window_key)
	elseif #targets > 1 then
		send_team(s, { op = "broadcast", bots = targets, prompt = prompt }, window_key)
	else
		send_team(s, { op = "quick_ask", bot = targets[1] or bot_name, text = prompt }, window_key)
	end
end

local function move_selection(s: any, delta: number)
	local cloud = s.page == "feishu"
	local source = if cloud then s.feishu else s
	local items = if cloud then source.members else s.bots
	local list = filter_members(items, member_query(s).text)
	if #list == 0 then return end
	local at = if cloud then 0 else 1
	for i, member in list do
		if (member.key or member.name) == source.sel then
			at = i
			break
		end
	end
	local member = list[math.clamp(at + delta, 1, #list)]
	source.sel = member.key or member.name
	if cloud then source.expanded = source.sel end
end

local function open_selected(s: any)
	if s.page == "feishu" then
		local member = s.feishu.by_key[s.feishu.sel]
		if member then feishu_layout(s, member, "open", s.window) end
	elseif s.sel then
		local le = best_live_entry(s.live[s.sel])
		if le and le.state ~= "exited" then
			dispatch_window(s, { op = "focus_pane", pane = le.pane }, nil)
		else
			dispatch_window(s, { op = "chat", bot = s.sel }, nil)
		end
	end
end

local function feishu_layer(s: any, d: any): any?
	local title, button, body = "", nil, {}
	local function input(key: string, field: tf.Field, placeholder: string)
		return ui.node("input", { key = key, text = field.text, cursor = tf.utf16(field), placeholder = placeholder })
	end
	local function label(value: string) return ui.el("div", { class = "tb-note tb-wrap", text = value }) end
	local function status(value: string) table.insert(body, label(value)) end
	local function scroll(rows: { any })
		table.insert(
			body,
			ui.node("scroll", { key = "contents", role = "tern-bots.feishu-dialog", gap = "none" }, rows)
		)
	end
	if d.error then table.insert(body, ui.el("div", { class = "tb-err", text = d.error })) end
	if d.kind == "feishu-add" then
		title = "添加飞书成员"
		status("当前飞书账号 " .. s.feishu.identity)
		table.insert(
			body,
			ui.el("div", { key = "find", class = "tb-ask-row" }, {
				input("feishu-find", d.query, "按关键词搜索智能体…"),
				btn("搜索", "feishu-find", { size = "sm", icon = "search", disabled = d.busy }),
			})
		)
		if d.busy then
			status("正在搜索…")
		elseif d.searched and #d.results == 0 and not d.error then
			status("没有匹配的智能体。")
		end
		local rows = {}
		for _, agent in d.results do
			local key = "feishu:" .. s.feishu.account .. ":" .. agent.open_id
			local member = s.feishu.by_key[key]
			local updating = member and agent.chat_id ~= "" and member.chat_id ~= agent.chat_id
			table.insert(
				rows,
				ui.el("div", { key = agent.open_id, class = "tb-tree-row tb-add-result" }, {
					avatar_node(s, { name = agent.name, seed = key, key = key }, "sm"),
					ui.el("div", { class = "tb-row-info" }, {
						ui.el("span", { class = "tb-row-name", text = agent.name }),
						ui.el("span", {
							class = "tb-row-sub",
							text = agent.open_id
								.. (if agent.chat_id == "" then " · 未绑定单聊" else " · 已有单聊"),
						}),
					}),
					btn(
						if updating then "更新单聊" elseif member then "已添加" else "添加",
						"feishu-add=" .. agent.open_id,
						{ size = "sm", disabled = d.saving or (member ~= nil and not updating) }
					),
				})
			)
		end
		if #rows > 0 then scroll(rows) end
		if d.more then status("只显示首批匹配结果，可缩小关键词。") end
	elseif d.kind == "feishu-profile" then
		title = "编辑 Tern 资料"
		status(d.member.remote_name .. " · " .. d.member.open_id)
		status("当前飞书账号 " .. s.feishu.identity)
		local chips: { any } = {
			btn("首字", "feishu-icon=initial", {
				size = "sm",
				variant = if d.icon == ""
						and not d.image
						and (d.reset_avatar or not d.member.avatar_file)
					then "on"
					else "ghost",
			}),
		}
		for _, icon in avatars.ICON_CHOICES do
			table.insert(
				chips,
				btn("", "feishu-icon=" .. icon, {
					size = "sm",
					variant = if d.icon == icon then "on" else "ghost",
					icon = icon,
					title = icon,
					key = icon,
				})
			)
		end
		table.insert(
			body,
			ui.el("div", { class = "tb-av-preview" }, {
				avatar_node(
					s,
					if d.reset_avatar then { name = d.member.name, seed = d.member.key, icon = d.icon } else d.member,
					"lg"
				),
				btn(
					if d.image then "已选本地图片" else "选本地图片…",
					"feishu-image",
					{ size = "sm", icon = "folder" }
				),
			})
		)
		table.insert(body, ui.el("div", { class = "tb-icon-grid" }, chips))
		for _, spec in { { "feishu-alias", "别名" }, { "feishu-role", "角色标签" }, { "feishu-note", "备注" } } do
			table.insert(
				body,
				ui.el("div", { key = spec[1] .. "-field", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = spec[2] }),
					input(spec[1], d.fields[spec[1]], spec[2]),
				})
			)
		end
		button = btn("保存", "feishu-save", { variant = "primary", disabled = d.saving })
	elseif d.kind == "feishu-history" then
		title = "飞书单聊历史"
		status(d.member.name .. " · 按近期在前显示当前账号可读的文本消息。")
		local rows = {}
		for _, item in d.messages do
			local author = if item.role == "user" then "我" else d.member.name
			local at = if item.time > 0 then " · " .. os.date("%Y-%m-%d %H:%M", math.floor(item.time / 1000)) else ""
			table.insert(
				rows,
				ui.el("div", { key = item.id, class = "tb-feishu-message" }, {
					label(author .. at),
					ui.el("div", { class = "tb-wrap", text = item.text }),
				})
			)
		end
		if #rows > 0 then scroll(rows) end
		if d.busy then
			status("正在读取…")
		elseif #rows == 0 and not d.error then
			status("本页暂无可显示的消息。")
		end
		if d.cursor then
			button = btn("加载更早", "feishu-history-next", { disabled = d.busy })
		elseif d.error then
			button = btn("重试读取", "feishu-history-next", { disabled = d.busy })
		end
	elseif d.kind == "feishu-check" then
		title = "核对飞书账号和派单目标"
		status("正在读取当前账号与所选单聊绑定。")
	elseif d.kind == "feishu-results" then
		title = "直接派单结果"
		local result = d.result
		local rows = {}
		for _, row in result.rows do
			local hidden = row.source == "飞书" and s.feishu.account ~= result.account
			local details = if hidden
				then {
					label("飞书 · " .. DELIVERY_LABELS[row.status]),
					label(
						if row.status == "unsent"
							then row.message or "未发送。"
							else "切回派单账号可查看该成员的结果。"
					),
				}
				else {
					ui.el("div", { class = "tb-label", text = row.source .. " · " .. row.name }),
					label(DELIVERY_LABELS[row.status]),
				}
			if not hidden then
				if row.message then table.insert(details, label(row.message)) end
				if row.reply then table.insert(details, ui.el("div", { class = "tb-wrap", text = row.reply })) end
			end
			table.insert(rows, ui.el("div", { class = "tb-feishu-message" }, details))
		end
		scroll(rows)
	else
		return nil
	end
	table.insert(
		body,
		ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn(if d.kind == "feishu-check" then "取消" else "关闭", "dlg-close"),
			button,
		})
	)
	table.insert(
		body,
		btn("", "dlg-close", { key = "end", size = "sm", variant = "ghost", icon = "x", title = "关闭" })
	)
	return ui.col({
		ui.node("overlay", {
			key = "dlg",
			head = title,
			icon = "user",
			size = "md",
			modal = true,
			["end"] = "layer.dlg.end",
			foot = "layer.dlg.foot",
		}, body),
	})
end

local function feishu_dialog_event(s: any, d: any, act: string, val: string?): boolean
	if act == "feishu-find" and d.kind == "feishu-add" then
		find_feishu(s, d)
	elseif act == "feishu-add" and d.kind == "feishu-add" and not d.saving then
		for _, agent in d.results do
			if agent.open_id == val then
				d.saving = true
				feishu.request(s, { op = "favorite", agent = agent, add = true }, function(output)
					if s.dialog ~= d then return end
					d.saving, d.error = false, output.message
				end)
				break
			end
		end
	elseif act == "feishu-history-next" and d.kind == "feishu-history" then
		fetch_feishu_history(s, d)
	elseif act == "feishu-icon" and d.kind == "feishu-profile" and not d.saving and val then
		d.icon, d.image, d.reset_avatar = if val == "initial" then "" else val, nil, true
	elseif act == "feishu-image" and d.kind == "feishu-profile" and not d.saving then
		avatars.pick_image_macos(function(path, err)
			if s.dialog ~= d then return end
			d.error = err
			if path then
				d.image, d.icon = path, ""
			end
			s.cx:render()
		end)
	elseif act == "feishu-save" and d.kind == "feishu-profile" and not d.saving then
		d.saving = true
		feishu.request(s, {
			op = "edit",
			target = feishu.target(d.member),
			icon = d.icon,
			alias = d.fields["feishu-alias"].text,
			role = d.fields["feishu-role"].text,
			note = d.fields["feishu-note"].text,
			image = d.image,
			reset_avatar = d.reset_avatar,
		}, function(output)
			if s.dialog ~= d then return end
			d.saving, d.error = false, output.message
			if output.status == "ready" then close_dialog(s) end
		end)
	else
		return false
	end
	return true
end

local function build_layer(s: any): any?
	local c = s.confirm
	if c then
		return ui.col({
			ui.node("overlay", {
				key = "confirm",
				head = c.title,
				icon = "warn",
				size = "sm",
				modal = true,
				["end"] = "layer.confirm.end",
				foot = "layer.confirm.foot",
			}, {
				ui.node("scroll", { key = "detail", role = "tern-bots.confirm", gap = "none" }, {
					ui.el("div", { class = "tb-note tb-wrap", text = c.detail }),
				}),
				ui.el("div", { key = "foot", class = "tb-foot" }, {
					ui.el("div", { class = "tb-grow" }),
					btn("取消", "confirm-cancel"),
					btn(c.label, "confirm-accept", { variant = "danger", icon = "warn" }),
				}),
				btn(
					"",
					"confirm-cancel",
					{ key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }
				),
			}),
		})
	end

	local d = s.dialog
	if not d then return if s.delegate.notice then ui.col({ delegate.toast(s) }) else nil end
	if string.sub(d.kind, 1, 7) == "feishu-" then return feishu_layer(s, d) end

	if d.kind == "new" then
		local chips: { any } = {}
		table.insert(
			chips,
			ui.el("button", {
				key = "none",
				class = "tb-icon-chip" .. (if d.icon == nil then " on" else ""),
				actions = { click = "new-icon=" },
			}, { ui.el("span", { text = "首字" }) })
		)
		for _, ic in avatars.ICON_CHOICES do
			table.insert(
				chips,
				ui.el("button", {
					key = ic,
					class = "tb-icon-chip" .. (if d.icon == ic then " on" else ""),
					title = ic,
					actions = { click = "new-icon=" .. ic },
				}, { ui.node("icon", { name = ic }) })
			)
		end

		local tpl_chips: { any } = {}
		for _, t in templates.LIST do
			table.insert(
				tpl_chips,
				ui.el("button", {
					key = "tpl:" .. t.id,
					class = "tb-tpl-chip" .. (if d.tpl == t.id then " on" else ""),
					title = t.desc,
					actions = { click = "new-tpl=" .. t.id },
				}, {
					ui.node("icon", { name = t.icon }),
					ui.el("span", { text = t.name }),
				})
			)
		end

		local preview_name = string.gsub(d.name.text, "^%s*(.-)%s*$", "%1")
		if preview_name == "" then preview_name = "Bot" end

		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		table.insert(
			body,
			ui.el("div", { key = "tplf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "角色模板（含预设人设与专属技能）" }),
				ui.el("div", { class = "tb-tpl-grid" }, tpl_chips),
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "row", class = "tb-av-preview" }, {
				ui.node("avatar", {
					variant = "square",
					text = preview_name,
					seed = preview_name,
					icon = d.icon,
					size = "lg",
				}),
				ui.el("div", { key = "nf", class = "tb-field tb-grow" }, {
					ui.el("span", { class = "tb-label", text = "名字（如：翠花）" }),
					ui.node("input", {
						key = "name",
						text = d.name.text,
						cursor = tf.utf16(d.name),
						placeholder = "输入 bot 名字…",
					}),
				}),
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "sf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "人设（SOUL.md）" }),
				ui.node("editor", {
					key = "soul",
					text = d.soul.text,
					cursor = tf.utf16(d.soul),
					maxLines = 6,
					placeholder = "写下语气、职责、禁忌…",
				}),
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "icf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "默认头像图标（创建后可上传图片）" }),
				ui.el("div", { class = "tb-icon-grid" }, chips),
			})
		)
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("创建", "dlg-create", { variant = "primary", icon = "check" }),
		})
		table.insert(body, foot)

		local close_btn =
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" })
		table.insert(body, close_btn)

		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "新建 Bot",
				icon = "plus",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "avatar" then
		local meta = bots.get_meta(d.bot)
		local config_error = meta.config_error
		local chips: { any } = {}
		for _, ic in avatars.ICON_CHOICES do
			table.insert(
				chips,
				ui.el("button", {
					key = ic,
					class = "tb-icon-chip" .. (if meta.icon == ic and not meta.avatar_file then " on" else ""),
					title = ic,
					actions = if config_error then nil else { click = "av-icon=" .. ic },
				}, { ui.node("icon", { name = ic }) })
			)
		end

		local body: { any } = {}
		if config_error then table.insert(body, ui.el("div", { class = "tb-err", text = config_error })) end
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		table.insert(
			body,
			ui.el("div", { class = "tb-av-preview" }, {
				avatar_node(s, meta, "lg"),
				ui.el("div", { class = "tb-row-info" }, {
					ui.el("span", { class = "tb-row-name", text = meta.name }),
					ui.el("span", {
						class = "tb-note",
						text = if meta.avatar_file
							then "当前：自定义图片 (" .. meta.avatar_file .. ")"
							elseif meta.icon then "当前：图标 " .. meta.icon
							else "当前：首字生成色块",
					}),
				}),
			})
		)
		table.insert(
			body,
			ui.el("div", { class = "tb-dock-actions" }, {
				btn(if d.picking then "选择中…" else "选择本地图片…", "av-pick", {
					variant = "primary",
					icon = "image",
					disabled = d.picking or config_error ~= nil,
				}),
				btn("恢复首字色块", "av-reset", { icon = "revert", disabled = config_error ~= nil }),
			})
		)
		table.insert(
			body,
			ui.el("div", { class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "或选一个内置图标" }),
				ui.el("div", { class = "tb-icon-grid" }, chips),
			})
		)

		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("完成", "dlg-close", { variant = "primary" }),
		})
		table.insert(body, foot)

		local close_btn =
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" })
		table.insert(body, close_btn)

		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "设置头像 · " .. d.bot,
				icon = "user",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "soul" then
		local body: { any } = {
			ui.el("div", { key = "sf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "~/bots/" .. d.bot .. "/SOUL.md" }),
				ui.node("editor", {
					key = "editsoul",
					text = d.soul.text,
					cursor = tf.utf16(d.soul),
					maxLines = 12,
					placeholder = "写下人设…",
				}),
			}),
			ui.el("div", { key = "foot", class = "tb-foot" }, {
				btn("在编辑器打开", "open-soul=" .. d.bot, { icon = "open" }),
				if d.conflict then btn("重新载入", "dlg-reload", { icon = "revert" }) else nil,
				ui.el("div", { class = "tb-grow" }),
				btn("取消", "dlg-close"),
				btn("保存", "dlg-save-soul", { variant = "primary", icon = "check" }),
			}),
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
		}
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "编辑人设 · " .. d.bot,
				icon = "pen",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "memory" then
		local meta = bots.get_meta(d.bot)
		local tabs: { any } = {
			ui.el("button", {
				key = "mem-index",
				class = "tb-tpl-chip" .. (if d.topic == nil then " on" else ""),
				actions = { click = "mem-tab=" },
			}, { ui.el("span", { text = "MEMORY.md" }) }),
		}
		for _, t in d.topics do
			table.insert(
				tabs,
				ui.el("button", {
					key = "mem-topic:" .. t,
					class = "tb-tpl-chip" .. (if d.topic == t then " on" else ""),
					actions = { click = "mem-tab=" .. t },
				}, { ui.el("span", { text = "memory/" .. t }) })
			)
		end
		local active_path = bots.dir(d.bot) .. "/" .. (if d.topic then "memory/" .. d.topic else "MEMORY.md")
		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, tabs))
		table.insert(
			body,
			ui.el("div", { key = "newtop", class = "tb-ask-row" }, {
				ui.node("input", {
					key = "newtopic",
					text = d.new_topic.text,
					cursor = tf.utf16(d.new_topic),
					placeholder = "新建主题文件名（如：architecture）…",
				}),
				btn("新建主题", "mem-new-topic", { size = "sm", icon = "plus" }),
				if d.topic
					then btn(
						"删除此主题",
						"mem-del-topic=" .. d.topic,
						{ variant = "danger", size = "sm", icon = "trash" }
					)
					else nil,
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "mf", class = "tb-field" }, {
				ui.el("span", {
					class = "tb-note",
					text = if meta.last_tidy
						then "上次自动整理：" .. meta.last_tidy
						else "点击「整理记忆」可由 Bot 从活跃对话提炼并归档。",
				}),
				ui.node("editor", {
					key = "editmem",
					text = d.mem.text,
					cursor = tf.utf16(d.mem),
					maxLines = 11,
					placeholder = "暂无记忆条目…",
				}),
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "foot", class = "tb-foot" }, {
				btn("外部打开", "open-path=" .. active_path, { icon = "open" }),
				btn("整理记忆", "tidy=" .. d.bot, { icon = "wand" }),
				if d.conflict then btn("重新载入", "dlg-reload", { icon = "revert" }) else nil,
				ui.el("div", { class = "tb-grow" }),
				btn("取消", "dlg-close"),
				btn("保存", "dlg-save-mem", { variant = "primary", icon = "check" }),
			})
		)
		table.insert(
			body,
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" })
		)
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "记忆库 · " .. d.bot,
				icon = "doc",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "skills" then
		local mode_chips: { any } = {}
		for _, mode in bots.SKILL_MODES do
			table.insert(
				mode_chips,
				ui.el("button", {
					key = "skmode:" .. mode,
					class = "tb-tpl-chip" .. (if d.skill_cfg.mode == mode then " on" else ""),
					actions = if d.config_error then nil else { click = "skill-mode=" .. mode },
				}, { ui.el("span", { text = bots.SKILL_MODE_LABELS[mode] }) })
			)
		end
		if d.skill_cfg.mode ~= "inherit" then
			table.insert(
				mode_chips,
				ui.el("button", {
					key = "sk-ws",
					class = "tb-tpl-chip" .. (if d.skill_cfg.include_workspace then " on" else ""),
					actions = if d.config_error then nil else { click = "skill-tog-ws" },
				}, {
					ui.el("span", {
						text = if d.skill_cfg.include_workspace then "含项目技能" else "不含项目技能",
					}),
				})
			)
		end

		local pool_chips: { any } = {}
		if d.skill_cfg.mode ~= "inherit" then
			local list_key = if d.skill_cfg.mode == "allowlist" then d.skill_cfg.include else d.skill_cfg.exclude
			local active_set: { [string]: boolean } = {}
			for _, item in list_key do
				active_set[item] = true
			end
			local pack_names: { string } = {}
			for pk in d.catalog.packs do
				table.insert(pack_names, pk)
			end
			table.sort(pack_names)
			for _, pk in pack_names do
				local ref = "@" .. pk
				local selected = if d.skill_cfg.mode == "allowlist"
					then active_set[ref] == true
					else not active_set[ref]
				table.insert(
					pool_chips,
					ui.el("button", {
						key = "skpool:" .. ref,
						class = "tb-tpl-chip" .. (if selected then " on" else ""),
						actions = { click = "skill-tog-pool=" .. ref },
					}, { ui.el("span", { text = ref }) })
				)
			end
			for _, sh in d.catalog.shared do
				local selected = if d.skill_cfg.mode == "allowlist"
					then active_set[sh.name] == true
					else not active_set[sh.name]
				table.insert(
					pool_chips,
					ui.el("button", {
						key = "skpool:" .. sh.name,
						class = "tb-tpl-chip" .. (if selected then " on" else ""),
						title = sh.path,
						actions = { click = "skill-tog-pool=" .. sh.name },
					}, { ui.el("span", { text = sh.name .. " · " .. sh.source }) })
				)
			end
		end

		local tabs: { any } = {}
		for _, sk in d.skills do
			table.insert(
				tabs,
				ui.el("button", {
					key = "sk:" .. sk,
					class = "tb-tpl-chip" .. (if d.active == sk then " on" else ""),
					actions = { click = "skill-tab=" .. sk },
				}, { ui.el("span", { text = sk }) })
			)
		end
		table.insert(
			tabs,
			ui.el("button", {
				key = "sk-new",
				class = "tb-tpl-chip" .. (if d.body and not d.active then " on" else ""),
				actions = { click = "skill-tab=" },
			}, {
				ui.node("icon", { name = "plus" }),
				ui.el("span", { text = "新技能" }),
			})
		)

		local body: { any } = {}
		if d.config_error then table.insert(body, ui.el("div", { class = "tb-err", text = d.config_error })) end
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		if d.resolved and #d.resolved.missing > 0 then
			table.insert(
				body,
				ui.el("div", {
					class = "tb-err",
					text = "缺失技能：" .. table.concat(d.resolved.missing, ", "),
				})
			)
		end
		table.insert(
			body,
			ui.el("div", { key = "skpol", class = "tb-field" }, {
				ui.el("span", {
					class = "tb-label",
					text = if d.skills_enforced
						then "技能加载策略（确认后保存，适用于下次启动）"
						else "技能选择会写入提示上下文，当前 Agent 仍按自己的规则加载技能。",
				}),
				ui.el("div", { class = "tb-mem-tabs" }, mode_chips),
			})
		)
		if d.skill_cfg.mode ~= "inherit" then
			table.insert(
				body,
				ui.el("div", { key = "skpoolf", class = "tb-field" }, {
					ui.el("span", {
						class = "tb-label",
						text = if d.skill_cfg.mode == "allowlist"
							then "共享技能池（勾选加入）"
							else "共享技能池（取消勾选以排除）",
					}),
					if #pool_chips > 0
						then ui.el("div", { class = "tb-mem-tabs" }, pool_chips)
						else ui.el("span", { class = "tb-label", text = "未发现共享技能" }),
				})
			)
		end
		table.insert(
			body,
			ui.el("div", { key = "skpriv", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "Bot 私有技能（~/bots/" .. d.bot .. "/skills/）" }),
				ui.el("div", { class = "tb-mem-tabs" }, tabs),
			})
		)
		if d.body and not d.active then
			table.insert(
				body,
				ui.el("div", { key = "snf", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = "新技能名称（写入 skills/<name>/SKILL.md）" }),
					ui.node("input", {
						key = "skillname",
						text = d.new_name.text,
						cursor = tf.utf16(d.new_name),
						placeholder = "例如：release-notes",
					}),
				})
			)
		end
		if d.body then
			table.insert(
				body,
				ui.el("div", { key = "sbf", class = "tb-field" }, {
					ui.el("span", {
						class = "tb-label",
						text = if d.path then "~/bots/" .. string.sub(d.path, #bots.ROOT + 2) else "SKILL.md 内容",
					}),
					ui.node("editor", {
						key = "skillbody",
						text = d.body.text,
						cursor = tf.utf16(d.body),
						maxLines = 11,
						placeholder = "---\nname: my-skill\ndescription: When to use this skill\n---\n\n# Steps\n",
					}),
				})
			)
		end
		local foot_items: { any } = {}
		if d.active then
			table.insert(
				foot_items,
				btn("删除技能", "skill-del=" .. d.active, { variant = "danger", icon = "trash" })
			)
		end
		if d.conflict then table.insert(foot_items, btn("重新载入", "dlg-reload", { icon = "revert" })) end
		table.insert(foot_items, ui.el("div", { class = "tb-grow" }))
		table.insert(foot_items, btn("取消", "dlg-close"))
		if d.body then
			table.insert(foot_items, btn("保存", "dlg-save-skill", { variant = "primary", icon = "check" }))
		end
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, foot_items)
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "专属技能 · " .. d.bot,
				icon = "wand",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "sform", role = "tern-bots.skills-form" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "launch" then
		local agent_chips: { any } = {}
		for _, agent in bots.AGENTS do
			local blocked = d.blocked[agent]
			table.insert(
				agent_chips,
				ui.el("button", {
					key = "la:" .. agent,
					class = "tb-tpl-chip" .. (if d.agent == agent then " on" else ""),
					title = blocked,
					actions = if blocked then nil else { click = "launch-agent=" .. agent },
				}, { ui.el("span", { text = bots.AGENT_LABELS[agent] .. (if blocked then "（受限）" else "") }) })
			)
		end
		local catalog = d.catalogs[d.agent]
		local labels = d.model_labels[d.agent]
		local model_chips: { any } = { btn("Agent 默认", "launch-model=", { size = "sm" }) }
		local query = if d.filter_models then string.lower(string.gsub(d.model.text, "^%s*(.-)%s*$", "%1")) else ""
		local first = (d.model_page - 1) * MODEL_PAGE_SIZE + 1
		local last = first + MODEL_PAGE_SIZE - 1
		local matches = 0
		if catalog then
			for _, mc in catalog do
				local label = if labels then labels[mc] or mc else mc
				if
					query == ""
					or string.find(string.lower(mc), query, 1, true)
					or (label ~= mc and string.find(string.lower(label), query, 1, true))
				then
					matches += 1
					if matches >= first and matches <= last then
						table.insert(
							model_chips,
							ui.el("button", {
								key = "lm:" .. mc,
								class = "tb-tpl-chip" .. (if d.model.text == mc then " on" else ""),
								actions = { click = "launch-model=" .. mc },
							}, { ui.el("span", { text = label }) })
						)
					end
				end
			end
		end
		local pages = math.max(1, math.ceil(matches / MODEL_PAGE_SIZE))
		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		table.insert(
			body,
			ui.el("div", { key = "lf", class = "tb-field" }, {
				ui.el(
					"span",
					{ class = "tb-label", text = "Agent（只对这次新会话生效，不改主备配置）" }
				),
				ui.el("div", { class = "tb-mem-tabs" }, agent_chips),
				ui.el("span", { class = "tb-label", text = "模型（输入可筛选，留空用 Agent 默认）" }),
				ui.node("input", {
					key = LAUNCH_FIELD,
					text = d.model.text,
					cursor = tf.utf16(d.model),
					placeholder = "搜索或直接输入模型 ID",
				}),
				ui.el("div", { class = "tb-mem-tabs" }, model_chips),
				if not catalog
					then ui.el("span", { class = "tb-label", text = "正在读取模型列表…" })
					elseif #catalog == 0 then ui.el(
						"span",
						{ class = "tb-label", text = "无法列出模型，可手动输入" }
					)
					elseif matches == 0 then ui.el(
						"span",
						{ class = "tb-label", text = "无匹配模型，可直接用输入的 ID" }
					)
					else ui.el("div", { class = "tb-mem-tabs" }, {
						btn(
							"上一页",
							if d.model_page > 1 then "model-prev" else nil,
							{ size = "sm", disabled = d.model_page == 1 }
						),
						ui.el("span", {
							class = "tb-label",
							text = string.format("%d 个模型 · %d/%d 页", matches, d.model_page, pages),
						}),
						btn(
							"下一页",
							if d.model_page < pages then "model-next" else nil,
							{ size = "sm", disabled = d.model_page >= pages }
						),
					}),
			})
		)
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("新建会话", "launch-go", { variant = "primary", icon = "plus" }),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "新建会话 · " .. d.bot,
				icon = "plus",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "profile-save" then
		local matrix_rows: { any } = {}
		for _, r in (d.rows or {}) do
			local model_text = r.model or "Agent 默认"
			if r.fallback_model then
				local fb_prefix = if r.fallback_agent ~= r.agent
					then (bots.AGENT_LABELS[r.fallback_agent] or r.fallback_agent) .. " · "
					else ""
				model_text ..= "  →  " .. fb_prefix .. r.fallback_model .. (if not r.fallback_auto
					then " (手动)"
					else "")
			end
			table.insert(
				matrix_rows,
				ui.el("div", { key = "pm:" .. r.bot, class = "tb-pm-row" }, {
					ui.el("span", { class = "tb-pm-bot", text = r.bot }),
					ui.el("span", { class = "tb-pm-agent", text = bots.AGENT_LABELS[r.agent] or r.agent }),
					ui.el("span", { class = "tb-pm-model", text = model_text, title = model_text }),
					if r.read_only_mode == "hard"
						then ui.el("span", { class = "tb-pm-ro hard", text = "只读" })
						elseif r.read_only_mode == "soft" then ui.el(
							"span",
							{ class = "tb-pm-ro soft", text = "软只读" }
						)
						else nil,
				})
			)
		end
		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		table.insert(
			body,
			ui.el("div", { key = "pnf", class = "tb-field" }, {
				ui.el("span", {
					class = "tb-label",
					text = "预设名称（将保存当前全部 Bot 的 Agent 与主备模型）",
				}),
				ui.node("input", {
					key = PROFILE_NAME_FIELD,
					text = d.name.text,
					cursor = tf.utf16(d.name),
					placeholder = "例如：个人 · 混合 / 公司 · 备用",
				}),
				ui.el("span", { class = "tb-label", text = "说明（可选）" }),
				ui.node("input", {
					key = PROFILE_NOTE_FIELD,
					text = d.note.text,
					cursor = tf.utf16(d.note),
					placeholder = "例如：Codex 只读 + AGY Helium",
				}),
			})
		)
		table.insert(
			body,
			ui.el("div", { key = "pm", class = "tb-field" }, {
				ui.el("span", {
					class = "tb-label",
					text = "将保存的当前模型配置（共 " .. tostring(#matrix_rows) .. " 个 Bot）",
				}),
				ui.el("div", { class = "tb-pm-list" }, matrix_rows),
			})
		)
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn(
				"保存并启用",
				"profile-save-go",
				{ variant = "primary", icon = "check", disabled = d.saving == true or s.profile_saving == true }
			),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "将当前配置存为新预设",
				icon = "sparkle",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "history" then
		local h = history_for(s, d.bot)
		local open_sids = open_sids_for_live(s.live)
		local all_items: { any } = {}
		for _, rec in h.list do
			if not open_sids[rec.id] and rec.has_msg ~= false then table.insert(all_items, rec) end
		end
		local q_raw = if d.query then d.query.text else ""
		local q_trim = string.lower(string.gsub(q_raw, "^%s*(.-)%s*$", "%1"))
		local filtered: { any } = {}
		if q_trim == "" then
			filtered = all_items
		else
			for _, rec in all_items do
				local hay = string.lower((rec.title or "") .. " " .. (rec.cwd or ""))
				if string.find(hay, q_trim, 1, true) then table.insert(filtered, rec) end
			end
		end
		local hist_page = get_hist_page(s, d.bot)
		local hp = ui_kit.paginate_history(filtered, true, ui_kit.HISTORY_DEFAULT_CAP, hist_page)
		ensure_page_heads(s, h, hp.items)

		local list_kids: { any } = {}
		if #hp.items == 0 then
			table.insert(
				list_kids,
				ui_kit.empty_state(
					ui,
					if q_trim ~= "" then "没有匹配的历史会话" else "暂无可恢复的历史会话",
					if q_trim ~= "" then "换个关键词试试，或清空搜索查看全部历史" else nil
				)
			)
		else
			for _, rec in hp.items do
				local ttl = if rec.title ~= "" then rec.title else "未命名会话"
				local when = if rec.ts then os.date("%m-%d %H:%M", rec.ts) else ""
				local dir_tail = if rec.cwd and rec.cwd ~= "" then folder_tail(rec.cwd) else ""
				local show_dir = dir_tail ~= "" and dir_tail ~= d.bot
				table.insert(
					list_kids,
					ui.el("div", {
						key = "hist:" .. rec.id,
						class = "tb-hist-modal-row tb-sess has-actions",
						title = ttl .. "\n" .. (rec.cwd or "") .. "\n点击恢复此会话（右键可删除）",
						actions = {
							click = "resume-session=" .. d.bot .. "\t" .. rec.id,
							menu = {
								{
									id = "del-session=" .. d.bot .. "\t" .. rec.id,
									label = "删除历史会话",
									icon = "trash",
									danger = true,
								},
							},
						},
					}, {
						ui.el("span", { class = "tb-dot" }),
						ui_kit.middle_text(ui, ttl, { class = "tb-hist-modal-title", title = ttl }),
						if show_dir then ui.el("span", { class = "tb-hist-modal-dir", text = dir_tail }) else nil,
						ui.el("span", { class = "tb-hist-modal-age", text = when }),
						btn("", "del-session=" .. d.bot .. "\t" .. rec.id, {
							key = "del:" .. rec.id,
							size = "sm",
							variant = "ghost",
							icon = "trash",
							title = "删除此历史会话",
						}),
					})
				)
			end
		end

		local pager: any? = nil
		if hp.pages > 1 then
			pager = ui.el("div", { key = "hpager:" .. d.bot, class = "tb-tree-pager" }, {
				btn("上一页", "hist-page=" .. d.bot .. "\t" .. tostring(hp.page - 1), {
					size = "sm",
					variant = "ghost",
					disabled = not hp.has_prev,
				}),
				ui.el("span", {
					class = "tb-note tb-grow",
					text = tostring(hp.page) .. " / " .. tostring(hp.pages) .. " · " .. tostring(hp.total) .. " 条",
				}),
				btn("下一页", "hist-page=" .. d.bot .. "\t" .. tostring(hp.page + 1), {
					size = "sm",
					variant = "ghost",
					disabled = not hp.has_more,
				}),
			})
		end

		local search_bar = ui.el("div", { key = "hfind", class = "tb-hist-search" }, {
			ui.node("input", {
				key = HISTORY_QUERY_FIELD,
				text = d.query.text,
				cursor = tf.utf16(d.query),
				placeholder = "搜索标题或目录…",
			}),
			if q_trim ~= ""
				then btn("清空", "hist-clear-search", { key = "hclear", size = "sm", variant = "ghost" })
				else nil,
		})

		local count_note = if q_trim ~= ""
			then ("匹配 " .. tostring(#filtered) .. " / " .. tostring(#all_items) .. " 条")
			else ("共 " .. tostring(#all_items) .. " 条历史会话")
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("span", { class = "tb-note tb-grow", text = count_note }),
			btn("关闭", "dlg-close", { variant = "ghost" }),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "历史会话 · " .. d.bot,
				icon = "clock",
				size = "md",
				modal = true,
				actions = { outside = "dlg-close" },
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				search_bar,
				ui.node("scroll", { key = "form", class = "tb-hist-modal-scroll" }, list_kids),
				pager,
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "health-check" then
		local diag = s.health_diag
		local sum = s.health_summary
		local tab = d.tab or "profiles"
		local tab_bar = ui.el("div", { key = "hctabs", class = "tb-mem-tabs" }, {
			ui.el("button", {
				key = "htab:profiles",
				class = "tb-tpl-chip" .. (if tab == "profiles" then " on" else ""),
				actions = { click = "health-check-tab=profiles" },
			}, { ui.el("span", { text = "预设诊断" }) }),
			ui.el("button", {
				key = "htab:dispatch",
				class = "tb-tpl-chip" .. (if tab == "dispatch" then " on" else ""),
				actions = { click = "health-check-tab=dispatch" },
			}, { ui.el("span", { text = "派单检查" }) }),
			ui.el("button", {
				key = "htab:deliveries",
				class = "tb-tpl-chip" .. (if tab == "deliveries" then " on" else ""),
				actions = { click = "health-check-tab=deliveries" },
			}, {
				ui.el("span", {
					text = "交付记录"
						.. (
							if sum and (sum.pending_accept + sum.blocker_count > 0)
								then " (" .. tostring(sum.pending_accept + sum.blocker_count) .. ")"
								else ""
						),
				}),
			}),
		})
		local body: { any } = {
			tab_bar,
			ui.el("div", {
				class = "tb-note",
				text = "只读预览 · 不写配置 · 不探测付费接口 · 预设切换仅影响新会话",
			}),
		}
		if tab == "profiles" and diag then
			for _, e in (diag.errors or {}) do
				table.insert(body, ui.el("div", { class = "tb-err", text = e }))
			end
			local chips: { any } = {}
			local sel_item: any = nil
			for _, p in (diag.profiles or {}) do
				if p.id == d.selected_profile then sel_item = p end
				local tag = (if p.active then "✓ " else "") .. p.name .. (if p.recommended then " [推荐]" else "")
				table.insert(
					chips,
					ui.el("button", {
						key = "hcp:" .. p.id,
						class = "tb-tpl-chip" .. (if d.selected_profile == p.id then " on" else ""),
						actions = { click = "health-check-prof=" .. p.id },
					}, { ui.el("span", { text = tag }) })
				)
			end
			if not sel_item and diag.profiles and diag.profiles[1] then sel_item = diag.profiles[1] end
			table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, chips))
			if sel_item then
				local p_tone = if sel_item.review_available then "ok" else "warn"
				table.insert(
					body,
					ui.el("div", { class = "tb-health-verdict " .. p_tone }, {
						ui.el("span", { class = "tb-label", text = sel_item.name }),
						ui.el("span", {
							class = "tb-badge tb-delivery-badge " .. p_tone,
							text = if sel_item.review_available then "审查可用" else "审查受限",
						}),
					})
				)
				local stat_line = "冲突 "
					.. tostring(sel_item.conflict_count)
					.. " · 软只读 "
					.. tostring(#sel_item.soft_readonly_bots)
					.. " · 缺备 "
					.. tostring(#sel_item.no_fallback_bots)
					.. " · 同源网关 "
					.. tostring(#sel_item.same_gateway_bots)
					.. " · 网关未知 "
					.. tostring(#sel_item.unknown_gateway_bots)
					.. " · 旧会话 "
					.. tostring(sel_item.stale_session_count)
				table.insert(body, ui.el("div", { class = "tb-note", text = stat_line }))
				local mrows: { any } = {}
				for _, r in (sel_item.rows or {}) do
					local gw_text = if r.gateway_relation == "same_origin"
						then "同源网关"
						elseif r.gateway_relation == "distinct" then "异源网关"
						elseif r.gateway_relation == "unknown" then "网关未知"
						else "无备用"
					local ro_text = if r.read_only_enforcement == "tool_restricted"
						then "工具只读"
						elseif r.read_only_enforcement == "soft_only" then "软只读降级"
						else "可写"
					local ro_cls = if r.read_only_enforcement == "tool_restricted"
						then "hard"
						elseif r.read_only_enforcement == "soft_only" then "soft"
						else ""
					local model_desc = (r.model or "未配置模型")
						.. (if r.fallback_model then " → " .. r.fallback_model else " · 缺备")
						.. " · "
						.. gw_text
						.. (if #r.stale_panes > 0 then " · 旧会话#" .. tostring(#r.stale_panes) else "")
					table.insert(
						mrows,
						ui.el("div", { key = "hcm:" .. r.bot, class = "tb-pm-row" }, {
							ui.el("span", { class = "tb-pm-bot", text = r.bot }),
							ui.el("span", { class = "tb-pm-agent", text = r.role_label }),
							ui.el("span", { class = "tb-pm-model", text = model_desc, title = model_desc }),
							ui.el("span", { class = "tb-pm-ro " .. ro_cls, text = ro_text }),
						})
					)
				end
				table.insert(body, ui.el("div", { class = "tb-pm-list" }, mrows))
				for _, pair in (sel_item.review_pairs or {}) do
					local ok_p = pair.preflight.allowed and pair.preflight.status == "ok"
					local ptxt = pair.impl_bot
						.. " → "
						.. pair.review_bot
						.. "："
						.. (if ok_p then "通过" else table.concat(pair.preflight.reasons, "；"))
					table.insert(body, ui.el("div", { class = if ok_p then "tb-note" else "tb-err", text = ptxt }))
				end
				for _, issue in (sel_item.issues or {}) do
					table.insert(body, ui.el("div", { class = "tb-note tb-wrap", text = "• " .. issue }))
				end
			end
			if diag.stale_sessions and #diag.stale_sessions > 0 then
				table.insert(body, ui.el("span", { class = "tb-label", text = "仍沿用旧路由的活动会话" }))
				for _, st_s in diag.stale_sessions do
					table.insert(
						body,
						ui.el("div", {
							class = "tb-note tb-wrap",
							text = "#" .. tostring(st_s.pane) .. " " .. st_s.bot .. "：" .. st_s.reason,
						})
					)
				end
			end
			if diag.recommended_profile_name then
				table.insert(
					body,
					ui.el("div", {
						class = "tb-note",
						text = "推荐合格路线（仅建议，不自动修改）："
							.. diag.recommended_profile_name,
					})
				)
			end
		elseif tab == "dispatch" then
			local bot_names: { string } = {}
			for _, m in (s.bots or {}) do
				table.insert(bot_names, m.name)
			end
			local impl_chips: { any } = {}
			local rev_chips: { any } = {}
			for _, bn in bot_names do
				table.insert(
					impl_chips,
					ui.el("button", {
						key = "hci:" .. bn,
						class = "tb-tpl-chip" .. (if d.impl_bot == bn then " on" else ""),
						actions = { click = "dcheck-impl=" .. bn },
					}, { ui.el("span", { text = bn }) })
				)
				table.insert(
					rev_chips,
					ui.el("button", {
						key = "hcr:" .. bn,
						class = "tb-tpl-chip" .. (if d.review_bot == bn then " on" else ""),
						actions = { click = "dcheck-rev=" .. bn },
					}, { ui.el("span", { text = bn }) })
				)
			end
			table.insert(body, ui.el("span", { class = "tb-label", text = "实现 Bot" }))
			table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, impl_chips))
			table.insert(body, ui.el("span", { class = "tb-label", text = "审查 Bot" }))
			table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, rev_chips))
			table.insert(
				body,
				ui.el("div", { class = "tb-health-opt-row" }, {
					btn(
						(if d.require_hard_readonly then "☑ " else "☐ ") .. "工具只读（非沙箱）",
						"dcheck-hard-ro",
						{
							size = "sm",
							variant = if d.require_hard_readonly then "on" else "ghost",
							title = "要求强制工具只读（非系统沙箱）",
						}
					),
				})
			)
			for _, node in render_preflight_summary(d) do
				table.insert(body, node)
			end
		else
			local todos = if sum then (sum.todos or {}) else {}
			if #todos == 0 then
				table.insert(
					body,
					ui.el("div", { class = "tb-note", text = "当前没有审查阻塞或待验收任务。" })
				)
			else
				for i, t in todos do
					table.insert(
						body,
						ui.el("button", {
							key = "hcd:" .. tostring(i),
							class = "tb-health-item " .. t.tone,
							actions = { click = "health-goto-task=" .. t.key },
						}, {
							ui.el("span", { class = "tb-health-item-k", text = t.bot .. " · " .. t.label }),
							ui.el("span", {
								class = "tb-health-item-d",
								text = t.job_id .. " #" .. tostring(t.index) .. " · " .. t.detail,
							}),
						})
					)
				end
			end
		end
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			btn("刷新诊断", "health-check-refresh", { size = "sm", icon = "refresh" }),
			ui.el("div", { class = "tb-grow" }),
			btn("关闭", "dlg-close"),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "团队健康检查（只读）",
				icon = "shield",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form", class = "tb-health-modal-scroll" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "dispatch-check" then
		local is_rework = d.mode == "rework"
		local body: { any } = {}
		if is_rework then
			if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
			table.insert(
				body,
				ui.el("div", {
					class = "tb-note tb-wrap",
					text = "返修目标：" .. tostring(d.impl_bot or "?") .. " · 关联阻塞任务：" .. tostring(
						d.source_job_id or "?"
					) .. " #" .. tostring(d.source_index or "?") .. (if d.source_version
							and d.source_version ~= ""
						then " · 原阻塞版本 " .. d.source_version
						else ""),
				})
			)
			table.insert(
				body,
				ui.el("div", { key = "dcvf", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = "新产物版本（必填，须区别于原版本）" }),
					ui.node("input", {
						key = DCHECK_VER_FIELD,
						text = d.version.text,
						cursor = tf.utf16(d.version),
						placeholder = "例如 v2 或新 commit SHA",
					}),
				})
			)
			local r_opts = d.rework_routes or {}
			if #r_opts > 0 then
				table.insert(
					body,
					ui.el("span", {
						class = "tb-label",
						text = "一次性返修路线（不修改全局默认）",
					})
				)
				local r_chips: { any } = {}
				for _, opt in r_opts do
					local sel = (d.route_profile == opt.profile_id) or (d.route_profile == nil and opt.active)
					local tag = opt.profile_name
						.. (if opt.active then " (当前)" else "")
						.. (if opt.config_no_auto_fallback then " · 关自动回退" else "")
					table.insert(
						r_chips,
						ui.el("button", {
							key = "rwroute:" .. opt.profile_id,
							class = "tb-tpl-chip" .. (if sel then " on" else ""),
							title = tostring(opt.route.agent)
								.. " · "
								.. tostring(opt.route.model or "未配置")
								.. (
									if opt.route.auto_fallback_enabled
										then " · 自动回退开"
										else " · 自动回退关"
								),
							actions = { click = "dcheck-route=" .. opt.profile_id },
						}, { ui.el("span", { text = tag }) })
					)
				end
				table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, r_chips))
				if d.rework_route then
					local rr = d.rework_route
					local rr_note = "当前返修路线："
						.. tostring(d.effective_profile_id or "默认")
						.. " · "
						.. tostring(rr.agent)
						.. " / "
						.. tostring(rr.model or "未配置")
					if rr.auto_fallback_enabled then
						rr_note ..= " · 自动回退：开" .. (if rr.fallback_model
							then "（" .. rr.fallback_model .. "）"
							else "") .. "。提示：宿主未提供完整有序切换链时，后续独立复审会标为待核实，不报通过。"
					else
						rr_note ..= " · 自动回退：关（仅配置关闭；仍待可信运行时提供完整模型链，未接入前复审将标为待核实）"
					end
					table.insert(
						body,
						ui.el("div", {
							class = if rr.auto_fallback_enabled then "tb-note tb-wrap warn" else "tb-note tb-wrap",
							text = rr_note,
						})
					)
				end
			end
		else
			table.insert(
				body,
				ui.el("div", {
					class = "tb-note tb-wrap",
					text = "送审关联："
						.. tostring(d.impl_job_id or "?")
						.. " #"
						.. tostring(d.impl_index or "?")
						.. " · 路线不改全局默认，不自动跨账号",
				})
			)
			table.insert(
				body,
				ui.el("div", { key = "dcvf", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = "变更版本（必填）" }),
					ui.node("input", {
						key = DCHECK_VER_FIELD,
						text = d.version.text,
						cursor = tf.utf16(d.version),
						placeholder = "例如 commit SHA 或 v1",
					}),
				})
			)
			local rev_chips: { any } = {}
			for _, m in (s.bots or {}) do
				table.insert(
					rev_chips,
					ui.el("button", {
						key = "dcr:" .. m.name,
						class = "tb-tpl-chip" .. (if d.review_bot == m.name then " on" else ""),
						actions = { click = "dcheck-rev=" .. m.name },
					}, { ui.el("span", { text = m.name }) })
				)
			end
			table.insert(body, ui.el("span", { class = "tb-label", text = "审查 Bot" }))
			table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, rev_chips))
			table.insert(
				body,
				ui.el("div", { class = "tb-health-opt-row" }, {
					btn(
						(if d.require_hard_readonly then "☑ " else "☐ ") .. "工具只读（非沙箱）",
						"dcheck-hard-ro",
						{
							size = "sm",
							variant = if d.require_hard_readonly then "on" else "ghost",
							title = "要求强制工具只读（非系统沙箱）",
						}
					),
				})
			)
			for _, node in render_preflight_summary(d) do
				table.insert(body, node)
			end
		end
		table.insert(
			body,
			ui.el("div", { key = "dcpf", class = "tb-field" }, {
				ui.el("span", {
					class = "tb-label",
					text = if is_rework then "返修指令（必填）" else "复审指令（必填）",
				}),
				ui.node("editor", {
					key = DCHECK_PROMPT_FIELD,
					text = d.prompt.text,
					cursor = tf.utf16(d.prompt),
					maxLines = 5,
					placeholder = if is_rework
						then "说明需修复的阻塞项、范围与验证要求…"
						else "说明本次复审重点、版本与检查范围…",
				}),
			})
		)
		local can_submit = is_rework or (d.preflight ~= nil and d.preflight.allowed == true)
		local foot_kids: { any } = {
			btn("取消", "dlg-close"),
			ui.el("div", { class = "tb-grow" }),
		}
		if not is_rework then
			table.insert(
				foot_kids,
				btn("重检", "dcheck-recheck", { size = "sm", icon = "refresh", title = "重新检查派单条件" })
			)
		end
		table.insert(
			foot_kids,
			btn(if is_rework then "派返修" else "派发复审", "dcheck-submit", {
				variant = "primary",
				icon = "send",
				disabled = not can_submit,
				title = if is_rework then "确认派返修" else "确认并派发复审",
			})
		)
		local foot = ui.el("div", { key = "foot", class = "tb-foot wrap" }, foot_kids)
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = if is_rework then "确认派发返修" else "独立复审预检",
				icon = "shield",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form", class = "tb-health-modal-scroll" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "handoff" then
		sync_handoff_fields(d)
		local draft: handoff.Draft = d.draft
		local fresh = draft.freshness
		local body: { any } = {}
		if fresh and fresh.needs_recheck and #fresh.reasons > 0 then
			table.insert(
				body,
				ui_kit.banner(ui, "warn", {
					key = "hoff-recheck",
					wrap = true,
					text = "需要重新核对：\n- " .. table.concat(fresh.reasons, "\n- "),
				})
			)
		end
		table.insert(
			body,
			ui.el("div", { key = "hoff-auth", class = "tb-delivery-card" }, {
				ui.el("span", { class = "tb-label", text = "只读规则说明" }),
				ui.el("div", { class = "tb-note tb-wrap", text = handoff.AUTHORIZATION_NOTICE }),
			})
		)
		if d.err then
			table.insert(body, ui_kit.banner(ui, "error", { key = "hoff-err", wrap = true, text = d.err }))
		end
		table.insert(
			body,
			ui.el("span", { class = "tb-label", text = "接收会话（仅允许同项目且空闲）" })
		)
		local targets: { handoff.TargetCandidate } = d.targets or {}
		local selected_target = find_handoff_target(targets, d.target_pane)
		if #targets == 0 then
			table.insert(
				body,
				ui.el("div", { class = "tb-note tb-wrap", text = "当前没有在线的 Bot 会话。" })
			)
		else
			local chips: { any } = {}
			for _, t in targets do
				local tc = handoff.check_target(draft, t)
				local tag = if tc.ok
					then "可发送"
					elseif tc.code == "CROSS_PROJECT" then "跨项目"
					elseif tc.code == "TARGET_BUSY" then tostring(t.state or "非空闲")
					else "不可用"
				local tail = if t.cwd then folder_tail(t.cwd) else "目录未知"
				table.insert(
					chips,
					ui.el("button", {
						key = "hofftgt:" .. tostring(t.pane),
						class = "tb-tpl-chip" .. (if d.target_pane == t.pane then " on" else ""),
						title = tc.reason or (t.bot .. " #" .. tostring(t.pane) .. " · " .. tail),
						actions = { click = "hoff-target=" .. tostring(t.pane) },
					}, {
						ui.el("span", {
							text = t.bot .. " #" .. tostring(t.pane) .. " · " .. tail .. " · " .. tag,
						}),
					})
				)
			end
			table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, chips))
		end
		local t_check = handoff.check_target(draft, selected_target)
		if not t_check.ok then
			table.insert(
				body,
				ui.el(
					"div",
					{ key = "hoff-tgt-err", class = "tb-err tb-wrap", text = t_check.reason or "目标不可用" }
				)
			)
		end
		for _, f in draft.fields do
			local fld_key = HANDOFF_FIELD_PREFIX .. f.key
			local field_kids: { any } = {
				ui.el("div", { class = "tb-toolbar tb-wrap" }, {
					btn((if f.enabled then "☑ " else "☐ ") .. f.label, "hoff-toggle=" .. f.key, {
						variant = "ghost",
						size = "sm",
						title = "勾选保留或取消移除该项",
					}),
					if f.hint
						then ui.el("span", { class = "tb-note tb-wrap", text = f.hint })
						else ui.el("span", { text = "" }),
				}),
			}
			if f.enabled then
				table.insert(
					field_kids,
					ui.node("editor", {
						key = fld_key,
						text = d.tf_fields[f.key].text,
						cursor = tf.utf16(d.tf_fields[f.key]),
						maxLines = 4,
						placeholder = "编辑" .. f.label .. "…",
					})
				)
			end
			table.insert(body, ui.el("div", { key = "hf_" .. f.key, class = "tb-field" }, field_kids))
		end
		table.insert(
			body,
			ui.el("div", { key = "hoff-preview", class = "tb-delivery-card" }, {
				ui.el("span", { class = "tb-label", text = "最终发送预览（发送内容与此一致）" }),
				ui.el("div", { class = "tb-note tb-wrap", text = handoff.render_message(draft) }),
			})
		)
		local foot = ui.el("div", { key = "foot", class = "tb-foot wrap" }, {
			btn("取消", "dlg-close", { title = "取消并不写入任何记录" }),
			btn(
				"刷新核对",
				"hoff-recheck",
				{ icon = "refresh", title = "重新读取任务与目标状态（不改写草稿）" }
			),
			btn("发送交接包", "hoff-submit", {
				variant = "primary",
				icon = "send",
				disabled = not t_check.ok or handoff.count_enabled_fields(draft) == 0,
				title = if not t_check.ok
					then (t_check.reason or "目标不可用")
					elseif handoff.count_enabled_fields(draft) == 0 then "请至少保留一项非空内容"
					else "发送当前预览内容给所选空闲会话",
			}),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "会话交接包",
				icon = "send",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form", class = "tb-health-modal-scroll" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "profile-manage" then
		local plist = s.profiles or {}
		local sel_def: bots.ProfileSummary? = nil
		local chips: { any } = {}
		for _, p in plist do
			if p.id == d.selected then sel_def = p end
			table.insert(
				chips,
				ui.el("button", {
					key = "pchip:" .. p.id,
					class = "tb-tpl-chip" .. (if d.selected == p.id then " on" else ""),
					title = if p.note ~= "" then p.note else p.id,
					actions = { click = "profile-manage-sel=" .. p.id },
				}, {
					ui.el("span", { text = (if p.active then "✓ " else "") .. p.name }),
				})
			)
		end
		local matrix_rows: { any } = {}
		for _, r in (d.rows or {}) do
			local model_text = r.model or "Agent 默认"
			if r.fallback_model then
				local fb_prefix = if r.fallback_agent ~= r.agent
					then (bots.AGENT_LABELS[r.fallback_agent] or r.fallback_agent) .. " · "
					else ""
				model_text ..= "  →  " .. fb_prefix .. r.fallback_model .. (if not r.fallback_auto
					then " (手动)"
					else "")
			end
			table.insert(
				matrix_rows,
				ui.el("div", { key = "pm:" .. r.bot, class = "tb-pm-row" }, {
					ui.el("span", { class = "tb-pm-bot", text = r.bot }),
					ui.el("span", { class = "tb-pm-agent", text = bots.AGENT_LABELS[r.agent] or r.agent }),
					ui.el("span", { class = "tb-pm-model", text = model_text, title = model_text }),
					if r.read_only_mode == "hard"
						then ui.el("span", { class = "tb-pm-ro hard", text = "物理只读" })
						elseif r.read_only_mode == "soft" then ui.el(
							"span",
							{ class = "tb-pm-ro soft", text = "软只读" }
						)
						else nil,
				})
			)
		end
		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { class = "tb-err", text = d.err })) end
		if #chips > 0 then
			table.insert(
				body,
				ui.el("div", { key = "plist", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = "已有预设（点击查看各 Bot 生效模型）" }),
					ui.el("div", { class = "tb-mem-tabs" }, chips),
				})
			)
		else
			table.insert(
				body,
				ui.el("div", {
					class = "tb-label",
					text = "还没有保存任何预设，点击下方「另存为新预设」即可从当前配置创建。",
				})
			)
		end
		if sel_def then
			local meta_line = "ID: " .. sel_def.id .. (if sel_def.note ~= "" then " · " .. sel_def.note else "")
			table.insert(
				body,
				ui.el("div", { key = "pinfo", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = meta_line }),
					ui.el("div", { class = "tb-pm-list" }, matrix_rows),
				})
			)
		end
		local foot_kids: { any } = {
			btn("另存为新预设…", "profile-save-open", { size = "sm", icon = "plus" }),
		}
		if sel_def then
			local busy = s.profile_saving == true
			table.insert(
				foot_kids,
				btn(
					"用当前覆盖更新",
					"profile-manage-overwrite=" .. sel_def.id,
					{ size = "sm", disabled = busy }
				)
			)
			table.insert(
				foot_kids,
				btn("删除", "profile-manage-del=" .. sel_def.id, { size = "sm", variant = "danger", disabled = busy })
			)
		end
		table.insert(foot_kids, ui.el("div", { class = "tb-grow" }))
		if sel_def and not sel_def.active then
			table.insert(
				foot_kids,
				btn(
					"启用此预设",
					"profile-manage-use=" .. sel_def.id,
					{ variant = "primary", icon = "check", disabled = s.profile_saving == true }
				)
			)
		else
			table.insert(foot_kids, btn("关闭", "dlg-close"))
		end
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, foot_kids)
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "管理预设",
				icon = "sliders",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	elseif d.kind == "settings" then
		local caps = bots.capabilities(d.agent)
		local mcp_notice: string? = nil
		if d.mcp_mode == "legacy" then
			local mode = bots.mcp_policy(d.agent, d.original.mcps)
			mcp_notice = if mode == "allowlist"
				then "所选 Agent 将应用已保存的白名单：" .. d.original_mcps_text
				elseif mode == "disabled" then "所选 Agent 将应用已保存的设置，禁用全部 MCP。"
				else "已保存的 MCP 设置在当前选择中不生效。"
		elseif (d.mcp_mode == "allowlist" and d.agent ~= "omp") or (d.mcp_mode == "disabled" and d.agent ~= "pi") then
			mcp_notice = "当前 Agent 无法应用所选 MCP 策略。"
		end
		local agent_chips: { any } = {}
		for _, agent in bots.AGENTS do
			table.insert(
				agent_chips,
				ui.el("button", {
					key = "agent:" .. agent,
					class = "tb-tpl-chip" .. (if d.agent == agent then " on" else ""),
					actions = { click = "set-agent=" .. agent },
				}, { ui.el("span", { text = bots.AGENT_LABELS[agent] }) })
			)
		end
		local catalog_agent = if d.model_slot == "fallback" then d.fallback_agent else d.agent
		local catalog = d.catalogs[catalog_agent]
		local labels = d.model_labels[catalog_agent]
		local slot = if d.model_slot == "fallback" then d.fallback else d.model
		local fb_agent_chips: { any } = {}
		for _, agent in bots.AGENTS do
			table.insert(
				fb_agent_chips,
				ui.el("button", {
					key = "fba:" .. agent,
					class = "tb-tpl-chip" .. (if d.fallback_agent == agent then " on" else ""),
					actions = { click = "set-fb-agent=" .. agent },
				}, { ui.el("span", { text = bots.AGENT_LABELS[agent] }) })
			)
		end
		local model_chips: { any } = {
			btn(if d.model_slot == "fallback" then "不配备用" else "Agent 默认", "set-model=", { size = "sm" }),
		}
		local query = if d.filter_models then string.lower(string.gsub(slot.text, "^%s*(.-)%s*$", "%1")) else ""
		local first = (d.model_page - 1) * MODEL_PAGE_SIZE + 1
		local last = first + MODEL_PAGE_SIZE - 1
		local matches = 0
		if catalog then
			for _, mc in catalog do
				local label = if labels then labels[mc] or mc else mc
				if
					query == ""
					or string.find(string.lower(mc), query, 1, true)
					or (label ~= mc and string.find(string.lower(label), query, 1, true))
				then
					matches += 1
					if matches >= first and matches <= last then
						table.insert(
							model_chips,
							ui.el("button", {
								key = "mc:" .. mc,
								class = "tb-tpl-chip" .. (if slot.text == mc then " on" else ""),
								actions = { click = "set-model=" .. mc },
							}, { ui.el("span", { text = label }) })
						)
					end
				end
			end
		end
		local pages = math.ceil(matches / MODEL_PAGE_SIZE)
		local think_chips: { any } = {}
		for _, th in bots.THINKING_CHOICES do
			table.insert(
				think_chips,
				ui.el("button", {
					key = "th:" .. (if th == "" then "default" else th),
					class = "tb-tpl-chip" .. (if d.thinking == th then " on" else ""),
					actions = { click = "set-thinking=" .. th },
				}, { ui.el("span", { text = if th == "" then "默认" else th }) })
			)
		end
		local dir_chips: { any } = {}
		for idx, ad in d.add_dirs do
			table.insert(
				dir_chips,
				ui.el("button", {
					key = "ad:" .. tostring(idx),
					class = "tb-ws-chip",
					title = ad .. "（点击移除）",
					actions = { click = "set-rm-dir=" .. tostring(idx) },
				}, {
					ui.node("icon", { name = "folder" }),
					ui.el("span", { text = folder_tail(ad) .. " ×" }),
				})
			)
		end

		local toggles: { any } = {}
		if caps.read_only then
			table.insert(
				toggles,
				ui.el("button", {
					key = "tog-ro",
					class = "tb-tpl-chip" .. (if d.read_only then " on" else ""),
					actions = { click = "set-tog-ro" },
				}, {
					ui.node("icon", { name = "lock" }),
					ui.el("span", {
						text = if d.read_only then "只读工具限制已开启" else "开启只读工具限制",
					}),
				})
			)
		end
		table.insert(
			toggles,
			ui.el("button", {
				key = "tog-watch",
				class = "tb-tpl-chip" .. (if d.watch_failures then " on" else ""),
				actions = { click = "set-tog-watch" },
			}, {
				ui.node("icon", { name = "warn" }),
				ui.el("span", {
					text = if d.watch_failures
						then "已开启：命令失败诊断提示"
						else "开启：命令失败诊断提示",
				}),
			})
		)
		table.insert(
			toggles,
			ui.el("button", {
				key = "tog-tidy",
				class = "tb-tpl-chip" .. (if d.auto_tidy then " on" else ""),
				actions = { click = "set-tog-tidy" },
			}, {
				ui.node("icon", { name = "wand" }),
				ui.el("span", {
					text = if d.auto_tidy
						then "已开启：每日 23:30 整理记忆"
						else "开启：每日 23:30 整理记忆",
				}),
			})
		)

		local fields: { any } = {
			if s.active_profile
				then ui_kit.banner(ui, "info", {
					key = "profile-note",
					wrap = true,
					text = "当前预设「"
						.. s.active_profile.name
						.. "」：修改 Agent 与主备模型将写入此预设，其余设置仍写入 bot.json。",
				})
				else nil,
			ui.el("div", { key = "agent", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "Agent（仅影响新会话）" }),
				ui.el("div", { class = "tb-mem-tabs" }, agent_chips),
				if d.agent ~= "omp"
					then ui.el("span", {
						class = "tb-label",
						text = "使用 Tern ACP，推理强度由会话中的 Agent 控件管理。",
					})
					else nil,
				ui.el("span", {
					class = "tb-label",
					text = if caps.skills
						then "支持专属技能加载策略。"
						else "专属技能选择会写入提示上下文。",
				}),
			}),
			ui.el("div", { key = "mf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "默认模型（留空使用 Agent 默认）" }),
				ui.node("input", {
					key = "model",
					text = d.model.text,
					cursor = tf.utf16(d.model),
					placeholder = "搜索或直接输入模型 ID",
				}),
				ui.el("span", {
					class = "tb-label",
					text = if d.fallback_agent ~= d.agent
						then "备用模型（跨 Agent：在会话菜单手动切换，新会话带上最近对话摘录）"
						elseif
							d.agent == "omp" and d.original_json.fallbackAuto ~= false
						then "备用模型（会话中出错自动切换，主备互切）"
						else "备用模型（会话出错时在会话菜单手动切换）",
				}),
				ui.node("input", {
					key = FALLBACK_FIELD,
					text = d.fallback.text,
					cursor = tf.utf16(d.fallback),
					placeholder = "留空不配备用；点此后下方列表选择备用模型",
				}),
				if d.model_slot == "fallback"
					then ui.el("span", { class = "tb-label", text = "备用模型所用 Agent" })
					else nil,
				if d.model_slot == "fallback" then ui.el("div", { class = "tb-mem-tabs" }, fb_agent_chips) else nil,
				ui.el("span", {
					class = "tb-label",
					text = if d.model_slot == "fallback"
						then "下方列表正在选择：备用模型（" .. bots.AGENT_LABELS[d.fallback_agent] .. "）"
						else "下方列表正在选择：默认模型",
				}),
				ui.el("div", { class = "tb-mem-tabs" }, model_chips),
				if not catalog
					then ui.el("span", { class = "tb-label", text = "正在读取模型列表…" })
					elseif #catalog == 0 then ui.el(
						"span",
						{ class = "tb-label", text = "无法列出模型，可手动输入" }
					)
					elseif matches == 0 then ui.el(
						"span",
						{ class = "tb-label", text = "无匹配模型，可直接保存输入的 ID" }
					)
					else ui.el("div", { class = "tb-mem-tabs" }, {
						btn(
							"上一页",
							if d.model_page > 1 then "model-prev" else nil,
							{ size = "sm", disabled = d.model_page == 1 }
						),
						ui.el("span", {
							class = "tb-label",
							text = string.format("%d 个模型 · %d/%d 页", matches, d.model_page, pages),
						}),
						btn(
							"下一页",
							if d.model_page < pages then "model-next" else nil,
							{ size = "sm", disabled = d.model_page == pages }
						),
					}),
			}),
			if d.agent == "omp"
				then ui.el("div", { key = "tf", class = "tb-field" }, {
					ui.el("span", { class = "tb-label", text = "推理强度" }),
					ui.el("div", { class = "tb-mem-tabs" }, think_chips),
				})
				else nil,
			ui.el("div", { key = "df", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "额外工作区" }),
				if caps.add_dirs
					then ui.el("div", { key = "adrow", class = "tb-ask-row" }, {
						ui.node("input", {
							key = "adddir",
							text = d.new_dir.text,
							cursor = tf.utf16(d.new_dir),
							placeholder = "输入目录路径…",
						}),
						btn("添加", "set-add-dir", { size = "sm", icon = "plus" }),
						if s.focused_cwd then btn("+ 当前目录", "set-add-cur-dir", { size = "sm" }) else nil,
					})
					else ui.el("span", {
						class = "tb-label",
						text = if #d.add_dirs == 0
							then "当前 Agent 不支持额外工作区。"
							else "当前 Agent 不使用已保存的额外工作区：" .. table.concat(
								d.add_dirs,
								"、"
							),
					}),
				if caps.add_dirs and #dir_chips > 0 then ui.el("div", { class = "tb-ws-row" }, dir_chips) else nil,
			}),
			ui.el("div", { key = "mcpf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "MCP" }),
				if caps.mcps
					then ui.el("div", { class = "tb-mem-tabs" }, {
						btn(
							"继承默认",
							"set-mcp=inherit",
							{ size = "sm", variant = if d.mcp_mode == "inherit" then "primary" else nil }
						),
						if d.agent == "pi"
							then btn(
								"全部禁用",
								"set-mcp=disabled",
								{ size = "sm", variant = if d.mcp_mode == "disabled" then "primary" else nil }
							)
							else btn(
								"指定白名单",
								"set-mcp=allowlist",
								{ size = "sm", variant = if d.mcp_mode == "allowlist" then "primary" else nil }
							),
					})
					else ui.el("span", { class = "tb-label", text = "当前 Agent 自行管理 MCP。" }),
				if d.agent == "omp" and d.mcp_mode == "allowlist"
					then ui.node("input", {
						key = "mcps",
						text = d.mcps.text,
						cursor = tf.utf16(d.mcps),
						placeholder = "例如：github, context7",
					})
					else nil,
				if mcp_notice then ui.el("span", { class = "tb-label", text = mcp_notice }) else nil,
			}),
			ui.el("div", { key = "af", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "安全与联动" }),
				ui.el("div", { class = "tb-mem-tabs" }, toggles),
				ui.el("span", {
					class = "tb-label",
					text = if caps.read_only
						then "只读设置仅限制 Agent 内置工具。MCP 和系统访问权限由各自配置决定。"
						elseif d.read_only then "已保存只读设置，当前 Agent 无法应用。"
						else "当前 Agent 无法应用插件的只读工具限制。",
				}),
			}),
		}
		-- Conditional fields leave nil holes; children lists must be contiguous or the renderer drops the rest.
		local body: { any } = {}
		if d.err then table.insert(body, ui.el("div", { key = "err", class = "tb-err", text = d.err })) end
		for i = 1, table.maxn(fields) do
			if fields[i] ~= nil then table.insert(body, fields[i]) end
		end
		local target_chips: { any } = {}
		if d.dispatch_mode == "list" then
			local names = table.clone(d.dispatch_targets)
			for _, bot in s.bots do
				if bot.name ~= d.bot and not table.find(names, bot.name) then table.insert(names, bot.name) end
			end
			local seen: { [string]: boolean } = {}
			for _, name in names do
				if not seen[name] then
					seen[name] = true
					table.insert(
						target_chips,
						ui.el("button", {
							key = "dt:" .. name,
							class = "tb-tpl-chip" .. (if table.find(d.dispatch_targets, name) then " on" else ""),
							actions = { click = "set-dispatch-target=" .. name },
						}, { ui.el("span", { text = name }) })
					)
				end
			end
		end
		table.insert(
			body,
			ui.el("div", { key = "dispatch", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "可转派的 Bot（dispatchAllow）" }),
				ui.el("div", { class = "tb-mem-tabs" }, {
					btn(
						"所有 Bot",
						"set-dispatch-mode=all",
						{ size = "sm", variant = if d.dispatch_mode == "all" then "primary" else nil }
					),
					btn(
						"指定 Bot",
						"set-dispatch-mode=list",
						{ size = "sm", variant = if d.dispatch_mode == "list" then "primary" else nil }
					),
				}),
				if #target_chips > 0 then ui.el("div", { class = "tb-mem-tabs" }, target_chips) else nil,
				ui.el("span", {
					class = "tb-label",
					text = if d.dispatch_mode == "invalid"
						then "已保存的转派配置格式异常，可选择新策略。"
						elseif
							d.dispatch_mode == "list" and #d.dispatch_targets == 0
						then "未选任何 Bot，禁止转派。"
						else "自派、循环转派和超出层级的请求仍会被拒绝。",
				}),
			})
		)
		table.insert(body, runtime.render(s, d.original, btn))
		if d.config_error then body = { ui.el("div", { class = "tb-err", text = d.config_error }) } end
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			if d.config_error
				then btn("重新载入", "reload-settings", { icon = "revert" })
				else btn("保存", "dlg-save-settings", {
					variant = "primary",
					icon = "check",
					disabled = d.saving == true or s.profile_saving == true,
				}),
		})
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "Agent、模型与联动 · " .. d.bot,
				icon = "sliders",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, {
				ui.node("scroll", { key = "form", role = "tern-bots.settings-form" }, body),
				foot,
				btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
			}),
		})
	end
	return nil
end

local function page_tabs(s: any): any
	local cols = s.cols or 40
	local icon_only = cols < 26
	local show_icons = cols >= 34 or icon_only
	local team_full = "团队 " .. tostring(#s.bots)
	local feishu_full = "飞书 " .. tostring(#s.feishu.members)
	local tasks_full = "任务"
	local pages = ui.el("div", { key = "pages", class = "tb-page-tabs" }, {
		btn(if icon_only then tostring(#s.bots) else team_full, "open-team-tab", {
			size = "sm",
			variant = if s.page == "team" then "on" else "ghost",
			icon = if show_icons then "users" else nil,
			title = team_full,
		}),
		btn(if icon_only then tostring(#s.feishu.members) else feishu_full, "open-feishu-tab", {
			size = "sm",
			variant = if s.page == "feishu" then "on" else "ghost",
			icon = if show_icons then "globe" else nil,
			title = feishu_full,
		}),
		btn(if icon_only then "" else tasks_full, "open-tasks-tab", {
			size = "sm",
			variant = if s.page == "tasks" then "on" else "ghost",
			icon = if show_icons then "list" else nil,
			title = tasks_full,
		}),
	})
	local fold = if s.window_state and s.window_state.activity_rail
		then btn("", "request-fold-sidebar", {
			icon = "arrow-left",
			size = "sm",
			variant = "ghost",
			title = "收起 Bots 主栏，显示头像栏",
		})
		else nil
	return ui.el("div", { key = "page-bar", class = "tb-page-bar" }, { pages, fold })
end

local panel: BlockDef<any> = {
	features = { "edit" },

	init = function(cx, args, saved)
		local restored = if type(saved) == "table" then saved.source else args[2]
		local name = if type(saved) == "table" then saved.sel else args[3]
		local raw_sid = if saved == nil then args[4] else nil
		local expected_sid: number? = if type(raw_sid) == "number" and raw_sid == raw_sid
			then raw_sid
			elseif type(raw_sid) == "string" and string.match(raw_sid, "^%-?%d+$") then tonumber(raw_sid)
			else nil
		local selected = if type(name) == "string" and bots.is_bot(name) then name else nil
		local s: any = {
			cx = cx,
			cols = cx.cols,
			bots = {},
			live = {},
			window_nav = {},
			feishu_panes = {},
			nav_collapsed = {},
			focused_cwd = nil,
			focused_pane = nil,
			last_failure = nil,
			blobs = {},
			sel = selected,
			expanded = selected,
			show_older = {},
			hist_page = {},
			multi_mode = false,
			multi_dispatch = "squad",
			multi = {},
			query = tf.new(""),
			page = if restored == "feishu" or restored == "tasks" then restored else "team",
			runtime_hindsight_health_url = "http://localhost:8888/health",
			tasks = {},
			feishu = feishu.new(),
			delegate = delegate.init(),
			ask = tf.new(""),
			window = args[1] or "",
			initial_window = if expected_sid ~= nil and type(args[1]) == "string" then args[1] else nil,
			initial_sid = if expected_sid ~= nil and type(args[1]) == "string" then expected_sid else nil,
			discover_after = 0,
			avatar_cache = {},
			expr_cache = {},
			alive = true,
		}
		refresh_window(s, nil)
		reload_bots(s)
		feishu.refresh(s)
		refresh_health_cache(s, true)
		local function tick()
			tern.timer(2500, function()
				if not s.alive or not pane_alive(s.cx.pane) then
					s.alive = false
					return
				end
				if not s.confirm then feishu.tick(s) end
				delegate.tick(s)
				local prof_changed = refresh_profiles_if_changed(s)
				if not s.dialog and not s.confirm then
					local changed = refresh_window(s, nil)
					if prof_changed then changed = true end
					if s.page == "tasks" and not s.tasks.retry_target and not s.tasks.settings then
						local tasks_changed = tasks.refresh(s)
						if tasks_changed then
							changed = true
							s.health_summary = task_view.board_summary(s, s.health_diag)
						elseif not s.health_summary then
							s.health_summary = task_view.board_summary(s, s.health_diag)
							changed = true
						end
					elseif tern.now() >= (s.health_due or 0) then
						changed = refresh_health_cache(s, true, true) or changed
					end
					if tern.now() >= s.bots_due then changed = reload_bots(s, true) or changed end
					local has_timed = false
					for _, entries in s.live do
						for _, le in entries do
							if le.state == "working" or le.state == "waiting_input" then
								has_timed = true
								break
							end
						end
						if has_timed then break end
					end
					if changed or has_timed then s.cx:render() end
				elseif prof_changed then
					s.cx:render()
				end
				tick()
			end)
		end
		tick()
		return s
	end,

	save = function(s) return { sel = s.sel, source = s.page } end,

	resize = function(s, cols, _rows, _cx) s.cols = cols end,

	title = function(s) return "Bots (" .. tostring(#s.bots) .. ")" end,

	view = function(s, _cx)
		local tabs = page_tabs(s)
		if s.page == "tasks" then return { main = ui.col({ tabs, tasks.render(s, btn) }), layer = build_layer(s) } end
		local cloud = s.page == "feishu"
		local items = if cloud then s.feishu.members else s.bots
		local q = member_query(s)
		local source = if cloud then s.feishu else s
		local narrow = (s.cols or 40) < 36
		local list = filter_members(items, q.text)

		local multi_count = #feishu.selected(s)
		for _, on in s.multi do
			if on then
				multi_count += 1
			end
		end
		local more: { any } = {}
		if not cloud then
			table.insert(more, { id = "clean-jobs", label = "清理本项目成功的后台派单", icon = "trash" })
			if s.sel then
				table.insert(more, {
					id = "close-others",
					label = "保留「" .. s.sel .. "」，关闭本项目其他空闲 Bot",
					icon = "x",
				})
			end
			table.insert(more, { id = "stop-all", label = "中断本项目运行中的 Bot", icon = "stop" })
			table.insert(more, { id = "health-check-open=profiles", label = "预设健康检查…", icon = "shield" })
			table.insert(more, { id = "clear-exited", label = "清理已退出会话", icon = "trash" })
		end
		if s.dispatch_result then
			table.insert(more, { id = "feishu-results", label = "查看最近派单结果", icon = "doc" })
		end
		if cloud and not delegate.member(s) then
			table.insert(more, { id = "delegate-open", label = "大飞分身 · 回复建议", icon = "user" })
			table.insert(more, {
				id = "delegate-toggle",
				label = if s.delegate.summary.enabled
					then "关闭大飞分身收件监听"
					else "开启大飞分身收件监听",
				icon = "user",
			})
		end

		local header_left: any
		local profile_dropdown: any? = nil
		if not cloud then
			local active_p = s.active_profile
			local pmenu: { any } = {}
			for _, p in (s.profiles or {}) do
				local pdesc = if p.note ~= "" then (p.name .. " · " .. p.note) else p.name
				table.insert(pmenu, {
					id = "profile-use=" .. p.id,
					label = (if p.active then "✓ " else "  ") .. pdesc,
					icon = "sparkle",
				})
			end
			table.insert(pmenu, {
				id = "profile-use-none",
				label = (if not active_p then "✓ " else "  ") .. "不使用预设（bot.json）",
				icon = "sliders",
			})
			table.insert(
				pmenu,
				{ id = "profile-save-open", label = "将当前配置存为新预设…", icon = "plus" }
			)
			table.insert(pmenu, { id = "profile-manage-open", label = "管理预设…", icon = "sliders" })
			table.insert(pmenu, { id = "health-check-open=profiles", label = "健康检查…", icon = "shield" })
			local profile_text = if s.profile_error then "预设异常" elseif active_p then active_p.name else "Bots"
			local profile_title = if s.profile_error
				then "profiles.json 异常：" .. s.profile_error
				elseif active_p then ("当前预设：" .. active_p.name .. (if active_p.note ~= ""
					then " · " .. active_p.note
					else "") .. "（点击切换或保存新预设）")
				else "点击切换预设或将当前配置存为预设"
			local profile_busy = s.profile_saving == true
			header_left = ui.el("div", { class = "tb-heading" }, {
				ui.el("button", {
					key = "profile-btn",
					class = "tb-profile-btn" .. (if s.profile_error then " err" else "") .. (if s.profile_menu_open
						then " open"
						else "") .. (if profile_busy then " disabled" else ""),
					title = profile_title,
					actions = if profile_busy then nil else { click = "profile-toggle", menu = pmenu },
				}, {
					ui.el("span", { class = "tb-title", text = profile_text }),
					ui.el("span", { class = "tb-profile-caret", text = if s.profile_menu_open then "▴" else "▾" }),
				}),
			})
			if s.profile_menu_open then
				local pop_kids: { any } = {
					ui.el("div", { key = "ppop-title", class = "tb-profile-pop-title", text = "切换预设" }),
				}
				if s.profile_error then
					table.insert(pop_kids, ui.el("div", { class = "tb-err", text = s.profile_error }))
				end
				for _, p in (s.profiles or {}) do
					table.insert(
						pop_kids,
						ui.el("button", {
							key = "ppop:" .. p.id,
							class = "tb-profile-item" .. (if p.active then " on" else "") .. (if profile_busy
								then " disabled"
								else ""),
							title = if p.note ~= "" then p.note else p.id,
							actions = if profile_busy then nil else { click = "profile-use=" .. p.id },
						}, {
							ui.el("div", { class = "tb-profile-item-main" }, {
								ui.el("span", { class = "tb-profile-item-name", text = p.name }),
								if p.note ~= ""
									then ui.el("span", { class = "tb-profile-item-note", text = p.note })
									else nil,
							}),
							if p.active then ui.el("span", { class = "tb-profile-check", text = "✓" }) else nil,
						})
					)
				end
				table.insert(
					pop_kids,
					ui.el("button", {
						key = "ppop:none",
						class = "tb-profile-item" .. (if not active_p then " on" else "") .. (if profile_busy
							then " disabled"
							else ""),
						actions = if profile_busy then nil else { click = "profile-use-none" },
					}, {
						ui.el("div", { class = "tb-profile-item-main" }, {
							ui.el("span", { class = "tb-profile-item-name", text = "不使用预设（bot.json）" }),
						}),
						if not active_p then ui.el("span", { class = "tb-profile-check", text = "✓" }) else nil,
					})
				)
				table.insert(
					pop_kids,
					ui.el("div", { key = "ppop-foot", class = "tb-profile-pop-foot" }, {
						btn(
							"存为新预设…",
							"profile-save-open",
							{ size = "sm", variant = "ghost", icon = "plus" }
						),
						btn(
							"管理预设…",
							"profile-manage-open",
							{ size = "sm", variant = "ghost", icon = "sliders" }
						),
						btn(
							"健康检查…",
							"health-check-open=profiles",
							{ size = "sm", variant = "ghost", icon = "shield" }
						),
					})
				)
				profile_dropdown = ui.el("div", { key = "profile-pop", class = "tb-profile-pop" }, pop_kids)
			end
		else
			header_left = ui.el("div", { class = "tb-heading" }, {
				ui.node("icon", { name = "sparkle" }),
				ui.el("span", { class = "tb-title", text = "Bots" }),
			})
		end

		local header = ui.el("div", { key = "nav", class = "tb-nav" }, {
			header_left,
			btn("", "toggle-search", {
				variant = if source.search_open then "on" else "ghost",
				size = "sm",
				icon = "search",
				title = if cloud then "筛选飞书成员 (/)" else "搜索 Bot (/)",
			}),
			btn(
				if narrow and multi_count == 0 then "" elseif multi_count > 0 then tostring(multi_count) else "",
				"multi-mode",
				{
					variant = if s.multi_mode then "on" else "ghost",
					size = "sm",
					icon = "users",
					title = "多选群发模式",
				}
			),
			btn("", "refresh", { variant = "ghost", size = "sm", icon = "redo", title = "刷新" }),
			btn("", "new", {
				variant = "ghost",
				size = "sm",
				icon = "plus",
				title = if cloud then "添加飞书成员" else "新建 Bot",
			}),
			if #more > 0
				then btn("", nil, {
					variant = "ghost",
					size = "sm",
					icon = "sliders",
					title = "批量操作与更多",
					menu = more,
				})
				else nil,
		})

		local search_box: any? = nil
		if source.search_open or q.text ~= "" or s.focus == SEARCH_FIELD then
			search_box = ui.node("input", {
				key = "search",
				icon = "search",
				text = q.text,
				cursor = tf.utf16(q),
				placeholder = if cloud then "筛选飞书成员…" else "搜索 Bot…",
				clearable = true,
			})
		end

		local fail_banner: any? = nil
		local fail = s.last_failure
		local watcher = if bots.is_recent_failure(fail) then s.watcher else nil
		if watcher and not cloud then
			fail_banner = ui_kit.banner(ui, "error", {
				key = "failbar",
				text = "exit " .. tostring(fail.status or 1) .. " · " .. string.sub(fail.line, 1, 24),
				title = "命令失败：" .. tostring(fail.line),
				actions = {
					btn("让 " .. watcher .. " 诊断", "diagnose=" .. watcher, { size = "sm", variant = "danger" }),
					btn("", "dismiss-fail", { size = "sm", variant = "ghost", icon = "x", title = "忽略" }),
				},
			})
		end
		local titles: { [number]: string } = {}
		for _, p in tern.pane.list() do
			titles[p.pane] = p.title
		end

		local rows: { any } = {}
		if cloud then
			for _, member in list do
				table.insert(rows, feishu_row(s, member))
			end
			if #rows == 0 then
				local no_match = s.feishu.account ~= nil and #items > 0 and q.text ~= ""
				local empty_actions: { any } = {}
				if s.feishu.account and #items == 0 then
					table.insert(
						empty_actions,
						btn("添加飞书成员", "new", { variant = "primary", size = "sm", icon = "plus" })
					)
				elseif no_match then
					table.insert(empty_actions, btn("清除筛选", "clear-search", { size = "sm", icon = "x" }))
				end
				table.insert(
					rows,
					ui_kit.empty_state(ui, {
						key = "empty",
						icon = if no_match then "search" else nil,
						title = if s.feishu.account
							then (if #items == 0 then "还没有飞书成员" else "没有匹配的飞书成员")
							else s.feishu.message or "正在读取飞书账号…",
						description = if no_match then "当前关键词无匹配项。" else nil,
						actions = empty_actions,
					})
				)
			end
		elseif #list == 0 then
			local no_match = #s.bots > 0 and q.text ~= ""
			local empty_actions: { any } = {}
			if #s.bots == 0 then
				table.insert(
					empty_actions,
					btn("新建 Bot", "new", { variant = "primary", size = "sm", icon = "plus" })
				)
			elseif no_match then
				table.insert(empty_actions, btn("清除筛选", "clear-search", { size = "sm", icon = "x" }))
			end
			table.insert(
				rows,
				ui_kit.empty_state(ui, {
					key = "empty",
					icon = if no_match then "search" else "sparkle",
					title = if #s.bots == 0 then "还没有 Bot" else "没有匹配的 Bot",
					description = if #s.bots == 0
						then "创建一个有独立人设和记忆的 Bot。"
						else "换个关键词试试。",
					actions = empty_actions,
				})
			)
		else
			local nav_by_pane: { [number]: any } = {}
			local nav_children: { [number]: { any } } = {}
			if type(s.window_nav) == "table" then
				for _, tab in s.window_nav do
					for _, p in tab.panes do
						nav_by_pane[p.pane] = p
					end
				end
				for _, tab in s.window_nav do
					for _, p in tab.panes do
						if type(p.parent) == "number" and nav_by_pane[p.parent] then
							nav_children[p.parent] = nav_children[p.parent] or {}
							table.insert(nav_children[p.parent], p)
						end
					end
				end
			end
			local bots_by_name: { [string]: bots.BotMeta } = {}
			for _, bm in s.bots do
				bots_by_name[bm.name] = bm
			end
			local bot_dispatching: { [string]: { string } } = {}
			local bot_dispatch_counts: { [string]: { [string]: number } } = {}
			local bot_dispatched_by: { [string]: string } = {}
			local docked_in_stack: { [string]: boolean } = {}
			for parent_pane, kids in nav_children do
				local pp = nav_by_pane[parent_pane]
				local pbot = if pp and type(pp.bot) == "string" then pp.bot else nil
				for _, k in kids do
					local active_kid = k.state == "working" or k.state == "waiting_input"
					if pbot and active_kid then
						bot_dispatching[pbot] = bot_dispatching[pbot] or {}
						bot_dispatch_counts[pbot] = bot_dispatch_counts[pbot] or {}
						local cname = if type(k.bot) == "string" and k.bot ~= ""
							then k.bot
							else ("#" .. tostring(k.pane))
						local prev_count = bot_dispatch_counts[pbot][cname] or 0
						bot_dispatch_counts[pbot][cname] = prev_count + 1
						if prev_count == 0 then
							table.insert(bot_dispatching[pbot], cname)
							if #bot_dispatching[pbot] <= 3 and bots_by_name[cname] then
								docked_in_stack[cname] = true
							end
						end
						if type(k.bot) == "string" and k.bot ~= "" then bot_dispatched_by[k.bot] = pbot end
					end
				end
			end
			local ordered_list: { bots.BotMeta } = {}
			local lead_count = 0
			for _, bm in list do
				if bm.role == "统筹" then
					lead_count += 1
					table.insert(ordered_list, bm)
				end
			end
			local team_count = #list - lead_count
			for _, bm in list do
				if bm.role ~= "统筹" then table.insert(ordered_list, bm) end
			end
			local divider_inserted = false
			local lead_bot_ref = find_lead_bot(s)
			local squad_dispatch_active = s.multi_mode
				and effective_multi_dispatch(s) == "squad"
				and lead_bot_ref ~= nil
			for _, m in ordered_list do
				local is_lead = m.role == "统筹"
				if not is_lead and lead_count > 0 and not divider_inserted then
					divider_inserted = true
					table.insert(
						rows,
						ui.el("div", { key = "lead-divider", class = "tb-lead-div" }, {
							ui.el("span", { class = "tb-lead-div-line" }),
							ui.el("span", {
								class = "tb-lead-div-text",
								text = "团队成员 · " .. tostring(team_count),
							}),
							ui.el("span", { class = "tb-lead-div-line" }),
						})
					)
				end
				local is_sel = m.name == s.sel
				local is_exp = m.name == s.expanded and not s.multi_mode
				local is_checked = s.multi[m.name] == true
				local entries = s.live[m.name] or {}
				local live_entry = best_live_entry(entries)
				local targets = bot_dispatching[m.name]
				local is_dispatching = targets ~= nil and #targets > 0
				local from_bot = bot_dispatched_by[m.name]
				local clean_about = m.about
				if clean_about ~= "" then
					local p1 = "你是" .. m.name
					local p2 = "你叫" .. m.name
					if string.sub(clean_about, 1, #p1) == p1 then
						clean_about = string.sub(clean_about, #p1 + 1)
					elseif string.sub(clean_about, 1, #p2) == p2 then
						clean_about = string.sub(clean_about, #p2 + 1)
					end
					clean_about = string.gsub(clean_about, "^[，,。、%s]+", "")
					clean_about = string.gsub(clean_about, "^专门负责", "")
					clean_about = string.gsub(clean_about, "^主要负责", "")
					clean_about = string.gsub(clean_about, "^负责", "")
					clean_about = string.gsub(clean_about, "^是", "")
					clean_about = string.gsub(clean_about, "^[，,。、%s]+", "")
					if clean_about == "" then clean_about = m.about end
				end
				local git_info = if live_entry and type(live_entry.git) == "table" then live_entry.git else nil
				local st_now_for_sub = if live_entry then live_entry.state else nil
				local unread_now = if live_entry then live_entry.unread else nil
				local sub_cls = if st_now_for_sub == "waiting_input"
					then "tb-row-sub warn"
					elseif st_now_for_sub == "exited" or unread_now == "failed" then "tb-row-sub err"
					else "tb-row-sub"
				local sub = if st_now_for_sub == "waiting_input"
					then "等你确认 · 点击直接跳转分块"
					elseif st_now_for_sub == "exited" then "已退出 · 右键重启或清理"
					elseif unread_now == "failed" then "后台任务失败 · 未读"
					elseif unread_now == "done" then "后台已完成 · 未读"
					elseif live_entry and live_entry.last_message then live_entry.last_message
					elseif git_info and (git_info.files or 0) > 0 then (
						"+"
						.. tostring(git_info.adds or 0)
						.. " -"
						.. tostring(git_info.dels or 0)
						.. " · "
						.. tostring(git_info.files)
						.. " 个文件已改"
					)
					elseif clean_about ~= "" then clean_about
					else "（未写人设）"
				local ic = if type(s.intercom) == "table" and live_entry
					then s.intercom[tostring(live_entry.pane)]
					else nil
				local meta_tag: any? = nil
				if ic and (ic.dir == "out" or ic.dir == "in") then
					meta_tag = ui.el("span", {
						class = "tb-ic-tag " .. ic.dir,
						text = (if ic.dir == "out" then "→ " else "← ") .. tostring(ic.peer or ""),
						title = "同标签对讲 · "
							.. tostring(ic.hop or 1)
							.. "/"
							.. tostring(ic.max_hops or 8)
							.. " 跳",
					})
				elseif is_dispatching then
					meta_tag = render_dispatch_stack(s, bots_by_name, targets, bot_dispatch_counts[m.name])
				elseif from_bot then
					local from_lbl = "← " .. from_bot
					if #entries > 1 then from_lbl = from_lbl .. " ×" .. tostring(#entries) end
					meta_tag = ui.el("span", {
						class = "tb-disp-from",
						text = from_lbl,
						title = "由 " .. from_bot .. " 派单" .. (if #entries > 1
							then ("（" .. tostring(#entries) .. " 个实例）")
							else ""),
					})
				elseif live_entry then
					local st_lbl, st_cls = state_badge(live_entry.state, live_entry.state_ts, live_entry.unread)
					if #entries > 1 then st_lbl = st_lbl .. "×" .. tostring(#entries) end
					meta_tag = ui.el("span", { class = "tb-row-age " .. st_cls, text = st_lbl })
				elseif not is_lead and m.role then
					meta_tag = ui.el("span", { class = "tb-row-age", text = m.role })
				end
				local top_kids: { any } = {}
				if is_lead then table.insert(top_kids, ui.el("span", { class = "tb-lead-badge", text = "统筹" })) end
				if meta_tag then table.insert(top_kids, meta_tag) end
				local sub_prefix: { any } = {}
				if git_info and type(git_info.branch) == "string" and git_info.branch ~= "" then
					table.insert(
						sub_prefix,
						ui.el("span", {
							class = "tb-git-pill",
							text = "⎇ " .. git_info.branch,
							title = (live_entry.cwd or "") .. (if (git_info.files or 0) > 0
								then (" · " .. tostring(git_info.files) .. " 个文件已改")
								else " · 工作区干净"),
						})
					)
					if
						(git_info.files or 0) > 0
						and live_entry
						and type(live_entry.cwd) == "string"
						and live_entry.cwd ~= ""
					then
						table.insert(
							sub_prefix,
							btn("Diff", "open-diff=" .. live_entry.cwd, {
								size = "sm",
								variant = "ghost tb-diff-chip",
								key = "diff:" .. m.name,
								title = "在旁侧打开 Git Diff (" .. tostring(git_info.files) .. " 个文件)",
							})
						)
					end
				end
				local here = s.focused_cwd ~= nil and s.focused_cwd ~= bots.dir(m.name)
				local tree_node = if is_exp
					then render_bot_tree(s, m, entries, titles, here, false)
					else render_bot_tree(s, m, entries, titles, here, true)
				local active = false
				if tree_node then
					for _, entry in entries do
						if entry.pane == s.focused_pane and (is_exp or ui_kit.is_active_state(entry.state)) then
							active = true
							break
						end
					end
				end
				local lead_locked = squad_dispatch_active and m.name == (lead_bot_ref :: bots.BotMeta).name
				table.insert(
					rows,
					render_member(s, m, {
						selected = is_sel,
						expanded = is_exp,
						active = active,
						checked = is_checked,
						locked = lead_locked,
						lead = is_lead,
						live = live_entry,
						intercom = ic,
						docked = docked_in_stack[m.name] == true,
						dispatched = from_bot,
						tags = top_kids,
						sub_prefix = if #sub_prefix > 0 then sub_prefix else nil,
						sub = sub,
						sub_class = sub_cls,
						fold = "toggle-bot=" .. m.name,
						click = if s.multi_mode and not lead_locked
							then "multi-tog=" .. m.name
							elseif
								not s.multi_mode
								and st_now_for_sub == "waiting_input"
								and live_entry
							then "focus-pane=" .. tostring(live_entry.pane)
							else "select=" .. m.name,
						menu = bot_actions(m, live_entry),
						tree = tree_node,
					})
				)
			end
		end

		local main_kids: { any } = { tabs }
		if not cloud then
			local hstrip = render_health_strip(s)
			if hstrip then table.insert(main_kids, hstrip) end
		end
		table.insert(main_kids, header)
		if profile_dropdown then table.insert(main_kids, profile_dropdown) end
		if search_box then table.insert(main_kids, search_box) end
		if fail_banner then table.insert(main_kids, fail_banner) end
		if cloud and s.feishu.identity then
			table.insert(
				main_kids,
				ui.el(
					"div",
					{ key = "identity", class = "tb-account", title = s.feishu.identity, text = s.feishu.identity }
				)
			)
		end
		table.insert(
			main_kids,
			ui.node("scroll", {
				key = "scroll",
				role = "tern-bots.rows",
				transition = "layout",
				transitionMs = 950,
				drag = if list == items and #list > 1 and not s.multi_mode then "reorder-bot" else nil,
				gap = "none",
			}, rows)
		)
		local wnav = render_window_nav(s)
		if wnav then table.insert(main_kids, wnav) end

		local dock: any? = nil
		local cur = selected_bot(s)
		if s.multi_mode and (cur or cloud or multi_count > 0) then
			local has_cloud = next(s.feishu.selected) ~= nil
			local lead = if has_cloud then nil else find_lead_bot(s)
			local mode = effective_multi_dispatch(s)
			local exclude = if mode == "squad" and lead then lead.name else nil
			local sel_targets = collect_multi_targets(s, exclude)

			local ask_placeholder = if has_cloud
				then ("直接派单给已选的 " .. tostring(multi_count) .. " 个成员…")
				elseif cloud and #sel_targets == 0 then "选中成员后输入派单内容…"
				elseif mode == "squad" and lead and #sel_targets >= 2 then (
					"交给 "
					.. lead.name
					.. " 带队（"
					.. table.concat(sel_targets, "、")
					.. "）…"
				)
				elseif #sel_targets == 1 then ("直接发给 " .. sel_targets[1] .. "（或用 @Bot名 指定）…")
				elseif #sel_targets > 1 then ("群发给已选的 " .. tostring(#sel_targets) .. " 个 Bot…")
				elseif mode == "squad" and lead then "点选小队成员，或输入 @Bot名 直接发消息…"
				else "勾选多个 Bot（或用 @Bot名）发送消息…"

			local dock_kids: { any } = {}
			if lead then
				table.insert(
					dock_kids,
					ui.el("div", { key = "sqmode", class = "tb-squad-bar" }, {
						btn("由 " .. lead.name .. " 带队", "squad-mode=squad", {
							size = "sm",
							variant = if mode == "squad" then "on" else "ghost",
						}),
						btn("直接群发", "squad-mode=broadcast", {
							size = "sm",
							variant = if mode == "broadcast" then "on" else "ghost",
						}),
					})
				)
			end
			local preset_kids: { any } = {
				btn(
					"开发+审",
					"squad-preset=dev-review",
					{ size = "sm", variant = "ghost", title = "快速选中 铁柱 + 翠花" }
				),
				btn(
					"全流程",
					"squad-preset=full",
					{ size = "sm", variant = "ghost", title = "快速选中 秀兰 + 铁柱 + 翠花 + 栓子" }
				),
				ui.el("div", { class = "tb-grow" }),
				btn("全选", "multi-all", { size = "sm", variant = "ghost" }),
				btn("清空", "multi-clear", { size = "sm", variant = "ghost" }),
			}
			table.insert(dock_kids, ui.el("div", { key = "sqpresets", class = "tb-squad-presets" }, preset_kids))
			table.insert(
				dock_kids,
				ui.el("div", { key = "askrow", class = "tb-ask-row" }, {
					ui.node("input", {
						key = "ask",
						text = s.ask.text,
						cursor = tf.utf16(s.ask),
						placeholder = ask_placeholder,
					}),
					btn("", "ask-send" .. (if cur then "=" .. cur.name else ""), {
						icon = "play",
						title = "发送 (Enter)",
						disabled = cloud and multi_count == 0,
					}),
				})
			)
			dock = ui.col({
				ui.el("div", { key = "dock", class = "tb-dock" }, dock_kids),
			})
		end
		if s.focus_req then
			local req = s.focus_req
			s.focus_req = nil
			local target = req
			if req == NEW_NAME_FIELD then
				target = "layer.dlg.row.nf.name"
			elseif req == NEW_SOUL_FIELD then
				target = "layer.dlg.sf.soul"
			elseif req == EDIT_SOUL_FIELD then
				target = "layer.dlg.sf.editsoul"
			elseif req == EDIT_MEM_FIELD then
				target = "layer.dlg.mf.editmem"
			elseif req == NEW_TOPIC_FIELD then
				target = "layer.dlg.newtop.newtopic"
			elseif req == MODEL_FIELD then
				target = "layer.dlg.form.mf.model"
			elseif req == FALLBACK_FIELD then
				target = "layer.dlg.form.mf.fallback"
			elseif req == ADD_DIR_FIELD then
				target = "layer.dlg.form.df.adrow.adddir"
			elseif req == MCPS_FIELD then
				target = "layer.dlg.form.mcpf.mcps"
			elseif req == SKILL_NAME_FIELD then
				target = "layer.dlg.sform.snf.skillname"
			elseif req == SKILL_BODY_FIELD then
				target = "layer.dlg.sform.sbf.skillbody"
			elseif req == PROFILE_NAME_FIELD then
				target = "layer.dlg.form.pnf.profilename"
			elseif req == PROFILE_NOTE_FIELD then
				target = "layer.dlg.form.pnf.profilenote"
			elseif req == DCHECK_PROMPT_FIELD then
				target = "layer.dlg.form.dcpf.dcheckprompt"
			elseif req == DCHECK_VER_FIELD then
				target = "layer.dlg.form.dcvf.dcheckver"
			elseif string.sub(req, 1, #HANDOFF_FIELD_PREFIX) == HANDOFF_FIELD_PREFIX then
				local hf_key = string.sub(req, #HANDOFF_FIELD_PREFIX + 1)
				target = "layer.dlg.form.hf_" .. hf_key .. "." .. req
			elseif req == HISTORY_QUERY_FIELD then
				target = "layer.dlg.hfind.histquery"
			elseif req == "feishu-find" then
				target = "layer.dlg.find.feishu-find"
			elseif req == "feishu-alias" then
				target = "layer.dlg.feishu-alias-field.feishu-alias"
			elseif req == ASK_FIELD then
				target = "dock.dock.askrow.ask"
			end
			tern.timer(0, function()
				if s.alive and s.focus == req then pcall(function() s.cx:frame({ { "focus", target } }) end) end
			end)
		end
		return {
			main = ui.col(main_kids),
			dock = dock,
			layer = build_layer(s),
		}
	end,

	key = function(s, k, _cx)
		if s.confirm then
			if k.name == "escape" then finish_confirmation(s, false) end
			return true
		end
		local d = s.dialog
		if d then
			if k.name == "escape" then
				request_close_dialog(s)
				return true
			end
			if d.kind == "feishu-add" then
				if k.name == "enter" then
					find_feishu(s, d)
					return true
				end
				return tf.key(d.query, k, false)
			elseif d.kind == "history" then
				local prev_text = d.query.text
				local handled = tf.key(d.query, k, false)
				if d.query.text ~= prev_text then set_hist_page(s, d.bot, 1) end
				return handled
			elseif d.kind == "feishu-profile" then
				local field = d.fields[s.focus]
				return if field then tf.key(field, k, false) else true
			elseif d.kind == "profile-save" then
				if s.focus == PROFILE_NAME_FIELD then
					if k.name == "tab" then
						set_focus(s, PROFILE_NOTE_FIELD)
						return true
					end
					if k.name == "enter" then
						submit_profile_save_dialog(s)
						return true
					end
					return tf.key(d.name, k, false)
				elseif s.focus == PROFILE_NOTE_FIELD then
					if k.name == "tab" then
						set_focus(s, PROFILE_NAME_FIELD)
						return true
					end
					if k.name == "enter" then
						submit_profile_save_dialog(s)
						return true
					end
					return tf.key(d.note, k, false)
				end
				return true
			elseif d.kind == "profile-manage" or d.kind == "health-check" then
				return true
			elseif d.kind == "dispatch-check" then
				if s.focus == DCHECK_PROMPT_FIELD then
					if k.name == "enter" then return tf.insert(d.prompt, "\n") end
					return tf.key(d.prompt, k, true)
				elseif s.focus == DCHECK_VER_FIELD then
					local before = d.version.text
					local handled = tf.key(d.version, k, false)
					if d.version.text ~= before then evaluate_dispatch_check(d) end
					return handled
				end
				return true
			elseif d.kind == "handoff" then
				if
					type(s.focus) == "string"
					and string.sub(s.focus, 1, #HANDOFF_FIELD_PREFIX) == HANDOFF_FIELD_PREFIX
				then
					local hf_key = string.sub(s.focus, #HANDOFF_FIELD_PREFIX + 1)
					local fld = d.tf_fields and d.tf_fields[hf_key]
					if fld then
						if k.name == "enter" then
							local changed = tf.insert(fld, "\n")
							if changed then handoff.set_field_value(d.draft, hf_key, fld.text) end
							return changed
						end
						local changed = tf.key(fld, k, true)
						if changed then handoff.set_field_value(d.draft, hf_key, fld.text) end
						return changed
					end
				end
				return true
			elseif d.kind == "launch" then
				if s.focus ~= LAUNCH_FIELD then return true end
				if k.name == "enter" then
					submit_launch_dialog(s)
					return true
				end
				local before = d.model.text
				local handled = tf.key(d.model, k, false)
				if d.model.text ~= before then
					d.model_page = 1
					d.filter_models = true
				end
				return handled
			elseif d.kind == "new" then
				if s.focus == NEW_NAME_FIELD then
					if k.name == "enter" or k.name == "tab" then
						set_focus(s, NEW_SOUL_FIELD)
						return true
					end
					return tf.key(d.name, k, false)
				elseif s.focus == NEW_SOUL_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_new_dialog(s)
						return true
					end
					if k.name == "enter" then return tf.insert(d.soul, "\n") end
					if k.name == "tab" then
						set_focus(s, NEW_NAME_FIELD)
						return true
					end
					return tf.key(d.soul, k, true)
				end
				return true
			elseif d.kind == "soul" then
				if s.focus == EDIT_SOUL_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_soul_dialog(s)
						return true
					end
					if k.name == "enter" then return tf.insert(d.soul, "\n") end
					return tf.key(d.soul, k, true)
				end
				return true
			elseif d.kind == "memory" then
				if s.focus == NEW_TOPIC_FIELD then
					if k.name == "enter" then
						create_memory_topic(s)
						return true
					end
					return tf.key(d.new_topic, k, false)
				elseif s.focus == EDIT_MEM_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_memory_dialog(s)
						return true
					end
					if k.name == "enter" then return tf.insert(d.mem, "\n") end
					return tf.key(d.mem, k, true)
				end
				return true
			elseif d.kind == "skills" then
				if s.focus == SKILL_NAME_FIELD and not d.active and d.new_name then
					if k.name == "enter" or k.name == "tab" then
						set_focus(s, SKILL_BODY_FIELD)
						return true
					end
					return tf.key(d.new_name, k, false)
				elseif s.focus == SKILL_BODY_FIELD and d.body then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_skill_dialog(s)
						return true
					end
					if k.name == "enter" then return tf.insert(d.body, "\n") end
					return tf.key(d.body, k, true)
				end
				return true
			elseif d.kind == "settings" then
				if s.focus == MODEL_FIELD or s.focus == FALLBACK_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_settings_dialog(s)
						return true
					end
					local field = if s.focus == FALLBACK_FIELD then d.fallback else d.model
					local before = field.text
					local handled = tf.key(field, k, false)
					if field.text ~= before then
						d.model_page = 1
						d.filter_models = true
					end
					return handled
				elseif s.focus == ADD_DIR_FIELD then
					if not bots.capabilities(d.agent).add_dirs then return true end
					if k.name == "enter" then
						local dir = string.gsub(d.new_dir.text, "^%s*(.-)%s*$", "%1")
						if dir ~= "" then
							table.insert(d.add_dirs, dir)
							tf.set(d.new_dir, "")
						end
						return true
					end
					return tf.key(d.new_dir, k, false)
				elseif s.focus == MCPS_FIELD then
					if d.agent ~= "omp" or d.mcp_mode ~= "allowlist" then return true end
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_settings_dialog(s)
						return true
					end
					return tf.key(d.mcps, k, false)
				end
				return true
			end
			return true
		end

		if s.page == "tasks" then return tasks.key(s, k) end
		local cloud = s.page == "feishu"
		local source = if cloud then s.feishu else s
		local q = member_query(s)
		if s.focus == ASK_FIELD then
			if k.name == "escape" then
				tf.set(s.ask, "")
				set_focus(s, nil)
				return true
			elseif k.name == "enter" then
				if not cloud or next(s.multi) or next(s.feishu.selected) then send_quick_ask(s, s.sel, nil) end
				return true
			end
			return tf.key(s.ask, k, false)
		end
		if s.focus == SEARCH_FIELD then
			if k.name == "escape" then
				tf.set(q, "")
				reset_hist_pages(s)
				set_focus(s, nil)
				return true
			elseif k.name == "down" or k.name == "up" or k.name == "enter" then
				set_focus(s, nil)
				if k.name == "enter" then
					open_selected(s)
				else
					move_selection(s, if k.name == "down" then 1 else -1)
				end
				return true
			end
			return tf.key(q, k, false)
		end
		if k.name == "escape" then
			if s.profile_menu_open then
				s.profile_menu_open = false
				return true
			elseif s.multi_mode then
				s.multi_mode, s.multi, s.feishu.selected, s.feishu.selection_stale = false, {}, {}, false
				return true
			elseif source.search_open or q.text ~= "" then
				tf.set(q, "")
				source.search_open = false
				reset_hist_pages(s)
				return true
			end
		elseif k.name == "up" or k.name == "down" then
			move_selection(s, if k.name == "down" then 1 else -1)
			return true
		elseif k.name == "enter" and source.sel then
			open_selected(s)
			return true
		elseif k.name == "/" then
			source.search_open = true
			set_focus(s, SEARCH_FIELD)
			return true
		elseif k.name == "n" and (k.meta or k.ctrl) then
			if cloud then
				add_dialog(s)
			else
				open_new_dialog(s)
			end
			return true
		end
		return false
	end,

	event = function(s, ev, cx)
		if
			ev.ev == "action"
			and ev.act == "delegate-notice"
			and type(ev.value) == "string"
			and not s.confirm
			and not s.dialog
		then
			delegate.notice(s, ev.value)
			cx:render()
			return
		end
		if ev.ev == "action" and ev.act == "window-state-changed" then
			local changed = refresh_window(s, if type(ev.value) == "string" then ev.value else ev.window)
			if refresh_profiles_if_changed(s) then changed = true end
			if changed then cx:render() end
			return
		end
		if ev.ev == "action" and ev.act == "mixed-result" and type(ev.value) == "string" then
			local result = s.dispatch_result
			local ok, update = pcall(tern.json.decode, ev.value)
			if ok and type(update) == "table" and result and update.id == result.id then
				local row = result.by_local[update.name]
				if row then
					row.status, row.message, row.reply = update.status, update.message, update.reply
					cx:render()
				end
			end
			return
		end
		if s.confirm then
			if ev.ev == "action" and (ev.act == "confirm-accept" or ev.act == "confirm-cancel") then
				finish_confirmation(s, ev.act == "confirm-accept")
				cx:render()
			end
			return
		end
		if ev.ev == "action" and ev.act == "team-sent" then
			local ok, r = pcall(tern.json.decode, ev.value)
			local pending = s.pending_send
			if ok and pending and r.id == pending.id then
				s.pending_send = nil
				if
					r.ok
					and pending.text == s.ask.text
					and window_state.equal(s.multi, pending.targets)
					and not next(s.feishu.selected)
				then
					tf.set(s.ask, "")
					s.multi, s.multi_mode = {}, false
					if s.focus == ASK_FIELD then set_focus(s, nil) end
					cx:render()
				end
			end
			return
		end
		if
			not s.confirm
			and not s.dialog
			and ev.ev == "action"
			and (ev.act == "open-team-tab" or ev.act == "open-feishu-tab" or ev.act == "open-tasks-tab")
		then
			local page = if ev.act == "open-feishu-tab"
				then "feishu"
				elseif ev.act == "open-tasks-tab" then "tasks"
				else "team"
			local target = if page == "team"
					and type(ev.value) == "string"
					and bots.is_bot(ev.value)
				then ev.value
				else nil
			if s.page ~= page or target then
				set_focus(s, nil)
				s.page = page
				if target then
					s.sel, s.expanded = target, target
					reset_hist_pages(s)
				end
				if page == "tasks" then tasks.refresh(s) end
				if page == "feishu" then feishu.refresh(s) end
				cx:render()
			end
			return
		end
		if s.page == "tasks" and not s.confirm then
			if ev.window then refresh_window(s, ev.window) end
			local raw_act = if type(ev) == "table" and type(ev.act) == "string" then ev.act else nil
			if raw_act == "task-rereview-open" then
				local row = task_view.selected(s)
				if row then
					open_dispatch_check_dialog(s, {
						mode = "review",
						impl_job_id = row.job_id,
						impl_index = row.index,
						impl_bot = row.bot,
						impl_model = row.actual_model or row.model,
						impl_model_source = if row.actual_model then "actual" else "configured",
						impl_model_chain = row.model_chain,
						version = row.version,
						cwd = row.cwd,
					})
					cx:render()
					return
				end
			elseif raw_act == "task-rework-open" then
				local row = task_view.selected(s)
				if row then
					local target_bot = (row.delivery_receipt and row.delivery_receipt.next_owner) or row.bot
					open_dispatch_check_dialog(s, {
						mode = "rework",
						source_job_id = row.job_id,
						source_index = row.index,
						source_version = row.version,
						impl_bot = target_bot,
						cwd = row.cwd,
					})
					cx:render()
					return
				end
			elseif raw_act == "task-handoff-open" then
				local row = task_view.selected(s)
				if row then
					open_handoff_dialog(s, row)
					cx:render()
					return
				end
			end
			local window = s.window
			if
				tasks.event(
					s,
					ev,
					function(st, payload) return dispatch_window(st, payload, window) end,
					confirm_action
				)
			then
				cx:render()
				return
			end
		end
		if ev.ev == "focus" and ev.id then
			if is_field(ev.id, "search") then
				s.focus = SEARCH_FIELD
			elseif is_field(ev.id, "ask") then
				s.focus = ASK_FIELD
			elseif is_field(ev.id, NEW_NAME_FIELD) then
				s.focus = NEW_NAME_FIELD
			elseif is_field(ev.id, NEW_SOUL_FIELD) then
				s.focus = NEW_SOUL_FIELD
			elseif is_field(ev.id, EDIT_SOUL_FIELD) then
				s.focus = EDIT_SOUL_FIELD
			elseif is_field(ev.id, EDIT_MEM_FIELD) then
				s.focus = EDIT_MEM_FIELD
			elseif is_field(ev.id, NEW_TOPIC_FIELD) then
				s.focus = NEW_TOPIC_FIELD
			elseif is_field(ev.id, MODEL_FIELD) then
				s.focus = MODEL_FIELD
				if s.dialog and s.dialog.kind == "settings" then s.dialog.model_slot = "model" end
			elseif is_field(ev.id, FALLBACK_FIELD) then
				s.focus = FALLBACK_FIELD
				if s.dialog and s.dialog.kind == "settings" then
					s.dialog.model_slot = "fallback"
					load_settings_models(s, s.dialog, s.dialog.fallback_agent)
				end
			elseif is_field(ev.id, LAUNCH_FIELD) then
				s.focus = LAUNCH_FIELD
			elseif is_field(ev.id, ADD_DIR_FIELD) then
				s.focus = ADD_DIR_FIELD
			elseif is_field(ev.id, SKILL_NAME_FIELD) then
				s.focus = SKILL_NAME_FIELD
			elseif is_field(ev.id, SKILL_BODY_FIELD) then
				s.focus = SKILL_BODY_FIELD
			elseif is_field(ev.id, PROFILE_NAME_FIELD) then
				s.focus = PROFILE_NAME_FIELD
			elseif is_field(ev.id, PROFILE_NOTE_FIELD) then
				s.focus = PROFILE_NOTE_FIELD
			elseif is_field(ev.id, DCHECK_PROMPT_FIELD) then
				s.focus = DCHECK_PROMPT_FIELD
			elseif is_field(ev.id, DCHECK_VER_FIELD) then
				s.focus = DCHECK_VER_FIELD
			elseif s.dialog and s.dialog.kind == "handoff" then
				local matched: string? = nil
				for _, f in s.dialog.draft.fields do
					local fk = HANDOFF_FIELD_PREFIX .. f.key
					if is_field(ev.id, fk) then
						matched = fk
						break
					end
				end
				s.focus = matched or ev.id
			elseif s.dialog and s.dialog.kind == "history" and is_field(ev.id, HISTORY_QUERY_FIELD) then
				s.focus = HISTORY_QUERY_FIELD
			elseif s.dialog and s.dialog.kind == "feishu-add" and is_field(ev.id, "feishu-find") then
				s.focus = "feishu-find"
			elseif s.dialog and s.dialog.kind == "feishu-profile" then
				for field in s.dialog.fields do
					if is_field(ev.id, field) then s.focus = field end
				end
			else
				s.focus = ev.id
			end
			cx:frame({ { "focus", ev.id } })
			cx:render()
			return
		end

		if ev.ev == "edit" then
			local target_field: tf.Field? = nil
			local multiline = false
			if ev.id == SEARCH_FIELD then
				target_field = member_query(s)
				reset_hist_pages(s)
			elseif s.dialog and s.dialog.kind == "history" and is_field(ev.id, HISTORY_QUERY_FIELD) then
				target_field = s.dialog.query
				set_hist_page(s, s.dialog.bot, 1)
			elseif s.dialog and s.dialog.kind == "feishu-add" and is_field(ev.id, "feishu-find") then
				target_field = s.dialog.query
			elseif s.dialog and s.dialog.kind == "feishu-profile" then
				for id, field in s.dialog.fields do
					if is_field(ev.id, id) then target_field = field end
				end
			elseif is_field(ev.id, "ask") then
				target_field = s.ask
			elseif
				s.dialog
				and (
					(s.dialog.kind == "new" and is_field(ev.id, NEW_NAME_FIELD))
					or (s.dialog.kind == "profile-save" and is_field(ev.id, PROFILE_NAME_FIELD))
				)
			then
				target_field = s.dialog.name
			elseif
				s.dialog
				and (
					(s.dialog.kind == "new" and is_field(ev.id, NEW_SOUL_FIELD))
					or (s.dialog.kind == "soul" and is_field(ev.id, EDIT_SOUL_FIELD))
				)
			then
				target_field = s.dialog.soul
				multiline = true
			elseif s.dialog and s.dialog.kind == "memory" and is_field(ev.id, EDIT_MEM_FIELD) then
				target_field = s.dialog.mem
				multiline = true
			elseif s.dialog and s.dialog.kind == "memory" and is_field(ev.id, NEW_TOPIC_FIELD) then
				target_field = s.dialog.new_topic
			elseif s.dialog and s.dialog.kind == "skills" and is_field(ev.id, SKILL_NAME_FIELD) then
				target_field = s.dialog.new_name
			elseif s.dialog and s.dialog.kind == "skills" and is_field(ev.id, SKILL_BODY_FIELD) then
				target_field = s.dialog.body
				multiline = true
			elseif s.dialog and s.dialog.kind == "profile-save" and is_field(ev.id, PROFILE_NOTE_FIELD) then
				target_field = s.dialog.note
			elseif s.dialog and s.dialog.kind == "dispatch-check" and is_field(ev.id, DCHECK_PROMPT_FIELD) then
				target_field = s.dialog.prompt
				multiline = true
			elseif s.dialog and s.dialog.kind == "dispatch-check" and is_field(ev.id, DCHECK_VER_FIELD) then
				target_field = s.dialog.version
			elseif s.dialog and s.dialog.kind == "handoff" then
				for _, f in s.dialog.draft.fields do
					local fk = HANDOFF_FIELD_PREFIX .. f.key
					if is_field(ev.id, fk) then
						target_field = s.dialog.tf_fields[f.key]
						multiline = true
						break
					end
				end
			elseif
				s.dialog
				and (
					(s.dialog.kind == "settings" and is_field(ev.id, MODEL_FIELD))
					or (s.dialog.kind == "launch" and is_field(ev.id, LAUNCH_FIELD))
				)
			then
				target_field = s.dialog.model
			elseif s.dialog and s.dialog.kind == "settings" and is_field(ev.id, FALLBACK_FIELD) then
				target_field = s.dialog.fallback
			elseif s.dialog and s.dialog.kind == "settings" and is_field(ev.id, ADD_DIR_FIELD) then
				target_field = s.dialog.new_dir
			elseif s.dialog and s.dialog.kind == "settings" and is_field(ev.id, MCPS_FIELD) then
				target_field = s.dialog.mcps
			end
			if target_field and type(ev.text) == "string" then
				local from_u = tonumber(ev.from) or 0
				local to_u = tonumber(ev.to) or from_u
				local cur_u = tonumber(ev.cursor)
				tf.apply_edit(target_field, from_u, to_u, ev.text, cur_u, multiline)
				if s.dialog and (target_field == s.dialog.model or target_field == s.dialog.fallback) then
					s.dialog.model_page = 1
					s.dialog.filter_models = true
				elseif s.dialog and s.dialog.kind == "feishu-add" then
					local d = s.dialog
					d.search, d.results, d.searched, d.busy, d.error, d.more = nil, {}, false, false, nil, false
				end
				cx:render()
			end
			return
		end
		if ev.ev ~= "action" then return end
		local act = ev.act or ""
		local val = if type(ev.value) == "string" then ev.value else nil
		local folding = act == "request-fold-sidebar"
		local closing = folding or act == "request-close-sidebar"
		refresh_window(s, if closing then val or ev.window else ev.window)
		-- Native menu picks can carry the unsplit item ID instead of an action value.
		if val == nil then
			local menu_act, menu_val = string.match(act, "^([^=]+)=(.+)$")
			if menu_act then
				act, val = menu_act, menu_val
			end
		end

		local cloud = s.page == "feishu"
		local source = if cloud then s.feishu else s
		local q = member_query(s)
		if act == "delegate-open" then
			dispatch_window(s, { op = "open_inbox", id = val }, ev.window or s.window)
			return
		elseif cloud and not s.dialog and act == "delegate-toggle" then
			delegate.toggle(s)
			return
		end
		if s.dialog and feishu_dialog_event(s, s.dialog, act, val) then
			cx:render()
			return
		end
		if cloud and not s.dialog and val and feishu_member_event(s, act, val, ev.window) then
			cx:render()
			return
		end

		if closing then
			-- The window owns pane removal and focus restoration, not the block.
			local window_key = val or ev.window or s.window
			-- The quick-ask box holds a draft too; closing the pane would drop it.
			local ask_dirty = string.find(s.ask.text, "%S") ~= nil
			discard_if_dirty(s, ask_dirty or has_unsaved_changes(s.dialog), function()
				if s.dialog then close_dialog(s) end
				local payload =
					{ op = "close_sidebar", pane = s.cx.pane, page = s.page, bot = s.sel, fold_only = folding }
				dispatch_window(s, payload, window_key)
			end)
		elseif act == "reorder-bot" then
			move_bot(s, ev.item, ev.value)
		elseif act == "clear" and ev.id == SEARCH_FIELD then
			tf.set(q, "")
			source.search_open = false
			reset_hist_pages(s)
		elseif act == "clear-search" then
			tf.set(q, "")
			source.search_open = false
			reset_hist_pages(s)
			if s.focus == SEARCH_FIELD then set_focus(s, nil) end
		elseif act == "toggle-search" then
			source.search_open = not source.search_open
			reset_hist_pages(s)
			if source.search_open then
				set_focus(s, SEARCH_FIELD)
			else
				tf.set(q, "")
				set_focus(s, nil)
			end
		elseif act == "new" and not s.dialog then
			if cloud then
				add_dialog(s)
			else
				open_new_dialog(s)
			end
		elseif act == "refresh" then
			if cloud then
				feishu.refresh(s)
			else
				reload_bots(s, nil, nil, cx)
			end
		elseif act == "feishu-results" and s.dispatch_result then
			s.dialog = { kind = "feishu-results", result = s.dispatch_result }
		elseif act == "multi-mode" then
			s.multi_mode = not s.multi_mode
			if s.multi_mode then
				set_focus(s, ASK_FIELD)
			else
				s.multi, s.feishu.selected, s.feishu.selection_stale = {}, {}, false
				if s.focus == ASK_FIELD then set_focus(s, nil) end
			end
		elseif act == "multi-tog" and val then
			s.multi[val] = if s.multi[val] then nil else true
			s.sel = val
		elseif act == "squad-mode" and val then
			s.multi_dispatch = if val == "broadcast" then "broadcast" else "squad"
		elseif act == "squad-preset" and val then
			s.multi = {}
			local wanted = if val == "dev-review"
				then { ["铁柱"] = true, ["翠花"] = true }
				elseif val == "full" then {
					["秀兰"] = true,
					["铁柱"] = true,
					["翠花"] = true,
					["栓子"] = true,
				}
				else {}
			for _, m in s.bots do
				if wanted[m.name] then s.multi[m.name] = true end
			end
			set_focus(s, ASK_FIELD)
		elseif act == "multi-all" and cloud then
			for _, member in s.feishu.members do
				s.feishu.selected[member.key] = feishu.target(member)
			end
		elseif act == "multi-all" then
			local lead = find_lead_bot(s)
			local exclude = if effective_multi_dispatch(s) == "squad" and lead then lead.name else nil
			s.multi = {}
			for _, m in s.bots do
				if m.name ~= exclude then s.multi[m.name] = true end
			end
		elseif act == "multi-clear" then
			s.multi, s.feishu.selected, s.feishu.selection_stale = {}, {}, false
		elseif act == "diagnose" and val then
			if val == s.watcher and s.last_failure then
				dispatch_window(s, { op = "diagnose", bot = val, session = s.tern_session_id }, ev.window)
			end
		elseif act == "dismiss-fail" then
			if s.tern_session_id ~= nil then
				pcall(tern.kv.set, window_state.failure_key(s.window, s.tern_session_id), nil)
				dispatch_window(s, { op = "dismiss_fail", session = s.tern_session_id }, ev.window)
				refresh_window(s, ev.window)
			end
		elseif act == "select" and val then
			if s.sel == val then
				s.expanded = if s.expanded == val then nil else val
			else
				s.sel = val
				s.expanded = val
				reset_hist_pages(s)
			end
			set_focus(s, nil)
		elseif act == "toggle-bot" and val then
			if s.sel ~= val then reset_hist_pages(s) end
			s.sel = val
			s.expanded = if s.expanded == val then nil else val
			set_focus(s, nil)
		elseif act == "toggle-older" and val then
			s.show_older[val] = not s.show_older[val]
			if not s.show_older[val] then set_hist_page(s, val, 1) end
		elseif act == "open-history" and val then
			s.sel = val
			open_history_dialog(s, val)
		elseif act == "hist-clear-search" then
			if s.dialog and s.dialog.kind == "history" then
				s.dialog.query = tf.new("")
				set_hist_page(s, s.dialog.bot, 1)
				set_focus(s, HISTORY_QUERY_FIELD)
			end
		elseif act == "hist-page" and val then
			local bot_name, pg = string.match(val, "^([^\t]+)\t(%d+)$")
			local n = tonumber(pg)
			if bot_name and n and n >= 1 then set_hist_page(s, bot_name, math.floor(n)) end
		elseif act == "chat" and val then
			s.sel = val
			dispatch_window(s, { op = "chat", bot = val }, ev.window)
		elseif act == "chat-here" and val then
			s.sel = val
			dispatch_window(s, { op = "chat_here", bot = val }, ev.window)
		elseif act == "toggle-new-pick" and val then
			s.new_pick = s.new_pick or {}
			s.new_pick[val] = not s.new_pick[val] or nil
		elseif act == "chat-pick" and val then
			local bot_name, which, where = string.match(val, "^([^\t]+)\t([^\t]+)\t(.+)$")
			if bot_name then
				s.sel = bot_name
				if s.new_pick then s.new_pick[bot_name] = nil end
				dispatch_window(
					s,
					{ op = if where == "here" then "chat_here" else "chat", bot = bot_name, backup = which == "backup" },
					ev.window
				)
			end
		elseif act == "chat-recent" and val then
			local bot_name, idx, where = string.match(val, "^([^\t]+)\t(%d+)\t(.+)$")
			local item = bot_name and bots.recent_launches(bot_name)[tonumber(idx) :: number]
			if bot_name and item then
				s.sel = bot_name
				if s.new_pick then s.new_pick[bot_name] = nil end
				dispatch_window(s, {
					op = if where == "here" then "chat_here" else "chat",
					bot = bot_name,
					agent = item.agent,
					model = item.model,
					pick = true,
				}, ev.window)
			end
		elseif act == "open-launch" and val then
			local bot_name, where = string.match(val, "^([^\t]+)\t(.+)$")
			if bot_name then
				if s.new_pick then s.new_pick[bot_name] = nil end
				open_launch_dialog(s, bot_name, where)
			end
		elseif act == "profile-toggle" then
			s.profile_menu_open = not s.profile_menu_open
			if s.profile_menu_open then reload_bots(s) end
		elseif act == "profile-use" and val then
			if s.profile_saving then return end
			s.profile_menu_open = false
			apply_profile_switch(s, val, ev.window)
		elseif act == "profile-use-none" then
			if s.profile_saving then return end
			s.profile_menu_open = false
			apply_profile_switch(s, nil, ev.window)
		elseif act == "profile-save-open" then
			s.profile_menu_open = false
			open_profile_save_dialog(s)
		elseif act == "profile-save-go" and s.dialog and s.dialog.kind == "profile-save" then
			submit_profile_save_dialog(s)
		elseif act == "profile-manage-open" then
			s.profile_menu_open = false
			open_profile_manage_dialog(s, nil)
		elseif act == "health-strip-toggle" then
			s.health_expanded = not (s.health_expanded == true)
		elseif act == "health-check-open" then
			s.profile_menu_open = false
			open_health_check_dialog(s, val, nil)
		elseif act == "health-check-tab" and val and s.dialog and s.dialog.kind == "health-check" then
			s.dialog.tab = val
			if val == "dispatch" then evaluate_dispatch_check(s.dialog) end
		elseif act == "health-check-prof" and val and s.dialog and s.dialog.kind == "health-check" then
			s.dialog.selected_profile = val
		elseif act == "health-check-refresh" and s.dialog and s.dialog.kind == "health-check" then
			if s.tasks then
				if s.tasks.cache then
					for _, entry in s.tasks.cache do
						entry.checked_at = nil
					end
				end
				if s.tasks.matters and s.tasks.matters.cache then table.clear(s.tasks.matters.cache) end
				s.tasks.force_refresh = true
			end
			refresh_health_cache(s, true)
			evaluate_dispatch_check(s.dialog)
		elseif act == "health-goto-task" and val then
			local job_id, index = string.match(val, "^(.+):(%d+)$")
			if job_id and index then
				close_dialog(s)
				s.health_expanded = false
				s.page = "tasks"
				if not s.tasks or not s.tasks.filters then task_view.init(s) end
				tasks.refresh(s)
				local target_key = job_id .. ":" .. index
				local target_row = s.tasks.by_key[target_key]
				if target_row and not task_view.matches(s.tasks, target_row) then
					s.tasks.filters = {
						project = "all",
						dispatcher = "all",
						bot = "all",
						time = "all",
						state = "all",
						archive = "all",
					}
				end
				s.tasks.selected = target_key
				s.tasks.page = 1
			end
		elseif act == "dcheck-impl" and val and s.dialog then
			s.dialog.impl_bot = val
			s.dialog.impl_model = nil
			evaluate_dispatch_check(s.dialog)
		elseif act == "dcheck-rev" and val and s.dialog then
			s.dialog.review_bot = val
			evaluate_dispatch_check(s.dialog)
		elseif act == "dcheck-route" and val and s.dialog then
			s.dialog.route_profile = val
			evaluate_dispatch_check(s.dialog)
		elseif act == "dcheck-hard-ro" and s.dialog then
			s.dialog.require_hard_readonly = not (s.dialog.require_hard_readonly == true)
			evaluate_dispatch_check(s.dialog)
		elseif act == "dcheck-recheck" and s.dialog then
			evaluate_dispatch_check(s.dialog)
		elseif act == "hoff-target" and val and s.dialog and s.dialog.kind == "handoff" then
			local pane_num = tonumber(val)
			if pane_num and find_handoff_target(s.dialog.targets or {}, pane_num) then
				s.dialog.target_pane = pane_num
				s.dialog.err = nil
			end
		elseif act == "hoff-toggle" and val and s.dialog and s.dialog.kind == "handoff" then
			sync_handoff_fields(s.dialog)
			handoff.toggle_field(s.dialog.draft, val)
			s.dialog.err = nil
		elseif act == "hoff-recheck" and s.dialog and s.dialog.kind == "handoff" then
			recheck_handoff_dialog(s, s.dialog)
		elseif act == "hoff-submit" and s.dialog and s.dialog.kind == "handoff" then
			local d = s.dialog
			sync_handoff_fields(d)
			local latest = refresh_task_for_handoff(s, d.draft.job_id, d.draft.index)
			d.targets = collect_handoff_targets(s)
			local target = find_handoff_target(d.targets, d.target_pane)
			local prep = handoff.prepare_send(d.draft, latest, target, {
				all_rows_by_key = if s.tasks then s.tasks.by_key else nil,
				confirmed_fp = d.draft.confirmed_recheck_fp,
			})
			if not prep.ok then
				if prep.needs_confirm and prep.freshness and target then
					local locked_fp = prep.freshness.fingerprint
					local detail = "检测到以下变化或证据缺口，交接内容不会自动改写：\n- "
						.. table.concat(prep.freshness.reasons, "\n- ")
						.. "\n\n确认按当前预览内容发送给 "
						.. target.bot
						.. " (#"
						.. tostring(target.pane)
						.. ")？"
					confirm_action(s, "需要重新核对后发送？", detail, "确认仍要发送", function()
						if s.dialog ~= d then return end
						sync_handoff_fields(d)
						local cur_latest = refresh_task_for_handoff(s, d.draft.job_id, d.draft.index)
						d.targets = collect_handoff_targets(s)
						local cur_target = find_handoff_target(d.targets, d.target_pane)
						local recheck_prep = handoff.prepare_send(d.draft, cur_latest, cur_target, {
							all_rows_by_key = if s.tasks then s.tasks.by_key else nil,
							confirmed_fp = locked_fp,
						})
						if not recheck_prep.ok then
							d.err = recheck_prep.reason or "发送前复核未通过"
							return
						end
						handoff.confirm_recheck(d.draft, locked_fp)
						local disk_fresh = handoff.recheck_freshness(d.draft, cur_latest, nil, { disk_only = true })
						local final_target = cur_target :: handoff.TargetCandidate
						local payload = {
							op = "handoff",
							target_pane = final_target.pane,
							target_bot = final_target.bot,
							target_cwd = final_target.cwd,
							job_id = d.draft.job_id,
							index = d.draft.index,
							project = d.draft.project,
							text = recheck_prep.text,
							version = d.draft.snapshot.version,
							fields_count = handoff.count_enabled_fields(d.draft),
							recheck_confirmed = true,
							expected_freshness_fp = disk_fresh.fingerprint,
							snapshot = d.draft.snapshot,
						}
						close_dialog(s)
						dispatch_window(s, payload, ev.window)
					end)
				else
					d.err = prep.reason or "无法发送交接包"
				end
			else
				local final_target = target :: handoff.TargetCandidate
				local disk_fresh = handoff.recheck_freshness(d.draft, latest, nil, { disk_only = true })
				local payload = {
					op = "handoff",
					target_pane = final_target.pane,
					target_bot = final_target.bot,
					target_cwd = final_target.cwd,
					job_id = d.draft.job_id,
					index = d.draft.index,
					project = d.draft.project,
					text = prep.text,
					version = d.draft.snapshot.version,
					fields_count = handoff.count_enabled_fields(d.draft),
					recheck_confirmed = d.draft.freshness.needs_recheck == true,
					expected_freshness_fp = disk_fresh.fingerprint,
					snapshot = d.draft.snapshot,
				}
				close_dialog(s)
				dispatch_window(s, payload, ev.window)
			end
		elseif act == "dcheck-submit" and s.dialog and s.dialog.kind == "dispatch-check" then
			local d = s.dialog
			local prompt_text = string.match(d.prompt.text, "^%s*(.-)%s*$") or ""
			if prompt_text == "" then
				d.err = "请填写本次指令"
			elseif d.mode == "rework" then
				local new_ver = string.match(d.version.text, "^%s*(.-)%s*$") or ""
				if new_ver == "" then
					d.err = "请填写新产物版本号（不可沿用原阻塞版本）"
				elseif d.source_version and d.source_version ~= "" and new_ver == d.source_version then
					d.err = "新产物版本（" .. new_ver .. "）须区别于原阻塞版本"
				else
					local payload = {
						op = "dispatch_rework",
						source_job_id = d.source_job_id,
						source_index = d.source_index,
						source_version = d.source_version,
						bot = d.impl_bot,
						cwd = d.cwd,
						version = new_ver,
						route_profile = d.route_profile,
						prompt = prompt_text,
					}
					local rr_line = "\n路线："
						.. tostring(d.effective_profile_id or "默认")
						.. "（不修改全局默认）"
					if d.rework_route and d.rework_route.auto_fallback_enabled then
						rr_line ..= "\n注意：该路线启用自动回退，宿主无完整切换链时复审将标为待核实。"
					end
					confirm_action(
						s,
						"确认派发返修任务？",
						"目标："
							.. tostring(d.impl_bot)
							.. " · 原版 "
							.. tostring(d.source_version or "未记录")
							.. " → 新版 "
							.. new_ver
							.. rr_line,
						"确认派发",
						function()
							close_dialog(s)
							dispatch_window(s, payload, ev.window)
						end
					)
				end
			else
				evaluate_dispatch_check(d)
				if d.preflight and d.preflight.allowed then
					local payload = {
						op = "dispatch_review",
						impl_job_id = d.impl_job_id,
						impl_index = d.impl_index,
						bot = d.review_bot,
						cwd = d.cwd,
						version = if d.version.text ~= "" then d.version.text else nil,
						require_hard_readonly = d.require_hard_readonly == true,
						route_profile = d.route_profile,
						prompt = prompt_text,
					}
					confirm_action(
						s,
						"确认并按此一次性路线派发复审？",
						tostring(d.impl_bot)
							.. " → "
							.. tostring(d.review_bot)
							.. "\n路线："
							.. tostring(d.effective_profile_id or "默认")
							.. "（不修改全局默认）",
						"确认派发",
						function()
							close_dialog(s)
							dispatch_window(s, payload, ev.window)
						end
					)
				end
			end
		elseif act == "profile-manage-sel" and val and s.dialog and s.dialog.kind == "profile-manage" then
			s.dialog.selected = val
			s.dialog.rows = bots.resolve_profile_matrix(val)
			s.dialog.err = nil
		elseif act == "profile-manage-use" and val and s.dialog and s.dialog.kind == "profile-manage" then
			if s.profile_saving then return end
			apply_profile_switch(s, val, ev.window)
			close_dialog(s)
		elseif act == "profile-manage-overwrite" and val and s.dialog and s.dialog.kind == "profile-manage" then
			if s.profile_saving then return end
			local target: bots.ProfileSummary? = nil
			for _, p in (s.profiles or {}) do
				if p.id == val then
					target = p
					break
				end
			end
			if target then
				local pdef = target :: bots.ProfileSummary
				confirm_action(
					s,
					"用当前配置覆盖预设？",
					"将用当前所有 Bot 的生效模型覆盖预设「"
						.. pdef.name
						.. "」（"
						.. pdef.id
						.. "）。",
					"确认覆盖",
					function()
						if s.profile_saving then return end
						local d = s.dialog
						set_profile_saving(s, d, true)
						local started, start_err = pcall(
							bots.save_profile,
							pdef.id,
							pdef.name,
							if pdef.note ~= "" then pdef.note else nil,
							pdef.active,
							function(_, _, _, err)
								set_profile_saving(s, d, false)
								if not s.alive then return end
								if err then
									s.cx:toast("error", "覆盖预设失败", tostring(err))
									s.cx:render()
									return
								end
								reload_bots(s)
								if s.dialog and s.dialog.kind == "profile-manage" then
									s.dialog.rows = bots.resolve_profile_matrix(pdef.id)
								end
								s.cx:toast("info", "已更新预设", pdef.name)
								s.cx:render()
							end
						)
						if not started then
							set_profile_saving(s, d, false)
							s.cx:toast("error", "覆盖预设失败", tostring(start_err))
							s.cx:render()
						end
					end
				)
			end
		elseif act == "profile-manage-del" and val and s.dialog and s.dialog.kind == "profile-manage" then
			if s.profile_saving then return end
			local target: bots.ProfileSummary? = nil
			for _, p in (s.profiles or {}) do
				if p.id == val then
					target = p
					break
				end
			end
			if target then
				local pdef = target :: bots.ProfileSummary
				confirm_action(
					s,
					"删除预设？",
					"删除「"
						.. pdef.name
						.. "」（"
						.. pdef.id
						.. "）不会改动任何 bot.json。"
						.. (
							if pdef.active
								then "该预设当前处于启用状态，删除后将自动退回直接读取 bot.json。"
								else ""
						),
					"确认删除",
					function()
						if s.profile_saving then return end
						local d = s.dialog
						set_profile_saving(s, d, true)
						local started, start_err = pcall(bots.delete_profile, pdef.id, function(_, err)
							set_profile_saving(s, d, false)
							if not s.alive then return end
							if err then
								s.cx:toast("error", "删除预设失败", tostring(err))
								s.cx:render()
								return
							end
							reload_bots(s)
							dispatch_window(s, { op = "sync_live" }, ev.window)
							if s.dialog and s.dialog.kind == "profile-manage" then
								local next_sel = if s.active_profile
									then s.active_profile.id
									elseif s.profiles and #s.profiles > 0 then s.profiles[1].id
									else nil
								s.dialog.selected = next_sel
								s.dialog.rows = if next_sel
									then bots.resolve_profile_matrix(next_sel)
									else bots.resolve_profile_matrix("")
							end
							s.cx:toast("info", "已删除预设", pdef.name)
							s.cx:render()
						end)
						if not started then
							set_profile_saving(s, d, false)
							s.cx:toast("error", "删除预设失败", tostring(start_err))
							s.cx:render()
						end
					end
				)
			end
		elseif act == "launch-agent" and val and s.dialog and s.dialog.kind == "launch" then
			local d = s.dialog
			if bots.AGENT_LABELS[val] and not d.blocked[val] and d.agent ~= val then
				d.agent = val
				tf.set(d.model, "")
				d.model_page = 1
				d.filter_models = false
				load_settings_models(s, d)
			end
		elseif act == "launch-model" and s.dialog and s.dialog.kind == "launch" then
			tf.set(s.dialog.model, val or "")
			s.dialog.filter_models = false
		elseif act == "launch-go" and s.dialog and s.dialog.kind == "launch" then
			submit_launch_dialog(s)
		elseif act == "chat-backup" and val then
			s.sel = val
			dispatch_window(
				s,
				{ op = if s.focused_cwd then "chat_here" else "chat", bot = val, backup = true },
				ev.window
			)
		elseif act == "resume-session" and val then
			local bot_name, sid = string.match(val, "^([^\t]+)\t(.+)$")
			bot_name = bot_name or s.sel
			sid = sid or val
			local rec: any = nil
			if bot_name then
				local h = history_for(s, bot_name)
				for _, r in h.list do
					if r.id == sid then
						rec = r
						break
					end
				end
			end
			if rec and bot_name then
				dispatch_window(
					s,
					{ op = "resume", bot = bot_name, sid = rec.id, cwd = rec.cwd, agent = rec.agent },
					ev.window
				)
				s.hist = nil
				if s.dialog and s.dialog.kind == "history" then
					s.dialog = nil
					set_focus(s, nil)
				end
			end
		elseif act == "del-session" and val then
			local bot_name, sid = string.match(val, "^([^\t]+)\t(.+)$")
			bot_name = bot_name or s.sel
			sid = sid or val
			local rec: any = nil
			if bot_name then
				local h = history_for(s, bot_name)
				for _, r in h.list do
					if r.id == sid then
						rec = r
						break
					end
				end
			end
			if rec and bot_name then
				local ttl = if rec.title ~= "" then rec.title else rec.id
				confirm_action(
					s,
					"删除历史会话？",
					"将永久删除「" .. ttl .. "」的会话记录。",
					"删除",
					function()
						bots.delete_session(rec.path)
						s.hist = nil
						s.cx:render()
					end
				)
			end
		elseif act == runtime.REFRESH_ACTION and s.dialog and s.dialog.kind == "settings" then
			runtime.refresh(s, s.dialog.original)
		elseif (act == "pin" or act == "park" or act == "restore") and val then
			local e = team_entry(s, tonumber(val))
			if e then
				dispatch_window(
					s,
					{ op = "team_pane", action = act, item = e, pane = e.pane, pin = not e.pinned },
					s.window
				)
			end
		elseif act == "focus-pane" and val then
			local p = tonumber(val)
			if p then dispatch_window(s, { op = "focus_pane", pane = p }, ev.window) end
		elseif act == "switch-model" and val then
			local p = tonumber(val)
			local entry = team_entry(s, p)
			if p and entry then
				confirm_action(
					s,
					"切换模型继续？",
					"同一 Agent：用另一个模型恢复同一会话，并关闭当前分块 #"
						.. tostring(p)
						.. "，正在执行的工作会被停止。跨 Agent：新开会话并带上最近对话摘录，原分块保留。",
					"切换",
					function() dispatch_window(s, { op = "switch_model", pane = p, item = entry }, ev.window) end
				)
			end
		elseif act == "toggle-nav-tab" and val then
			local tid = tonumber(val)
			if tid then s.nav_collapsed[tid] = not s.nav_collapsed[tid] end
		elseif act == "close-pane" and val then
			local p = tonumber(val)
			if p then
				dispatch_window(s, { op = "close_pane", pane = p }, ev.window)
				tern.timer(200, function()
					if s.alive and refresh_window(s, ev.window) then s.cx:render() end
				end)
			end
		elseif act == "interrupt-pane" and val then
			local p = tonumber(val)
			if p then dispatch_window(s, { op = "interrupt_pane", pane = p }, ev.window) end
		elseif act == "stop-pane" and val then
			local p = tonumber(val)
			local entry = team_entry(s, p)
			if p and entry then
				confirm_action(
					s,
					"关闭会话？",
					"将关闭会话 #" .. tostring(p) .. " 并停止其中正在执行的工作。",
					"关闭会话",
					function()
						dispatch_window(
							s,
							{ op = "stop_pane", pane = p, item = if entry.owned then entry else nil },
							ev.window
						)
						tern.timer(250, function()
							if s.alive then
								s.hist = nil
								refresh_window(s, ev.window)
								s.cx:render()
							end
						end)
					end
				)
			end
		elseif act == "jump-waiting" and val then
			local p = tonumber(val)
			if p then
				s.wait_idx = (s.wait_idx or 0) + 1
				dispatch_window(s, { op = "focus_pane", pane = p }, ev.window)
			end
		elseif act == "stop-all" or act == "clear-exited" or act == "close-others" or act == "clean-jobs" then
			team_batch(s, act)
		elseif act == "open-diff" and val then
			dispatch_window(s, { op = "open_diff", cwd = val }, ev.window)
		elseif act == "ask-send" and (not cloud or next(s.multi) or next(s.feishu.selected)) then
			send_quick_ask(s, val or s.sel, ev.window)
		elseif act == "avatar" and val and not s.dialog then
			s.sel = val
			open_avatar_dialog(s, val)
		elseif act == "soul" and val and not s.dialog then
			s.sel = val
			open_soul_dialog(s, val)
		elseif act == "mem" and val and not s.dialog then
			s.sel = val
			open_memory_dialog(s, val, nil)
		elseif act == "mem-tab" and s.dialog and s.dialog.kind == "memory" then
			local d = s.dialog
			local topic = if val and val ~= "" then val else nil
			if topic ~= d.topic then
				discard_if_dirty(s, has_unsaved_changes(d), function() open_memory_dialog(s, d.bot, topic) end)
			end
		elseif act == "mem-new-topic" and s.dialog and s.dialog.kind == "memory" then
			create_memory_topic(s)
		elseif act == "mem-del-topic" and s.dialog and s.dialog.kind == "memory" and val and val == s.dialog.topic then
			local d = s.dialog
			local detail = "将永久删除 memory/" .. val .. "。"
			if has_unsaved_changes(d) then
				detail ..= " 当前草稿也会丢弃。"
			end
			confirm_action(s, "删除记忆主题？", detail, "删除主题", function()
				if delete_document(s, "memory/" .. val, function() return bots.delete_memory_topic(d.bot, val) end) then
					close_dialog(s)
					reload_bots(s)
					open_memory_dialog(s, d.bot, nil)
				end
			end)
		elseif act == "skills" and val and not s.dialog then
			s.sel = val
			open_skills_dialog(s, val, nil)
		elseif
			act == "skill-mode"
			and val
			and bots.SKILL_MODE_LABELS[val]
			and s.dialog
			and s.dialog.kind == "skills"
		then
			local d = s.dialog
			if d.skill_cfg.mode ~= val then
				save_skill_policy(
					s,
					d,
					"mode",
					val,
					"技能策略将设为「" .. bots.SKILL_MODE_LABELS[val] .. "」。"
				)
			end
		elseif act == "skill-tog-ws" and s.dialog and s.dialog.kind == "skills" then
			local d = s.dialog
			local include = not d.skill_cfg.include_workspace
			save_skill_policy(
				s,
				d,
				"includeWorkspace",
				include,
				if include then "加入项目技能。" else "关闭项目技能加载。"
			)
		elseif act == "skill-tog-pool" and val and val ~= "" and s.dialog and s.dialog.kind == "skills" then
			local d = s.dialog
			local allowlist = d.skill_cfg.mode == "allowlist"
			local list = table.clone(if allowlist then d.skill_cfg.include else d.skill_cfg.exclude)
			local idx = table.find(list, val)
			if idx then
				table.remove(list, idx)
			else
				table.insert(list, val)
				table.sort(list)
			end
			local label = if allowlist then "白名单" else "排除名单"
			save_skill_policy(
				s,
				d,
				if allowlist then "include" else "exclude",
				tern.json.array(list),
				if idx
					then "从" .. label .. "移除「" .. val .. "」。"
					else "将「" .. val .. "」加入" .. label .. "。"
			)
		elseif act == "skill-tab" and s.dialog and s.dialog.kind == "skills" then
			local d = s.dialog
			local sk = val or ""
			if sk ~= (d.active or "") or not d.body then
				discard_if_dirty(s, has_unsaved_changes(d), function() open_skills_dialog(s, d.bot, sk) end)
			end
		elseif act == "skill-del" and s.dialog and s.dialog.kind == "skills" and val and val == s.dialog.active then
			local d = s.dialog
			local detail = "将永久删除 skills/" .. val .. "。"
			if has_unsaved_changes(d) then
				detail ..= " 当前草稿也会丢弃。"
			end
			confirm_action(s, "删除技能？", detail, "删除技能", function()
				if delete_document(s, "skills/" .. val, function() return bots.delete_skill(d.bot, val) end) then
					close_dialog(s)
					reload_bots(s)
					open_skills_dialog(s, d.bot, nil)
				end
			end)
		elseif act == "dlg-save-skill" then
			submit_skill_dialog(s)
		elseif act == "settings" and val and not s.dialog then
			s.sel = val
			open_settings_dialog(s, val)
		elseif act == "reload-settings" and s.dialog and s.dialog.kind == "settings" and s.dialog.config_error then
			open_settings_dialog(s, s.dialog.bot)
		elseif act == "set-agent" and val and bots.AGENT_LABELS[val] and s.dialog and s.dialog.kind == "settings" then
			local d = s.dialog
			if val ~= d.agent then
				d.drafts[d.agent] = { model = d.model, fallback = d.fallback, thinking = d.thinking }
				local draft = d.drafts[val]
				if d.fallback_agent == d.agent then d.fallback_agent = val end
				d.agent = val
				d.model = if draft then draft.model else tf.new("")
				d.fallback = if draft then draft.fallback else tf.new("")
				d.model_slot = "model"
				d.model_page = 1
				d.filter_models = false
				d.thinking = if draft then draft.thinking else d.original.thinking or ""
				d.err = nil
				set_focus(s, MODEL_FIELD)
				load_settings_models(s, d)
			end
		elseif
			act == "set-fb-agent"
			and val
			and bots.AGENT_LABELS[val]
			and s.dialog
			and s.dialog.kind == "settings"
		then
			local d = s.dialog
			if val ~= d.fallback_agent then
				d.fallback_agent = val
				tf.set(d.fallback, "")
				d.model_slot = "fallback"
				d.model_page = 1
				d.filter_models = false
				load_settings_models(s, d, val)
			end
		elseif act == "set-model" and s.dialog and s.dialog.kind == "settings" then
			tf.set(if s.dialog.model_slot == "fallback" then s.dialog.fallback else s.dialog.model, val or "")
			if s.dialog.filter_models then s.dialog.model_page = 1 end
			s.dialog.filter_models = false
		elseif act == "model-prev" and s.dialog and (s.dialog.kind == "settings" or s.dialog.kind == "launch") then
			s.dialog.model_page = math.max(1, s.dialog.model_page - 1)
		elseif act == "model-next" and s.dialog and (s.dialog.kind == "settings" or s.dialog.kind == "launch") then
			s.dialog.model_page += 1
		elseif act == "set-thinking" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.thinking = val or ""
		elseif act == "set-add-dir" and s.dialog and s.dialog.kind == "settings" then
			local dir = string.gsub(s.dialog.new_dir.text, "^%s*(.-)%s*$", "%1")
			if dir ~= "" and bots.capabilities(s.dialog.agent).add_dirs then
				table.insert(s.dialog.add_dirs, dir)
				tf.set(s.dialog.new_dir, "")
			end
		elseif
			act == "set-add-cur-dir"
			and s.dialog
			and s.dialog.kind == "settings"
			and s.focused_cwd
			and bots.capabilities(s.dialog.agent).add_dirs
		then
			local exists = false
			for _, d_item in s.dialog.add_dirs do
				if d_item == s.focused_cwd then
					exists = true
					break
				end
			end
			if not exists then table.insert(s.dialog.add_dirs, s.focused_cwd) end
		elseif
			act == "set-rm-dir"
			and s.dialog
			and s.dialog.kind == "settings"
			and val
			and bots.capabilities(s.dialog.agent).add_dirs
		then
			local idx = tonumber(val)
			if idx and s.dialog.add_dirs[idx] then table.remove(s.dialog.add_dirs, idx) end
		elseif act == "set-mcp" and s.dialog and s.dialog.kind == "settings" then
			local d = s.dialog
			if
				bots.capabilities(d.agent).mcps
				and (
					val == "inherit"
					or (d.agent == "pi" and val == "disabled")
					or (d.agent == "omp" and val == "allowlist")
				)
			then
				d.mcp_mode = val
				if val == "allowlist" then set_focus(s, MCPS_FIELD) end
			end
		elseif
			act == "set-dispatch-mode"
			and s.dialog
			and s.dialog.kind == "settings"
			and (val == "all" or val == "list")
		then
			s.dialog.dispatch_mode = val
		elseif
			act == "set-dispatch-target"
			and s.dialog
			and s.dialog.kind == "settings"
			and val
			and s.dialog.dispatch_mode == "list"
		then
			local d = s.dialog
			if table.find(d.dispatch_targets, val) then
				local targets = {}
				for _, name in d.dispatch_targets do
					if name ~= val then table.insert(targets, name) end
				end
				d.dispatch_targets = targets
			elseif val ~= d.bot and bots.is_bot(val) then
				table.insert(d.dispatch_targets, val)
			end
		elseif
			act == "set-tog-ro"
			and s.dialog
			and s.dialog.kind == "settings"
			and bots.capabilities(s.dialog.agent).read_only
		then
			s.dialog.read_only = not s.dialog.read_only
		elseif act == "set-tog-watch" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.watch_failures = not s.dialog.watch_failures
		elseif act == "set-tog-tidy" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.auto_tidy = not s.dialog.auto_tidy
		elseif act == "dlg-save-settings" then
			submit_settings_dialog(s)
		elseif act == "tidy" and val then
			discard_if_dirty(s, has_unsaved_changes(s.dialog), function()
				close_dialog(s)
				dispatch_window(s, { op = "tidy", bot = val }, ev.window)
			end)
		elseif act == "open-soul" and val then
			dispatch_window(s, { op = "open", path = bots.dir(val) .. "/SOUL.md" }, ev.window)
		elseif act == "open-path" and val then
			dispatch_window(s, { op = "open", path = val }, ev.window)
		elseif act == "delete" and val and not s.dialog then
			s.sel = val
			confirm_action(
				s,
				"删除 " .. val .. "？",
				"将删除整个 ~/bots/"
					.. val
					.. "/，包括 memory、skills、sessions、bot.json 及其他文件，不可恢复。",
				"删除",
				function()
					if delete_document(s, val, function() return bots.delete(val) end) then reload_bots(s) end
				end
			)
		elseif act == "dlg-close" then
			request_close_dialog(s)
		elseif act == "dlg-reload" and s.dialog and s.dialog.conflict then
			local d = s.dialog
			discard_if_dirty(s, has_unsaved_changes(d), function()
				if d.kind == "soul" then
					open_soul_dialog(s, d.bot)
				elseif d.kind == "memory" then
					open_memory_dialog(s, d.bot, d.topic)
				elseif d.kind == "skills" then
					open_skills_dialog(s, d.bot, d.active)
				end
			end)
		elseif act == "dlg-create" then
			submit_new_dialog(s)
		elseif act == "dlg-save-soul" then
			submit_soul_dialog(s)
		elseif act == "dlg-save-mem" then
			submit_memory_dialog(s)
		elseif act == "new-tpl" and s.dialog and s.dialog.kind == "new" and val then
			local d = s.dialog
			local tpl = templates.find(val)
			if tpl.id ~= d.tpl then
				discard_if_dirty(s, new_template_changed(d), function()
					d.tpl = tpl.id
					d.soul = tf.new(tpl.soul)
					d.original = tpl.soul
					d.icon = template_icon(tpl)
				end)
			end
		elseif act == "new-icon" and s.dialog and s.dialog.kind == "new" then
			s.dialog.icon = if val and val ~= "" then val else nil
		elseif act == "av-icon" and s.dialog and s.dialog.kind == "avatar" and val and val ~= "" then
			if write_document(s, function() bots.set_icon(s.dialog.bot, val) end) then reload_bots(s) end
		elseif act == "av-reset" and s.dialog and s.dialog.kind == "avatar" then
			if write_document(s, function() bots.clear_avatar(s.dialog.bot) end) then reload_bots(s) end
		elseif act == "av-pick" and s.dialog and s.dialog.kind == "avatar" then
			local d = s.dialog
			local _, config_err = bots.read_json(d.bot)
			if not d.picking and not config_err then
				d.picking, d.err = true, nil
				avatars.pick_image_macos(function(path, err)
					if not s.alive or not pane_alive(s.cx.pane) or s.dialog ~= d then return end
					d.picking = false
					local _, read_err = bots.read_json(d.bot)
					d.err = err or read_err
					if
						path
						and not d.err
						and write_document(s, function() return avatars.import_image_file(d.bot, path) end)
					then
						reload_bots(s)
						s.cx:toast("info", "已更新头像", d.bot)
					end
					s.cx:render()
				end)
			end
		end
		cx:render()
	end,
}

panel.set_window_rail = function(window: string, enabled: boolean, win_os: string?)
	window_rail[window] = {
		enabled = enabled == true,
		os = if type(win_os) == "string" and win_os ~= "" then win_os else nil,
	}
end

panel.has_window_rail = function(window: string): boolean return window_rail[window] ~= nil end

return panel
