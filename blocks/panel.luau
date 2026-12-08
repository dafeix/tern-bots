--!strict
-- Left sidebar block for managing persona bots under ~/bots/<name>/ and setting avatars.

local ui = tern.ui
local bots = require("../lib/bots")
local avatars = require("../lib/avatars")
local templates = require("../lib/templates")
local tf = require("../lib/textfield")

local SEARCH_FIELD = "main.search"
local ASK_FIELD = "dock.ask"
local NEW_NAME_FIELD = "name"
local NEW_SOUL_FIELD = "soul"
local EDIT_SOUL_FIELD = "editsoul"
local EDIT_MEM_FIELD = "editmem"
local NEW_TOPIC_FIELD = "newtopic"
local MODEL_FIELD = "model"
local ADD_DIR_FIELD = "adddir"
local SKILL_NAME_FIELD = "skillname"
local SKILL_BODY_FIELD = "skillbody"
local MODEL_CHOICES = { "", "opus", "sonnet", "haiku", "gpt-5.2", "codex", "gemini-2.5-pro" }
local function is_field(ev_id: string?, suffix: string): boolean
	if not ev_id then
		return false
	end
	return ev_id == suffix or string.sub(ev_id, -#suffix - 1) == "." .. suffix
end
local function pane_alive(id: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == id then
			return true
		end
	end
	return false
end

local function btn(label: string, act: string?, opts: { variant: string?, size: string?, icon: string?, disabled: boolean?, title: string?, key: string? }?): any
	local o = opts or {}
	local cls = "tb-btn"
	if o.variant then cls ..= " " .. o.variant end
	if o.size then cls ..= " " .. o.size end
	if label == "" and o.icon then cls ..= " icon" end
	local kids: { any } = {}
	if o.icon then
		table.insert(kids, ui.node("icon", { name = o.icon }))
	end
	if label ~= "" then
		table.insert(kids, ui.el("span", { text = label }))
	end
	return ui.el("button", {
		key = o.key,
		class = cls,
		title = o.title or label,
		aria = if label == "" then o.title else nil,
		actions = if act and not o.disabled then { click = act } else nil,
	}, kids)
end

local function avatar_node(s: any, meta: bots.BotMeta, size: string): any
	local blob_id = s.blobs[meta.name]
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

local function read_live_by_bot(): { [string]: { any } }
	local ok, snap = pcall(tern.kv.get, "live_snapshot")
	local by_bot: { [string]: { any } } = {}
	if ok and type(snap) == "table" then
		for _, e in snap do
			if type(e) == "table" and type(e.bot) == "string" then
				by_bot[e.bot] = by_bot[e.bot] or {}
				table.insert(by_bot[e.bot], e)
			end
		end
	end
	return by_bot
end

local function read_focused_cwd(): string?
	local ok, cwd = pcall(tern.kv.get, "focused_cwd")
	if ok and type(cwd) == "string" and cwd ~= "" then
		return cwd
	end
	return nil
end

local function read_last_failure(): { [string]: any }?
	local ok, raw = pcall(tern.kv.get, "last_failure")
	if ok and type(raw) == "table" and type(raw.line) == "string" then
		return raw
	end
	return nil
end
local function folder_tail(path: string?): string
	if not path or path == "" then
		return ""
	end
	return string.match(path, "([^/]+)/*$") or path
end

local function best_live_entry(entries: { any }?): any?
	if not entries or #entries == 0 then
		return nil
	end
	for _, e in entries do
		if e.state == "waiting_input" then
			return e
		end
	end
	for _, e in entries do
		if e.state == "working" then
			return e
		end
	end
	return entries[1]
end

local function state_badge(state: string): (string, string)
	if state == "working" then
		return "运行中", "live"
	elseif state == "waiting_input" then
		return "等你确认", "warn"
	elseif state == "idle" then
		return "在线", "ok"
	end
	return "已退出", ""
end

local function reload_bots(s: any)
	s.bots = bots.list()
	s.live = read_live_by_bot()
	s.focused_cwd = read_focused_cwd()
	s.last_failure = read_last_failure()
	local blobs: { [string]: string } = {}
	for _, m in s.bots do
		local b = avatars.load_blob(s.cx, m)
		if b then
			blobs[m.name] = b
		end
	end
	s.blobs = blobs
	if s.sel then
		local found = false
		for _, m in s.bots do
			if m.name == s.sel then
				found = true
				break
			end
		end
		if not found then
			s.sel = nil
		end
	end
	if not s.sel and #s.bots > 0 then
		s.sel = s.bots[1].name
	end
end
local function selected_bot(s: any): bots.BotMeta?
	if not s.sel then
		return nil
	end
	for _, m in s.bots do
		if m.name == s.sel then
			return m
		end
	end
	return nil
end

local function filtered_bots(s: any): { bots.BotMeta }
	local q = string.lower(string.gsub(s.query.text, "^%s*(.-)%s*$", "%1"))
	if q == "" then
		return s.bots
	end
	local out: { bots.BotMeta } = {}
	for _, m in s.bots do
		if string.find(string.lower(m.name), q, 1, true) or string.find(string.lower(m.about), q, 1, true) then
			table.insert(out, m)
		end
	end
	return out
end

local function dispatch_window(s: any, payload: { [string]: any }, window_key: string?)
	s.launch_seq += 1
	local nonce = tostring(os.time()) .. "-" .. tostring(s.cx.pane) .. "-" .. tostring(s.launch_seq)
	local ok, encoded = pcall(tern.json.encode, payload)
	if not ok or type(encoded) ~= "string" then
		s.cx:toast("error", "Bots", "Failed to encode action")
		return
	end
	pcall(tern.kv.set, "launch:" .. nonce, encoded)
	s.cx:open("tern-bots://action?n=" .. nonce, if window_key then { window = window_key } else nil)
end

local function set_focus(s: any, field_id: string?)
	s.focus = field_id
	if field_id then
		s.focus_req = field_id
	else
		s.cx:frame({ { "focus", (tern.json :: any).null } })
	end
end

local function open_new_dialog(s: any)
	local tpl = templates.find("blank")
	s.dialog = {
		kind = "new",
		tpl = tpl.id,
		name = tf.new(""),
		soul = tf.new(tpl.soul),
		icon = nil,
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
	s.dialog = {
		kind = "soul",
		bot = bot_name,
		soul = tf.new(bots.read_soul(bot_name)),
		err = nil,
	}
	set_focus(s, EDIT_SOUL_FIELD)
end

local function open_memory_dialog(s: any, bot_name: string, topic: string?)
	local topics = bots.list_memory_topics(bot_name)
	local text = if topic then bots.read_memory_topic(bot_name, topic) else bots.read_memory(bot_name)
	s.dialog = {
		kind = "memory",
		bot = bot_name,
		topic = topic, -- nil = MEMORY.md
		topics = topics,
		mem = tf.new(text),
		new_topic = tf.new(""),
		err = nil,
	}
	set_focus(s, EDIT_MEM_FIELD)
end

local function open_skills_dialog(s: any, bot_name: string, skill_name: string?)
	local skills = bots.list_skills(bot_name)
	local active = skill_name
	if not active and #skills > 0 then
		active = skills[1]
	end
	local text = if active then bots.read_skill(bot_name, active) else ""
	s.dialog = {
		kind = "skills",
		bot = bot_name,
		skills = skills,
		active = active,
		new_name = tf.new(""),
		body = tf.new(text),
		err = nil,
	}
	set_focus(s, if active then SKILL_BODY_FIELD else SKILL_NAME_FIELD)
end

local function open_settings_dialog(s: any, bot_name: string)
	local meta = bots.get_meta(bot_name)
	s.dialog = {
		kind = "settings",
		bot = bot_name,
		model = tf.new(meta.model or ""),
		thinking = meta.thinking or "",
		add_dirs = meta.add_dirs,
		new_dir = tf.new(""),
		watch_failures = meta.watch_failures,
		auto_tidy = meta.auto_tidy,
		err = nil,
	}
	set_focus(s, MODEL_FIELD)
end

local function open_delete_dialog(s: any, bot_name: string)
	s.dialog = {
		kind = "delete",
		bot = bot_name,
		err = nil,
	}
	set_focus(s, nil)
end
local function close_dialog(s: any)
	s.dialog = nil
	set_focus(s, nil)
end

local function submit_new_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "new" then
		return
	end
	local name = string.gsub(d.name.text, "^%s*(.-)%s*$", "%1")
	local tpl = templates.find(d.tpl)
	local ok, err = bots.create(name, d.soul.text, d.icon, tpl.skills)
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
	if not d or d.kind ~= "soul" then
		return
	end
	bots.write_soul(d.bot, d.soul.text)
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存人设", d.bot .. "/SOUL.md")
end

local function submit_memory_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "memory" then
		return
	end
	if d.topic then
		bots.write_memory_topic(d.bot, d.topic, d.mem.text)
	else
		bots.write_memory(d.bot, d.mem.text)
	end
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存记忆", if d.topic then d.bot .. "/memory/" .. d.topic else d.bot .. "/MEMORY.md")
end

local function submit_skill_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "skills" then
		return
	end
	local target = d.active
	if not target or target == "" then
		local raw = string.gsub(d.new_name.text, "^%s*(.-)%s*$", "%1")
		if raw == "" then
			d.err = "请输入技能名（例如：code-audit）"
			return
		end
		target = raw
	end
	if not bots.write_skill(d.bot, target, d.body.text) then
		d.err = "技能名无效"
		return
	end
	local saved_name = string.gsub(target, "%.md$", "")
	reload_bots(s)
	open_skills_dialog(s, d.bot, saved_name)
	s.cx:toast("info", "已保存技能", d.bot .. "/skills/" .. saved_name .. "/SKILL.md")
end

local function submit_settings_dialog(s: any)
	local d = s.dialog
	if not d or d.kind ~= "settings" then
		return
	end
	local model = string.gsub(d.model.text, "^%s*(.-)%s*$", "%1")
	bots.write_json(d.bot, {
		model = if model ~= "" then model else tern.json.null,
		thinking = if d.thinking and d.thinking ~= "" then d.thinking else tern.json.null,
		addDirs = tern.json.array(d.add_dirs),
		watchFailures = d.watch_failures == true,
		autoTidy = d.auto_tidy == true,
	})
	dispatch_window(s, { op = "sync_schedule" }, nil)
	reload_bots(s)
	close_dialog(s)
	s.cx:toast("info", "已保存配置", d.bot)
end

local function send_quick_ask(s: any, bot_name: string, window_key: string?)
	local text = string.gsub(s.ask.text, "^%s*(.-)%s*$", "%1")
	if text == "" then
		return
	end

	-- Broadcast mode: either multi-select checkboxes or @bot1 @bot2 prefix
	local targets: { string } = {}
	if next(s.multi) ~= nil then
		for _, m in s.bots do
			if s.multi[m.name] then
				table.insert(targets, m.name)
			end
		end
	end
	local rest = text
	while true do
		local mention, after = string.match(rest, "^@(%S+)%s*(.*)$")
		if mention and bots.is_bot(mention) then
			local exists = false
			for _, t in targets do
				if t == mention then exists = true break end
			end
			if not exists then
				table.insert(targets, mention)
			end
			rest = after
		else
			break
		end
	end
	if #targets > 1 or (#targets == 1 and targets[1] ~= bot_name) then
		local prompt = if rest ~= "" then rest else text
		dispatch_window(s, { op = "broadcast", bots = targets, prompt = prompt, cwd = s.focused_cwd }, window_key)
		tf.set(s.ask, "")
		set_focus(s, nil)
		return
	end

	local live = best_live_entry(s.live[bot_name])
	if live and live.state ~= "exited" then
		dispatch_window(s, { op = "ask_live", pane = live.pane, bot = bot_name, text = text }, window_key)
	else
		local cwd = s.focused_cwd
		dispatch_window(s, { op = "chat", bot = bot_name, prompt = text, cwd = cwd }, window_key)
	end
	tf.set(s.ask, "")
	set_focus(s, nil)
end

local function move_selection(s: any, delta: number)
	local list = filtered_bots(s)
	if #list == 0 then
		return
	end
	local idx = 1
	for i, m in list do
		if m.name == s.sel then
			idx = i
			break
		end
	end
	local next_idx = math.max(1, math.min(#list, idx + delta))
	s.sel = list[next_idx].name
end

local function build_layer(s: any): any?
	local d = s.dialog
	if not d then
		return nil
	end

	if d.kind == "new" then
		local chips: { any } = {}
		table.insert(chips, ui.el("button", {
			key = "none",
			class = "tb-icon-chip" .. (if d.icon == nil then " on" else ""),
			actions = { click = "new-icon=" },
		}, { ui.el("span", { text = "首字" }) }))
		for _, ic in avatars.ICON_CHOICES do
			table.insert(chips, ui.el("button", {
				key = ic,
				class = "tb-icon-chip" .. (if d.icon == ic then " on" else ""),
				title = ic,
				actions = { click = "new-icon=" .. ic },
			}, { ui.node("icon", { name = ic }) }))
		end

		local tpl_chips: { any } = {}
		for _, t in templates.LIST do
			table.insert(tpl_chips, ui.el("button", {
				key = "tpl:" .. t.id,
				class = "tb-tpl-chip" .. (if d.tpl == t.id then " on" else ""),
				title = t.desc,
				actions = { click = "new-tpl=" .. t.id },
			}, {
				ui.node("icon", { name = t.icon }),
				ui.el("span", { text = t.name }),
			}))
		end

		local preview_name = string.gsub(d.name.text, "^%s*(.-)%s*$", "%1")
		if preview_name == "" then
			preview_name = "Bot"
		end

		local body: { any } = {}
		if d.err then
			table.insert(body, ui.el("div", { class = "tb-err", text = d.err }))
		end
		table.insert(body, ui.el("div", { key = "tplf", class = "tb-field" }, {
			ui.el("span", { class = "tb-label", text = "角色模板（含预设人设与专属技能）" }),
			ui.el("div", { class = "tb-tpl-grid" }, tpl_chips),
		}))
		table.insert(body, ui.el("div", { key = "row", class = "tb-av-preview" }, {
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
		}))
		table.insert(body, ui.el("div", { key = "sf", class = "tb-field" }, {
			ui.el("span", { class = "tb-label", text = "人设（SOUL.md）" }),
			ui.node("editor", {
				key = "soul",
				text = d.soul.text,
				cursor = tf.utf16(d.soul),
				maxLines = 6,
				placeholder = "写下语气、职责、禁忌…",
			}),
		}))
		table.insert(body, ui.el("div", { key = "icf", class = "tb-field" }, {
			ui.el("span", { class = "tb-label", text = "默认头像图标（创建后可上传图片）" }),
			ui.el("div", { class = "tb-icon-grid" }, chips),
		}))
		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("创建", "dlg-create", { variant = "primary", icon = "check" }),
		})
		table.insert(body, foot)

		local close_btn = btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" })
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
			table.insert(chips, ui.el("button", {
				key = ic,
				class = "tb-icon-chip" .. (if meta.icon == ic and not meta.avatar_file then " on" else ""),
				title = ic,
				actions = { click = "av-icon=" .. ic },
			}, { ui.node("icon", { name = ic }) }))
		end

		local body: { any } = {}
		if d.err then
			table.insert(body, ui.el("div", { class = "tb-err", text = d.err }))
		end
		table.insert(body, ui.el("div", { class = "tb-av-preview" }, {
			avatar_node(s, meta, "lg"),
			ui.el("div", { class = "tb-row-info" }, {
				ui.el("span", { class = "tb-row-name", text = meta.name }),
				ui.el("span", {
					class = "tb-note",
					text = if meta.avatar_file then "当前：自定义图片 (" .. meta.avatar_file .. ")"
						elseif meta.icon then "当前：图标 " .. meta.icon
						else "当前：首字生成色块",
				}),
			}),
		}))
		table.insert(body, ui.el("div", { class = "tb-dock-actions" }, {
			btn(if d.picking then "选择中…" else "选择本地图片…", "av-pick", {
				variant = "primary",
				icon = "image",
				disabled = d.picking,
			}),
			btn("恢复首字色块", "av-reset", { icon = "revert" }),
		}))
		table.insert(body, ui.el("div", { class = "tb-field" }, {
			ui.el("span", { class = "tb-label", text = "或选一个内置图标" }),
			ui.el("div", { class = "tb-icon-grid" }, chips),
		}))

		local foot = ui.el("div", { key = "foot", class = "tb-foot" }, {
			ui.el("div", { class = "tb-grow" }),
			btn("完成", "dlg-close", { variant = "primary" }),
		})
		table.insert(body, foot)

		local close_btn = btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" })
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
			table.insert(tabs, ui.el("button", {
				key = "mem-topic:" .. t,
				class = "tb-tpl-chip" .. (if d.topic == t then " on" else ""),
				actions = { click = "mem-tab=" .. t },
			}, { ui.el("span", { text = "memory/" .. t }) }))
		end
		local active_path = bots.dir(d.bot) .. "/" .. (if d.topic then "memory/" .. d.topic else "MEMORY.md")
		local body: { any } = {}
		if d.err then
			table.insert(body, ui.el("div", { class = "tb-err", text = d.err }))
		end
		table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, tabs))
		table.insert(body, ui.el("div", { key = "newtop", class = "tb-ask-row" }, {
			ui.node("input", {
				key = "newtopic",
				text = d.new_topic.text,
				cursor = tf.utf16(d.new_topic),
				placeholder = "新建主题文件名（如：architecture）…",
			}),
			btn("新建主题", "mem-new-topic", { size = "sm", icon = "plus" }),
			if d.topic then btn("删除此主题", "mem-del-topic=" .. d.topic, { variant = "danger", size = "sm", icon = "trash" }) else nil,
		}))
		table.insert(body, ui.el("div", { key = "mf", class = "tb-field" }, {
			ui.el("span", {
				class = "tb-note",
				text = if meta.last_tidy then "上次自动整理：" .. meta.last_tidy else "点击「整理记忆」可由 Bot 从活跃对话提炼并归档。",
			}),
			ui.node("editor", {
				key = "editmem",
				text = d.mem.text,
				cursor = tf.utf16(d.mem),
				maxLines = 11,
				placeholder = "暂无记忆条目…",
			}),
		}))
		table.insert(body, ui.el("div", { key = "foot", class = "tb-foot" }, {
			btn("外部打开", "open-path=" .. active_path, { icon = "open" }),
			btn("整理记忆", "tidy=" .. d.bot, { icon = "wand" }),
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("保存", "dlg-save-mem", { variant = "primary", icon = "check" }),
		}))
		table.insert(body, btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }))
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
		local tabs: { any } = {}
		for _, sk in d.skills do
			table.insert(tabs, ui.el("button", {
				key = "sk:" .. sk,
				class = "tb-tpl-chip" .. (if d.active == sk then " on" else ""),
				actions = { click = "skill-tab=" .. sk },
			}, { ui.el("span", { text = sk }) }))
		end
		table.insert(tabs, ui.el("button", {
			key = "sk-new",
			class = "tb-tpl-chip" .. (if d.active == nil then " on" else ""),
			actions = { click = "skill-tab=" },
		}, {
			ui.node("icon", { name = "plus" }),
			ui.el("span", { text = "新技能" }),
		}))

		local body: { any } = {}
		if d.err then
			table.insert(body, ui.el("div", { class = "tb-err", text = d.err }))
		end
		table.insert(body, ui.el("div", { class = "tb-mem-tabs" }, tabs))
		if not d.active then
			table.insert(body, ui.el("div", { key = "snf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "新技能名称（写入 skills/<name>/SKILL.md）" }),
				ui.node("input", {
					key = "skillname",
					text = d.new_name.text,
					cursor = tf.utf16(d.new_name),
					placeholder = "例如：release-notes",
				}),
			}))
		end
		table.insert(body, ui.el("div", { key = "sbf", class = "tb-field" }, {
			ui.el("span", {
				class = "tb-label",
				text = if d.active then "~/bots/" .. d.bot .. "/skills/" .. d.active .. "/SKILL.md" else "SKILL.md 内容",
			}),
			ui.node("editor", {
				key = "skillbody",
				text = d.body.text,
				cursor = tf.utf16(d.body),
				maxLines = 11,
				placeholder = "---\nname: my-skill\ndescription: When to use this skill\n---\n\n# Steps\n",
			}),
		}))
		table.insert(body, ui.el("div", { key = "foot", class = "tb-foot" }, {
			if d.active then btn("删除技能", "skill-del=" .. d.active, { variant = "danger", icon = "trash" }) else nil,
			ui.el("div", { class = "tb-grow" }),
			btn("取消", "dlg-close"),
			btn("保存", "dlg-save-skill", { variant = "primary", icon = "check" }),
		}))
		table.insert(body, btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }))
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "专属技能 · " .. d.bot,
				icon = "wand",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "settings" then
		local model_chips: { any } = {}
		for _, mc in MODEL_CHOICES do
			table.insert(model_chips, ui.el("button", {
				key = "mc:" .. (if mc == "" then "default" else mc),
				class = "tb-tpl-chip" .. (if d.model.text == mc then " on" else ""),
				actions = { click = "set-model=" .. mc },
			}, { ui.el("span", { text = if mc == "" then "默认" else mc }) }))
		end
		local think_chips: { any } = {}
		for _, th in bots.THINKING_CHOICES do
			table.insert(think_chips, ui.el("button", {
				key = "th:" .. (if th == "" then "default" else th),
				class = "tb-tpl-chip" .. (if d.thinking == th then " on" else ""),
				actions = { click = "set-thinking=" .. th },
			}, { ui.el("span", { text = if th == "" then "默认" else th }) }))
		end
		local dir_chips: { any } = {}
		for idx, ad in d.add_dirs do
			table.insert(dir_chips, ui.el("button", {
				key = "ad:" .. tostring(idx),
				class = "tb-ws-chip",
				title = ad .. "（点击移除）",
				actions = { click = "set-rm-dir=" .. tostring(idx) },
			}, {
				ui.node("icon", { name = "folder" }),
				ui.el("span", { text = folder_tail(ad) .. " ×" }),
			}))
		end

		local body: { any } = {
			ui.el("div", { key = "mf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "专属模型（--model，留空沿用全局默认）" }),
				ui.node("input", {
					key = "model",
					text = d.model.text,
					cursor = tf.utf16(d.model),
					placeholder = "如：opus / sonnet / gpt-5.2",
				}),
				ui.el("div", { class = "tb-mem-tabs" }, model_chips),
			}),
			ui.el("div", { key = "tf", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "推理强度（--thinking）" }),
				ui.el("div", { class = "tb-mem-tabs" }, think_chips),
			}),
			ui.el("div", { key = "df", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "额外工作区上下文（--add-dir）" }),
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
			ui.el("div", { key = "af", class = "tb-field" }, {
				ui.el("span", { class = "tb-label", text = "Tern 联动" }),
				ui.el("div", { class = "tb-mem-tabs" }, {
					ui.el("button", {
						key = "tog-watch",
						class = "tb-tpl-chip" .. (if d.watch_failures then " on" else ""),
						actions = { click = "set-tog-watch" },
					}, {
						ui.node("icon", { name = "warn" }),
						ui.el("span", { text = if d.watch_failures then "已开启：命令失败诊断提示" else "开启：命令失败诊断提示" }),
					}),
					ui.el("button", {
						key = "tog-tidy",
						class = "tb-tpl-chip" .. (if d.auto_tidy then " on" else ""),
						actions = { click = "set-tog-tidy" },
					}, {
						ui.node("icon", { name = "wand" }),
						ui.el("span", { text = if d.auto_tidy then "已开启：每日 23:30 整理记忆" else "开启：每日 23:30 整理记忆" }),
					}),
				}),
			}),
			ui.el("div", { key = "foot", class = "tb-foot" }, {
				ui.el("div", { class = "tb-grow" }),
				btn("取消", "dlg-close"),
				btn("保存", "dlg-save-settings", { variant = "primary", icon = "check" }),
			}),
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
		}
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "模型与联动 · " .. d.bot,
				icon = "sliders",
				size = "md",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	elseif d.kind == "delete" then
		local body: { any } = {
			ui.el("div", {
				class = "tb-note",
				text = "将删除 ~/bots/" .. d.bot .. "/ 及其 SOUL.md、MEMORY.md 和头像文件，不可恢复。",
			}),
			ui.el("div", { key = "foot", class = "tb-foot" }, {
				ui.el("div", { class = "tb-grow" }),
				btn("取消", "dlg-close"),
				btn("删除", "dlg-delete-confirm", { variant = "danger", icon = "trash" }),
			}),
			btn("", "dlg-close", { key = "end", variant = "ghost", size = "sm", icon = "x", title = "关闭" }),
		}
		return ui.col({
			ui.node("overlay", {
				key = "dlg",
				head = "删除 " .. d.bot .. "？",
				icon = "warn",
				size = "sm",
				modal = true,
				["end"] = "layer.dlg.end",
				foot = "layer.dlg.foot",
			}, body),
		})
	end
	return nil
end

local panel: BlockDef<any> = {
	features = { "edit" },

	init = function(cx, _args, saved)
		pcall(tern.fs.write, tern.plugin.data .. "/panel-cols", tostring(cx.cols))
		local s: any = {
			cx = cx,
			cols = cx.cols,
			bots = {},
			live = {},
			focused_cwd = nil,
			last_failure = nil,
			blobs = {},
			sel = if type(saved) == "table" and type(saved.sel) == "string" then saved.sel else nil,
			multi_mode = false,
			multi = {},
			query = tf.new(""),
			ask = tf.new(""),
			focus = nil,
			dialog = nil,
			launch_seq = 0,
			alive = true,
			tick_n = 0,
		}
		reload_bots(s)
		local function tick()
			tern.timer(2500, function()
				if not s.alive or not pane_alive(s.cx.pane) then
					s.alive = false
					return
				end
				s.tick_n += 1
				if not s.dialog then
					if s.tick_n % 6 == 0 then
						reload_bots(s)
					else
						s.live = read_live_by_bot()
						s.focused_cwd = read_focused_cwd()
						s.last_failure = read_last_failure()
					end
					s.cx:render()
				end
				tick()
			end)
		end
		tick()
		return s
	end,

	save = function(s)
		return { sel = s.sel }
	end,

	resize = function(s, cols, _rows, _cx)
		s.cols = cols
		pcall(tern.fs.write, tern.plugin.data .. "/panel-cols", tostring(cols))
	end,

	title = function(s)
		return "Bots (" .. tostring(#s.bots) .. ")"
	end,

	view = function(s, _cx)
		local narrow = (s.cols or 40) < 36
		local list = filtered_bots(s)

		local multi_count = 0
		for _, on in s.multi do
			if on then multi_count += 1 end
		end

		local header = ui.el("div", { key = "nav", class = "tb-nav" }, {
			ui.node("icon", { name = "sparkle" }),
			ui.el("span", { class = "tb-title", text = "Bots" }),
			ui.el("span", { class = "tb-count", text = tostring(#s.bots) }),
			btn(if narrow then "" else (if multi_count > 0 then "群发(" .. tostring(multi_count) .. ")" else "群发"), "multi-mode", {
				variant = if s.multi_mode or multi_count > 0 then "primary" else "ghost",
				size = "sm",
				icon = "users",
				title = "多选群发模式",
			}),
			btn("", "refresh", { variant = "ghost", size = "sm", icon = "redo", title = "刷新" }),
			btn(if narrow then "" else "新建", "new", { variant = "primary", size = "sm", icon = "plus", title = "新建 Bot" }),
		})

		local search_box = ui.node("input", {
			key = "search",
			icon = "search",
			text = s.query.text,
			cursor = tf.utf16(s.query),
			placeholder = "过滤 bot…",
			clearable = true,
		})

		local fail_banner: any? = nil
		if s.last_failure then
			local target_bot = s.sel
			for _, m in s.bots do
				if m.watch_failures then
					target_bot = m.name
					break
				end
			end
			if target_bot then
				fail_banner = ui.el("div", { key = "failbar", class = "tb-fail-bar" }, {
					ui.node("icon", { name = "warn" }),
					ui.el("span", {
						class = "tb-fail-text",
						text = "exit " .. tostring(s.last_failure.status or 1) .. " · " .. string.sub(s.last_failure.line or "", 1, 24),
					}),
					btn("让 " .. target_bot .. " 诊断", "diagnose=" .. target_bot, { size = "sm", variant = "danger" }),
					btn("", "dismiss-fail", { size = "sm", variant = "ghost", icon = "x", title = "忽略" }),
				})
			end
		end

		local rows: { any } = {}
		if #list == 0 then
			table.insert(rows, ui.el("div", { key = "empty", class = "tb-empty" }, {
				ui.node("icon", { name = "sparkle" }),
				ui.el("span", {
					text = if #s.bots == 0 then "还没有 bot" else "没有匹配的 bot",
				}),
				ui.el("span", {
					class = "tb-note",
					text = if #s.bots == 0 then "点右上角「新建」，创建翠花、嘎子等独立人设。" else "清空搜索关键词试试。",
				}),
				if #s.bots == 0 then btn("新建 Bot", "new", { variant = "primary", size = "sm", icon = "plus" }) else nil,
			}))
		else
			for _, m in list do
				local is_sel = m.name == s.sel
				local is_checked = s.multi[m.name] == true
				local entries = s.live[m.name]
				local live_entry = best_live_entry(entries)
				local sub = if live_entry and live_entry.last_message
					then live_entry.last_message
					elseif m.about ~= "" then m.about
					else "（未写人设）"
				local top_kids: { any } = {
					ui.el("span", { class = "tb-row-name", text = m.name }),
				}
				if live_entry then
					local st_lbl, st_cls = state_badge(live_entry.state)
					if #entries > 1 then
						st_lbl = st_lbl .. "×" .. tostring(#entries)
					end
					table.insert(top_kids, ui.el("span", { class = "tb-dot " .. live_entry.state }))
					table.insert(top_kids, ui.el("span", { class = "tb-badge " .. st_cls, text = st_lbl }))
				elseif m.memory_count > 0 then
					table.insert(top_kids, ui.el("span", { class = "tb-badge", text = tostring(m.memory_count) .. " 记" }))
				end
				if #m.skills > 0 then
					table.insert(top_kids, ui.el("span", { class = "tb-badge", text = tostring(#m.skills) .. " 技" }))
				end
				if m.model then
					table.insert(top_kids, ui.el("span", { class = "tb-badge", text = m.model }))
				end
				local menu: { any } = {}
				if live_entry then
					table.insert(menu, { id = "focus-pane=" .. tostring(live_entry.pane), label = "切到活跃会话", icon = "eye" })
				end
				table.insert(menu, { id = "chat-here=" .. m.name, label = "在当前目录对话", icon = "folder" })
				table.insert(menu, { id = "chat-split=" .. m.name, label = "右侧分屏对话", icon = "split" })
				table.insert(menu, { id = "chat=" .. m.name, label = "在 Bot 目录对话", icon = "terminal" })
				table.insert(menu, { id = "avatar=" .. m.name, label = "设置头像…", icon = "user" })
				table.insert(menu, { id = "soul=" .. m.name, label = "编辑人设…", icon = "pen" })
				table.insert(menu, { id = "mem=" .. m.name, label = "记忆库 & 整理…", icon = "doc" })
				table.insert(menu, { id = "skills=" .. m.name, label = "专属技能…", icon = "wand" })
				table.insert(menu, { id = "settings=" .. m.name, label = "模型与联动…", icon = "sliders" })
				table.insert(menu, { id = "delete=" .. m.name, label = "删除…", icon = "trash", danger = true })
				local row_kids: { any } = {}
				if s.multi_mode then
					table.insert(row_kids, ui.el("span", {
						class = "tb-check" .. (if is_checked then " on" else ""),
						text = if is_checked then "✓" else "",
					}))
				end
				table.insert(row_kids, avatar_node(s, m, "md"))
				table.insert(row_kids, ui.el("div", { class = "tb-row-info" }, {
					ui.el("div", { class = "tb-row-top" }, top_kids),
					ui.el("span", { class = "tb-row-sub", text = sub }),
				}))
				table.insert(rows, ui.el("div", {
					key = "bot:" .. m.name,
					class = "tb-row" .. (if is_sel then " sel" else ""),
					title = m.about,
					actions = {
						click = if s.multi_mode then "multi-tog=" .. m.name else "select=" .. m.name,
						dblclick = if live_entry then "focus-pane=" .. tostring(live_entry.pane) else "chat=" .. m.name,
						menu = menu,
					},
				}, row_kids))
			end
		end

		local main_kids: { any } = {
			header,
			search_box,
			fail_banner,
			ui.node("scroll", { key = "scroll", class = "tb-scroll", gap = "xs", grow = 1 }, rows),
		}

		local dock: any? = nil
		local cur = selected_bot(s)
		if cur then
			local entries = s.live[cur.name] or {}
			local live_entry = best_live_entry(entries)
			local cur_tail = folder_tail(s.focused_cwd)
			local model_tag = if cur.model then cur.model .. (if cur.thinking then "/" .. cur.thinking else "") else nil
			local dock_sub = if live_entry and live_entry.last_message
				then live_entry.last_message
				elseif live_entry then (state_badge(live_entry.state) .. " · " .. folder_tail(live_entry.cwd))
				elseif model_tag then model_tag .. (if cur.about ~= "" then " · " .. cur.about else "")
				elseif cur.about ~= "" then cur.about
				else "~/bots/" .. cur.name

			local act_btns: { any } = {}
			if s.focused_cwd and s.focused_cwd ~= bots.dir(cur.name) then
				table.insert(act_btns, btn("在 " .. cur_tail, "chat-here=" .. cur.name, {
					variant = if live_entry then nil else "primary",
					size = "sm",
					icon = "folder",
					title = "在 " .. s.focused_cwd .. " 新标签页对话",
				}))
				table.insert(act_btns, btn("分屏", "chat-here-split=" .. cur.name, {
					size = "sm",
					icon = "split",
					title = "在右侧分屏中启动对话",
				}))
				table.insert(act_btns, btn("Home", "chat=" .. cur.name, { size = "sm", icon = "terminal", title = "在 ~/bots/" .. cur.name .. " 启动" }))
			else
				table.insert(act_btns, btn("对话", "chat=" .. cur.name, {
					variant = if live_entry then nil else "primary",
					size = "sm",
					icon = "play",
				}))
				table.insert(act_btns, btn("分屏", "chat-split=" .. cur.name, {
					size = "sm",
					icon = "split",
					title = "在右侧分屏中启动对话",
				}))
			end
			table.insert(act_btns, btn("头像", "avatar=" .. cur.name, { size = "sm", icon = "user" }))
			table.insert(act_btns, btn("人设", "soul=" .. cur.name, { size = "sm", icon = "pen" }))
			table.insert(act_btns, btn("记忆", "mem=" .. cur.name, { size = "sm", icon = "doc" }))
			table.insert(act_btns, btn("技能", "skills=" .. cur.name, { size = "sm", icon = "wand" }))
			table.insert(act_btns, btn("", "settings=" .. cur.name, { size = "sm", icon = "sliders", title = "模型与联动设置" }))
			table.insert(act_btns, btn("", "delete=" .. cur.name, { variant = "danger", size = "sm", icon = "trash", title = "删除 Bot" }))

			local ask_placeholder = if multi_count > 0
				then "群发给已选的 " .. tostring(multi_count) .. " 个 Bot…"
				elseif live_entry then "给在线 " .. cur.name .. " 发消息（也可用 @名 群发）…"
				elseif cur_tail ~= "" then "在 " .. cur_tail .. " 问 " .. cur.name .. "（@名 可群发）…"
				else "给 " .. cur.name .. " 发一句话…"

			local dock_kids: { any } = {
				ui.el("div", { class = "tb-dock-head" }, {
					avatar_node(s, cur, "lg"),
					ui.el("div", { class = "tb-row-info" }, {
						ui.el("div", { class = "tb-row-top" }, {
							ui.el("span", { class = "tb-row-name", text = cur.name }),
							if model_tag then ui.el("span", { class = "tb-badge", text = model_tag }) else nil,
						}),
						ui.el("span", { class = "tb-row-sub", text = dock_sub }),
					}),
				}),
			}

			if #entries > 0 then
				local live_rows: { any } = {}
				for idx, le in entries do
					if idx <= 3 then
						local st_lbl, st_cls = state_badge(le.state)
						table.insert(live_rows, ui.el("div", { key = "live:" .. tostring(le.pane), class = "tb-live-row" }, {
							ui.el("span", { class = "tb-dot " .. le.state }),
							ui.el("span", { class = "tb-live-label", text = folder_tail(le.cwd) .. " · " .. st_lbl }),
							btn("切过去", "focus-pane=" .. tostring(le.pane), { size = "sm", variant = if idx == 1 then "primary" else nil }),
							if le.state == "working" then btn("", "interrupt-pane=" .. tostring(le.pane), { size = "sm", icon = "stop", title = "中断 (Ctrl-C)" }) else nil,
							btn("", "stop-pane=" .. tostring(le.pane), { size = "sm", variant = "ghost", icon = "x", title = "关闭会话" }),
						}))
					end
				end
				table.insert(dock_kids, ui.el("div", { class = "tb-live-list" }, live_rows))
			end

			table.insert(dock_kids, ui.el("div", { key = "askrow", class = "tb-ask-row" }, {
				ui.node("input", {
					key = "ask",
					text = s.ask.text,
					cursor = tf.utf16(s.ask),
					placeholder = ask_placeholder,
				}),
				btn("", "ask-send=" .. cur.name, { variant = "primary", size = "sm", icon = "play", title = "发送 (Enter)" }),
			}))
			table.insert(dock_kids, ui.el("div", { class = "tb-dock-actions" }, act_btns))

			if #cur.workspaces > 0 or (s.focused_cwd and s.focused_cwd ~= bots.dir(cur.name)) then
				local ws_chips: { any } = {}
				local has_cur = false
				for idx, ws in cur.workspaces do
					if ws == s.focused_cwd then
						has_cur = true
					end
					if idx <= 4 then
						table.insert(ws_chips, ui.el("button", {
							key = "ws:" .. tostring(idx),
							class = "tb-ws-chip",
							title = "在 " .. ws .. " 启动 " .. cur.name,
							actions = {
								click = "chat-ws=" .. tostring(idx),
								menu = { { id = "rm-ws=" .. tostring(idx), label = "移除工作区", icon = "trash" } },
							},
						}, {
							ui.node("icon", { name = "folder" }),
							ui.el("span", { text = folder_tail(ws) }),
						}))
					end
				end
				if s.focused_cwd and s.focused_cwd ~= bots.dir(cur.name) and not has_cur then
					table.insert(ws_chips, ui.el("button", {
						key = "ws-bind",
						class = "tb-ws-chip",
						title = "将当前目录 " .. s.focused_cwd .. " 绑定为常用工作区",
						actions = { click = "bind-here=" .. cur.name },
					}, {
						ui.node("icon", { name = "plus" }),
						ui.el("span", { text = "绑定 " .. cur_tail }),
					}))
				end
				if #ws_chips > 0 then
					table.insert(dock_kids, ui.el("div", { class = "tb-ws-row" }, ws_chips))
				end
			end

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
				target = "layer.dlg.mf.model"
			elseif req == ADD_DIR_FIELD then
				target = "layer.dlg.df.adrow.adddir"
			elseif req == SKILL_NAME_FIELD then
				target = "layer.dlg.snf.skillname"
			elseif req == SKILL_BODY_FIELD then
				target = "layer.dlg.sbf.skillbody"
			elseif req == ASK_FIELD then
				target = "dock.dock.askrow.ask"
			end
			tern.timer(0, function()
				if s.alive then
					pcall(function()
						s.cx:frame({ { "focus", target } })
					end)
				end
			end)
		end
		return {
			main = ui.col(main_kids),
			dock = dock,
			layer = build_layer(s),
		}
	end,

	key = function(s, k, _cx)
		local d = s.dialog
		if d then
			if k.name == "escape" then
				close_dialog(s)
				return true
			end
			if d.kind == "new" then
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
					if k.name == "enter" then
						return tf.insert(d.soul, "\n")
					end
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
					if k.name == "enter" then
						return tf.insert(d.soul, "\n")
					end
					return tf.key(d.soul, k, true)
				end
				return true
			elseif d.kind == "memory" then
				if s.focus == NEW_TOPIC_FIELD then
					if k.name == "enter" then
						local topic = string.gsub(d.new_topic.text, "^%s*(.-)%s*$", "%1")
						if topic ~= "" then
							if string.sub(topic, -3) ~= ".md" then
								topic ..= ".md"
							end
							if bots.valid_name(topic) then
								bots.write_memory_topic(d.bot, topic, "# " .. string.gsub(topic, "%.md$", "") .. "\n\n")
								open_memory_dialog(s, d.bot, topic)
							else
								d.err = "主题文件名无效"
							end
						end
						return true
					end
					return tf.key(d.new_topic, k, false)
				elseif s.focus == EDIT_MEM_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_memory_dialog(s)
						return true
					end
					if k.name == "enter" then
						return tf.insert(d.mem, "\n")
					end
					return tf.key(d.mem, k, true)
				end
				return true
			elseif d.kind == "skills" then
				if s.focus == SKILL_NAME_FIELD then
					if k.name == "enter" or k.name == "tab" then
						set_focus(s, SKILL_BODY_FIELD)
						return true
					end
					return tf.key(d.new_name, k, false)
				elseif s.focus == SKILL_BODY_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_skill_dialog(s)
						return true
					end
					if k.name == "enter" then
						return tf.insert(d.body, "\n")
					end
					return tf.key(d.body, k, true)
				end
				return true
			elseif d.kind == "settings" then
				if s.focus == MODEL_FIELD then
					if k.name == "enter" and (k.meta or k.ctrl) then
						submit_settings_dialog(s)
						return true
					end
					return tf.key(d.model, k, false)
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
				end
				return true
			elseif d.kind == "delete" then
				if k.name == "enter" then
					local target = d.bot
					bots.delete(target)
					reload_bots(s)
					close_dialog(s)
					s.cx:toast("info", "已删除 " .. target)
					return true
				end
				return true
			end
			return true
		end

		if s.focus == ASK_FIELD then
			if k.name == "escape" then
				tf.set(s.ask, "")
				set_focus(s, nil)
				return true
			elseif k.name == "enter" and s.sel then
				send_quick_ask(s, s.sel, nil)
				return true
			end
			return tf.key(s.ask, k, false)
		end

		if s.focus == SEARCH_FIELD then
			if k.name == "escape" then
				tf.set(s.query, "")
				set_focus(s, nil)
				return true
			elseif k.name == "down" or k.name == "up" or k.name == "enter" then
				set_focus(s, nil)
				if k.name == "enter" and s.sel then
					dispatch_window(s, { op = "chat", bot = s.sel }, nil)
				elseif k.name == "down" then
					move_selection(s, 1)
				elseif k.name == "up" then
					move_selection(s, -1)
				end
				return true
			end
			return tf.key(s.query, k, false)
		end

		if k.name == "up" then
			move_selection(s, -1)
			return true
		elseif k.name == "down" then
			move_selection(s, 1)
			return true
		elseif k.name == "enter" and s.sel then
			dispatch_window(s, { op = "chat", bot = s.sel }, nil)
			return true
		elseif k.name == "/" then
			set_focus(s, SEARCH_FIELD)
			return true
		elseif k.name == "n" and (k.meta or k.ctrl) then
			open_new_dialog(s)
			return true
		end
		return false
	end,

	event = function(s, ev, cx)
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
				target_field = s.query
			elseif is_field(ev.id, "ask") then
				target_field = s.ask
			elseif s.dialog and s.dialog.kind == "new" and is_field(ev.id, NEW_NAME_FIELD) then
				target_field = s.dialog.name
			elseif s.dialog and s.dialog.kind == "new" and is_field(ev.id, NEW_SOUL_FIELD) then
				target_field = s.dialog.soul
				multiline = true
			elseif s.dialog and s.dialog.kind == "soul" and is_field(ev.id, EDIT_SOUL_FIELD) then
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
			end
			if target_field and type(ev.text) == "string" then
				local from_u = tonumber(ev.from) or 0
				local to_u = tonumber(ev.to) or from_u
				local cur_u = tonumber(ev.cursor)
				tf.apply_edit(target_field, from_u, to_u, ev.text, cur_u, multiline)
				cx:render()
			end
			return
		end
		if ev.ev ~= "action" then
			return
		end
		local act = ev.act or ""
		local val = if type(ev.value) == "string" then ev.value else nil

		if act == "clear" and ev.id == SEARCH_FIELD then
			tf.set(s.query, "")
		elseif act == "refresh" then
			reload_bots(s)
		elseif act == "multi-mode" then
			s.multi_mode = not s.multi_mode
			if not s.multi_mode then
				s.multi = {}
			end
		elseif act == "multi-tog" and val then
			s.multi[val] = if s.multi[val] then nil else true
			s.sel = val
		elseif act == "diagnose" and val then
			dispatch_window(s, { op = "diagnose", bot = val }, ev.window)
			s.last_failure = nil
		elseif act == "dismiss-fail" then
			pcall(tern.kv.set, "last_failure", nil)
			s.last_failure = nil
		elseif act == "new" then
			open_new_dialog(s)
		elseif act == "select" and val then
			s.sel = val
			set_focus(s, nil)
		elseif act == "chat" and val then
			s.sel = val
			dispatch_window(s, { op = "chat", bot = val }, ev.window)
		elseif act == "chat-split" and val then
			s.sel = val
			dispatch_window(s, { op = "chat", bot = val, how = "split" }, ev.window)
		elseif act == "chat-here" and val then
			s.sel = val
			dispatch_window(s, { op = "chat_here", bot = val }, ev.window)
		elseif act == "chat-here-split" and val then
			s.sel = val
			dispatch_window(s, { op = "chat_here", bot = val, how = "split" }, ev.window)
		elseif act == "chat-ws" and val then
			local cur = selected_bot(s)
			local idx = tonumber(val)
			if cur and idx and cur.workspaces[idx] then
				dispatch_window(s, { op = "chat", bot = cur.name, cwd = cur.workspaces[idx] }, ev.window)
			end
		elseif act == "rm-ws" and val then
			local cur = selected_bot(s)
			local idx = tonumber(val)
			if cur and idx and cur.workspaces[idx] then
				bots.remove_workspace(cur.name, cur.workspaces[idx])
				reload_bots(s)
			end
		elseif act == "bind-here" and val then
			dispatch_window(s, { op = "bind_here", bot = val }, ev.window)
			tern.timer(250, function()
				if s.alive then
					reload_bots(s)
					s.cx:render()
				end
			end)
		elseif act == "focus-pane" and val then
			local p = tonumber(val)
			if p then
				dispatch_window(s, { op = "focus_pane", pane = p }, ev.window)
			end
		elseif act == "interrupt-pane" and val then
			local p = tonumber(val)
			if p then
				dispatch_window(s, { op = "interrupt_pane", pane = p }, ev.window)
			end
		elseif act == "stop-pane" and val then
			local p = tonumber(val)
			if p then
				dispatch_window(s, { op = "stop_pane", pane = p }, ev.window)
				tern.timer(250, function()
					if s.alive then
						s.live = read_live_by_bot()
						s.cx:render()
					end
				end)
			end
		elseif act == "ask-send" and val then
			send_quick_ask(s, val, ev.window)
		elseif act == "avatar" and val then
			s.sel = val
			open_avatar_dialog(s, val)
		elseif act == "soul" and val then
			s.sel = val
			open_soul_dialog(s, val)
		elseif act == "mem" and val then
			s.sel = val
			open_memory_dialog(s, val, nil)
		elseif act == "mem-tab" and s.dialog and s.dialog.kind == "memory" then
			local topic = if val and val ~= "" then val else nil
			open_memory_dialog(s, s.dialog.bot, topic)
		elseif act == "mem-new-topic" and s.dialog and s.dialog.kind == "memory" then
			local topic = string.gsub(s.dialog.new_topic.text, "^%s*(.-)%s*$", "%1")
			if topic == "" then
				s.dialog.err = "请输入主题文件名"
			else
				if string.sub(topic, -3) ~= ".md" then
					topic ..= ".md"
				end
				if bots.valid_name(topic) then
					bots.write_memory_topic(s.dialog.bot, topic, "# " .. string.gsub(topic, "%.md$", "") .. "\n\n")
					open_memory_dialog(s, s.dialog.bot, topic)
				else
					s.dialog.err = "主题文件名无效"
				end
			end
		elseif act == "mem-del-topic" and s.dialog and s.dialog.kind == "memory" and val and val ~= "" then
			bots.delete_memory_topic(s.dialog.bot, val)
			reload_bots(s)
			open_memory_dialog(s, s.dialog.bot, nil)
		elseif act == "skills" and val then
			s.sel = val
			open_skills_dialog(s, val, nil)
		elseif act == "skill-tab" and s.dialog and s.dialog.kind == "skills" then
			local sk = if val and val ~= "" then val else nil
			if sk then
				open_skills_dialog(s, s.dialog.bot, sk)
			else
				s.dialog.active = nil
				s.dialog.new_name = tf.new("")
				s.dialog.body = tf.new("---\nname: new-skill\ndescription: \n---\n\n# Steps\n")
				set_focus(s, SKILL_NAME_FIELD)
			end
		elseif act == "skill-del" and s.dialog and s.dialog.kind == "skills" and val and val ~= "" then
			bots.delete_skill(s.dialog.bot, val)
			reload_bots(s)
			open_skills_dialog(s, s.dialog.bot, nil)
		elseif act == "dlg-save-skill" then
			submit_skill_dialog(s)
		elseif act == "settings" and val then
			s.sel = val
			open_settings_dialog(s, val)
		elseif act == "set-model" and s.dialog and s.dialog.kind == "settings" then
			tf.set(s.dialog.model, val or "")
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
				if d_item == s.focused_cwd then exists = true break end
			end
			if not exists then
				table.insert(s.dialog.add_dirs, s.focused_cwd)
			end
		elseif act == "set-rm-dir" and s.dialog and s.dialog.kind == "settings" and val then
			local idx = tonumber(val)
			if idx and s.dialog.add_dirs[idx] then
				table.remove(s.dialog.add_dirs, idx)
			end
		elseif act == "set-tog-watch" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.watch_failures = not s.dialog.watch_failures
		elseif act == "set-tog-tidy" and s.dialog and s.dialog.kind == "settings" then
			s.dialog.auto_tidy = not s.dialog.auto_tidy
		elseif act == "dlg-save-settings" then
			submit_settings_dialog(s)
		elseif act == "tidy" and val then
			close_dialog(s)
			dispatch_window(s, { op = "tidy", bot = val }, ev.window)
		elseif act == "open-soul" and val then
			dispatch_window(s, { op = "open", path = bots.dir(val) .. "/SOUL.md" }, ev.window)
		elseif act == "open-mem" and val then
			dispatch_window(s, { op = "open", path = bots.dir(val) .. "/MEMORY.md" }, ev.window)
		elseif act == "open-path" and val then
			dispatch_window(s, { op = "open", path = val }, ev.window)
		elseif act == "delete" and val then
			s.sel = val
			open_delete_dialog(s, val)
		elseif act == "dlg-close" then
			close_dialog(s)
		elseif act == "dlg-create" then
			submit_new_dialog(s)
		elseif act == "dlg-save-soul" then
			submit_soul_dialog(s)
		elseif act == "dlg-save-mem" then
			submit_memory_dialog(s)
		elseif act == "dlg-delete-confirm" and s.dialog and s.dialog.kind == "delete" then
			local target = s.dialog.bot
			bots.delete(target)
			reload_bots(s)
			close_dialog(s)
			cx:toast("info", "已删除 " .. target)
		elseif act == "new-tpl" and s.dialog and s.dialog.kind == "new" and val then
			local tpl = templates.find(val)
			s.dialog.tpl = tpl.id
			s.dialog.soul = tf.new(tpl.soul)
			s.dialog.icon = if tpl.id == "blank" then nil else tpl.icon
		elseif act == "new-icon" and s.dialog and s.dialog.kind == "new" then
			s.dialog.icon = if val and val ~= "" then val else nil
		elseif act == "av-icon" and s.dialog and s.dialog.kind == "avatar" and val and val ~= "" then
			bots.set_icon(s.dialog.bot, val)
			reload_bots(s)
		elseif act == "av-reset" and s.dialog and s.dialog.kind == "avatar" then
			bots.clear_avatar(s.dialog.bot)
			reload_bots(s)
		elseif act == "av-pick" and s.dialog and s.dialog.kind == "avatar" then
			local bot_name = s.dialog.bot
			s.dialog.picking = true
			avatars.pick_image_macos(function(path, err)
				if not s.alive or not pane_alive(s.cx.pane) then
					return
				end
				if s.dialog and s.dialog.kind == "avatar" then
					s.dialog.picking = false
				end
				if err then
					if s.dialog and s.dialog.kind == "avatar" then
						s.dialog.err = err
					else
						s.cx:toast("error", "设置头像失败", err)
					end
				elseif path then
					local ok, ierr = avatars.import_image_file(bot_name, path)
					if ok then
						reload_bots(s)
						s.cx:toast("info", "已更新头像", bot_name)
					elseif s.dialog and s.dialog.kind == "avatar" then
						s.dialog.err = ierr
					end
				end
				s.cx:render()
			end)
		end
		cx:render()
	end,
}

return panel
