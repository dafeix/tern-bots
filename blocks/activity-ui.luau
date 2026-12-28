--!strict
-- Pure keyed UI. The window validates all navigation against its live snapshot.
local SIZE = 30 -- Stored pixels and canvas are both 30×30.
local PIXEL_BYTES = SIZE * SIZE * 8
type PaintJob = { id: string, hex: string }
local pending_a: { [string]: PaintJob } = {}
local pending_b: { [string]: PaintJob } = {}
local shown_a: { [string]: string } = {}
local shown_b: { [string]: string } = {}
local painting = false
local entries: { [string]: any } = {}
local order: { string } = {}
local shown: string? = nil
local timer: number? = nil
local labels = {
	offline = "离线",
	idle = "在线",
	working = "运行中",
	waiting_input = "待确认",
	done = "完成未读",
	failed = "失败未读",
	exited = "已退出",
}

local pages = {
	{ "page:team", "团队成员", "users" },
	{ "page:feishu", "飞书活动会话", "send" },
	{ "page:tasks", "当前工作区进行中的任务", "list-checks" },
}

local function badge(ui: PaneUI, key: string, count: number)
	local id = key .. ":count"
	if count > 0 then
		ui.el(id, key, "span")
		ui.classes(id, "tb-rail-count")
		ui.text(id, if count > 99 then "99+" else tostring(count))
	else
		ui.remove(id)
	end
end

local function button(ui: PaneUI, key: string, parent: string, title: string)
	ui.el(key, parent, "button")
	ui.attr(key, "type", "button")
	ui.attr(key, "aria-label", title)
	ui.bind(key, "click")
end

local function icon_button(ui: PaneUI, key: string, parent: string, title: string, icon: string)
	button(ui, key, parent, title)
	ui.classes(key, "tb-rail-button")
	ui.attr(key, "title", title)
	local child = key .. ":icon"
	ui.el(child, key, "span")
	ui.classes(child, "tb-rail-icon")
	ui.attr(child, "aria-hidden", "true")
	ui.icon(child, icon)
end

local function clear_hover(ui: PaneUI)
	if timer then
		ui.cancel(timer)
		timer = nil
	end
	if shown then
		shown = nil
		ui.remove("detail")
	end
end

local function session_title(session: any): string
	return (if session.selected then "● " else "")
		.. (session.folder or "工作区")
		.. " · "
		.. (labels[session.status] or "在线")
		.. (if session.parked then " · 停靠" else "")
		.. (
			if session.direction
				then (if session.direction == "out" then " · → " else " · ← ")
					.. (session.peer or "终端")
					.. (if session.relation then "（" .. session.relation .. "）" else "")
				else ""
		)
end

local function detail(ui: PaneUI, key: string)
	local item = entries[key]
	if not item then return end
	local lines = { item.name .. (if item.role then " · " .. item.role else "") }
	if #item.sessions == 0 then
		table.insert(lines, "离线 · 点击查看团队资料")
	else
		for i, session in ipairs(item.sessions) do
			if i > 6 then
				table.insert(lines, "另有 " .. tostring(#item.sessions - 6) .. " 个会话 · 右键查看")
				break
			end
			table.insert(lines, session_title(session))
		end
	end
	ui.el("detail", "rail", "div")
	ui.classes("detail", "tb-rail-detail")
	ui.attr("detail", "role", "tooltip")
	ui.text("detail", table.concat(lines, "\n"))
	ui.layer("detail", "tooltip")
	ui.anchor("detail", key, { side = "right", gap = 12, margin = 8, dismiss = false })
end

local function monogram(name: string): string
	local first, last = name:match("^(%S+)%s+.-(%S+)%s*$")
	if first and last then
		return first:sub(1, (utf8.offset(first, 2) or #first + 1) - 1)
			.. last:sub(1, (utf8.offset(last, 2) or #last + 1) - 1)
	end
	return name:sub(1, (utf8.offset(name, 3) or #name + 1) - 1)
end

local function valid_hex(hex: any): boolean
	return type(hex) == "string" and #hex == PIXEL_BYTES and not hex:find("[^0-9a-f]")
end

local function frame_hex(model: any, name: string, id: string?): string?
	if type(id) ~= "string" or id == "" then return nil end
	local hex: any = nil
	if id == "base" then
		hex = if type(model.pixels) == "table" then model.pixels[name] else nil
	else
		local by_bot = if type(model.frames) == "table" then model.frames[name] else nil
		hex = if type(by_bot) == "table" then by_bot[id] else nil
	end
	return if valid_hex(hex) then hex else nil
end

local function show_monogram(ui: PaneUI, key: string, name: string)
	local letter = key .. ":letter"
	ui.el(letter, key .. ":stage", "span")
	ui.classes(letter, "tb-rail-monogram")
	ui.text(letter, monogram(name))
end

-- selene: allow(mixed_table)
local function paint(ui: PaneUI, key: string, slot: "a" | "b", pixels: string)
	local runs = {}
	for y = 0, SIZE - 1 do
		local offset = y * SIZE * 8 + 1
		local start, color = 0, pixels:sub(offset, offset + 7)
		for x = 1, SIZE do
			local next_color = if x < SIZE then pixels:sub(offset + x * 8, offset + x * 8 + 7) else ""
			if next_color ~= color then
				if color:sub(7) ~= "00" then
					table.insert(runs, { "rect", start, y, x - start, 1, fill = "#" .. color })
				end
				start, color = x, next_color
			end
		end
	end
	local photo = if slot == "b" then key .. ":photo-b" else key .. ":photo"
	ui.el(photo, key .. ":stage", "div")
	ui.classes(photo, if slot == "b" then "tb-rail-photo tb-rail-frame-b" else "tb-rail-photo")
	ui.attr(photo, "aria-hidden", "true")
	ui.canvas(photo, { { "clip", 0, 0, SIZE, SIZE, runs, radius = 8 } })
	if slot == "a" then ui.remove(key .. ":letter") end
end

local function paint_next(ui: PaneUI)
	if painting or (not next(pending_a) and not next(pending_b)) then return end
	painting = true
	-- Keep roster paint outside the mount/update budget, at most one frame canvas per callback.
	ui.after(16, function()
		painting = false
		local painted = false
		for _, key in ipairs(order) do
			local job = pending_a[key]
			if job then
				pending_a[key] = nil
				if entries[key] then
					shown_a[key] = job.id
					paint(ui, key, "a", job.hex)
					painted = true
					break
				end
			end
		end
		if not painted then
			for _, key in ipairs(order) do
				local job = pending_b[key]
				if job then
					pending_b[key] = nil
					if entries[key] then
						shown_b[key] = job.id
						paint(ui, key, "b", job.hex)
						break
					end
				end
			end
		end
		paint_next(ui)
	end, "rail")
end

local function sync_frame(ui: PaneUI, model: any, key: string, item: any)
	local want_a: string? = if type(item.frame_a) == "string"
		then item.frame_a
		elseif type(model.pixels) == "table" and model.pixels[item.name] then "base"
		else nil
	local hex_a = frame_hex(model, item.name, want_a)
	if want_a ~= "base" and not hex_a then
		want_a = "base"
		hex_a = frame_hex(model, item.name, "base")
	end
	if want_a and hex_a then
		if shown_a[key] == want_a then
			pending_a[key] = nil
		elseif not pending_a[key] or pending_a[key].id ~= want_a or pending_a[key].hex ~= hex_a then
			pending_a[key] = { id = want_a, hex = hex_a }
		end
	else
		pending_a[key] = nil
		if shown_a[key] then
			shown_a[key] = nil
			ui.remove(key .. ":photo")
			show_monogram(ui, key, item.name)
		end
	end

	local want_b: string? = if want_a and hex_a and type(item.frame_b) == "string" then item.frame_b else nil
	local hex_b = frame_hex(model, item.name, want_b)
	if want_b and hex_b then
		if shown_b[key] == want_b then
			pending_b[key] = nil
		else
			if shown_b[key] then
				shown_b[key] = nil
				ui.remove(key .. ":photo-b")
			end
			if not pending_b[key] or pending_b[key].id ~= want_b or pending_b[key].hex ~= hex_b then
				pending_b[key] = { id = want_b, hex = hex_b }
			end
		end
	else
		pending_b[key] = nil
		if shown_b[key] then
			shown_b[key] = nil
			ui.remove(key .. ":photo-b")
		end
	end
end

local function render(ui: PaneUI, model: any)
	local roster, next_order, reordered = {}, {}, false
	for i, item in ipairs(model.bots) do
		local key = "bot:" .. item.name
		roster[key] = item
		next_order[i] = key
		reordered = reordered or order[i] ~= key
		if not entries[key] then
			button(ui, key, "roster", item.name)
			for _, event in { "pointerenter", "pointerleave", "focus", "blur", "contextmenu" } do
				ui.bind(key, event)
			end
			ui.el(key .. ":stage", key, "span")
			ui.classes(key .. ":stage", "tb-rail-stage")
			ui.attr(key .. ":stage", "aria-hidden", "true")
			show_monogram(ui, key, item.name)
			ui.el(key .. ":ring", key, "span")
			ui.classes(key .. ":ring", "tb-rail-ring")
			ui.attr(key .. ":ring", "aria-hidden", "true")
			ui.el(key .. ":status", key, "span")
			ui.classes(key .. ":status", "tb-rail-status")
		end
		sync_frame(ui, model, key, item)
		local phase = if type(item.phase) == "number" then item.phase % 5 else 0
		local status = labels[item.status] or labels.offline
		ui.attr(key, "aria-label", item.name .. " · " .. status .. " · " .. tostring(#item.sessions) .. " 个会话")
		ui.attr(key, "aria-pressed", tostring(item.selected == true))
		ui.classes(
			key,
			"tb-rail-button tb-rail-avatar st-"
				.. item.status
				.. " av-p"
				.. tostring(phase)
				.. (if item.selected then " is-selected" else "")
				.. (if item.incoming then " ic-in" else "")
				.. (if item.outgoing then " ic-out" else "")
		)
		badge(ui, key, if #item.sessions > 1 then #item.sessions else 0)
	end
	for key in entries do
		if not roster[key] then
			pending_a[key], pending_b[key], shown_a[key], shown_b[key] = nil, nil, nil, nil
			ui.remove(key)
		end
	end
	if reordered then
		local before: string? = nil
		for i = #next_order, 1, -1 do
			ui.insert(next_order[i], "roster", before)
			before = next_order[i]
		end
	end
	entries, order = roster, next_order
	paint_next(ui)
	if shown then
		if entries[shown] then
			detail(ui, shown)
		else
			clear_hover(ui)
		end
	end
	local counts = { #model.bots, model.feishu, model.tasks }
	for i, item in ipairs(pages) do
		local key, count = item[1], counts[i]
		local title = item[2] .. " · " .. tostring(count)
		ui.attr(key, "title", title)
		ui.attr(key, "aria-label", title)
		badge(ui, key, count)
	end
end

return {
	mount = function(ui: PaneUI, model: any)
		pending_a, pending_b, shown_a, shown_b = {}, {}, {}, {}
		entries, order, painting, shown, timer = {}, {}, false, nil, nil
		ui.el("rail", "", "nav")
		ui.classes("rail", "tb-activity")
		ui.attr("rail", "aria-label", "Bot 活动栏")
		ui.shortcut("rail", "escape", "clear-hover")
		icon_button(ui, "restore", "rail", "展开 Bots 主栏", "arrow-right")
		ui.attr("restore", "aria-expanded", "false")
		ui.el("roster", "rail", "div")
		ui.classes("roster", "tb-rail-roster")
		ui.el("pages", "rail", "div")
		ui.classes("pages", "tb-rail-pages")
		for _, item in ipairs(pages) do
			icon_button(ui, item[1], "pages", item[2], item[3])
		end
		render(ui, model)
	end,
	update = render,
	event = function(ui: PaneUI, ev: PaneEvent)
		local key = ev.key
		local item = entries[key]
		if item and (ev.ev == "pointerenter" or ev.ev == "focus") then
			clear_hover(ui)
			timer = ui.after(240, function()
				timer, shown = nil, key
				detail(ui, key)
			end, key)
		elseif ev.ev == "pointerleave" or ev.ev == "blur" or (ev.ev == "shortcut" and ev.value == "clear-hover") then
			clear_hover(ui)
		elseif item and ev.ev == "contextmenu" then
			clear_hover(ui)
			local menu: { any } = {}
			for i, session in ipairs(item.sessions) do
				if i > 60 then break end
				table.insert(menu, { id = tostring(session.pane), label = "定位 " .. session_title(session) })
			end
			if #menu > 0 then table.insert(menu, "-") end
			table.insert(menu, { id = "details", label = "打开团队资料" })
			table.insert(menu, { id = "launch", label = "启动新会话" })
			ui.menu(key, menu, { x = ev.clientX, y = ev.clientY })
		elseif ev.ev == "menu" and item and ev.value ~= "" then
			ui.send(key, "select", ev.value)
		elseif ev.ev == "click" then
			clear_hover(ui)
			ui.send(key, "select", if item and item.sessions[1] then tostring(item.sessions[1].pane) else "details")
		end
	end,
}
