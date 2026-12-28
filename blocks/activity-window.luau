--!strict
-- Window-side data for the independent desktop activity rail.
local bots = require("../lib/bots")
local state = require("../lib/window-state")
local keys = require("../lib/session_state").keys
local jobs = require("./team-jobs")

local M = {}
local PREF = "activity_rail"
local FOLD_HANDOFF_PREFIX = "activity_rail_fold_handoff:"
local PIXEL_FILE = "/Library/Application Support/Tern Bots Local/activity-pixels-v1.json"
local PIXEL_BYTES = 30 * 30 * 8
local roster: { any } = {}
local next_roster = 0
type Folded = { page: string, bot: string? }
local folded_tabs: { [string]: Folded } = {}
local mounted: { tab: number, id: string }? = nil
local mount_serial = 0
local last_model: any = nil
local pixels: { [string]: string }? = nil

-- This entry runs in the native window. Its model stays in the local keyed
-- mount; never put these pixels in KV, pane state, blobs or the plugin package.
local function local_pixels(): { [string]: string }?
	local home = tern.getenv("HOME")
	if not home or home == "" then return nil end
	local ok, data = pcall(function() return tern.json.decode(tern.fs.read(home .. PIXEL_FILE, 256 * 1024)) end)
	if not ok or type(data) ~= "table" or type(data.pixels) ~= "table" then return nil end
	local valid = {}
	local count = 0
	for name, hex in data.pixels do
		if type(name) == "string" and type(hex) == "string" and #hex == PIXEL_BYTES and not hex:find("[^0-9a-f]") then
			valid[name] = hex
			count += 1
			if count == 32 then break end
		end
	end
	return if count > 0 then valid else nil
end

function M.enabled(): boolean
	if tern.runtime.os ~= "macos" then return false end
	local pref = tern.kv.get(PREF)
	return type(pref) == "table" and pref.enabled == true
end

function M.set_enabled(enabled: boolean) tern.kv.set(PREF, { enabled = enabled }) end

-- Absence of a panel is not a fold. Do not infer a tab from the pre-upgrade
-- global page/bot preference, or from tabs with intentionally empty layouts.
function M.folded(tab: number): Folded? return folded_tabs[tostring(tab)] end

function M.set_folded(tab: number, page: string?, name: string?)
	folded_tabs[tostring(tab)] = if page then { page = page, bot = name } else nil
end

-- Preserve intent during a plugin reload, not over the life of a tab ID on
-- disk. A new window discards any handoff left by a prior process.
function M.take_folds(window: string, reload: boolean)
	if not reload then folded_tabs = {} end
	local key = FOLD_HANDOFF_PREFIX .. window
	local saved = tern.kv.get(key)
	if type(saved) ~= "table" then return end
	if reload then folded_tabs = saved end
	tern.kv.set(key, nil)
end

function M.save_folds(window: string)
	if next(folded_tabs) then tern.kv.set(FOLD_HANDOFF_PREFIX .. window, folded_tabs) end
end

function M.unmount()
	local previous = mounted
	if not previous then return end
	mounted, last_model, pixels = nil, nil, nil
	tern.ui.unmount(previous.id)
end

function M.leave_tab(tab: number?)
	if mounted and mounted.tab ~= tab then M.unmount() end
end

function M.is_mounted(tab: number): boolean return mounted ~= nil and mounted.tab == tab end

local function roster_items(now: number): { any }
	if now < next_roster then return roster end
	next_roster = now + 5000
	local names = bots.list_names()
	local order = tern.kv.get(keys.BOT_ORDER)
	local rank = {}
	if type(order) == "table" then
		for i, name in ipairs(order) do
			if type(name) == "string" then rank[name] = i end
		end
	end
	table.sort(names, function(a, b)
		local ai, bi = rank[a] or math.huge, rank[b] or math.huge
		return if ai == bi then a < b else ai < bi
	end)
	local next_items = {}
	for _, name in names do
		local conf = bots.read_raw_json(name)
		table.insert(next_items, {
			name = name,
			role = if type(conf.role) == "string" and conf.role ~= "" then conf.role else nil,
		})
	end
	roster = next_items
	return roster
end

local function appearance(entry: any): string
	if entry.state == "working" or entry.state == "waiting_input" or entry.state == "exited" then return entry.state end
	return entry.unread or "idle"
end

local priority = { waiting_input = 6, working = 5, failed = 4, done = 3, idle = 2, exited = 1 }

function M.render(tab: number, snapshot: any, event: (any, WindowCx) -> (), restore: (WindowCx) -> ())
	M.leave_tab(tab)
	local groups, parents = {}, {}
	for _, nav_tab in snapshot.nav do
		for _, entry in nav_tab.panes do
			if entry.parent then parents[entry.pane] = entry.parent end
		end
	end
	local active_tasks, feishu_sessions = 0, 0
	for _, _entry in snapshot.feishu do
		feishu_sessions += 1
	end
	for _, entry in snapshot.live do
		if jobs.has_active(entry.pane) then
			active_tasks += 1
		end
		local group = groups[entry.bot]
		if not group then
			group = { sessions = {}, selected = false, status = "exited" }
			groups[entry.bot] = group
		end
		local status = appearance(entry)
		local ic = snapshot.intercom[tostring(entry.pane)]
		local direction = if ic then ic.dir else nil
		local relation = if ic and parents[entry.pane] == ic.peer_pane
			then "父会话"
			elseif ic and parents[ic.peer_pane] == entry.pane then "子会话"
			else nil
		local selected = snapshot.focused_pane == entry.pane
		if selected then group.selected = true end
		if (priority[status] or 0) > (priority[group.status] or 0) then group.status = status end
		if direction then group[direction] = true end
		table.insert(group.sessions, {
			pane = entry.pane,
			folder = entry.cwd and entry.cwd:match("([^/]+)/?$") or nil,
			parked = entry.parked,
			selected = selected,
			status = status,
			direction = direction,
			peer = ic and ic.peer,
			relation = relation,
		})
	end
	local rows = {}
	for _, item in roster_items(tern.now()) do
		local group = groups[item.name]
		if group then
			table.sort(group.sessions, function(a, b)
				if a.selected ~= b.selected then return a.selected end
				if a.parked ~= b.parked then return not a.parked end
				return a.pane > b.pane
			end)
		end
		table.insert(rows, {
			name = item.name,
			role = item.role,
			status = if group then group.status else "offline",
			selected = group and group.selected,
			incoming = group and group["in"],
			outgoing = group and group.out,
			sessions = if group then group.sessions else {},
		})
	end
	local model = { bots = rows, feishu = feishu_sessions, tasks = active_tasks }
	if state.equal(last_model, model) then return end
	if not mounted then pixels = local_pixels() end
	-- The host can recreate a native mount using its latest model after a
	-- reconnect. Include the cached pixels, but don't reread or compare them.
	local local_model = if pixels then table.clone(model) else model
	if pixels then local_model.pixels = pixels end
	if mounted then
		tern.ui.update(mounted.id, local_model)
	else
		-- Tern delivers queued events by mount ID, so an old click must not
		-- resolve to a newly mounted rail after a tab switch or another fold.
		mount_serial += 1
		local mount = { tab = tab, id = "activity-" .. tostring(mount_serial) }
		mounted = mount
		tern.ui.mount(mount.id, {
			ui = "activity",
			slot = "overlay.panel",
			model = local_model,
			event = function(ev, cx)
				if mounted == mount then event(ev, cx) end
			end,
			closed = function(reason, problem, cx)
				if mounted ~= mount then return end
				mounted, last_model, pixels = nil, nil, nil
				if reason == "failed" then
					M.set_enabled(false)
					cx:toast("error", "56px Bot 栏加载失败", problem)
					restore(cx)
				end
			end,
		})
	end
	last_model = model
end

return M
