--!strict
-- Local personal inbox. The bridge, not the UI, owns identity, revisions and delivery.
local ui = tern.ui
local tf = require("../lib/textfield")
local IPC = require("./delegate-ipc")
local D = {}

function D.member(s: any): any
	local match = nil
	for _, member in s.feishu.members do
		if member.remote_name == "大飞分身" then
			if match then return nil end
			match = member
		end
	end
	return match
end

function D.notice(s: any, value: string)
	local count, id = string.match(value, "^(%d+):([%w_%-]+)$")
	if not count or not id then return end
	if s.delegate.summary.muted or s.delegate.summary.enabled == false then return end
	local notice = { count = tonumber(count) or 1, id = id }
	s.delegate.notice = notice
	tern.timer(6500, function()
		if s.alive and s.delegate.notice == notice then
			s.delegate.notice = nil
			s.cx:render()
		end
	end)
end

function D.toast(s: any): any?
	local notice = s.delegate.notice
	if not notice then return nil end
	return ui.node("toast", {
		key = "notice:" .. notice.id,
		text = "飞书 · 大飞分身",
		sub = if notice.count == 1 then "收到新的待回复消息" else tostring(notice.count) .. " 条新待处理",
		tone = "info",
		action = "delegate-open=" .. notice.id,
		label = "查看建议",
	})
end

local function request(s: any, data: any, then_do: (any) -> ())
	IPC.run("panel", data, 45000, function(output)
		if not s.alive then return end
		then_do(output)
		s.cx:render()
	end)
end

function D.is(d: any): boolean return d ~= nil and d.kind == "personal-delegate" end
function D.dirty(d: any): boolean return D.is(d) and d.draft.text ~= d.original end

local function select_row(d: any, row: any)
	d.row = row
	d.id = if row then row.id else nil
	d.original = if row then row.draft or "" else ""
	d.tone = nil
	tf.set(d.draft, d.original)
	d.earlier = false
end

local function last_at(row: any): number
	local last = if row.context and #row.context > 0 then row.context[#row.context] else nil
	return tonumber(if last and last.at then last.at else row.created) or 0
end

local DIRECT_SHOWN = 5

local function read_selected(s: any, d: any)
	local row = d.row
	if not row or type(row.unread_message) ~= "string" then return end
	local message = row.unread_message
	request(s, { op = "mark_read", id = row.id, message = message }, function(output)
		if output.ok and row.unread_message == message then row.unread_message = nil end
	end)
end

-- Pending rows belong to one source tab; the done tab (src nil) lists both. Private chats show only
-- the most recent DIRECT_SHOWN rounds of their status.
local function shown(d: any, row: any, src: string?, done: boolean): boolean
	if (row.state == "pending") == done then return false end
	if src and row.source ~= src then return false end
	if row.source ~= "direct" then return true end
	local pinned = if done then nil else d.pinned_direct
	if row.id == pinned then return true end
	local newer = 0
	local stamp = last_at(row)
	for _, other in d.rows do
		if
			other.source == "direct"
			and other.id ~= row.id
			and other.id ~= pinned
			and (other.state == "pending") == not done
			and (last_at(other) > stamp or (last_at(other) == stamp and other.id > row.id))
		then
			newer += 1
		end
	end
	return newer < (if pinned then DIRECT_SHOWN - 1 else DIRECT_SHOWN)
end

local function visible(d: any, row: any): boolean return shown(d, row, if d.done then nil else d.src, d.done) end

local function count_of(d: any, src: string): number
	local n = 0
	for _, row in d.rows do
		if shown(d, row, src, false) then
			n += 1
		end
	end
	return n
end

-- Keep the pending tab on a source that has rounds when the current one is empty.
local function fit_source(d: any)
	if d.done then return end
	if count_of(d, d.src) == 0 then
		local other = if d.src == "direct" then "group" else "direct"
		if count_of(d, other) > 0 then d.src = other end
	end
end

local function refresh(s: any, reset: boolean?)
	local d = s.dialog
	local p = s.delegate
	if p.busy then return end
	p.busy = true
	request(s, { op = if D.is(d) then "list" else "status", id = if D.is(d) then d.id else nil }, function(output)
		p.busy = false
		p.due = tern.now() + 2500
		if output.ok then
			p.summary = output
		else
			p.summary = {}
		end
		if s.dialog ~= d or not D.is(d) then
			if D.is(s.dialog) then p.due = 0 end
			return
		end
		if not output.ok then
			d.load_error = output.message
			d.blocked = true
			d.rows, d.row = {}, nil
			return
		end
		d.blocked, d.load_error = false, nil
		d.rows = output.rows or {}
		local best, current, oldest_unread = nil, nil, nil
		for _, row in d.rows do
			if row.id == d.id then current = row end
			if d.read_on_open and not oldest_unread and row.unread_message then oldest_unread = row end
		end
		if not current and d.read_on_open then current = oldest_unread end
		if current and (d.deep_link or d.read_on_open) then
			d.done, d.src = current.state ~= "pending", current.source
			d.pinned_direct = if not d.done and d.src == "direct" then current.id else nil
		elseif not current then
			d.pinned_direct = nil
			fit_source(d)
		end
		d.deep_link = nil
		for _, row in d.rows do
			if visible(d, row) then
				best = row
				break
			end
		end
		if current and D.dirty(d) and not reset then
			-- Preserve unsaved keystrokes, but show the freshest original messages.
			d.row = current
			d.review = d.review or d.base_rev ~= current.rev
		elseif not d.working and not s.confirm then
			if current and visible(d, current) then
				if d.base_rev ~= current.rev or not d.row or d.original ~= (current.draft or "") or reset then
					select_row(d, current)
				end
			else
				select_row(d, best)
			end
			d.base_rev = if d.row then d.row.rev else nil
			d.review = false
			if d.read_on_open then
				d.read_on_open = false
				read_selected(s, d)
			end
		end
	end)
end

function D.tick(s: any)
	if (s.page == "feishu" or D.is(s.dialog)) and not s.confirm and tern.now() >= s.delegate.due then refresh(s) end
end

function D.init(): any return { summary = {}, due = 0 } end

function D.open(s: any, id: string?, explicit: boolean)
	s.dialog = {
		kind = "personal-delegate",
		draft = tf.new(""),
		original = "",
		rows = {},
		id = id,
		deep_link = id ~= nil,
		read_on_open = explicit,
		done = false,
		src = "direct",
	}
	s.delegate.due = 0
	refresh(s)
end

function D.toggle(s: any)
	local p = s.delegate
	if p.toggling or p.summary.enabled == nil then return end
	p.toggling = true
	request(s, { op = "toggle", enabled = not p.summary.enabled }, function(output)
		p.toggling = false
		if not output.ok then s.cx:toast("error", "大飞分身 · 收件监听", output.message) end
		p.due = 0
		refresh(s)
	end)
end

function D.field(d: any, id: string?): (any, boolean)
	if not D.is(d) or d.working or not id then return nil, false end
	local key = string.match(id, "([^.]+)$")
	if d.config then return d.config[key], false end
	if key == "delegate-draft" and d.row and d.row.state == "pending" then return d.draft, true end
	return nil, false
end

local function note(text: string, key: string?): any
	return ui.el("div", { key = key, class = "tb-note tb-wrap", text = text })
end

local function action(label: string, act: string?, opts: any?): any
	return ui.el("button", {
		key = if opts then opts.key else nil,
		class = "tb-btn sm" .. (if opts and opts.primary then " primary" else ""),
		title = label,
		actions = if act then { click = act } else nil,
	}, { ui.el("span", { class = "tb-btn-label", text = label }) })
end

function D.switch(s: any): any
	local summary = s.delegate.summary
	if summary.enabled == nil then return nil end
	return action(
		if summary.enabled then "监听开" else "监听关",
		if s.delegate.toggling then nil else "delegate-toggle",
		{ key = "delegate-toggle", primary = summary.enabled }
	)
end

function D.unread_badge(s: any): any
	local count = s.delegate.summary.unread or 0
	if count < 1 then return nil end
	return ui.el("span", {
		key = "delegate-unread",
		class = "tb-badge warn",
		text = (if count > 99 then "99+" else tostring(count)) .. " 未读",
		title = tostring(count) .. " 轮有未读消息",
	})
end

function D.entry(s: any): any
	local count = s.delegate.summary.count or 0
	local high = s.delegate.summary.high or 0
	return ui.el("button", {
		key = "delegate-open",
		class = "tb-btn tb-personal-entry",
		actions = { click = "delegate-open" },
	}, {
		ui.el("span", { class = "tb-btn-label", text = "回复建议" }),
		if high > 0 then ui.el("span", { class = "tb-personal-high", text = tostring(high) .. " 重要" }) else nil,
		if count > 0
			then ui.el("span", { class = "tb-personal-count", text = tostring(count) .. " 待处理" })
			else nil,
		ui.el("span", { class = "tb-personal-arrow", text = "›", aria_hidden = true }),
	})
end

local function settings_view(s: any, d: any): any
	local p, c = s.delegate.summary, d.config
	local contents: { any } = {}
	table.insert(contents, note("账号：" .. (p.identity or "尚未绑定")))
	for _, toggle in
		{
			{ "direct", "本人私聊" },
			{ "group_at", "群里点名 @ 我" },
			{ "muted", "静音提醒" },
			{ "prefix", "回复前缀「" .. (p.prefix_text or "【AI 自动回复】") .. "」" },
		}
	do
		local key, label = toggle[1], toggle[2]
		table.insert(
			contents,
			action(
				label .. (if c[key] then "：开" else "：关"),
				"delegate-setting=" .. key,
				{ key = key, primary = c[key] }
			)
		)
	end
	for _, item in
		{
			{
				"delegate-chats",
				"私聊范围：留空 = 全部私聊（最近活跃的 20 个）；填会话 ID 则只收所填的（逗号分隔）",
				"oc_…",
			},
			{ "delegate-groups", "群聊范围：仅所填的会话 ID（逗号分隔）", "oc_…" },
			{
				"delegate-model",
				"已批准处理工作消息的模型（填 provider/model；留空则只收件，不起草）",
				"provider/model",
			},
		}
	do
		local field = c[item[1]]
		table.insert(contents, note(item[2]))
		table.insert(
			contents,
			ui.node("input", { key = item[1], text = field.text, cursor = tf.utf16(field), placeholder = item[3] })
		)
	end
	table.insert(
		contents,
		note(
			"自动回复：限时内新收到的消息，「稳妥」草稿会直接发出（开头带标识）；重要、手改过的不会发。"
		)
	)
	local left = (tonumber(p.auto_until) or 0) - os.time() * 1000
	table.insert(
		contents,
		ui.el("div", { key = "auto", class = "tb-foot wrap" }, {
			action(
				if left > 0
					then "自动回复中 · 剩 " .. tostring(math.ceil(left / 60000)) .. " 分钟"
					else "自动回复：关",
				nil,
				{ key = "auto-state", primary = left > 0 }
			),
			if left > 0 then action("停止", "delegate-auto=0", { key = "auto-0" }) else nil,
			action("30 分钟", "delegate-auto=30", { key = "auto-30" }),
			action("1 小时", "delegate-auto=60", { key = "auto-60" }),
			action("2 小时", "delegate-auto=120", { key = "auto-120" }),
		})
	)
	table.insert(
		contents,
		note("手动关闭不补扫关闭期间的消息，保留已有建议。静音只关闭提醒。")
	)
	table.insert(
		contents,
		ui.el("div", { key = "foot", class = "tb-foot" }, {
			action("返回", "delegate-back"),
			action("保存设置", if d.working then nil else "delegate-configure", { primary = true }),
		})
	)
	return ui.node("scroll", { key = "settings", role = "tern-bots.delegate", gap = "sm" }, contents)
end

local function clip(text: string, n: number): string
	local flat = string.gsub(text, "%s+", " ")
	if utf8.len(flat) and (utf8.len(flat) :: number) > n then
		return string.sub(flat, 1, (utf8.offset(flat, n + 1) or (#flat + 1)) - 1) .. "…"
	end
	return flat
end

local function stamp(ms: any): string
	local n = tonumber(ms)
	if not n or n <= 0 then return "" end
	return os.date("%m-%d %H:%M", math.floor(n / 1000)) :: string
end

local function status_of(row: any): string
	if row.send_state == "sent" then return "已发送" end
	if row.send_state == "unknown" then return "发送结果待确认" end
	if row.send_state == "sending" then return "正在发送" end
	if row.state == "pending" then return if row.draft and row.draft ~= "" then "草稿就绪" else "待起草" end
	if row.state == "auto" then return "自动归档" end
	return if row.state == "ignored" then "已忽略" else "已处理"
end

local function low_count(d: any): number
	local n = 0
	for _, row in d.rows do
		if row.state == "pending" and row.priority == 0 and not row.edited and row.send_state == "" then
			n += 1
		end
	end
	return n
end

local function inbox_stats(d: any): any
	local pending_n, high_n, done_n = 0, 0, 0
	for _, row in (d.rows or {}) do
		if row.state == "pending" then
			pending_n += 1
			if row.priority == 2 then
				high_n += 1
			end
		else
			done_n += 1
		end
	end
	local function chip(label: string, n: number, tone: string?): any
		return ui.el("span", { class = "tb-stat" .. (if tone and n > 0 then " " .. tone else "") }, {
			ui.el("span", { text = label }),
			ui.el("span", { class = "tb-stat-n", text = tostring(n) }),
		})
	end
	return ui.el("div", { key = "inbox-stats", class = "tb-stats" }, {
		chip("待处理", pending_n, "live"),
		chip("高优", high_n, "err"),
		chip("已处理", done_n, "ok"),
	})
end

local function header(s: any, d: any): any
	local p = s.delegate.summary
	local low = low_count(d)
	local summary = if p.enabled then "监听开" else "监听关"
	local auto_left = (tonumber(p.auto_until) or 0) - os.time() * 1000
	if auto_left > 0 then
		summary ..= " · 自动回复剩 " .. tostring(math.ceil(auto_left / 60000)) .. " 分钟"
	end
	if p.muted then
		summary ..= " · 静音"
	end
	if type(p.health) == "string" and p.health ~= "" then
		summary ..= " · " .. p.health
	end
	return ui.el("div", { key = "bar", class = "tb-foot wrap" }, {
		action(
			"单聊 " .. tostring(count_of(d, "direct")),
			"delegate-tab=direct",
			{ key = "t-direct", primary = not d.done and d.src == "direct" }
		),
		action(
			"群聊 " .. tostring(count_of(d, "group")),
			"delegate-tab=group",
			{ key = "t-group", primary = not d.done and d.src == "group" }
		),
		action("已处理", "delegate-tab=done", { key = "t-done", primary = d.done }),
		if low > 0 and not d.done
			then action("忽略可晚点 " .. tostring(low), "delegate-ignore-low", { key = "t-low" })
			else nil,
		ui.el("div", { class = "tb-grow" }),
		note(summary, "health"),
		action("收件设置", "delegate-settings", { key = "t-settings" }),
	})
end

-- Strip the "单聊 "/"群 " prefix (the tab already says it) and never show id tails like "…869f26".
local function clean_label(label: string, source: string): string
	local name = string.gsub(label, "^单聊 ", "")
	name = string.gsub(name, "^群 ", "")
	if string.find(name, "…", 1, true) then return if source == "direct" then "对方" else "群聊" end
	return name
end

local function rows_box(d: any, expand: { any }?): any
	local rows: { any } = {}
	local sections = {
		{ source = "direct", title = "单聊 · 最近 5 条", groups = {}, by = {} },
		{ source = "group", title = "群聊", groups = {}, by = {} },
	}
	local tint = 0
	-- Rows arrive oldest first; groups keep the order of their oldest round.
	for _, row in d.rows do
		if visible(d, row) then
			local section = if row.source == "direct" then sections[1] else sections[2]
			local label = clean_label(row.label or row.target or "会话", row.source)
			local group = section.by[label]
			if not group then
				tint += 1
				group = { label = label, rows = {}, tint = ((tint - 1) % 6) + 1, idx = tint, top = 0 }
				section.by[label] = group
				table.insert(section.groups, group)
			end
			table.insert(group.rows, row)
			if row.state == "pending" then group.top = math.max(group.top, row.priority or 1) end
		end
	end
	-- Important conversations first; ties keep the oldest-first order.
	for _, section in sections do
		table.sort(section.groups, function(a, b)
			if a.top ~= b.top then return a.top > b.top end
			return a.idx < b.idx
		end)
	end
	for _, section in sections do
		if d.done and #section.groups > 0 then
			local count = 0
			for _, group in section.groups do
				count += #group.rows
			end
			table.insert(
				rows,
				ui.el("div", { key = "sec:" .. section.source, class = "tb-inbox-section" }, {
					ui.el("span", { class = "tb-inbox-section-name", text = section.title }),
					ui.el("div", { class = "tb-grow" }),
					ui.el("span", { class = "tb-inbox-grp-n", text = tostring(count) .. " 轮" }),
				})
			)
		end
		for _, group in section.groups do
			local open = false
			for _, row in group.rows do
				if d.id == row.id then open = true end
			end
			local avatar = ui.el("span", {
				class = "tb-inbox-ava " .. (if section.source == "direct" then "dm" else "grp"),
				text = string.sub(
					group.label,
					1,
					utf8.offset(group.label, 2) and utf8.offset(group.label, 2) - 1 or #group.label
				),
			})
			table.insert(
				rows,
				ui.el("div", {
					key = "grp:" .. section.source .. group.label,
					role = "button",
					class = "tb-inbox-grp g" .. tostring(group.tint),
					actions = { click = "delegate-row=" .. group.rows[1].id },
				}, {
					avatar,
					ui.el("span", { class = "tb-inbox-grp-name", text = group.label }),
					ui.el("div", { class = "tb-grow" }),
					ui.el("span", {
						class = "tb-inbox-grp-n",
						text = tostring(#group.rows) .. (if d.done then " 轮" else " 待处理"),
					}),
					ui.el("span", { class = "tb-inbox-grp-n", text = if open then "▾" else "▸" }),
				})
			)
			if open then
				for _, row in group.rows do
					local last = if row.context and #row.context > 0 then row.context[#row.context] else nil
					local cells: { any } = { ui.el("span", { class = "tb-inbox-time", text = stamp(last_at(row)) }) }
					if row.state == "pending" and row.priority == 2 then
						table.insert(cells, ui.el("span", { class = "tb-inbox-pri hi", text = "重要" }))
					elseif row.state == "pending" and row.priority == 0 then
						table.insert(cells, ui.el("span", { class = "tb-inbox-pri lo", text = "可晚点" }))
					end
					table.insert(
						cells,
						ui.el("span", { class = "tb-inbox-sub", text = if last then clip(last.text, 40) else "" })
					)
					table.insert(cells, ui.el("span", { class = "tb-inbox-state", text = status_of(row) }))
					table.insert(
						rows,
						ui.el("div", {
							key = row.id,
							role = "button",
							class = "tb-inbox-row g" .. tostring(group.tint) .. (if row.state == "pending"
									and row.priority == 2
								then " pri-hi"
								elseif row.state == "pending" and row.priority == 0 then " pri-lo"
								else "") .. (if d.id == row.id then " on" else ""),
							actions = { click = "delegate-row=" .. row.id },
						}, cells)
					)
					if expand and d.id == row.id then
						table.insert(rows, ui.el("div", { key = "open:" .. row.id, class = "tb-inbox-open" }, expand))
					end
				end
			end
		end
	end
	if #rows == 0 then table.insert(rows, note("没有回复建议。", "empty")) end
	return ui.el("div", { key = "rows", class = "tb-inbox-rows" }, rows)
end

local function body(s: any, d: any): any
	local p = s.delegate.summary
	local row = d.row
	local wide = (s.cols or 0) >= (s.rows or 0) * 4 and (s.cols or 0) >= 100
	local top: { any } = { inbox_stats(d), header(s, d) }
	if d.load_error or d.error then
		table.insert(top, ui.el("div", { key = "err", class = "tb-err", text = d.load_error or d.error }))
	end
	local c: { any } = {}
	local draft_from = 0
	local function page(content: { any }, foot: any): any
		return ui.node("col", { key = "page-col", grow = 1, gap = "sm", min = { h = "1lines" } }, {
			ui.node("scroll", { key = "page", role = "tern-bots.delegate", grow = 1, min = { h = "1lines" } }, {
				ui.node("col", { key = "content", gap = "md", basis = "content" }, content),
			}),
			foot,
		})
	end
	if not row then
		table.insert(top, rows_box(d, nil))
		return page(top, nil)
	end
	local head: { any } = {
		ui.el("span", { class = "tb-inbox-h", text = (row.label or "会话") .. " · 本轮原消息" }),
		ui.el("div", { class = "tb-grow" }),
	}
	if type(row.link) == "string" and string.match(row.link, "^https://applink%.feishu%.cn/") then
		table.insert(head, ui.el("span", { key = "source-link", href = row.link, text = "在飞书打开 ↗" }))
	end
	table.insert(c, ui.el("div", { key = "orig-head", class = "tb-inbox-sec" }, head))
	for _, m in row.context or {} do
		-- Older rows stored an opaque id tail when the sender name was unknown; hide it.
		local author = if m.author and not string.find(m.author, "^…") then m.author else "对方"
		table.insert(
			c,
			ui.el("div", { key = "msg:" .. m.id, class = "tb-inbox-msg" }, {
				ui.el("div", { class = "tb-inbox-meta" }, {
					ui.el("span", { class = "tb-inbox-who", text = author }),
					ui.el("span", { class = "tb-inbox-at", text = if m.at then stamp(m.at) else "" }),
				}),
				ui.el("div", { class = "tb-wrap tb-inbox-text", text = m.text }),
			})
		)
	end
	if row.earlier and #row.earlier > 0 then
		table.insert(
			c,
			action(if d.earlier then "收起更早上下文 ▴" else "展开更早上下文 ▾", "delegate-earlier")
		)
		if d.earlier then
			for _, m in row.earlier do
				table.insert(
					c,
					note(
						(if m.at then stamp(m.at) .. "  " else "") .. (m.author or "") .. "  " .. m.text,
						"earlier:" .. m.id
					)
				)
			end
		end
	end
	local foot: any = nil
	draft_from = #c
	if row.state == "pending" then
		table.insert(
			c,
			ui.el("div", { key = "draft-head", class = "tb-inbox-sec" }, {
				ui.el("span", { class = "tb-inbox-h", text = "建议回复 · 可编辑" }),
			})
		)
		if row.options and #row.options > 0 then
			local chips: { any } = {}
			local selected = d.tone
			for _, option in row.options do
				local matches = d.draft.text == option.text
				if selected == nil and matches then selected = option.tone end
				table.insert(
					chips,
					action(
						option.tone,
						"delegate-tone=" .. option.tone,
						{ key = "tone:" .. option.tone, primary = selected == option.tone and matches }
					)
				)
			end
			table.insert(c, ui.el("div", { key = "tones", class = "tb-foot wrap" }, chips))
		end
		table.insert(
			c,
			ui.node("editor", {
				key = "delegate-draft",
				text = d.draft.text,
				cursor = tf.utf16(d.draft),
				maxLines = 12,
				placeholder = "建议尚未生成时也可以手写回复",
			})
		)
		if row.stale or d.review then
			table.insert(
				c,
				note("有新消息或草稿变化。已保留手改内容，请核对本轮后再确认。")
			)
		end
		table.insert(
			c,
			note(
				(p.identity or "当前飞书用户")
					.. " → "
					.. (row.target or "本轮会话")
					.. " · 引用本轮最新消息",
				"route"
			)
		)
		if not d.working then
			foot = ui.el("div", { key = "foot", class = "tb-foot wrap tb-inbox-foot" }, {
				action("忽略本轮", "delegate-ignore"),
				action("重新起草", "delegate-regenerate"),
				ui.el("div", { class = "tb-grow" }),
				action("保存草稿", if D.dirty(d) then "delegate-save" else nil),
				action(
					"以本人身份回复",
					if string.find(d.draft.text, "%S") then "delegate-send" else nil,
					{ primary = true }
				),
			})
		end
	elseif row.state == "auto" then
		table.insert(c, note("模型判断这条无需回复，已自动归档。", "auto-note"))
		if not d.working then
			foot = ui.el("div", { key = "foot", class = "tb-foot wrap tb-inbox-foot" }, {
				ui.el("div", { class = "tb-grow" }),
				action("恢复到待处理", "delegate-restore", { primary = true }),
			})
		end
	elseif d.original ~= "" then
		table.insert(c, note(d.original, "saved-draft"))
	end
	if not wide then
		-- Narrow (side-by-side half screen): the open row expands in place, actions follow the draft.
		if foot then table.insert(c, foot) end
		table.insert(top, rows_box(d, c))
		return page(top, nil)
	end
	-- Wide and short (stacked half screen): rows on top, original left, draft and actions right.
	local left: { any } = {}
	local right: { any } = {}
	for i, node in c do
		table.insert(if i <= draft_from then left else right, node)
	end
	if foot then table.insert(right, foot) end
	table.insert(top, rows_box(d, nil))
	table.insert(
		top,
		ui.el("div", { key = "cols", class = "tb-inbox-cols" }, {
			ui.el("div", { key = "col-orig", class = "tb-inbox-col" }, left),
			ui.el("div", { key = "col-draft", class = "tb-inbox-col" }, right),
		})
	)
	return page(top, nil)
end

-- Main-area page: one centered column, capped width. Tabs, conversations, original, draft, pinned actions.
function D.view(s: any, _cols: number?): any
	local d = s.dialog
	local inner = if d.config then settings_view(s, d) else body(s, d)
	return inner
end

-- Keyboard: Ctrl+Enter sends (still behind the confirm dialog), Alt+1..4 picks a tone, Alt+Down/Up moves
-- between visible rounds. Returns true when the key was taken.
function D.shortcut(s: any, k: any, confirm: any): boolean
	local d = s.dialog
	if not D.is(d) or d.config or d.working or d.blocked or not d.row or d.row.state ~= "pending" then return false end
	if k.ctrl and k.name == "enter" then return D.event(s, "delegate-send", nil, confirm) end
	if not k.alt then return false end
	local n = tonumber(k.name)
	if n and n >= 1 and n <= 9 then
		local option = if d.row.options then d.row.options[n] else nil
		if not option then return true end
		return D.event(s, "delegate-tone", option.tone, confirm)
	end
	if k.name == "down" or k.name == "up" then
		local step = if k.name == "down" then 1 else -1
		local list: { any } = {}
		local at = 0
		for _, row in d.rows do
			if visible(d, row) then
				table.insert(list, row)
				if row.id == d.id then at = #list end
			end
		end
		local target = list[at + step]
		if not target then return true end
		return D.event(s, "delegate-row", target.id, confirm)
	end
	return false
end

function D.event(s: any, act: string, value: string?, confirm: any): boolean
	local d = s.dialog
	if not D.is(d) then return false end
	if d.working or d.blocked then return string.sub(act, 1, 9) == "delegate-" end
	local function write(data: any)
		d.working, d.error = true, nil
		request(s, data, function(output)
			if s.dialog ~= d then return end
			d.working, d.error = false, if output.ok then nil else output.message
			if output.ok then
				if data.op == "configure" then d.config = nil end
				if data.op == "edit" then d.original = data.text end
				if data.op == "ignore" or data.op == "send" then select_row(d, nil) end
				if data.op == "restore" then
					select_row(d, nil)
					d.done = false
				end
			end
			-- An overlapping read may be completing from before this mutation. A new
			-- read after the callback observes the committed revision.
			s.delegate.due = 0
			refresh(s, output.ok)
		end)
	end
	local function discard(run: () -> ())
		if D.dirty(d) then
			confirm(s, "丢弃未保存的草稿修改？", "已保存的草稿仍会保留。", "丢弃修改", run)
		else
			run()
		end
	end
	if act == "delegate-tab" or act == "delegate-row" then
		discard(function()
			select_row(d, nil)
			d.deep_link, d.error, d.read_on_open = nil, nil, false
			if act == "delegate-tab" then
				d.pinned_direct = nil
				d.done = value == "done"
				if not d.done then d.src = value end
				for _, row in d.rows do
					if visible(d, row) then
						select_row(d, row)
						break
					end
				end
			else
				if d.pinned_direct ~= value then d.pinned_direct = nil end
				for _, row in d.rows do
					if row.id == value then
						select_row(d, row)
						break
					end
				end
			end
			d.base_rev, d.review = if d.row then d.row.rev else nil, false
			read_selected(s, d)
		end)
	elseif act == "delegate-tone" then
		local row = d.row
		for _, option in if row and row.state == "pending" then row.options or {} else {} do
			if option.tone == value then
				d.tone = option.tone
				tf.set(d.draft, option.text)
				break
			end
		end
	elseif act == "delegate-ignore-low" then
		local n = low_count(d)
		if n < 1 then return false end
		confirm(
			s,
			"忽略全部「可晚点」？",
			tostring(n) .. " 轮标为可晚点的待处理会被忽略。手改过的草稿不会动。",
			"全部忽略",
			function() write({ op = "ignore_low" }) end
		)
	elseif act == "delegate-auto" then
		local minutes = tonumber(value) or 0
		local run = function() write({ op = "auto", minutes = minutes }) end
		if minutes <= 0 then
			run()
		else
			confirm(
				s,
				"开启自动回复？",
				"接下来 "
					.. tostring(minutes)
					.. " 分钟内收到的新消息，「稳妥」草稿会不经确认直接发出，开头带「"
					.. (s.delegate.summary.prefix_text or "")
					.. "」。重要消息、手改过的草稿不会自动发。",
				"开启",
				run
			)
		end
	elseif act == "delegate-earlier" then
		d.earlier = not d.earlier
	elseif act == "delegate-settings" then
		local p = s.delegate.summary
		local settings = p.settings or {}
		d.config = {
			direct = settings.direct == true,
			group_at = settings.group_at == true,
			muted = p.muted == true,
			prefix = p.prefix == true,
			["delegate-chats"] = tf.new(table.concat(settings.direct_chats or {}, ", ")),
			["delegate-groups"] = tf.new(table.concat(settings.group_chats or {}, ", ")),
			["delegate-model"] = tf.new(settings.model or ""),
		}
	elseif act == "delegate-back" then
		d.config = nil
	elseif
		act == "delegate-setting"
		and d.config
		and (value == "direct" or value == "group_at" or value == "muted" or value == "prefix")
	then
		d.config[value] = not d.config[value]
	elseif act == "delegate-configure" and d.config then
		local c = d.config
		local function chat_ids(field: string): { string }
			local ids = tern.json.array({})
			for chat in string.gmatch(c[field].text, "[^,%s]+") do
				table.insert(ids, chat)
			end
			return ids
		end
		write({
			op = "configure",
			direct = c.direct,
			group_at = c.group_at,
			muted = c.muted,
			prefix = c.prefix,
			direct_chats = chat_ids("delegate-chats"),
			group_chats = chat_ids("delegate-groups"),
			model = string.match(c["delegate-model"].text, "^%s*(.-)%s*$"),
		})
	elseif d.row and d.row.state == "auto" then
		if act ~= "delegate-restore" then return false end
		write({ op = "restore", id = d.row.id, rev = d.row.rev })
	elseif d.row and d.row.state == "pending" then
		local row, text = d.row, d.draft.text
		local command = ({
			["delegate-save"] = "edit",
			["delegate-ignore"] = "ignore",
			["delegate-regenerate"] = "regenerate",
		})[act]
		if command then
			local run = function()
				write({ op = command, id = row.id, rev = row.rev, text = if command == "edit" then text else nil })
			end
			if command == "regenerate" and (D.dirty(d) or row.edited) then
				confirm(
					s,
					"用新的建议替换手改草稿？",
					"重新起草会替换已编辑文本。",
					"重新起草",
					run
				)
			elseif command == "ignore" then
				discard(run)
			else
				run()
			end
		elseif act == "delegate-send" and string.find(text, "%S") then
			local detail = (s.delegate.summary.identity or "当前飞书用户")
				.. " → "
				.. (row.target or row.label or "")
				.. "\n将引用本轮最新消息。"
				.. (if s.delegate.summary.prefix
					then "\n发出时会在开头加一行「" .. (s.delegate.summary.prefix_text or "") .. "」。"
					else "")
				.. (if d.review or row.stale then "请确认你已看过新消息。" else "")
				.. "\n\n"
				.. text
			confirm(
				s,
				"以本人身份回复飞书？",
				detail,
				"确认发送",
				function() write({ op = "send", id = row.id, rev = row.rev, text = text, confirmed = true }) end
			)
		else
			return false
		end
	else
		return false
	end
	return true
end

return D
