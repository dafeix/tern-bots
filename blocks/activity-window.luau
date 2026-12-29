--!strict
-- Window-side data for the independent desktop activity rail.
local bots = require("../lib/bots")
local state = require("../lib/window-state")
local keys = require("../lib/session_state").keys
local jobs = require("./team-jobs")

local M = {}
local PREF = "activity_rail"
local FOLD_STATE_PREFIX = "activity_rail_folds:"
local FOLD_HANDOFF_PREFIX = "activity_rail_fold_handoff:"
local PANEL_KIND = "tern-bots.panel"
local PIXEL_FILE = "/Library/Application Support/Tern Bots Local/activity-pixels-v1.json"
local LEGACY_PIXEL_BYTES = 30 * 30 * 8
local PIXEL_BYTES = 42 * 42 * 8
local MAX_PIXEL_FILE = 6 * 1024 * 1024
local MAX_BOT_PIXELS = 32
local MAX_FRAMES = 256
local MAX_PIXEL_KEYS_SCAN = 128
local MAX_FRAME_BOT_KEYS_SCAN = 128
local MAX_BOT_FRAME_KEYS_SCAN = 32
local MAX_TOTAL_FRAME_KEYS_SCAN = 512
local MAX_CHECKS_PER_TICK = 8
local VALIDATE_TICK_MS = 16
local ALLOWED_FRAMES: { [string]: boolean } = {
	blink = true,
	["work-1"] = true,
	["work-2"] = true,
	["wait-1"] = true,
	["wait-2"] = true,
	["done-1"] = true,
	["done-2"] = true,
	talk = true,
	error = true,
}
local roster: { any } = {}
local next_roster = 0
export type PanePrint = {
	pane: number,
	kind: string?,
	block: string?,
	cwd: string?,
}
export type TabMeta = {
	session: number,
	host: string?,
	epoch: string?,
	panes: { PanePrint },
}
type Folded = {
	page: string,
	bot: string?,
	session: number?,
	host: string?,
	epoch: string?,
	panes: { PanePrint }?,
}
local folded_tabs: { [string]: Folded } = {}
local pending_folds: { [string]: Folded } = {}
local needs_epoch: { [string]: boolean } = {}
local current_window: string? = nil
local mounted: { tab: number, id: string }? = nil
local mount_serial = 0
local last_model: any = nil
local pixels: { [string]: string }? = nil
local cached_frames: { [string]: { [string]: string } }? = nil
local verified_pixels: { [string]: boolean } = {}
local verified_frames: { [string]: { [string]: boolean } } = {}
local pixels_loaded = false
local load_timer: TimerHandle? = nil
local pending_render: { rows: { any }, feishu: number, tasks: number }? = nil
local validate_timer: TimerHandle? = nil
local validate_gen = 0

type CheckState = "ok" | "bad" | "pending"
type Budget = { left: number, pending: boolean }

local function cancel_validation()
	validate_gen += 1
	if load_timer then
		local handle = load_timer
		load_timer = nil
		pcall(function() handle:cancel() end)
	end
	if validate_timer then
		local handle = validate_timer
		validate_timer = nil
		pcall(function() handle:cancel() end)
	end
end

local function valid_hex_len(hex: any): boolean
	if type(hex) ~= "string" then return false end
	local len = #hex
	return len == PIXEL_BYTES or len == LEGACY_PIXEL_BYTES
end

local function valid_hex(hex: any): boolean return valid_hex_len(hex) and not (hex :: string):find("[^0-9a-f]") end

local function check_base(name: string, budget: Budget): CheckState
	if not pixels then return "bad" end
	local hex = pixels[name]
	if not hex then return "bad" end
	local ok = verified_pixels[name]
	if ok ~= nil then return if ok then "ok" else "bad" end
	if budget.left <= 0 then
		budget.pending = true
		return "pending"
	end
	budget.left -= 1
	ok = valid_hex(hex)
	verified_pixels[name] = ok
	if not ok then pixels[name] = nil end
	return if ok then "ok" else "bad"
end

local function check_frame(name: string, expr: string, budget: Budget): CheckState
	local bot_frames = if cached_frames then cached_frames[name] else nil
	if not bot_frames then return "bad" end
	local hex = bot_frames[expr]
	if not hex then return "bad" end
	local bucket = verified_frames[name]
	if not bucket then
		bucket = {}
		verified_frames[name] = bucket
	end
	local ok = bucket[expr]
	if ok ~= nil then return if ok then "ok" else "bad" end
	if budget.left <= 0 then
		budget.pending = true
		return "pending"
	end
	budget.left -= 1
	ok = valid_hex(hex)
	bucket[expr] = ok
	if not ok then bot_frames[expr] = nil end
	return if ok then "ok" else "bad"
end

local function verified_base_only(name: string): string?
	return if pixels and pixels[name] and verified_pixels[name] == true then "base" else nil
end

-- This entry runs in the native window. Its model stays in the local keyed
-- mount; never put these pixels or expression frames in KV, pane state, blobs or the plugin package.
-- Bound both accepted counts and total scanned keys so malformed dense JSON cannot stall the window.
-- Only check hex length eagerly; defer full character validation to budgeted async ticks
-- so 32 Bots entering working at once never overrun the 50 ms window hook budget.
local function local_pixels(): ({ [string]: string }?, { [string]: { [string]: string } }?)
	local home = tern.getenv("HOME")
	if not home or home == "" then return nil, nil end
	local ok, data = pcall(function() return tern.json.decode(tern.fs.read(home .. PIXEL_FILE, MAX_PIXEL_FILE)) end)
	if not ok or type(data) ~= "table" then return nil, nil end
	local valid_pixels: { [string]: string }? = nil
	if type(data.pixels) == "table" then
		local out: { [string]: string } = {}
		local count = 0
		local scanned = 0
		for name, hex in data.pixels do
			scanned += 1
			if scanned > MAX_PIXEL_KEYS_SCAN then break end
			if type(name) == "string" and valid_hex_len(hex) then
				out[name] = hex
				count += 1
				if count == MAX_BOT_PIXELS then break end
			end
		end
		if count > 0 then valid_pixels = out end
	end
	local valid_frames: { [string]: { [string]: string } }? = nil
	if type(data.frames) == "table" then
		local out: { [string]: { [string]: string } } = {}
		local bot_count = 0
		local frame_count = 0
		local bot_scanned = 0
		local total_frame_scanned = 0
		for name, map in data.frames do
			bot_scanned += 1
			if bot_scanned > MAX_FRAME_BOT_KEYS_SCAN or total_frame_scanned >= MAX_TOTAL_FRAME_KEYS_SCAN then break end
			if type(name) == "string" and type(map) == "table" then
				local entry: { [string]: string } = {}
				local entry_count = 0
				local entry_scanned = 0
				for expr, hex in map do
					if frame_count >= MAX_FRAMES or total_frame_scanned >= MAX_TOTAL_FRAME_KEYS_SCAN then break end
					entry_scanned += 1
					if entry_scanned > MAX_BOT_FRAME_KEYS_SCAN then break end
					total_frame_scanned += 1
					if type(expr) == "string" and ALLOWED_FRAMES[expr] and valid_hex_len(hex) then
						entry[expr] = hex
						entry_count += 1
						frame_count += 1
					end
				end
				if entry_count > 0 then
					out[name] = entry
					bot_count += 1
					if bot_count == MAX_BOT_PIXELS or frame_count >= MAX_FRAMES then break end
				end
			end
		end
		if bot_count > 0 then valid_frames = out end
	end
	return valid_pixels, valid_frames
end

local function avatar_phase(name: string): number
	local sum = 0
	for i = 1, #name do
		sum += string.byte(name, i)
	end
	return sum % 5
end

-- Mirror blocks/panel.luau resolve_avatar_frames state mapping, with graceful fallback to static base.
-- Unverified frames past the per-tick budget remain uncached (deferred) rather than failing.
local function resolve_frames(
	name: string,
	status: string,
	incoming: boolean?,
	outgoing: boolean?,
	budget: Budget
): (string?, string?)
	local function pick(expr: string): CheckState return check_frame(name, expr, budget) end
	local base_state: CheckState? = nil
	local function fallback_base(): string?
		if base_state == nil then base_state = check_base(name, budget) end
		return if base_state == "ok" then "base" else nil
	end
	local function resolve_pair(expr_a: string, expr_b: string?): (string?, string?)
		local a_state = pick(expr_a)
		local frame_a: string? = nil
		if a_state == "ok" then
			frame_a = expr_a
		elseif a_state == "pending" then
			frame_a = verified_base_only(name)
			return frame_a, nil
		else
			frame_a = fallback_base()
		end
		local frame_b: string? = nil
		if frame_a ~= nil and expr_b ~= nil and pick(expr_b) == "ok" then frame_b = expr_b end
		return frame_a, frame_b
	end
	if incoming or outgoing then
		local frame_a = fallback_base()
		local frame_b = if frame_a ~= nil and pick("talk") == "ok" then "talk" else nil
		return frame_a, frame_b
	elseif status == "working" then
		return resolve_pair("work-1", "work-2")
	elseif status == "waiting_input" then
		return resolve_pair("wait-1", "wait-2")
	elseif status == "done" then
		return resolve_pair("done-1", "done-2")
	elseif status == "exited" or status == "failed" then
		return resolve_pair("error", nil)
	elseif status == "idle" then
		local frame_a = fallback_base()
		local frame_b = if frame_a ~= nil and pick("blink") == "ok" then "blink" else nil
		return frame_a, frame_b
	end
	return fallback_base(), nil
end

function M.enabled(): boolean
	if tern.runtime.os ~= "macos" then return false end
	local pref = tern.kv.get(PREF)
	return type(pref) == "table" and pref.enabled == true
end

function M.set_enabled(enabled: boolean) tern.kv.set(PREF, { enabled = enabled }) end

local function valid_pane_print(item: any): PanePrint?
	if type(item) ~= "table" or type(item.pane) ~= "number" or item.pane ~= item.pane then return nil end
	return {
		pane = item.pane,
		kind = if type(item.kind) == "string" and item.kind ~= "" then item.kind else nil,
		block = if type(item.block) == "string" and item.block ~= "" then item.block else nil,
		cwd = if type(item.cwd) == "string" and item.cwd ~= "" then item.cwd else nil,
	}
end

local function valid_fold(item: any): Folded?
	if type(item) ~= "table" then return nil end
	local page = item.page
	if page ~= "team" and page ~= "feishu" and page ~= "tasks" then return nil end
	local rec: Folded = {
		page = page,
		bot = if type(item.bot) == "string" and item.bot ~= "" then item.bot else nil,
		session = if type(item.session) == "number" and item.session == item.session then item.session else nil,
		host = if type(item.host) == "string" and item.host ~= "" then item.host else nil,
		epoch = if type(item.epoch) == "string" and item.epoch ~= "" then item.epoch else nil,
	}
	if type(item.panes) == "table" then
		local prints: { PanePrint } = {}
		for _, p in item.panes do
			local parsed = valid_pane_print(p)
			if parsed then table.insert(prints, parsed) end
		end
		if #prints > 0 then
			table.sort(prints, function(a, b) return a.pane < b.pane end)
			rec.panes = prints
		end
	end
	return rec
end

local function has_identity(rec: Folded): boolean
	return rec.session ~= nil
		and rec.host ~= nil
		and rec.epoch ~= nil
		and rec.epoch ~= ""
		and type(rec.panes) == "table"
		and #rec.panes > 0
end

local function resolve_host(session_id: number, sessions: { any }?, hosts: { any }?): string?
	if type(sessions) ~= "table" or type(hosts) ~= "table" then return nil end
	local host_id: number? = nil
	for _, s in sessions do
		if type(s) == "table" and s.id == session_id and type(s.host) == "number" then
			host_id = s.host
			break
		end
	end
	if host_id == nil then return nil end
	for _, h in hosts do
		if type(h) == "table" and h.id == host_id then
			if h.kind == "remote" then
				local target = if type(h.address) == "string" and h.address ~= ""
					then h.address
					elseif type(h.name) == "string" and h.name ~= "" then h.name
					else tostring(h.id)
				return "remote:" .. target
			end
			return "local"
		end
	end
	return nil
end

function M.host_key_of(h: any): string?
	if type(h) ~= "table" then return nil end
	if h.kind == "remote" then
		local target = if type(h.address) == "string" and h.address ~= ""
			then h.address
			elseif type(h.name) == "string" and h.name ~= "" then h.name
			else tostring(h.id)
		return "remote:" .. target
	end
	return "local"
end

local function capture_panes(tab: number, panes: { any }): { PanePrint }
	local out: { PanePrint } = {}
	for _, p in panes do
		if type(p) == "table" and p.tab == tab and p.block ~= PANEL_KIND and type(p.pane) == "number" then
			table.insert(out, {
				pane = p.pane,
				kind = if type(p.kind) == "string" and p.kind ~= "" then p.kind else nil,
				block = if type(p.block) == "string" and p.block ~= "" then p.block else nil,
				cwd = if type(p.cwd) == "string" and p.cwd ~= "" then p.cwd else nil,
			})
		end
	end
	table.sort(out, function(a, b) return a.pane < b.pane end)
	return out
end

function M.capture_tab(
	tab: number,
	tabs: { any },
	panes: { any },
	sessions: { any }?,
	hosts: { any }?,
	host_epochs: { [string]: string }?
): TabMeta?
	local tab_info: any = nil
	for _, t in tabs do
		if type(t) == "table" and t.id == tab then
			tab_info = t
			break
		end
	end
	if not tab_info or type(tab_info.session) ~= "number" then return nil end
	local prints = capture_panes(tab, panes)
	if #prints == 0 then return nil end
	local host = resolve_host(tab_info.session, sessions, hosts)
	local epoch = if host and host_epochs then host_epochs[host] else nil
	return {
		session = tab_info.session,
		host = host,
		epoch = epoch,
		panes = prints,
	}
end

local function persist_folds(window: string?)
	if window == nil then return end
	local out: { [string]: Folded } = {}
	for k, rec in pending_folds do
		if has_identity(rec) then out[k] = rec end
	end
	for k, rec in folded_tabs do
		if has_identity(rec) then out[k] = rec end
	end
	local key = FOLD_STATE_PREFIX .. window
	local next_value: any = if next(out) then out else nil
	local ok, current = pcall(tern.kv.get, key)
	if ok and state.equal(current, next_value) then return end
	pcall(tern.kv.set, key, next_value)
end

local function tab_has_panel(tab_panes: { any }): boolean
	for _, p in tab_panes do
		if p.block == PANEL_KIND then return true end
	end
	return false
end

local function match_pending(
	rec: Folded,
	tab: any,
	tab_panes: { any },
	tab_host: string?,
	host_epoch: string?
): ("match" | "reject" | "wait", string?)
	if not has_identity(rec) then return "reject", "identity" end
	if tab_has_panel(tab_panes) then return "reject", "panel" end
	if tab.session ~= rec.session then return "reject", "session" end
	if tab_host == nil then return "wait", nil end
	if tab_host ~= rec.host then return "reject", "host" end
	if host_epoch == nil then return "wait", nil end
	if host_epoch ~= rec.epoch then return "reject", "epoch" end
	if #tab_panes == 0 then return "wait", nil end
	local by_id: { [number]: any } = {}
	for _, p in tab_panes do
		if type(p.pane) == "number" then by_id[p.pane] = p end
	end
	local saw_ambiguous = false
	for _, saved in rec.panes :: { PanePrint } do
		local live = by_id[saved.pane]
		if live then
			local kind_ok = saved.kind == nil or live.kind == saved.kind
			local block_ok = saved.block == nil or live.block == saved.block
			if kind_ok and block_ok then
				local live_cwd = if type(live.cwd) == "string" and live.cwd ~= "" then live.cwd else nil
				if saved.cwd ~= nil then
					if live_cwd == saved.cwd then return "match", nil end
					if live_cwd == nil then saw_ambiguous = true end
				elseif live_cwd == nil or saved.block ~= nil then
					return "match", nil
				end
			end
		end
	end
	return if saw_ambiguous then "wait" else "reject", if saw_ambiguous then nil else "pane"
end

local function match_active(
	rec: Folded,
	tab: any,
	tab_panes: { any },
	tab_host: string?,
	host_epoch: string?,
	skip_epoch: boolean
): boolean
	if tab_has_panel(tab_panes) then return false end
	if rec.session ~= nil and tab.session ~= rec.session then return false end
	if rec.host ~= nil and tab_host ~= nil and tab_host ~= rec.host then return false end
	if not skip_epoch and rec.epoch ~= nil and host_epoch ~= nil and host_epoch ~= rec.epoch then return false end
	if type(rec.panes) == "table" and #rec.panes > 0 and #tab_panes > 0 then
		local by_id: { [number]: boolean } = {}
		for _, p in tab_panes do
			if type(p.pane) == "number" then by_id[p.pane] = true end
		end
		for _, saved in rec.panes do
			if by_id[saved.pane] then return true end
		end
		return false
	end
	return true
end

-- Absence of a panel is not a fold. Do not infer a tab from the pre-upgrade
-- global page/bot preference, or from tabs with intentionally empty layouts.
function M.folded(tab: number): Folded? return folded_tabs[tostring(tab)] end

function M.has_pending(): boolean return next(pending_folds) ~= nil end

function M.has_pending_for(tab: number): boolean return pending_folds[tostring(tab)] ~= nil end

function M.has_active(): boolean return next(folded_tabs) ~= nil end

function M.has_host_folds(host_key: string): boolean
	for _, rec in folded_tabs do
		if rec.host == host_key then return true end
	end
	for _, rec in pending_folds do
		if rec.host == host_key then return true end
	end
	return false
end

-- Demote active records belonging to a disconnected or restarted host back to
-- pending_folds so they must re-verify against the new host epoch.
function M.demote_host(host_key: string): boolean
	local changed = false
	for k, rec in table.clone(folded_tabs) do
		if rec.host == host_key and has_identity(rec) then
			folded_tabs[k] = nil
			needs_epoch[k] = nil
			pending_folds[k] = rec
			changed = true
		end
	end
	return changed
end

function M.new_host_tracker()
	local epochs: { [string]: string } = {}
	local epoch_inflight: { [string]: boolean } = {}
	local epoch_gen: { [string]: number } = {}
	local probe_after: { [string]: number } = {}
	local last_rail: { [number]: string } = {}
	local pending_rail: { [number]: string } = {}
	local rail_gen: { [number]: number } = {}
	local connected_id: { [string]: number } = {}
	local host_panels: { [number]: { [number]: boolean } } = {}
	local panel_sync_key: { [number]: string } = {}

	local function clear_rail(hid: number)
		last_rail[hid] = nil
		pending_rail[hid] = nil
		rail_gen[hid] = (rail_gen[hid] or 0) + 1
		local panels = host_panels[hid]
		if panels then
			for pane_id in panels do
				panel_sync_key[pane_id] = nil
			end
			host_panels[hid] = nil
		end
	end

	local function clear_panel_keys(hid: number)
		local panels = host_panels[hid]
		if panels then
			for pane_id in panels do
				panel_sync_key[pane_id] = nil
			end
			host_panels[hid] = nil
		end
	end

	local tracker = {
		epochs = epochs,
	}

	function tracker.invalidate(_self: any, hk: string, hid: number?, preserve_rail: boolean?): boolean
		epochs[hk] = nil
		epoch_inflight[hk] = nil
		epoch_gen[hk] = (epoch_gen[hk] or 0) + 1
		probe_after[hk] = nil
		local target_hid = hid or connected_id[hk]
		if target_hid ~= nil then
			if preserve_rail then
				clear_panel_keys(target_hid)
			else
				clear_rail(target_hid)
			end
		end
		return M.demote_host(hk)
	end

	function tracker.sync_hosts(_self: any, hosts: { any }?): ({ string }, boolean)
		if type(hosts) ~= "table" or #hosts == 0 then return {}, false end
		local live_connected: { [string]: number } = {}
		for _, h in hosts do
			if type(h) == "table" and type(h.id) == "number" and h.state == "connected" then
				local hk = M.host_key_of(h)
				if hk then live_connected[hk] = h.id end
			end
		end
		local invalidated: { string } = {}
		local demoted = false
		for hk, old_hid in table.clone(connected_id) do
			local new_hid = live_connected[hk]
			if new_hid == nil or new_hid ~= old_hid then
				connected_id[hk] = nil
				if tracker:invalidate(hk, old_hid, false) then demoted = true end
				table.insert(invalidated, hk)
			end
		end
		for hk, hid in live_connected do
			if connected_id[hk] == nil then
				-- Guard against reused host_id from a previously disconnected host.
				clear_rail(hid)
				connected_id[hk] = hid
			end
		end
		return invalidated, demoted
	end

	function tracker.should_probe(_self: any, hk: string, now: number, force: boolean?): boolean
		if epoch_inflight[hk] then return false end
		if epochs[hk] == nil then return true end
		if not force then return false end
		return now >= (probe_after[hk] or 0)
	end

	function tracker.begin_epoch(_self: any, hk: string, now: number, probe_ms: number): number?
		if epoch_inflight[hk] then return nil end
		epoch_inflight[hk] = true
		probe_after[hk] = now + probe_ms
		local gen = (epoch_gen[hk] or 0) + 1
		epoch_gen[hk] = gen
		return gen
	end

	function tracker.abort_epoch(_self: any, hk: string, gen: number)
		if epoch_gen[hk] ~= gen then return end
		epoch_inflight[hk] = nil
		if epochs[hk] == nil then probe_after[hk] = nil end
	end

	function tracker.finish_epoch(
		_self: any,
		hk: string,
		hid: number,
		gen: number,
		reply: any,
		err: any,
		now: number,
		probe_ms: number,
		need_rail: boolean,
		current_rail_key: string?
	): {
		stale: boolean,
		changed_epoch: boolean,
		epoch_updated: boolean,
		need_rail_resync: boolean,
		demoted: boolean,
	}
		if epoch_gen[hk] ~= gen then
			return {
				stale = true,
				changed_epoch = false,
				epoch_updated = false,
				need_rail_resync = false,
				demoted = false,
			}
		end
		epoch_inflight[hk] = nil
		if err or type(reply) ~= "table" or type(reply.epoch) ~= "string" or reply.epoch == "" then
			if epochs[hk] == nil then probe_after[hk] = nil end
			return {
				stale = false,
				changed_epoch = false,
				epoch_updated = false,
				need_rail_resync = false,
				demoted = false,
			}
		end
		local prev = epochs[hk]
		if prev ~= nil and prev ~= reply.epoch then
			local demoted = tracker:invalidate(hk, hid, false)
			epochs[hk] = reply.epoch
			probe_after[hk] = now + probe_ms
			return {
				stale = false,
				changed_epoch = true,
				epoch_updated = true,
				need_rail_resync = true,
				demoted = demoted,
			}
		end
		epochs[hk] = reply.epoch
		probe_after[hk] = now + probe_ms
		local need_rail_resync = false
		if
			need_rail
			and reply.has_rail == false
			and current_rail_key ~= nil
			and last_rail[hid] == current_rail_key
			and pending_rail[hid] == nil
		then
			clear_rail(hid)
			need_rail_resync = true
		end
		return {
			stale = false,
			changed_epoch = false,
			epoch_updated = prev == nil,
			need_rail_resync = need_rail_resync,
			demoted = false,
		}
	end

	function tracker.rail_synced(_self: any, hid: number, rail_key: string): boolean return last_rail[hid] == rail_key end

	function tracker.begin_rail(_self: any, hid: number, rail_key: string): number?
		if pending_rail[hid] == rail_key then return nil end
		pending_rail[hid] = rail_key
		local gen = (rail_gen[hid] or 0) + 1
		rail_gen[hid] = gen
		return gen
	end

	function tracker.abort_rail(_self: any, hid: number, gen: number, rail_key: string)
		if rail_gen[hid] ~= gen then return end
		if pending_rail[hid] == rail_key then pending_rail[hid] = nil end
	end

	function tracker.finish_rail(
		_self: any,
		hid: number,
		hk: string?,
		gen: number,
		rail_key: string,
		reply: any,
		err: any
	): {
		stale: boolean,
		ok: boolean,
		changed_epoch: boolean,
		epoch_updated: boolean,
		demoted: boolean,
	}
		if rail_gen[hid] ~= gen then
			return { stale = true, ok = false, changed_epoch = false, epoch_updated = false, demoted = false }
		end
		if pending_rail[hid] == rail_key then pending_rail[hid] = nil end
		if err or type(reply) ~= "table" or reply.ok ~= true then
			return { stale = false, ok = false, changed_epoch = false, epoch_updated = false, demoted = false }
		end
		last_rail[hid] = rail_key
		local changed_epoch = false
		local epoch_updated = false
		local demoted = false
		if hk and type(reply.epoch) == "string" and reply.epoch ~= "" then
			local prev = epochs[hk]
			if prev ~= nil and prev ~= reply.epoch then
				demoted = tracker:invalidate(hk, hid, true)
				epochs[hk] = reply.epoch
				changed_epoch = true
				epoch_updated = true
			elseif prev == nil then
				epochs[hk] = reply.epoch
				epoch_updated = true
			end
		end
		return {
			stale = false,
			ok = true,
			changed_epoch = changed_epoch,
			epoch_updated = epoch_updated,
			demoted = demoted,
		}
	end

	function tracker.record_panel(_self: any, hid: number, pane_id: number)
		local bucket = host_panels[hid]
		if not bucket then
			bucket = {}
			host_panels[hid] = bucket
		end
		bucket[pane_id] = true
	end

	function tracker.forget_pane(_self: any, pane_id: number)
		panel_sync_key[pane_id] = nil
		for _, bucket in host_panels do
			bucket[pane_id] = nil
		end
	end

	function tracker.panel_synced(_self: any, pane_id: number, rail_key: string): boolean
		return panel_sync_key[pane_id] == rail_key
	end

	function tracker.mark_panel_synced(_self: any, pane_id: number, rail_key: string) panel_sync_key[pane_id] = rail_key end

	return tracker
end

function M.stamp_host_epoch(host_key: string, epoch: string, window: string?): boolean
	if epoch == "" then return false end
	local changed = false
	for k, rec in folded_tabs do
		if rec.host == host_key and (needs_epoch[k] or rec.epoch == nil or rec.epoch == "") then
			rec.epoch = epoch
			needs_epoch[k] = nil
			changed = true
		end
	end
	if changed then persist_folds(window or current_window) end
	return changed
end

function M.set_folded(tab: number, page: string?, name: string?, meta: TabMeta?, window: string?)
	local k = tostring(tab)
	pending_folds[k] = nil
	needs_epoch[k] = nil
	if page then
		local rec: Folded = { page = page, bot = name }
		if meta then
			rec.session = meta.session
			rec.host = meta.host
			rec.epoch = meta.epoch
			rec.panes = meta.panes
			if meta.epoch == nil or meta.epoch == "" then needs_epoch[k] = true end
		end
		folded_tabs[k] = rec
	else
		folded_tabs[k] = nil
	end
	persist_folds(window or current_window)
end

function M.clear_session(session_id: number, window: string?)
	local changed = false
	for k, rec in folded_tabs do
		if rec.session == session_id then
			folded_tabs[k] = nil
			needs_epoch[k] = nil
			changed = true
		end
	end
	for k, rec in pending_folds do
		if rec.session == session_id then
			pending_folds[k] = nil
			needs_epoch[k] = nil
			changed = true
		end
	end
	if changed then persist_folds(window or current_window) end
end

function M.refresh_tab(
	tab: number,
	tabs: { any },
	panes: { any },
	sessions: { any }?,
	hosts: { any }?,
	window: string?,
	host_epochs: { [string]: string }?
)
	local k = tostring(tab)
	local rec = folded_tabs[k]
	if not rec then return end
	local meta = M.capture_tab(tab, tabs, panes, sessions, hosts, host_epochs)
	if not meta then return end
	local next_epoch = if needs_epoch[k] or rec.epoch == nil then (meta.epoch or rec.epoch) else rec.epoch
	if
		rec.session == meta.session
		and rec.host == meta.host
		and rec.epoch == next_epoch
		and state.equal(rec.panes, meta.panes)
	then
		return
	end
	rec.session = meta.session
	rec.host = meta.host
	rec.epoch = next_epoch
	if next_epoch ~= nil and next_epoch ~= "" then needs_epoch[k] = nil end
	rec.panes = meta.panes
	persist_folds(window or current_window)
end

function M.refresh_folds(
	tabs: { any },
	panes: { any },
	sessions: { any }?,
	hosts: { any }?,
	window: string?,
	host_epochs: { [string]: string }?
)
	local changed = false
	for k, rec in folded_tabs do
		local id = tonumber(k)
		if id then
			local meta = M.capture_tab(id, tabs, panes, sessions, hosts, host_epochs)
			if meta then
				local next_epoch = if needs_epoch[k] or rec.epoch == nil then (meta.epoch or rec.epoch) else rec.epoch
				if
					rec.session ~= meta.session
					or rec.host ~= meta.host
					or rec.epoch ~= next_epoch
					or not state.equal(rec.panes, meta.panes)
				then
					rec.session = meta.session
					rec.host = meta.host
					rec.epoch = next_epoch
					if next_epoch ~= nil and next_epoch ~= "" then needs_epoch[k] = nil end
					rec.panes = meta.panes
					changed = true
				end
			end
		end
	end
	if changed then persist_folds(window or current_window) end
end

-- Verify persisted cold-start records against live tabs/panes AND host VM epoch
-- before exposing them via folded(). Never prune records solely by absence
-- (bootstrap tabs or disconnected remote hosts can temporarily omit live tabs).
function M.reconcile(
	tabs: { any },
	panes: { any },
	sessions: { any }?,
	hosts: { any }?,
	window: string?,
	host_epochs: { [string]: string }?
): (boolean, { number })
	if next(pending_folds) == nil and next(folded_tabs) == nil then return false, {} end
	local tab_by_key: { [string]: any } = {}
	local panes_by_key: { [string]: { any } } = {}
	for _, t in tabs do
		if type(t) == "table" and type(t.id) == "number" then
			local k = tostring(t.id)
			tab_by_key[k] = t
			panes_by_key[k] = {}
		end
	end
	for _, p in panes do
		if type(p) == "table" and type(p.tab) == "number" then
			local bucket = panes_by_key[tostring(p.tab)]
			if bucket then table.insert(bucket, p) end
		end
	end
	local active_changed = false
	local persist_dirty = false
	local rejected_epoch_tabs: { number } = {}

	for k, rec in table.clone(pending_folds) do
		local tab = tab_by_key[k]
		if tab then
			local tab_panes = panes_by_key[k]
			local tab_host = resolve_host(tab.session, sessions, hosts)
			local host_epoch = if tab_host and host_epochs then host_epochs[tab_host] else nil
			local verdict, reason = match_pending(rec, tab, tab_panes, tab_host, host_epoch)
			if verdict == "match" then
				pending_folds[k] = nil
				local refreshed = capture_panes(tab.id, tab_panes)
				if #refreshed > 0 and not state.equal(rec.panes, refreshed) then
					rec.panes = refreshed
					persist_dirty = true
				end
				folded_tabs[k] = rec
				active_changed = true
			elseif verdict == "reject" then
				pending_folds[k] = nil
				persist_dirty = true
				if reason == "epoch" then table.insert(rejected_epoch_tabs, tab.id) end
			end
		end
	end

	for k, rec in table.clone(folded_tabs) do
		local tab = tab_by_key[k]
		if tab then
			local tab_panes = panes_by_key[k]
			local tab_host = resolve_host(tab.session, sessions, hosts)
			local host_epoch = if tab_host and host_epochs then host_epochs[tab_host] else nil
			if not match_active(rec, tab, tab_panes, tab_host, host_epoch, needs_epoch[k] == true) then
				folded_tabs[k] = nil
				needs_epoch[k] = nil
				active_changed = true
				persist_dirty = true
			end
		end
	end

	if persist_dirty then persist_folds(window or current_window) end
	return active_changed, rejected_epoch_tabs
end

-- Reload restores in-flight active folds and preserves pending remote folds from
-- the one-shot handoff. Without a handoff (or on cold start), persisted records
-- are always staged into pending_folds until reconcile() verifies host epoch.
function M.take_folds(window: string, reload: boolean)
	current_window = window
	folded_tabs = {}
	pending_folds = {}
	needs_epoch = {}
	local handoff_key = FOLD_HANDOFF_PREFIX .. window
	local handoff_ok, handoff = pcall(tern.kv.get, handoff_key)
	if handoff_ok and handoff ~= nil then pcall(tern.kv.set, handoff_key, nil) end
	local store_key = FOLD_STATE_PREFIX .. window
	local saved_ok, saved = pcall(tern.kv.get, store_key)
	local dropped = false

	if reload and handoff_ok and type(handoff) == "table" then
		if handoff._v == 2 then
			if type(handoff.active) == "table" then
				for k, raw in handoff.active do
					local rec = if type(k) == "string" and tonumber(k) ~= nil then valid_fold(raw) else nil
					if rec then
						folded_tabs[k] = rec
						needs_epoch[k] = true
					end
				end
			end
			if type(handoff.pending) == "table" then
				for k, raw in handoff.pending do
					local rec = if type(k) == "string" and tonumber(k) ~= nil then valid_fold(raw) else nil
					if rec and has_identity(rec) and folded_tabs[k] == nil then pending_folds[k] = rec end
				end
			end
		else
			-- Legacy flat handoff map from an earlier version (one-shot reload only).
			for k, raw in handoff do
				local rec = if type(k) == "string" and tonumber(k) ~= nil then valid_fold(raw) else nil
				if rec then
					folded_tabs[k] = rec
					needs_epoch[k] = true
				end
			end
		end
	end

	-- Stage persistent records into pending_folds (never blindly into folded_tabs).
	if saved_ok and type(saved) == "table" then
		for k, raw in saved do
			if folded_tabs[k] == nil and pending_folds[k] == nil then
				local rec = if type(k) == "string" and tonumber(k) ~= nil then valid_fold(raw) else nil
				if rec and has_identity(rec) then
					pending_folds[k] = rec
				else
					dropped = true
				end
			end
		end
	end

	if dropped then persist_folds(window) end
end

function M.save_folds(window: string)
	current_window = window
	if next(folded_tabs) or next(pending_folds) then
		pcall(tern.kv.set, FOLD_HANDOFF_PREFIX .. window, {
			_v = 2,
			active = folded_tabs,
			pending = pending_folds,
		})
	else
		pcall(tern.kv.set, FOLD_HANDOFF_PREFIX .. window, nil)
	end
	persist_folds(window)
end

function M.unmount()
	local previous = mounted
	cancel_validation()
	pending_render = nil
	pixels_loaded = false
	if not previous then return end
	mounted, last_model, pixels, cached_frames = nil, nil, nil, nil
	table.clear(verified_pixels)
	table.clear(verified_frames)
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

local function build_local_model(rows: { any }, feishu_sessions: number, active_tasks: number): (any, any)
	local model = { bots = rows, feishu = feishu_sessions, tasks = active_tasks }
	-- The host can recreate a native mount using its latest model after a
	-- reconnect. Include only each Bot's currently active verified base/expression
	-- frames (never the full 9-frame bank), without rereading or comparing raw hex.
	local active_pixels: { [string]: string }? = nil
	if pixels then
		local out: { [string]: string } = {}
		local any_base = false
		for _, row in rows do
			if row.frame_a == "base" and pixels[row.name] then
				out[row.name] = pixels[row.name]
				any_base = true
			end
		end
		if any_base then active_pixels = out end
	end
	local active_frames: { [string]: { [string]: string } }? = nil
	if cached_frames then
		local out: { [string]: { [string]: string } } = {}
		local any_frame = false
		for _, row in rows do
			local bot_frames = cached_frames[row.name]
			if bot_frames then
				local pair: { [string]: string } = {}
				local has_pair = false
				if row.frame_a and row.frame_a ~= "base" and bot_frames[row.frame_a] then
					pair[row.frame_a] = bot_frames[row.frame_a]
					has_pair = true
				end
				if row.frame_b and bot_frames[row.frame_b] then
					pair[row.frame_b] = bot_frames[row.frame_b]
					has_pair = true
				end
				if has_pair then
					out[row.name] = pair
					any_frame = true
				end
			end
		end
		if any_frame then active_frames = out end
	end
	local local_model = if active_pixels or active_frames then table.clone(model) else model
	if active_pixels then local_model.pixels = active_pixels end
	if active_frames then local_model.frames = active_frames end
	return model, local_model
end

local function run_validation_tick(target: { tab: number, id: string })
	local job = pending_render
	if not job then return end
	local budget: Budget = { left = MAX_CHECKS_PER_TICK, pending = false }
	local resolved_rows = {}
	for i, base_row in job.rows do
		local row = table.clone(base_row)
		local frame_a, frame_b = resolve_frames(row.name, row.status, row.incoming, row.outgoing, budget)
		row.frame_a = frame_a
		row.frame_b = frame_b
		resolved_rows[i] = row
	end
	local model, local_model = build_local_model(resolved_rows, job.feishu, job.tasks)
	if not state.equal(last_model, model) then
		tern.ui.update(target.id, local_model)
		last_model = model
	end
	if budget.pending then return true end
	pending_render = nil
	return false
end

local function schedule_validation()
	if validate_timer or not mounted or not pending_render then return end
	if type(tern.timer) ~= "function" then return end
	local gen = validate_gen
	local target = mounted
	validate_timer = tern.timer(VALIDATE_TICK_MS, function()
		if gen ~= validate_gen or mounted ~= target then return end
		validate_timer = nil
		if run_validation_tick(target) then schedule_validation() end
	end)
end

-- Decouple bounded pixel cache read/decode from cold mount and roster_items's bot.json reads.
local function schedule_pixel_load()
	if pixels_loaded or load_timer or not mounted then return end
	if type(tern.timer) ~= "function" then return end
	local gen = validate_gen
	local target = mounted
	load_timer = tern.timer(0, function()
		if gen ~= validate_gen or mounted ~= target then return end
		load_timer = nil
		pixels_loaded = true
		pixels, cached_frames = local_pixels()
		if pending_render and run_validation_tick(target) then schedule_validation() end
	end)
end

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
	local defer_load = false
	if not mounted then
		cancel_validation()
		pending_render = nil
		table.clear(verified_pixels)
		table.clear(verified_frames)
		pixels, cached_frames = nil, nil
		if type(tern.timer) == "function" then
			pixels_loaded = false
			defer_load = true
		else
			pixels_loaded = true
			pixels, cached_frames = local_pixels()
		end
	end
	local budget: Budget = { left = MAX_CHECKS_PER_TICK, pending = false }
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
		local status = if group then group.status else "offline"
		local incoming = group and group["in"]
		local outgoing = group and group.out
		local frame_a, frame_b = nil, nil
		if pixels_loaded then
			frame_a, frame_b = resolve_frames(item.name, status, incoming, outgoing, budget)
		end
		table.insert(rows, {
			name = item.name,
			role = item.role,
			status = status,
			selected = group and group.selected,
			incoming = incoming,
			outgoing = outgoing,
			phase = avatar_phase(item.name),
			frame_a = frame_a,
			frame_b = frame_b,
			sessions = if group then group.sessions else {},
		})
	end
	if defer_load or not pixels_loaded or budget.pending then
		pending_render = { rows = rows, feishu = feishu_sessions, tasks = active_tasks }
	else
		pending_render = nil
		cancel_validation()
	end
	local model, local_model = build_local_model(rows, feishu_sessions, active_tasks)
	if not state.equal(last_model, model) then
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
					cancel_validation()
					pending_render = nil
					pixels_loaded = false
					mounted, last_model, pixels, cached_frames = nil, nil, nil, nil
					table.clear(verified_pixels)
					table.clear(verified_frames)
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
	if not pixels_loaded then
		schedule_pixel_load()
	elseif budget.pending then
		schedule_validation()
	end
end

return M
