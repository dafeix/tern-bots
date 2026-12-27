--!strict
-- Pure Luau UI helper primitives shared across tern-bots panel, tasks and delegate views.
-- No host globals are referenced here so the module passes standalone `luau-analyze`.

local M = {}

M.HISTORY_PAGE = 150
M.HISTORY_DEFAULT_CAP = 4

local PRIORITY_RANK: { [string]: number } = {
	waiting_input = 6,
	exited = 5,
	unread_failed = 4,
	unread_done = 3,
	working = 2,
	idle = 1,
}

export type BannerTone = "error" | "warn" | "info"

export type BannerOpts = {
	key: string?,
	icon: string?,
	text: string,
	title: string?,
	wrap: boolean?,
	actions: { any }?,
}

export type EmptyStateOpts = {
	key: string?,
	icon: string?,
	title: string,
	description: string?,
	actions: { any }?,
}

export type MiddleTextOpts = {
	class: string?,
	title: string?,
	min_tail: number?,
	max_tail: number?,
}

export type HistoryPage<T> = {
	items: { T },
	total: number,
	shown: number,
	remaining: number,
	page: number,
	pages: number,
	has_prev: boolean,
	has_more: boolean,
	capped: boolean,
}

local function char_len(s: string): number
	local n = utf8.len(s)
	return if n ~= nil then n else #s
end

local function is_separator_byte(b: number): boolean
	return b == 45 or b == 47 or b == 46 or b == 95 -- '-', '/', '.', '_'
end

--- Splits a long identifier/path/model/session name at the last `-`, `/`, `.`, or `_`
--- whose trailing segment (including the separator) is between `min_tail` (default 4)
--- and `max_tail` (default 17) characters long. Returns `(head, tail)` or `(text, "")`
--- when no suitable split point exists.
function M.middle_split(text: string, min_tail: number?, max_tail: number?): (string, string)
	local lo = if min_tail ~= nil then min_tail else 4
	local hi = if max_tail ~= nil then max_tail else 17
	if lo < 1 then lo = 1 end
	if hi < lo then hi = lo end
	local total = char_len(text)
	if total <= lo then return text, "" end

	for i = #text, 2, -1 do
		if is_separator_byte(string.byte(text, i)) then
			local tail = string.sub(text, i)
			local tlen = char_len(tail)
			if tlen >= lo and tlen <= hi then
				local head = string.sub(text, 1, i - 1)
				if char_len(head) >= 1 then return head, tail end
			elseif tlen > hi then
				break
			end
		end
	end
	return text, ""
end

--- Returns the highest-priority state string from a list using:
--- waiting_input > exited > unread_failed > unread_done > working > idle.
function M.pick_priority_state(states: { string }): string?
	local best: string? = nil
	local best_rank = 0
	for _, st in states do
		local rank = PRIORITY_RANK[st]
		if rank and rank > best_rank then
			best = st
			best_rank = rank
		end
	end
	return best
end

--- Derives the effective UI priority state for a live bot entry (including unread flags).
function M.entry_state(entry: any): string?
	if type(entry) ~= "table" then return nil end
	local st = entry.state
	if st == "waiting_input" then return "waiting_input" end
	if st == "exited" then return "exited" end
	if entry.unread == "failed" then return "unread_failed" end
	if entry.unread == "done" then return "unread_done" end
	if st == "working" then return "working" end
	if st == "idle" then return "idle" end
	return nil
end

function M.is_active_state(state: string?): boolean return state == "working" or state == "waiting_input" end

--- Paginates a history list so expanded views never exceed `M.HISTORY_PAGE` (150) rows,
--- keeping Tern's list virtualization responsive.
function M.paginate_history<T>(items: { T }, expanded: boolean, cap: number?, page: number?): HistoryPage<T>
	local total = #items
	local c = if cap ~= nil and cap > 0 then math.floor(cap) else M.HISTORY_DEFAULT_CAP
	if not expanded then
		local n = math.min(total, c)
		local sliced: { T } = {}
		for i = 1, n do
			table.insert(sliced, items[i])
		end
		return {
			items = sliced,
			total = total,
			shown = n,
			remaining = math.max(0, total - n),
			page = 1,
			pages = 1,
			has_prev = false,
			has_more = total > c,
			capped = false,
		}
	end
	local pages = math.max(1, math.ceil(total / M.HISTORY_PAGE))
	local cur = math.max(1, math.min(pages, math.floor(page or 1)))
	local start_idx = (cur - 1) * M.HISTORY_PAGE + 1
	local end_idx = math.min(total, cur * M.HISTORY_PAGE)
	local sliced: { T } = {}
	for i = start_idx, end_idx do
		table.insert(sliced, items[i])
	end
	return {
		items = sliced,
		total = total,
		shown = #sliced,
		remaining = math.max(0, total - end_idx),
		page = cur,
		pages = pages,
		has_prev = cur > 1,
		has_more = cur < pages,
		capped = total > M.HISTORY_PAGE,
	}
end

--- Unified semantic banner (`error` / `warn` / `info`) with icon, text and optional compact actions.
function M.banner(ui: any, tone: BannerTone, opts: BannerOpts): any
	local icon = opts.icon or (if tone == "info" then "info" else "warn")
	local cls = "tb-banner " .. tone .. (if opts.wrap then " wrap" else "")
	local kids: { any } = {
		ui.node("icon", { name = icon }),
		ui.el("span", { class = "tb-banner-text", text = opts.text }),
	}
	if opts.actions and #opts.actions > 0 then
		local actions_node: any = ui.el("div", { class = "tb-banner-actions" }, opts.actions)
		table.insert(kids, actions_node)
	end
	return ui.el("div", { key = opts.key, class = cls, title = opts.title or opts.text }, kids)
end

--- Unified empty-state card with optional icon, description and action buttons.
function M.empty_state(ui: any, opts: EmptyStateOpts): any
	local kids: { any } = {}
	if opts.icon then
		local icon_node: any = ui.node("icon", { name = opts.icon })
		table.insert(kids, icon_node)
	end
	local title_node: any = ui.el("span", { class = "tb-empty-title", text = opts.title })
	table.insert(kids, title_node)
	if opts.description and opts.description ~= "" then
		local desc_node: any = ui.el("span", { class = "tb-note", text = opts.description })
		table.insert(kids, desc_node)
	end
	if opts.actions and #opts.actions > 0 then
		local actions_node: any = ui.el("div", { class = "tb-empty-actions" }, opts.actions)
		table.insert(kids, actions_node)
	end
	return ui.el("div", { key = opts.key or "empty", class = "tb-empty" }, kids)
end

--- Renders a middle-truncated text node using `middle_split`, putting the full text in `title`.
function M.middle_text(ui: any, text: string, opts: MiddleTextOpts?): any
	local o: MiddleTextOpts = if opts ~= nil then opts else {}
	local head, tail = M.middle_split(text, o.min_tail, o.max_tail)
	local title = o.title or text
	local cls_opt = o.class
	if tail == "" then return ui.el("span", { class = cls_opt, text = text, title = title }) end
	local cls = if cls_opt ~= nil and cls_opt ~= "" then ("tb-mid-text " .. cls_opt) else "tb-mid-text"
	return ui.el("span", { class = cls, title = title }, {
		ui.el("span", { class = "tb-mid-head", text = head }),
		ui.el("span", { class = "tb-mid-tail", text = tail }),
	})
end

return M
