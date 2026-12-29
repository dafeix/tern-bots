--!strict
-- Pure keyed UI. The window validates all navigation against its live snapshot.
local DISPLAY_SIZE = 30 -- Logical CSS px box; canvas clips at 30×30 with radius 8.
local SIZE_1X = 30
local SIZE_2X = 42
local PIXEL_BYTES_1X = SIZE_1X * SIZE_1X * 8
local PIXEL_BYTES_2X = SIZE_2X * SIZE_2X * 8
local MAX_CANVAS_ITEMS = 34000 -- Well below Tern 1.0.6's ~43,000 retained item crash cliff.
local MAX_BUDGET_WAKES = 4
type PaintJob = { id: string, hex: string, released: number? }
type PaintResult = "ok" | "bad" | "budget"
local pending_a: { [string]: PaintJob } = {}
local pending_b: { [string]: PaintJob } = {}
local shown_a: { [string]: string } = {}
local shown_b: { [string]: string } = {}
local items_a: { [string]: number } = {}
local items_b: { [string]: number } = {}
local total_items = 0
local budget_wakes = 0
local deferred_a: { [string]: string } = {}
local deferred_b: { [string]: string } = {}
local bad_frames: { [string]: { [string]: string } } = {}
local current_model: any = nil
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

local function pixel_size_fast(hex: any): number?
	if type(hex) ~= "string" then return nil end
	local len = #hex
	if len == PIXEL_BYTES_2X then return SIZE_2X end
	if len == PIXEL_BYTES_1X then return SIZE_1X end
	return nil
end

local function pixel_size(hex: any): number?
	local size = pixel_size_fast(hex)
	if not size or hex:find("[^0-9a-f]") then return nil end
	return size
end

local function raw_frame_hex(model: any, name: string, id: string?): string?
	if type(id) ~= "string" or id == "" then return nil end
	local hex: any = nil
	if id == "base" then
		hex = if type(model.pixels) == "table" then model.pixels[name] else nil
	else
		local by_bot = if type(model.frames) == "table" then model.frames[name] else nil
		hex = if type(by_bot) == "table" then by_bot[id] else nil
	end
	return if pixel_size_fast(hex) then hex else nil
end

local function is_bad_frame(key: string, id: string, hex: string): boolean
	local bucket = bad_frames[key]
	return bucket ~= nil and bucket[id] == hex
end

local function mark_bad_frame(key: string, id: string, hex: string)
	local bucket = bad_frames[key]
	if not bucket then
		bucket = {}
		bad_frames[key] = bucket
	end
	bucket[id] = hex
end

local function frame_hex(model: any, name: string, id: string?, key: string): string?
	local hex = raw_frame_hex(model, name, id)
	if not hex or not id or is_bad_frame(key, id, hex) then return nil end
	return hex
end

local function show_monogram(ui: PaneUI, key: string, name: string)
	local letter = key .. ":letter"
	ui.el(letter, key .. ":stage", "span")
	ui.classes(letter, "tb-rail-monogram")
	ui.text(letter, monogram(name))
end

local function set_slot_items(slot_map: { [string]: number }, key: string, count: number): boolean
	local prev = slot_map[key] or 0
	if count > 0 then
		slot_map[key] = count
	else
		slot_map[key] = nil
	end
	total_items += count - prev
	return count < prev
end

local function clear_b(ui: PaneUI, key: string, keep_deferred: boolean?)
	pending_b[key] = nil
	if not keep_deferred then deferred_b[key] = nil end
	local freed = set_slot_items(items_b, key, 0)
	if shown_b[key] then
		shown_b[key] = nil
		ui.remove(key .. ":photo-b")
	end
	if freed and not keep_deferred then
		table.clear(deferred_a)
		table.clear(deferred_b)
	end
end

local function clear_a_to_monogram(ui: PaneUI, key: string, name: string, keep_deferred: boolean?)
	if not keep_deferred then deferred_a[key] = nil end
	local freed = set_slot_items(items_a, key, 0)
	if shown_a[key] then
		shown_a[key] = nil
		ui.remove(key .. ":photo")
		show_monogram(ui, key, name)
	end
	if freed and not keep_deferred then
		table.clear(deferred_a)
		table.clear(deferred_b)
	end
end

local function evict_b_for_budget(ui: PaneUI, needed_total: number): boolean
	for i = #order, 1, -1 do
		if needed_total <= MAX_CANVAS_ITEMS then return true end
		local victim = order[i]
		local used = items_b[victim]
		if used and used > 0 then
			deferred_b[victim] = if current_model and entries[victim]
				then frame_hex(current_model, entries[victim].name, shown_b[victim], victim) or ""
				else ""
			clear_b(ui, victim, true)
			needed_total -= used
		end
	end
	return needed_total <= MAX_CANVAS_ITEMS
end

local function wake_deferred(skip_slot: ("a" | "b")?, skip_key: string?)
	if
		not current_model
		or (next(deferred_a) == nil and next(deferred_b) == nil)
		or budget_wakes >= MAX_BUDGET_WAKES
	then
		return
	end
	budget_wakes += 1
	table.clear(deferred_a)
	table.clear(deferred_b)
	for _, rkey in ipairs(order) do
		local item = entries[rkey]
		if item then
			local requested_a: string? = if type(item.frame_a) == "string"
				then item.frame_a
				elseif type(current_model.pixels) == "table" and current_model.pixels[item.name] then "base"
				else nil
			local raw_a = raw_frame_hex(current_model, item.name, requested_a)
			local a_rejected = requested_a ~= nil and raw_a ~= nil and is_bad_frame(rkey, requested_a, raw_a)
			local want_a: string? = requested_a
			local hex_a = frame_hex(current_model, item.name, want_a, rkey)
			if want_a ~= "base" and not hex_a then
				want_a = "base"
				hex_a = frame_hex(current_model, item.name, "base", rkey)
			end
			if
				want_a
				and hex_a
				and not (skip_slot == "a" and rkey == skip_key)
				and shown_a[rkey] ~= want_a
				and not pending_a[rkey]
			then
				pending_a[rkey] = { id = want_a, hex = hex_a }
			end
			local want_b: string? = if not a_rejected
					and want_a
					and hex_a
					and type(item.frame_b) == "string"
				then item.frame_b
				else nil
			local hex_b = frame_hex(current_model, item.name, want_b, rkey)
			if
				want_b
				and hex_b
				and not (skip_slot == "b" and rkey == skip_key)
				and shown_b[rkey] ~= want_b
				and not pending_b[rkey]
			then
				pending_b[rkey] = { id = want_b, hex = hex_b }
			end
		end
	end
end

-- selene: allow(mixed_table)
local function paint(ui: PaneUI, key: string, slot: "a" | "b", pixels: string, released: number?): PaintResult
	local size = pixel_size(pixels)
	if not size then return "bad" end
	local runs = {}
	for y = 0, size - 1 do
		local offset = y * size * 8 + 1
		local start, color = 0, pixels:sub(offset, offset + 7)
		for x = 1, size do
			local next_color = if x < size then pixels:sub(offset + x * 8, offset + x * 8 + 7) else ""
			if next_color ~= color then
				if color:sub(7) ~= "00" then
					table.insert(runs, { "rect", start, y, x - start, 1, fill = "#" .. color })
				end
				start, color = x, next_color
			end
		end
	end
	local scaled = size ~= DISPLAY_SIZE
	local item_count = #runs + (if scaled then 2 else 1)
	local slot_map = if slot == "b" then items_b else items_a
	local prev = slot_map[key] or 0
	local next_total = total_items - prev + item_count
	if next_total > MAX_CANVAS_ITEMS then
		if slot == "a" then
			evict_b_for_budget(ui, next_total)
			next_total = total_items - (items_a[key] or 0) + item_count
		end
		if next_total > MAX_CANVAS_ITEMS then
			if slot == "b" then
				deferred_b[key] = pixels
				clear_b(ui, key, true)
			else
				deferred_a[key] = pixels
				clear_b(ui, key, true)
				if entries[key] then clear_a_to_monogram(ui, key, entries[key].name, true) end
			end
			return "budget"
		end
	end
	local content: { any } = if not scaled
		then runs
		else { { "transform", { DISPLAY_SIZE / size, 0, 0, DISPLAY_SIZE / size, 0, 0 }, runs } }
	local photo = if slot == "b" then key .. ":photo-b" else key .. ":photo"
	ui.el(photo, key .. ":stage", "div")
	ui.classes(photo, if slot == "b" then "tb-rail-photo tb-rail-frame-b" else "tb-rail-photo")
	ui.attr(photo, "aria-hidden", "true")
	ui.canvas(photo, { { "clip", 0, 0, DISPLAY_SIZE, DISPLAY_SIZE, content, radius = 8 } })
	local baseline = math.max(prev, released or 0)
	set_slot_items(slot_map, key, item_count)
	if slot == "a" then
		deferred_a[key] = nil
		ui.remove(key .. ":letter")
	else
		deferred_b[key] = nil
	end
	if item_count < baseline then wake_deferred(slot, key) end
	return "ok"
end

local function reject_frame(ui: PaneUI, key: string, slot: "a" | "b", job: PaintJob)
	mark_bad_frame(key, job.id, job.hex)
	if slot == "b" then
		clear_b(ui, key)
		if (job.released or 0) > 0 then wake_deferred("b", key) end
		return
	end
	clear_b(ui, key)
	local item = entries[key]
	if not item then return end
	clear_a_to_monogram(ui, key, item.name)
	if job.id ~= "base" and current_model then
		local base_hex = frame_hex(current_model, item.name, "base", key)
		if base_hex and deferred_a[key] ~= base_hex then pending_a[key] = { id = "base", hex = base_hex } end
	end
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
					local result = paint(ui, key, "a", job.hex, job.released)
					if result == "ok" then
						shown_a[key] = job.id
					elseif result == "bad" then
						reject_frame(ui, key, "a", job)
					end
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
						local result = paint(ui, key, "b", job.hex, job.released)
						if result == "ok" then
							shown_b[key] = job.id
						elseif result == "bad" then
							reject_frame(ui, key, "b", job)
						end
						break
					end
				end
			end
		end
		paint_next(ui)
	end, "rail")
end

local function sync_frame(ui: PaneUI, model: any, key: string, item: any)
	local requested_a: string? = if type(item.frame_a) == "string"
		then item.frame_a
		elseif type(model.pixels) == "table" and model.pixels[item.name] then "base"
		else nil
	local raw_a = raw_frame_hex(model, item.name, requested_a)
	local a_rejected = requested_a ~= nil and raw_a ~= nil and is_bad_frame(key, requested_a, raw_a)
	local want_a: string? = requested_a
	local hex_a = frame_hex(model, item.name, want_a, key)
	if want_a ~= "base" and not hex_a then
		want_a = "base"
		hex_a = frame_hex(model, item.name, "base", key)
	end
	if want_a and hex_a then
		if shown_a[key] == want_a then
			pending_a[key] = nil
			deferred_a[key] = nil
		elseif deferred_a[key] == hex_a then
			pending_a[key] = nil
		elseif not pending_a[key] or pending_a[key].id ~= want_a or pending_a[key].hex ~= hex_a then
			pending_a[key] = { id = want_a, hex = hex_a }
		end
	else
		pending_a[key] = nil
		clear_a_to_monogram(ui, key, item.name)
	end

	local a_deferred = hex_a ~= nil and deferred_a[key] == hex_a
	local want_b: string? = if not a_rejected
			and not a_deferred
			and want_a
			and hex_a
			and type(item.frame_b) == "string"
		then item.frame_b
		else nil
	local hex_b = frame_hex(model, item.name, want_b, key)
	if want_b and hex_b then
		if shown_b[key] == want_b then
			pending_b[key] = nil
			deferred_b[key] = nil
		elseif deferred_b[key] == hex_b then
			pending_b[key] = nil
		else
			local released_b = 0
			if shown_b[key] then
				released_b = items_b[key] or 0
				set_slot_items(items_b, key, 0)
				shown_b[key] = nil
				ui.remove(key .. ":photo-b")
			end
			if not pending_b[key] or pending_b[key].id ~= want_b or pending_b[key].hex ~= hex_b then
				local carry = if pending_b[key] then (pending_b[key].released or 0) else 0
				pending_b[key] = { id = want_b, hex = hex_b, released = math.max(released_b, carry) }
			elseif released_b > 0 then
				pending_b[key].released = math.max(pending_b[key].released or 0, released_b)
			end
		end
	else
		clear_b(ui, key)
	end
end

local function render(ui: PaneUI, model: any)
	current_model = model
	budget_wakes = 0
	local roster, next_order, reordered = {}, {}, false
	for i, item in ipairs(model.bots) do
		local key = "bot:" .. item.name
		roster[key] = item
		next_order[i] = key
		reordered = reordered or order[i] ~= key
	end
	local freed_any = false
	for key in entries do
		if not roster[key] then
			if set_slot_items(items_a, key, 0) then freed_any = true end
			if set_slot_items(items_b, key, 0) then freed_any = true end
			pending_a[key], pending_b[key], shown_a[key], shown_b[key] = nil, nil, nil, nil
			deferred_a[key], deferred_b[key], bad_frames[key] = nil, nil, nil
			ui.remove(key)
		end
	end
	if freed_any then
		table.clear(deferred_a)
		table.clear(deferred_b)
	end
	for i, item in ipairs(model.bots) do
		local key = next_order[i]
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
		pending_a, pending_b, shown_a, shown_b, bad_frames = {}, {}, {}, {}, {}
		items_a, items_b, total_items, budget_wakes, deferred_a, deferred_b = {}, {}, 0, 0, {}, {}
		entries, order, current_model, painting, shown, timer = {}, {}, nil, false, nil, nil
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
