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
local MODEL_PAGE_SIZE = 6
local ADD_DIR_FIELD = "adddir"
local MCPS_FIELD = "mcps"
local SKILL_NAME_FIELD = "skillname"
local SKILL_BODY_FIELD = "skillbody"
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

local function avatar_node(s: any, meta: any, size: string): any
	local blob_id = meta.blob or s.blobs[meta.key or meta.name]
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

local HISTORY_LIMIT = 30

local function open_sids_for_live(by_bot: { [string]: { any } }): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, entries in by_bot do
		for _, e in entries do
			if type(e.sid) == "string" and e.sid ~= "" then out[e.sid] = true end
		end
	end
	return out
end

-- Cached per selected bot and Tern session; reload_bots() drops the cache so the list stays fresh.
local function history_for(s: any, name: string): ({ any }, number)
	local tsid = s.tern_session_id
	if tsid == nil then return {}, 0 end
	local h = s.hist
	if h == nil or h.bot ~= name or h.tsid ~= tsid then
		local list, total = bots.list_sessions(name, HISTORY_LIMIT, tsid)
		h = { bot = name, tsid = tsid, list = list, total = total }
		s.hist = h
		bots.load_session_heads(list, function()
			if s.alive then s.cx:render() end
		end)
	end
	return h.list, h.total
end

local function refresh_window(s: any, from_event: string?): boolean
	local window: string = from_event or s.window
	local panel_id = tostring(s.cx.pane)
	local raw = window_state.read(window)
	local sid = if raw and type(raw.panels) == "table" then raw.panels[panel_id] else nil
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
					break
				end
			end
		end
	end
	local visible = raw ~= nil and sid ~= nil and raw.session == sid
	local ok, failure = pcall(tern.kv.get, window_state.failure_key(window, sid))
	local next_state = {
		window = window,
		sid = sid,
		live = if visible then raw.live else {},
		nav = if visible then raw.nav else {},
		feishu = if visible then raw.feishu or {} else {},
		pane = if visible then raw.focused_pane else nil,
		cwd = if visible then raw.focused_cwd else nil,
		failure = if sid ~= nil and ok and bots.is_recent_failure(failure) then failure else nil,
	}
	if window_state.equal(next_state, s.window_state) then return false end
	local live = live_by_bot(next_state.live)
	if sid ~= s.tern_session_id or not window_state.equal(open_sids_for_live(live), open_sids_for_live(s.live)) then
		s.hist = nil
	end
	s.window_state = next_state
	s.window, s.tern_session_id = window, sid
	s.live, s.window_nav, s.feishu_panes = live, next_state.nav, next_state.feishu
	s.focused_pane, s.focused_cwd, s.last_failure = next_state.pane, next_state.cwd, next_state.failure
	return true
end

local function best_live_entry(entries: { any }?): any?
	if not entries or #entries == 0 then return nil end
	for _, e in entries do
		if e.state == "waiting_input" then return e end
	end
	for _, e in entries do
		if e.state == "working" then return e end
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

local function state_badge(state: string, state_ts: number?): (string, string)
	local elapsed = if type(state_ts) == "number" and state_ts > 0 then math.max(0, os.time() - state_ts) else nil
	if state == "working" then
		local lbl = if elapsed then ("运行中 " .. format_duration(elapsed)) else "运行中"
		local cls = if elapsed and elapsed >= 300 then "warn" else "live"
		return lbl, cls
	elseif state == "waiting_input" then
		local lbl = if elapsed then ("等你确认 " .. format_duration(elapsed)) else "等你确认"
		return lbl, "warn"
	elseif state == "idle" then
		return "在线", "ok"
	end
	return "已退出", ""
end
local function render_avatar_wrap(s: any, m: any, live_entry: any?, docked: boolean?): any
	local st = if live_entry then live_entry.state else nil
	local active_cls = if st == "working" then " working" elseif st == "waiting_input" then " waiting_input" else ""
	local kids: { any } = { avatar_node(s, m, "md") }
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
	if live_entry then
		local dot_text = if st == "waiting_input" then "!" elseif st == "exited" then "×" else ""
		table.insert(kids, ui.el("span", { class = "tb-av-dot " .. live_entry.state, text = dot_text }))
	end
	return ui.el("div", { class = "tb-av-wrap" .. active_cls }, kids)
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
	return ui.el("div", {
		key = p.key,
		class = "tb-tree-row tb-sess" .. (p.class or "") .. (if p.active then " sel" else ""),
		title = p.title,
		actions = { click = p.click, menu = p.menu },
	}, {
		ui.el("span", { class = "tb-dot" .. (if p.state then " " .. p.state else "") }),
		ui.el("div", { class = "tb-row-info" }, {
			ui.el("span", { class = "tb-row-name", text = p.name }),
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
	table.insert(kids, render_avatar_wrap(s, m, p.live, p.docked))
	local top: { any } = { ui.el("span", { class = "tb-row-name", text = m.name }) }
	if p.badge then table.insert(top, p.badge) end
	for _, node in (p.tags or {}) :: { any } do
		table.insert(top, node)
	end
	table.insert(
		kids,
		ui.el("div", { class = "tb-row-info" }, {
			ui.el("div", { class = "tb-row-top" }, top),
			if p.sub then ui.el("span", { class = p.sub_class or "tb-row-sub", text = p.sub }) else nil,
		})
	)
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
			else "")
		.. (if p.dispatched then " dispatched" else "")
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
	here: boolean
): any
	local kids: { any } = {}
	local hist = history_for(s, m.name)
	local open_sids = open_sids_for_live(s.live)
	local hist_items: { any } = {}
	for _, rec in hist do
		if not open_sids[rec.id] and rec.has_msg ~= false then table.insert(hist_items, rec) end
	end

	for _, le in entries do
		local st_lbl, st_cls = state_badge(le.state, le.state_ts)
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
		table.insert(
			kids,
			session_row({
				key = "sess:" .. tostring(le.pane),
				title = ttl .. "\n" .. (le.cwd or ""),
				name = ttl,
				sub = sub,
				state = le.state,
				active = is_active,
				click = "focus-pane=" .. tostring(le.pane),
				menu = {
					if le.state == "working"
						then {
							id = "interrupt-pane=" .. tostring(le.pane),
							label = "中断 (Ctrl-C)",
							icon = "stop",
						}
						else nil,
					{ id = "stop-pane=" .. tostring(le.pane), label = "关闭会话", icon = "x", danger = true },
				},
				badge = st_lbl,
				badge_class = "tb-badge " .. st_cls,
				extra = if le.state == "working"
					then btn(
						"",
						"interrupt-pane=" .. tostring(le.pane),
						{ size = "sm", variant = "ghost", icon = "stop", title = "中断 (Ctrl-C)", key = "int" }
					)
					else nil,
				close = btn(
					"",
					"stop-pane=" .. tostring(le.pane),
					{ size = "sm", variant = "ghost", icon = "x", title = "关闭会话", key = "stop" }
				),
			})
		)
	end

	local CAP = 4
	local show_all = s.show_older[m.name] == true
	local shown = if show_all or #hist_items <= CAP then hist_items else { table.unpack(hist_items, 1, CAP) }
	for _, rec in shown do
		local ttl = if rec.title ~= "" then rec.title else "未命名会话"
		local when = if rec.ts then os.date("%m-%d %H:%M", rec.ts) else ""
		local sub = when
		if rec.cwd and rec.cwd ~= "" then sub = sub .. " · " .. folder_tail(rec.cwd) end
		table.insert(
			kids,
			ui.el("div", {
				key = "hist:" .. rec.id,
				class = "tb-tree-row tb-sess tb-hist",
				title = ttl .. "\n" .. (rec.cwd or "") .. "\n点击恢复此会话（右键可删除）",
				actions = {
					click = "resume-session=" .. m.name .. "\t" .. rec.id,
					menu = {
						{
							id = "del-session=" .. m.name .. "\t" .. rec.id,
							label = "删除历史会话",
							icon = "trash",
							danger = true,
						},
					},
				},
			}, {
				ui.el("span", { class = "tb-dot" }),
				ui.el("div", { class = "tb-row-info" }, {
					ui.el("span", { class = "tb-row-name", text = ttl }),
					ui.el("span", { class = "tb-row-sub", text = sub }),
				}),
				ui.el("span", { class = "tb-tree-age", text = when }),
			})
		)
	end
	if #hist_items > CAP then
		table.insert(
			kids,
			ui.el("button", {
				key = "older:" .. m.name,
				class = "tb-tree-more",
				actions = { click = "toggle-older=" .. m.name },
			}, {
				ui.el("span", {
					text = if show_all
						then "收起历史"
						else "展开更早 " .. tostring(#hist_items - CAP) .. " 条",
				}),
			})
		)
	end

	table.insert(
		kids,
		ui.el("div", { key = "tree-foot", class = "tb-tree-foot" }, {
			btn("新会话", (if here then "chat-here=" else "chat=") .. m.name, {
				size = "sm",
				variant = "ghost",
				icon = "plus",
				title = if here then "在 " .. s.focused_cwd .. " 新建会话" else "在 Bot 目录新建会话",
			}),
		})
	)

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

local function render_nav_pane_row(s: any, p: any, depth: number, is_last: boolean): any
	local is_active = s.focused_pane ~= nil and s.focused_pane == p.pane
	local cwd_tail = folder_tail(p.cwd)
	local name = if type(p.title) == "string" and p.title ~= ""
		then p.title
		elseif cwd_tail ~= "" then cwd_tail
		else ("块 #" .. tostring(p.pane))
	if type(p.bot) == "string" and p.bot ~= "" and not string.find(name, p.bot, 1, true) then
		name = p.bot .. " · " .. name
	end
	local sub = if type(p.last_message) == "string" and p.last_message ~= ""
		then p.last_message
		elseif cwd_tail ~= "" and cwd_tail ~= name then cwd_tail
		else ""
	local badge: any? = nil
	if type(p.state) == "string" and p.state ~= "" then
		local st_lbl, st_cls = state_badge(p.state)
		badge = ui.el("span", { class = "tb-badge " .. st_cls, text = st_lbl })
	end
	local dot_cls = if type(p.state) == "string" and p.state ~= "" then ("tb-dot " .. p.state) else "tb-dot"
	local row = ui.el("div", {
		key = "navp:" .. tostring(p.pane),
		class = "tb-tree-row tb-sess tb-wnav-pane" .. (if is_active then " sel" else ""),
		title = name .. (if type(p.cwd) == "string" and p.cwd ~= "" then ("\n" .. p.cwd) else ""),
		actions = {
			click = "focus-pane=" .. tostring(p.pane),
			menu = {
				{ id = "focus-pane=" .. tostring(p.pane), label = "聚焦到此块", icon = "eye" },
				{ id = "close-pane=" .. tostring(p.pane), label = "关闭此块", icon = "x", danger = true },
			},
		},
	}, {
		ui.el("span", { class = dot_cls }),
		ui.el("div", { class = "tb-row-info" }, {
			ui.el("span", { class = "tb-row-name", text = name }),
			if sub ~= "" then ui.el("span", { class = "tb-row-sub", text = sub }) else nil,
		}),
		badge,
		btn(
			"",
			"close-pane=" .. tostring(p.pane),
			{ size = "sm", variant = "ghost", icon = "x", title = "关闭此块", key = "close" }
		),
	})
	if depth == 0 then return row end
	local flow_cls = if p.state == "working" then " flow" elseif p.state == "waiting_input" then " warn" else ""
	local guides: { any } = {}
	for i = 1, depth - 1 do
		table.insert(guides, ui.el("span", { key = "g:" .. tostring(i), class = "tb-wnav-guide" }))
	end
	table.insert(
		guides,
		ui.el("span", {
			key = "arm",
			class = "tb-wnav-arm" .. (if is_last then " last" else "") .. flow_cls,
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

	local rows: { any } = {}
	local seen: { [number]: boolean } = {}
	local function emit_subtree(p: any, depth: number, is_last: boolean)
		if seen[p.pane] then return end
		seen[p.pane] = true
		table.insert(rows, render_nav_pane_row(s, p, depth, is_last))
		local kids = children_of[p.pane]
		if kids then
			for i, k in kids do
				emit_subtree(k, depth + 1, i == #kids)
			end
		end
	end

	local has_tree = next(children_of) ~= nil
	if has_tree then
		for _, r in roots do
			emit_subtree(r, 0, true)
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

local function reload_bots(s: any, periodic: boolean?): boolean
	local now = tern.now()
	s.bots_due = now + 60000
	local items = bots.list()
	apply_bot_order(items)
	local watcher: string? = nil
	local cache: { [string]: any } = {}
	local blobs: { [string]: string } = {}
	for _, m in items do
		if m.watch_failures and (watcher == nil or m.name < watcher) then watcher = m.name end
		if m.avatar_file then
			local entry = s.avatar_cache[m.name]
			if not entry or entry.path ~= m.avatar_file or entry.mime ~= m.avatar_mime or now >= entry.expires then
				entry = {
					path = m.avatar_file,
					mime = m.avatar_mime,
					blob = avatars.load_blob(s.cx, m),
					expires = now + 5 * 60000,
				}
			end
			cache[m.name] = entry
			blobs[m.name] = entry.blob
		end
	end
	local changed = not window_state.equal(s.bots, items) or not window_state.equal(s.blobs, blobs)
	s.bots, s.blobs, s.avatar_cache, s.watcher = items, blobs, cache, watcher
	if not periodic then
		s.hist = nil
	elseif s.hist then
		local list, total = bots.list_sessions(s.hist.bot, HISTORY_LIMIT, s.hist.tsid)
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
	elseif d.kind == "settings" then
		local original = d.original
		local orig_mcps = if original.mcps then table.concat(original.mcps, ", ") else ""
		if
			d.agent ~= original.agent
			or d.model.text ~= (original.model or "")
			or d.thinking ~= (original.thinking or "")
			or d.watch_failures ~= original.watch_failures
			or d.auto_tidy ~= original.auto_tidy
			or d.read_only ~= original.read_only
			or d.mcps.text ~= orig_mcps
			or d.new_dir.text ~= ""
			or #d.add_dirs ~= #original.add_dirs
		then
			return true
		end
		for i, dir in d.add_dirs do
			if dir ~= original.add_dirs[i] then return true end
		end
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

local function save_skill_policy(s: any, d: any)
	local cfg = d.skill_cfg
	local ok = write_document(s, function()
		if cfg.mode == "inherit" and #cfg.include == 0 and #cfg.exclude == 0 and cfg.include_workspace then
			bots.write_json(d.bot, { skills = tern.json.null })
		else
			bots.write_json(d.bot, {
				skills = {
					mode = cfg.mode,
					include = tern.json.array(cfg.include),
					exclude = tern.json.array(cfg.exclude),
					includeWorkspace = cfg.include_workspace == true,
				},
			})
		end
	end)
	if not ok then return end
	d.resolved = bots.resolve_skills(d.bot, nil, nil, d.shared_skills, d.skill_packs)
	reload_bots(s)
end

-- nil selects the first existing skill; "" explicitly opens a new draft.
local function open_skills_dialog(s: any, bot_name: string, skill_name: string?)
	local meta = bots.get_meta(bot_name)
	local skills = bots.list_skills(bot_name)
	local shared = bots.discover_shared_skills()
	local packs = bots.load_skill_packs()
	local cfg = {
		mode = meta.skill_config.mode,
		include = table.clone(meta.skill_config.include),
		exclude = table.clone(meta.skill_config.exclude),
		include_workspace = meta.skill_config.include_workspace,
	}
	local active = skill_name or skills[1]
	local d: any = {
		kind = "skills",
		bot = bot_name,
		skills = skills,
		shared_skills = shared,
		skill_packs = packs,
		skill_cfg = cfg,
		resolved = bots.resolve_skills(bot_name, nil, nil, shared, packs),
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

local function load_settings_models(s: any, d: any)
	if d.catalogs[d.agent] ~= nil then return end
	local agent = d.agent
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
		if s.alive and s.dialog == d and d.agent == agent then s.cx:render() end
	end)
end

local function open_settings_dialog(s: any, bot_name: string)
	local meta = bots.get_meta(bot_name)
	s.dialog = {
		kind = "settings",
		bot = bot_name,
		agent = meta.agent,
		catalogs = {},
		model_labels = {},
		drafts = {},
		model = tf.new(meta.model or ""),
		model_page = 1,
		filter_models = false,
		thinking = meta.thinking or "",
		original = meta,
		add_dirs = table.clone(meta.add_dirs),
		new_dir = tf.new(""),
		watch_failures = meta.watch_failures,
		auto_tidy = meta.auto_tidy,
		read_only = meta.read_only,
		mcps = tf.new(if meta.mcps then table.concat(meta.mcps, ", ") else ""),
		err = nil,
	}
	set_focus(s, MODEL_FIELD)
	load_settings_models(s, s.dialog)
end

local function close_dialog(s: any)
	s.dialog = nil
	set_focus(s, nil)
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
	d.resolved = bots.resolve_skills(d.bot, nil, nil, d.shared_skills, d.skill_packs)
	set_focus(s, SKILL_BODY_FIELD)
	reload_bots(s)
	s.cx:toast("info", "已保存技能", d.path)
	-- Saved either way; for Pi bots, Pi's own parser then says whether Pi will load it. Only the
	-- latest save of this file counts, across reopened dialogs.
	local path, text = d.path, d.body.text
	s.skill_check_seq = s.skill_check_seq or {}
	local seq = (s.skill_check_seq[path] or 0) + 1
	s.skill_check_seq[path] = seq
	if bots.get_meta(d.bot).agent ~= "pi" then return end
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

local function submit_settings_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "settings" then return end
	local model = string.gsub(d.model.text, "^%s*(.-)%s*$", "%1")
	local raw_mcps = string.gsub(d.mcps.text, "^%s*(.-)%s*$", "%1")
	local mcps_patch: any = tern.json.null
	if raw_mcps ~= "" then
		local list: { string } = {}
		local seen: { [string]: boolean } = {}
		for part in string.gmatch(raw_mcps, "[^,]+") do
			local clean = string.gsub(part, "^%s*(.-)%s*$", "%1")
			if clean ~= "" and not seen[clean] then
				seen[clean] = true
				table.insert(list, clean)
			end
		end
		if #list > 0 then mcps_patch = tern.json.array(list) end
	end
	local saved = write_document(
		s,
		function()
			bots.write_json(d.bot, {
				agent = d.agent,
				model = if model ~= "" then model else tern.json.null,
				thinking = if d.agent == "omp" and d.thinking and d.thinking ~= "" then d.thinking else tern.json.null,
				addDirs = tern.json.array(d.add_dirs),
				watchFailures = d.watch_failures == true,
				autoTidy = d.auto_tidy == true,
				readOnly = d.read_only == true,
				mcps = mcps_patch,
			})
		end
	)
	if not saved then return end
	dispatch_window(s, { op = "sync_schedule" }, nil)
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存配置", d.bot)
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
		dispatch_window(s, { op = "squad_ask", lead = lead.name, members = targets, prompt = prompt }, window_key)
		tf.set(s.ask, "")
		s.multi = {}
		s.multi_mode = false
		set_focus(s, nil)
		return
	end
	if #targets > 1 or (#targets == 1 and (has_explicit_mention or targets[1] ~= bot_name)) then
		if #targets == 1 then
			dispatch_window(s, { op = "quick_ask", bot = targets[1], text = prompt }, window_key)
		else
			dispatch_window(s, { op = "broadcast", bots = targets, prompt = prompt }, window_key)
		end
		tf.set(s.ask, "")
		if s.multi_mode then
			s.multi = {}
			s.multi_mode = false
		end
		set_focus(s, nil)
		return
	end

	local target_bot = if #targets == 1 then targets[1] else bot_name
	dispatch_window(s, { op = "quick_ask", bot = target_bot, text = text }, window_key)
	tf.set(s.ask, "")
	if s.multi_mode then
		s.multi = {}
		s.multi_mode = false
	end
	set_focus(s, nil)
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
		local chips: { any } = {}
		for _, ic in avatars.ICON_CHOICES do
			table.insert(
				chips,
				ui.el("button", {
					key = ic,
					class = "tb-icon-chip" .. (if meta.icon == ic and not meta.avatar_file then " on" else ""),
					title = ic,
					actions = { click = "av-icon=" .. ic },
				}, { ui.node("icon", { name = ic }) })
			)
		end

		local body: { any } = {}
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
					disabled = d.picking,
				}),
				btn("恢复首字色块", "av-reset", { icon = "revert" }),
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
					actions = { click = "skill-mode=" .. mode },
				}, { ui.el("span", { text = bots.SKILL_MODE_LABELS[mode] }) })
			)
		end
		if d.skill_cfg.mode ~= "inherit" then
			table.insert(
				mode_chips,
				ui.el("button", {
					key = "sk-ws",
					class = "tb-tpl-chip" .. (if d.skill_cfg.include_workspace then " on" else ""),
					actions = { click = "skill-tog-ws" },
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
			for pk in d.skill_packs do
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
			for _, sh in d.shared_skills do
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
				ui.el(
					"span",
					{ class = "tb-label", text = "技能加载策略（仅影响新会话，点击即保存）" }
				),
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
							then "共享技能池（勾选启用；私有技能始终加载）"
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
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			if d.active
				then btn("删除技能", "skill-del=" .. d.active, { variant = "danger", icon = "trash" })
				else nil,
			if d.conflict then btn("重新载入", "dlg-reload", { icon = "revert" }) else nil,
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			if d.body then btn("保存", "dlg-save-skill", { variant = "primary", icon = "check" }) else nil,
		})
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
	elseif d.kind == "settings" then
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
		local catalog = d.catalogs[d.agent]
		local labels = d.model_labels[d.agent]
		local model_chips: { any } = { btn("Agent 默认", "set-model=", { size = "sm" }) }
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
								key = "mc:" .. mc,
								class = "tb-tpl-chip" .. (if d.model.text == mc then " on" else ""),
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

		local body: { any } = {
			ui.el("div", { key = "agent", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "Agent（仅影响新会话）" }),
				ui.el("div", { class = "tb-mem-tabs" }, agent_chips),
				if d.agent ~= "omp"
					then ui.el("span", {
						class = "tb-label",
						text = "使用 Tern ACP；推理强度由会话中的 Agent 控件管理",
					})
					else nil,
			}),
			ui.el("div", { key = "mf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "默认模型（留空使用 Agent 默认）" }),
				ui.node("input", {
					key = "model",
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
				ui.el("span", { class = "tb-label", text = "额外工作区（--add-dir）" }),
				ui.el("div", { key = "adrow", class = "tb-ask-row" }, {
					ui.node("input", {
						key = "adddir",
						text = d.new_dir.text,
						cursor = tf.utf16(d.new_dir),
						placeholder = "输入目录路径…",
					}),
					btn("添加", "set-add-dir", { size = "sm", icon = "plus" }),
					if s.focused_cwd then btn("+ 当前目录", "set-add-cur-dir", { size = "sm" }) else nil,
				}),
				if #dir_chips > 0 then ui.el("div", { class = "tb-ws-row" }, dir_chips) else nil,
			}),
			ui.el("div", { key = "mcpf", class = "tb-field" }, {
				ui.el(
					"span",
					{ class = "tb-label", text = "MCP 白名单（OMP --only-mcp，逗号分隔，留空默认）" }
				),
				ui.node("input", {
					key = "mcps",
					text = d.mcps.text,
					cursor = tf.utf16(d.mcps),
					placeholder = "例如：github, context7",
				}),
			}),
			ui.el("div", { key = "af", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "安全与联动" }),
				ui.el("div", { class = "tb-mem-tabs" }, {
					ui.el("button", {
						key = "tog-ro",
						class = "tb-tpl-chip" .. (if d.read_only then " on" else ""),
						actions = { click = "set-tog-ro" },
					}, {
						ui.node("icon", { name = "lock" }),
						ui.el("span", {
							text = if d.read_only
								then "已开启：物理只读模式"
								else "开启：物理只读模式",
						}),
					}),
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
					}),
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
					}),
				}),
			}),
		}
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("保存", "dlg-save-settings", { variant = "primary", icon = "check" }),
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
	return ui.el("div", { key = "pages", class = "tb-page-tabs" }, {
		btn(
			"团队 " .. tostring(#s.bots),
			"open-team-tab",
			{ size = "sm", variant = if s.page == "team" then "on" else "ghost" }
		),
		btn(
			"飞书 " .. tostring(#s.feishu.members),
			"open-feishu-tab",
			{ size = "sm", variant = if s.page == "feishu" then "on" else "ghost" }
		),
	})
end

local panel: BlockDef<any> = {
	features = { "edit" },

	init = function(cx, args, saved)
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
			sel = if type(saved) == "table" and type(saved.sel) == "string" then saved.sel else nil,
			expanded = if type(saved) == "table" and type(saved.sel) == "string" then saved.sel else nil,
			show_older = {},
			multi_mode = false,
			multi_dispatch = "squad",
			multi = {},
			query = tf.new(""),
			page = if type(saved) == "table" and saved.source == "feishu" then "feishu" else "team",
			feishu = feishu.new(),
			delegate = delegate.init(),
			ask = tf.new(""),
			window = args[1] or "",
			discover_after = 0,
			avatar_cache = {},
			alive = true,
		}
		refresh_window(s, nil)
		reload_bots(s)
		feishu.refresh(s)
		local function tick()
			tern.timer(2500, function()
				if not s.alive or not pane_alive(s.cx.pane) then
					s.alive = false
					return
				end
				if not s.confirm then feishu.tick(s) end
				delegate.tick(s)
				if not s.dialog and not s.confirm then
					local changed = refresh_window(s, nil)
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
			table.insert(more, { id = "stop-all", label = "全部中断 (Ctrl-C)", icon = "stop" })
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

		local header = ui.el("div", { key = "nav", class = "tb-nav" }, {
			ui.el("div", { class = "tb-heading" }, {
				ui.node("icon", { name = "sparkle" }),
				ui.el("span", { class = "tb-title", text = "Bots" }),
			}),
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
			fail_banner = ui.el("div", { key = "failbar", class = "tb-fail-bar" }, {
				ui.node("icon", { name = "warn" }),
				ui.el("span", {
					class = "tb-fail-text",
					text = "exit " .. tostring(fail.status or 1) .. " · " .. string.sub(fail.line, 1, 24),
				}),
				btn("让 " .. watcher .. " 诊断", "diagnose=" .. watcher, { size = "sm", variant = "danger" }),
				btn("", "dismiss-fail", { size = "sm", variant = "ghost", icon = "x", title = "忽略" }),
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
				table.insert(
					rows,
					ui.el("div", { key = "empty", class = "tb-empty" }, {
						ui.el("span", {
							class = "tb-empty-title",
							text = if s.feishu.account
								then (if #items == 0 then "还没有飞书成员" else "没有匹配的飞书成员")
								else s.feishu.message or "正在读取飞书账号…",
						}),
						if s.feishu.account and #items == 0
							then btn("添加飞书成员", "new", { variant = "primary", size = "sm", icon = "plus" })
							else nil,
					})
				)
			end
		elseif #list == 0 then
			table.insert(
				rows,
				ui.el("div", { key = "empty", class = "tb-empty" }, {
					ui.node("icon", { name = "sparkle" }),
					ui.el("span", {
						class = "tb-empty-title",
						text = if #s.bots == 0 then "还没有 Bot" else "没有匹配的 Bot",
					}),
					ui.el("span", {
						class = "tb-note",
						text = if #s.bots == 0
							then "创建一个有独立人设和记忆的 Bot。"
							else "换个关键词试试。",
					}),
					if #s.bots == 0
						then btn("新建 Bot", "new", { variant = "primary", size = "sm", icon = "plus" })
						else nil,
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
				local sub_cls = if st_now_for_sub == "waiting_input"
					then "tb-row-sub warn"
					elseif st_now_for_sub == "exited" then "tb-row-sub err"
					else "tb-row-sub"
				local sub = if st_now_for_sub == "waiting_input"
					then "等你确认 · 点击直接跳转分块"
					elseif st_now_for_sub == "exited" then "已退出 · 右键重启或清理"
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
				local meta_tag: any? = nil
				if is_dispatching then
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
					local st_lbl, st_cls = state_badge(live_entry.state, live_entry.state_ts)
					if #entries > 1 then st_lbl = st_lbl .. "×" .. tostring(#entries) end
					meta_tag = ui.el("span", { class = "tb-row-age " .. st_cls, text = st_lbl })
				elseif not is_lead and m.role then
					meta_tag = ui.el("span", { class = "tb-row-age", text = m.role })
				end
				local top_kids: { any } = {}
				if is_lead then table.insert(top_kids, ui.el("span", { class = "tb-lead-badge", text = "统筹" })) end
				if git_info and type(git_info.branch) == "string" and git_info.branch ~= "" then
					table.insert(
						top_kids,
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
							top_kids,
							btn("Diff", "open-diff=" .. live_entry.cwd, {
								size = "sm",
								variant = "ghost",
								key = "diff:" .. m.name,
								title = "在旁侧打开 Git Diff (" .. tostring(git_info.files) .. " 个文件)",
							})
						)
					end
				end
				if meta_tag then table.insert(top_kids, meta_tag) end
				local active = false
				for _, entry in entries do
					if is_exp and entry.pane == s.focused_pane then active = true end
				end
				local here = s.focused_cwd ~= nil and s.focused_cwd ~= bots.dir(m.name)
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
						docked = docked_in_stack[m.name] == true,
						dispatched = from_bot,
						tags = top_kids,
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
						tree = if is_exp then render_bot_tree(s, m, entries, titles, here) else nil,
					})
				)
			end
		end

		local main_kids: { any } = { tabs, header }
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
			elseif req == ADD_DIR_FIELD then
				target = "layer.dlg.form.df.adrow.adddir"
			elseif req == MCPS_FIELD then
				target = "layer.dlg.form.mcpf.mcps"
			elseif req == SKILL_NAME_FIELD then
				target = "layer.dlg.sform.snf.skillname"
			elseif req == SKILL_BODY_FIELD then
				target = "layer.dlg.sform.sbf.skillbody"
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
			elseif d.kind == "feishu-profile" then
				local field = d.fields[s.focus]
				return if field then tf.key(field, k, false) else true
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
				if s.focus == MODEL_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_settings_dialog(s)
						return true
					end
					local before = d.model.text
					local handled = tf.key(d.model, k, false)
					if d.model.text ~= before then
						d.model_page = 1
						d.filter_models = true
					end
					return handled
				elseif s.focus == ADD_DIR_FIELD then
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
			if s.multi_mode then
				s.multi_mode, s.multi, s.feishu.selected, s.feishu.selection_stale = false, {}, {}, false
				return true
			elseif source.search_open or q.text ~= "" then
				tf.set(q, "")
				source.search_open = false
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
		if ev.ev == "action" and ev.act == "feishu-panes-changed" then
			if refresh_window(s, if type(ev.value) == "string" then ev.value else ev.window) then cx:render() end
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
		if not s.dialog and ev.ev == "action" and (ev.act == "open-team-tab" or ev.act == "open-feishu-tab") then
			local page = if ev.act == "open-feishu-tab" then "feishu" else "team"
			if s.page ~= page then
				set_focus(s, nil)
				s.page = page
				if page == "feishu" then feishu.refresh(s) end
				cx:render()
			end
			return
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
			elseif is_field(ev.id, ADD_DIR_FIELD) then
				s.focus = ADD_DIR_FIELD
			elseif is_field(ev.id, SKILL_NAME_FIELD) then
				s.focus = SKILL_NAME_FIELD
			elseif is_field(ev.id, SKILL_BODY_FIELD) then
				s.focus = SKILL_BODY_FIELD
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
			elseif s.dialog and s.dialog.kind == "feishu-add" and is_field(ev.id, "feishu-find") then
				target_field = s.dialog.query
			elseif s.dialog and s.dialog.kind == "feishu-profile" then
				for id, field in s.dialog.fields do
					if is_field(ev.id, id) then target_field = field end
				end
			elseif is_field(ev.id, "ask") then
				target_field = s.ask
			elseif s.dialog and s.dialog.kind == "new" and is_field(ev.id, NEW_NAME_FIELD) then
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
			elseif s.dialog and s.dialog.kind == "settings" and is_field(ev.id, MODEL_FIELD) then
				target_field = s.dialog.model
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
				if s.dialog and target_field == s.dialog.model then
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
		refresh_window(s, if act == "request-close-sidebar" then val or ev.window else ev.window)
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

		if act == "request-close-sidebar" then
			-- The window owns pane removal and focus restoration, not the block.
			local window_key = val or ev.window or s.window
			-- The quick-ask box holds a draft too; closing the pane would drop it.
			local ask_dirty = string.find(s.ask.text, "%S") ~= nil
			discard_if_dirty(s, ask_dirty or has_unsaved_changes(s.dialog), function()
				if s.dialog then close_dialog(s) end
				dispatch_window(s, { op = "close_sidebar", pane = s.cx.pane }, window_key)
			end)
		elseif act == "reorder-bot" then
			move_bot(s, ev.item, ev.value)
		elseif act == "clear" and ev.id == SEARCH_FIELD then
			tf.set(q, "")
			source.search_open = false
		elseif act == "toggle-search" then
			source.search_open = not source.search_open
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
				reload_bots(s)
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
				refresh_window(s, ev.window)
			end
		elseif act == "select" and val then
			if s.sel == val then
				s.expanded = if s.expanded == val then nil else val
			else
				s.sel = val
				s.expanded = val
			end
			set_focus(s, nil)
		elseif act == "toggle-bot" and val then
			s.sel = val
			s.expanded = if s.expanded == val then nil else val
			set_focus(s, nil)
		elseif act == "toggle-older" and val then
			s.show_older[val] = not s.show_older[val]
		elseif act == "chat" and val then
			s.sel = val
			dispatch_window(s, { op = "chat", bot = val }, ev.window)
		elseif act == "chat-here" and val then
			s.sel = val
			dispatch_window(s, { op = "chat_here", bot = val }, ev.window)
		elseif act == "resume-session" and val then
			local bot_name, sid = string.match(val, "^([^\t]+)\t(.+)$")
			bot_name = bot_name or s.sel
			sid = sid or val
			local rec: any = nil
			if bot_name then
				for _, r in history_for(s, bot_name) do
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
			end
		elseif act == "del-session" and val then
			local bot_name, sid = string.match(val, "^([^\t]+)\t(.+)$")
			bot_name = bot_name or s.sel
			sid = sid or val
			local rec: any = nil
			if bot_name then
				for _, r in history_for(s, bot_name) do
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
		elseif act == "focus-pane" and val then
			local p = tonumber(val)
			if p then dispatch_window(s, { op = "focus_pane", pane = p }, ev.window) end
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
			if p then
				confirm_action(
					s,
					"关闭会话？",
					"将关闭会话 #" .. tostring(p) .. " 并停止其中正在执行的工作。",
					"关闭会话",
					function()
						dispatch_window(s, { op = "stop_pane", pane = p }, ev.window)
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
		elseif act == "stop-all" then
			confirm_action(
				s,
				"中断全部运行中 Bot？",
				"将向所有运行中/待确认 Bot 发送中断 (Ctrl-C)。",
				"全停",
				function() dispatch_window(s, { op = "stop_all" }, ev.window) end
			)
		elseif act == "clear-exited" then
			dispatch_window(s, { op = "clear_exited" }, ev.window)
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
				d.skill_cfg.mode = val
				save_skill_policy(s, d)
			end
		elseif act == "skill-tog-ws" and s.dialog and s.dialog.kind == "skills" then
			local d = s.dialog
			d.skill_cfg.include_workspace = not d.skill_cfg.include_workspace
			save_skill_policy(s, d)
		elseif act == "skill-tog-pool" and val and val ~= "" and s.dialog and s.dialog.kind == "skills" then
			local d = s.dialog
			local list = if d.skill_cfg.mode == "allowlist" then d.skill_cfg.include else d.skill_cfg.exclude
			local idx = table.find(list, val)
			if idx then
				table.remove(list, idx)
			else
				table.insert(list, val)
				table.sort(list)
			end
			save_skill_policy(s, d)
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
		elseif act == "set-agent" and val and bots.AGENT_LABELS[val] and s.dialog and s.dialog.kind == "settings" then
			local d = s.dialog
			if val ~= d.agent then
				d.drafts[d.agent] = { model = d.model, thinking = d.thinking }
				local draft = d.drafts[val]
				d.agent = val
				d.model = if draft then draft.model else tf.new("")
				d.model_page = 1
				d.filter_models = false
				d.thinking = if draft then draft.thinking else ""
				set_focus(s, MODEL_FIELD)
				load_settings_models(s, d)
			end
		elseif act == "set-model" and s.dialog and s.dialog.kind == "settings" then
			tf.set(s.dialog.model, val or "")
			if s.dialog.filter_models then s.dialog.model_page = 1 end
			s.dialog.filter_models = false
		elseif act == "model-prev" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.model_page = math.max(1, s.dialog.model_page - 1)
		elseif act == "model-next" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.model_page += 1
		elseif act == "set-thinking" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.thinking = val or ""
		elseif act == "set-add-dir" and s.dialog and s.dialog.kind == "settings" then
			local dir = string.gsub(s.dialog.new_dir.text, "^%s*(.-)%s*$", "%1")
			if dir ~= "" then
				table.insert(s.dialog.add_dirs, dir)
				tf.set(s.dialog.new_dir, "")
			end
		elseif act == "set-add-cur-dir" and s.dialog and s.dialog.kind == "settings" and s.focused_cwd then
			local exists = false
			for _, d_item in s.dialog.add_dirs do
				if d_item == s.focused_cwd then
					exists = true
					break
				end
			end
			if not exists then table.insert(s.dialog.add_dirs, s.focused_cwd) end
		elseif act == "set-rm-dir" and s.dialog and s.dialog.kind == "settings" and val then
			local idx = tonumber(val)
			if idx and s.dialog.add_dirs[idx] then table.remove(s.dialog.add_dirs, idx) end
		elseif act == "set-tog-ro" and s.dialog and s.dialog.kind == "settings" then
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
			local bot_name = s.dialog.bot
			s.dialog.picking = true
			avatars.pick_image_macos(function(path, err)
				if not s.alive or not pane_alive(s.cx.pane) then return end
				if s.dialog and s.dialog.kind == "avatar" then s.dialog.picking = false end
				if err then
					if s.dialog and s.dialog.kind == "avatar" then
						s.dialog.err = err
					else
						s.cx:toast("error", "设置头像失败", err)
					end
				elseif path then
					if write_document(s, function() return avatars.import_image_file(bot_name, path) end) then
						reload_bots(s)
						s.cx:toast("info", "已更新头像", bot_name)
					end
				end
				s.cx:render()
			end)
		end
		cx:render()
	end,
}

return panel
