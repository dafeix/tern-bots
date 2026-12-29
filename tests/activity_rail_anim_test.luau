--!strict
local fs = require("@lune/fs")
local mock = require("./mock_tern")

local SIZE = 42
local LEGACY_SIZE = 30
local PIXEL_BYTES = SIZE * SIZE * 8
local LEGACY_PIXEL_BYTES = LEGACY_SIZE * LEGACY_SIZE * 8
local MAX_CANVAS_ITEMS = 34000

local function noisy_hex(seed: number, size: number?): string
	local s = size or SIZE
	local parts = {}
	for i = 0, s * s - 1 do
		local r = (seed * 37 + i * 17) % 256
		local g = (seed * 13 + i * 53) % 256
		local b = (seed * 29 + i * 11) % 256
		table.insert(parts, string.format("%02x%02x%02xff", r, g, b))
	end
	return table.concat(parts)
end

local function count_canvas_items(ops: any): number
	local total = 0
	for _, op in ipairs(ops) do
		total += 1
		if op[1] == "clip" then
			total += count_canvas_items(op[6])
		elseif op[1] == "transform" then
			total += count_canvas_items(op[3])
		end
	end
	return total
end

local function solid(tag: string, size: number?): string
	local s = size or SIZE
	return string.rep(tag, s * s)
end

local HOME = "/mock home"
local PIXEL_PATH = HOME .. "/Library/Application Support/Tern Bots Local/activity-pixels-v1.json"
local EXPRS = { "blink", "work-1", "work-2", "wait-1", "wait-2", "done-1", "done-2", "talk", "error" }

local mounts: { [string]: any } = {}
local updates: { any } = {}
local timers: { { fn: () -> (), cancelled: boolean } } = {}
local stale_timers: { () -> () } = {}
local fake_now = 0
local api: any = table.clone(mock.api)
api.runtime = { os = "macos" }
api.now = function(): number return fake_now end
api.kv = {
	get = function(key: string) return mock.kv[key] end,
	set = function(key: string, value: any) mock.kv[key] = value end,
}
api.ui = {
	mount = function(id: string, spec: any) mounts[id] = spec end,
	update = function(id: string, model: any) table.insert(updates, { id = id, model = model }) end,
	unmount = function(id: string) mounts[id] = nil end,
}
api.timer = function(_ms: number, fn: () -> ())
	local entry = { fn = fn, cancelled = false }
	table.insert(timers, entry)
	return {
		cancel = function()
			entry.cancelled = true
			table.insert(stale_timers, fn)
		end,
	}
end
-- selene: allow(incorrect_standard_library_use)
tern = api

local function drain_timers(limit: number?): number
	local steps = 0
	local max_steps = limit or 40
	while #timers > 0 and steps < max_steps do
		local entry = table.remove(timers, 1) :: { fn: () -> (), cancelled: boolean }
		if not entry.cancelled then
			entry.fn()
			steps += 1
		end
	end
	return steps
end

local function latest_model(mount_spec: any): any
	if #updates > 0 then return updates[#updates].model end
	return mount_spec.model
end

local activity = require("../blocks/activity-window")
local activity_ui = require("../blocks/activity-ui")

local function seed_bots(names: { string })
	mock.directories[HOME .. "/bots"] = table.clone(names)
	for _, name in ipairs(names) do
		local dir = HOME .. "/bots/" .. name
		mock.directories[dir] = { "SOUL.md", "bot.json" }
		mock.files[dir .. "/SOUL.md"] = "# " .. name
		mock.files[dir .. "/bot.json"] = "{}"
	end
end

local function make_full_cache(names: { string }): any
	local pixels, frames = {}, {}
	for i, name in ipairs(names) do
		local base = string.format("%02x1020ff", i)
		pixels[name] = solid(base)
		local map = {}
		for j, expr in ipairs(EXPRS) do
			map[expr] = string.format("%02x%02x40ff", i, j * 20):rep(SIZE * SIZE)
		end
		frames[name] = map
	end
	return { pixels = pixels, frames = frames }
end

local function find_row(model: any, name: string): any
	for _, r in ipairs(model.bots) do
		if r.name == name then return r end
	end
	return nil
end

local function snapshot(live: { any }, intercom: { [string]: any }?): any
	return {
		nav = {},
		feishu = {},
		live = live,
		intercom = intercom or {},
		focused_pane = if live[1] then live[1].pane else nil,
	}
end

local function make_ui_spy()
	local canvases: { [string]: number } = {}
	local canvas_ops: { [string]: any } = {}
	local retained_items: { [string]: number } = {}
	local removed: { string } = {}
	local classes: { [string]: string } = {}
	local parents: { [string]: string } = {}
	local after_queue: { () -> () } = {}
	local peak_items = 0
	local function total_retained(): number
		local sum = 0
		for _, n in retained_items do
			sum += n
		end
		return sum
	end
	local ui: any = {
		el = function(key: string, parent: string) parents[key] = parent end,
		text = function() end,
		attr = function() end,
		classes = function(key: string, value: string) classes[key] = value end,
		bind = function() end,
		shortcut = function() end,
		icon = function() end,
		insert = function() end,
		layer = function() end,
		anchor = function() end,
		menu = function() end,
		send = function() end,
		cancel = function() end,
		remove = function(key: string)
			table.insert(removed, key)
			retained_items[key] = nil
			local prefix = key .. ":"
			for rk in table.clone(retained_items) do
				if rk:sub(1, #prefix) == prefix then retained_items[rk] = nil end
			end
		end,
		canvas = function(key: string, ops: any)
			canvases[key] = (canvases[key] or 0) + 1
			canvas_ops[key] = ops
			retained_items[key] = count_canvas_items(ops)
			local cur = total_retained()
			if cur > peak_items then peak_items = cur end
		end,
		after = function(_ms: number, fn: () -> ()) table.insert(after_queue, fn) end,
	}
	local function drain(limit: number?): number
		local steps = 0
		local max_steps = limit or 200
		while #after_queue > 0 and steps < max_steps do
			local fn = table.remove(after_queue, 1) :: () -> ()
			fn()
			steps += 1
		end
		return steps
	end
	return {
		ui = ui,
		canvases = canvases,
		canvas_ops = canvas_ops,
		retained_items = retained_items,
		total_retained = total_retained,
		peak_items = function(): number return peak_items end,
		removed = removed,
		classes = classes,
		parents = parents,
		queue = after_queue,
		drain = drain,
	}
end

-- 1. All states map to the exact same expression frame pairs as blocks/panel.luau, with 10 Bots capacity.
local ten_bots = {}
for i = 1, 10 do
	table.insert(ten_bots, string.format("bot-%02d", i))
end
seed_bots(ten_bots)
mock.files[PIXEL_PATH] = mock.encode(make_full_cache(ten_bots))

local live = {
	{ pane = 1, bot = "bot-01", cwd = "/w", state = "idle" },
	{ pane = 2, bot = "bot-02", cwd = "/w", state = "working" },
	{ pane = 3, bot = "bot-03", cwd = "/w", state = "waiting_input" },
	{ pane = 4, bot = "bot-04", cwd = "/w", state = "idle", unread = "done" },
	{ pane = 5, bot = "bot-05", cwd = "/w", state = "idle", unread = "failed" },
	{ pane = 6, bot = "bot-06", cwd = "/w", state = "exited" },
	{ pane = 7, bot = "bot-07", cwd = "/w", state = "working" },
	{ pane = 8, bot = "bot-08", cwd = "/w", state = "idle" },
}
local ic = {
	["7"] = { dir = "out", peer = "bot-08", peer_pane = 8 },
	["8"] = { dir = "in", peer = "bot-07", peer_pane = 7 },
}
activity.render(1, snapshot(live, ic), function() end, function() end)
local mount_id, mount_spec = next(mounts)
assert(mount_id ~= nil and mount_spec ~= nil, "expected initial mount")
-- Cold mount defers pixel cache load to its own timer callback so it never contends with bot.json reads.
assert(mount_spec.model.pixels == nil and mount_spec.model.frames == nil, "cold mount must defer pixel load")
assert(#timers == 1, "expected single pixel-load timer on cold mount")
-- First timer tick loads cache and validates <= 8 images, deferring remaining bots.
local first_tick = drain_timers(1)
assert(first_tick == 1)
local after_load = latest_model(mount_spec)
local initial_validated = 0
for _, r in ipairs(after_load.bots) do
	if r.frame_a ~= nil then
		initial_validated += 1
	end
	if r.frame_b ~= nil then
		initial_validated += 1
	end
end
assert(initial_validated <= 8, "first validation tick exceeded 8-image budget: " .. tostring(initial_validated))
assert(#timers == 1, "expected single continuation timer for deferred validation")
local val_ticks = drain_timers(10)
assert(val_ticks >= 1, "expected async validation tick to finish remaining 10-bot frames")
local m = latest_model(mount_spec)
table.clear(updates)
assert(find_row(m, "bot-01").frame_a == "base" and find_row(m, "bot-01").frame_b == "blink")
assert(find_row(m, "bot-02").frame_a == "work-1" and find_row(m, "bot-02").frame_b == "work-2")
assert(find_row(m, "bot-03").frame_a == "wait-1" and find_row(m, "bot-03").frame_b == "wait-2")
assert(find_row(m, "bot-04").frame_a == "done-1" and find_row(m, "bot-04").frame_b == "done-2")
assert(find_row(m, "bot-05").frame_a == "error" and find_row(m, "bot-05").frame_b == nil)
assert(find_row(m, "bot-06").frame_a == "error" and find_row(m, "bot-06").frame_b == nil)
assert(find_row(m, "bot-07").frame_a == "base" and find_row(m, "bot-07").frame_b == "talk")
assert(find_row(m, "bot-08").frame_a == "base" and find_row(m, "bot-08").frame_b == "talk")
assert(find_row(m, "bot-09").frame_a == "base" and find_row(m, "bot-09").frame_b == nil)
assert(find_row(m, "bot-10").frame_a == "base" and find_row(m, "bot-10").frame_b == nil)

-- Model sends only currently active expression frames, never the whole 9-frame bank.
local active_frame_count = 0
for _, map in m.frames do
	for expr in map do
		active_frame_count += 1
		assert(expr ~= "base")
	end
end
assert(
	active_frame_count == 11,
	"expected only 11 active expr frames for 10 bots, got " .. tostring(active_frame_count)
)
-- No pixel data leaks into KV.
for k in mock.kv do
	assert(not tostring(k):find("pixel", 1, true) and not tostring(k):find("frame", 1, true), "pixels leaked to KV")
end

-- Unchanged snapshot produces zero disk reads and zero tern.ui.update calls.
local reads_before = mock.read_counts[PIXEL_PATH] or 0
activity.render(1, snapshot(live, ic), function() end, function() end)
assert(#updates == 0, "unchanged snapshot must not call tern.ui.update")
assert((mock.read_counts[PIXEL_PATH] or 0) == reads_before, "snapshot must not reread local pixel cache")

-- 2. activity-ui paints incrementally (1 canvas per timer), preserves rings/badges/order, and skips unchanged bots.
local spy = make_ui_spy()
activity_ui.mount(spy.ui, m)
assert(next(spy.canvases) == nil, "mount must keep canvas painting outside mount budget")
assert(#spy.queue == 1, "expected single serialized paint callback")
local steps = spy.drain(40)
assert(steps == 16, "expected 10 base/frame_a + 6 frame_b = 16 single-canvas ticks, got " .. tostring(steps))
assert(spy.classes["bot:bot-02"]:find("st%-working") ~= nil, "working state class preserved")
assert(spy.classes["bot:bot-02"]:find("av%-p%d") ~= nil, "phase class applied")
assert(spy.parents["bot:bot-02:ring"] == "bot:bot-02", "status ring preserved")
assert(spy.parents["bot:bot-02:status"] == "bot:bot-02", "status dot preserved")
assert(spy.parents["bot:bot-02:photo"] == "bot:bot-02:stage", "frame A lives inside animated stage")
assert(spy.parents["bot:bot-02:photo-b"] == "bot:bot-02:stage", "frame B lives inside animated stage")
assert(spy.canvases["bot:bot-01:photo"] == 1 and spy.canvases["bot:bot-01:photo-b"] == 1)
-- Verify 42×42 canvas wraps runs in transform 30/42 inside a 30×30 radius=8 clip.
local ops_42 = spy.canvas_ops["bot:bot-02:photo"]
assert(type(ops_42) == "table" and #ops_42 == 1)
local clip_42 = ops_42[1]
assert(clip_42[1] == "clip" and clip_42[2] == 0 and clip_42[3] == 0 and clip_42[4] == 30 and clip_42[5] == 30)
assert(clip_42.radius == 8)
local xform_42 = clip_42[6][1]
assert(xform_42[1] == "transform")
local expected_scale = 30 / 42
assert(
	math.abs(xform_42[2][1] - expected_scale) < 1e-6
		and xform_42[2][2] == 0
		and xform_42[2][3] == 0
		and math.abs(xform_42[2][4] - expected_scale) < 1e-6
		and xform_42[2][5] == 0
		and xform_42[2][6] == 0
)
assert(#xform_42[3] == 42, "expected 42 horizontal runs for solid 42×42 image, got " .. tostring(#xform_42[3]))
assert(xform_42[3][1][4] == 42, "expected run width 42")

-- Change only bot-01 from idle -> exited: only bot-01 repaints frame A (error) and drops frame B; bots 02..10 untouched.
local live2 = table.clone(live)
live2[1] = { pane = 1, bot = "bot-01", cwd = "/w", state = "exited" }
activity.render(1, snapshot(live2, ic), function() end, function() end)
assert(#updates == 1, "single bot change should send one update")
assert((mock.read_counts[PIXEL_PATH] or 0) == reads_before, "update must not reread pixel cache")
local before_b1 = spy.canvases["bot:bot-01:photo"]
local before_b2 = spy.canvases["bot:bot-02:photo"]
local before_b2_b = spy.canvases["bot:bot-02:photo-b"]
activity_ui.update(spy.ui, updates[1].model)
assert(table.find(spy.removed, "bot:bot-01:photo-b") ~= nil, "exited bot must drop blink overlay")
local delta_steps = spy.drain(10)
assert(delta_steps == 1, "only changed bot's frame A should repaint, got " .. tostring(delta_steps))
assert(spy.canvases["bot:bot-01:photo"] == before_b1 + 1)
assert(spy.canvases["bot:bot-02:photo"] == before_b2 and spy.canvases["bot:bot-02:photo-b"] == before_b2_b)

-- 3. Old v1 cache (30×30 pixels only, no frames) stays compatible and paints at scale=1 without monogram fallback.
activity.unmount()
table.clear(updates)
mock.files[PIXEL_PATH] = mock.encode({ pixels = { ["bot-01"] = solid("abcdef11", LEGACY_SIZE) } })
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local old_spec = { model = latest_model(select(2, next(mounts))) }
local r_old = find_row(old_spec.model, "bot-01")
assert(r_old.frame_a == "base" and r_old.frame_b == nil, "old v1 cache must fall back to static base")
assert(old_spec.model.frames == nil)
local old_spy = make_ui_spy()
activity_ui.mount(old_spy.ui, old_spec.model)
assert(old_spy.drain(20) == 1, "expected legacy 30×30 base avatar to paint")
local ops_30 = old_spy.canvas_ops["bot:bot-01:photo"]
assert(ops_30[1][1] == "clip" and ops_30[1][4] == 30 and ops_30[1][5] == 30 and ops_30[1].radius == 8)
assert(ops_30[1][6][1][1] == "rect", "legacy 30×30 canvas must draw rects directly at scale 1")
assert(#ops_30[1][6] == 30 and ops_30[1][6][1][4] == 30)

-- 3b. Mixed caches: 30×30 base + 60×60 B and reverse 60×60 base + 30×30 B paint each slot at its own scale.
activity.unmount()
mock.files[PIXEL_PATH] = mock.encode({
	pixels = { ["bot-01"] = solid("abcdef11", LEGACY_SIZE) },
	frames = { ["bot-01"] = { ["work-2"] = solid("11aa22ff", SIZE) } },
})
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local mix_spec = { model = latest_model(select(2, next(mounts))) }
local r_mix = find_row(mix_spec.model, "bot-01")
assert(r_mix.frame_a == "base" and r_mix.frame_b == "work-2")
local mix_spy = make_ui_spy()
activity_ui.mount(mix_spy.ui, mix_spec.model)
assert(mix_spy.drain(20) == 2)
assert(mix_spy.canvas_ops["bot:bot-01:photo"][1][6][1][1] == "rect")
assert(mix_spy.canvas_ops["bot:bot-01:photo-b"][1][6][1][1] == "transform")

activity.unmount()
mock.files[PIXEL_PATH] = mock.encode({
	pixels = { ["bot-01"] = solid("abcdef11", SIZE) },
	frames = { ["bot-01"] = { ["work-2"] = solid("11aa22ff", LEGACY_SIZE) } },
})
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local rev_spec = { model = latest_model(select(2, next(mounts))) }
local r_rev = find_row(rev_spec.model, "bot-01")
assert(r_rev.frame_a == "base" and r_rev.frame_b == "work-2")
local rev_spy = make_ui_spy()
activity_ui.mount(rev_spy.ui, rev_spec.model)
assert(rev_spy.drain(20) == 2)
assert(rev_spy.canvas_ops["bot:bot-01:photo"][1][6][1][1] == "transform")
assert(rev_spy.canvas_ops["bot:bot-01:photo-b"][1][6][1][1] == "rect")

-- 4. Bad / corrupt / unknown / wrong-size / rejected-60×60 expression frames fall back to static base without crashing.
activity.unmount()
mock.files[PIXEL_PATH] = mock.encode({
	pixels = { ["bot-01"] = solid("112233ff") },
	frames = {
		["bot-01"] = {
			["work-1"] = "NOT-VALID-HEX",
			["work-2"] = solid("aabbccff", 60),
			["bogus"] = solid("445566ff"),
		},
	},
})
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local bad_spec = { model = latest_model(select(2, next(mounts))) }
local r_bad = find_row(bad_spec.model, "bot-01")
assert(r_bad.frame_a == "base" and r_bad.frame_b == nil, "corrupt frames must fall back to static base")
assert(bad_spec.model.frames == nil)

-- 5. Partial frame cache: missing work-1 falls back to base while valid work-2 still animates.
activity.unmount()
mock.files[PIXEL_PATH] = mock.encode({
	pixels = { ["bot-01"] = solid("112233ff") },
	frames = { ["bot-01"] = { ["work-2"] = solid("998877ff") } },
})
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local part_spec = { model = latest_model(select(2, next(mounts))) }
local r_part = find_row(part_spec.model, "bot-01")
assert(
	r_part.frame_a == "base" and r_part.frame_b == "work-2",
	"missing frame A falls back to base while keeping frame B"
)

-- 5b. 32 Bots entering working at once (64 frames): budgeted async validation completes cleanly, and unmount cancels timer safely.
activity.unmount()
table.clear(updates)
table.clear(timers)
table.clear(stale_timers)
local bots32 = {}
local live32 = {}
for i = 1, 32 do
	local name = string.format("bot-%02d", i)
	table.insert(bots32, name)
	table.insert(live32, { pane = i, bot = name, cwd = "/w", state = "working" })
end
local pixels32, frames32 = {}, {}
for i, name in ipairs(bots32) do
	pixels32[name] = solid(string.format("%02x1020ff", i))
	frames32[name] = {
		["work-1"] = solid(string.format("%02x3040ff", i)),
		["work-2"] = solid(string.format("%02x5060ff", i)),
	}
end
seed_bots(bots32)
fake_now += 10000
mock.files[PIXEL_PATH] = mock.encode({ pixels = pixels32, frames = frames32 })
activity.render(1, snapshot(live32), function() end, function() end)
local _, spec32 = next(mounts)
assert(spec32.model.pixels == nil and spec32.model.frames == nil, "32-bot cold mount must defer pixel load")
assert(#timers == 1, "expected single pixel-load timer for 32-bot mount")
drain_timers(1)
local loaded32 = latest_model(spec32)
local init32 = 0
for _, r in ipairs(loaded32.bots) do
	if r.frame_a ~= nil then
		init32 += 1
	end
	if r.frame_b ~= nil then
		init32 += 1
	end
end
assert(init32 == 8, "32-bot first validation tick must validate exactly 8 images, got " .. tostring(init32))
assert(#timers == 1, "expected exactly 1 pending validation timer for 32-bot mount")
-- Unmount mid-flight cancels pending timer and stale callback is ignored.
activity.unmount()
assert(#stale_timers == 1, "unmount must cancel pending validation timer")
local updates_before_stale = #updates
stale_timers[1]()
assert(#updates == updates_before_stale, "stale timer callback must not update after unmount")
-- Re-mount and drain load tick + all 7 continuation ticks (64 / 8 = 8 ticks total).
table.clear(updates)
table.clear(timers)
activity.render(1, snapshot(live32), function() end, function() end)
local ticks32 = drain_timers(20)
assert(ticks32 == 8, "expected 1 load + 7 continuation = 8 ticks for 64 images at 8/tick, got " .. tostring(ticks32))
local final32 = latest_model(select(2, next(mounts)))
for _, r in ipairs(final32.bots) do
	assert(r.frame_a == "work-1" and r.frame_b == "work-2", "expected all 32 bots resolved: " .. r.name)
end

-- 5c. Malformed dense JSON (excess wrong-type / invalid-size / unknown keys) stops at hard scan caps without accepting bad entries.
activity.unmount()
table.clear(updates)
table.clear(timers)
local dense_pixels = {}
local dense_frames = {}
for i = 1, 400 do
	local bad_key = string.format("bad-%03d", i)
	dense_pixels[bad_key] = if i % 2 == 0 then 12345 else "short"
	local bad_map = {}
	for j = 1, 60 do
		bad_map["x" .. tostring(j)] = "bad"
	end
	dense_frames[bad_key] = bad_map
end
-- Place one bot with > 32 invalid keys and valid work-1/work-2; cap must reject/bound scan cleanly.
local mixed_bot_map = {}
for j = 1, 50 do
	mixed_bot_map["junk-" .. tostring(j)] = 999
end
dense_frames["bot-01"] = mixed_bot_map
seed_bots({ "bot-01" })
fake_now += 10000
mock.files[PIXEL_PATH] = mock.encode({ pixels = dense_pixels, frames = dense_frames })
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
drain_timers(10)
local dense_spec = { model = latest_model(select(2, next(mounts))) }
local r_dense = find_row(dense_spec.model, "bot-01")
assert(r_dense.frame_a == nil and r_dense.frame_b == nil, "malformed dense JSON must not accept invalid entries")
assert(dense_spec.model.pixels == nil and dense_spec.model.frames == nil)

-- 5d. UI rejection of equal-length invalid hex: clears old A/B, falls back to base, blocks B, and avoids re-enqueueing.
local bad_hex_a = string.rep("z", PIXEL_BYTES)
local bad_hex_b = string.rep("Z", PIXEL_BYTES)
local good_base = solid("112233ff")
local good_a = solid("445566ff")
local good_b = solid("778899ff")
local good_b2 = solid("aabbccff")
local ui_spy = make_ui_spy()
local m_good = {
	bots = {
		{ name = "bot-01", status = "working", phase = 0, frame_a = "work-1", frame_b = "work-2", sessions = {} },
	},
	feishu = 0,
	tasks = 0,
	pixels = { ["bot-01"] = good_base },
	frames = { ["bot-01"] = { ["work-1"] = good_a, ["work-2"] = good_b } },
}
activity_ui.mount(ui_spy.ui, m_good)
assert(ui_spy.drain(10) == 2)
assert(ui_spy.canvases["bot:bot-01:photo"] == 1 and ui_spy.canvases["bot:bot-01:photo-b"] == 1)

-- Update with equal-length bad A ("done-1"), valid B ("done-2"), and valid base.
table.clear(ui_spy.removed)
local m_bad_a = {
	bots = {
		{ name = "bot-01", status = "done", phase = 0, frame_a = "done-1", frame_b = "done-2", sessions = {} },
	},
	feishu = 0,
	tasks = 0,
	pixels = { ["bot-01"] = good_base },
	frames = { ["bot-01"] = { ["done-1"] = bad_hex_a, ["done-2"] = good_b2 } },
}
activity_ui.update(ui_spy.ui, m_bad_a)
-- Tick 1 rejects bad A, removes old A and old B, cancels done-2, and queues fallback base.
assert(ui_spy.drain(1) == 1)
assert(table.find(ui_spy.removed, "bot:bot-01:photo") ~= nil, "bad A must remove old A")
assert(table.find(ui_spy.removed, "bot:bot-01:photo-b") ~= nil, "bad A must remove old B")
assert(ui_spy.canvases["bot:bot-01:photo-b"] == 1, "bad A must block painting done-2")
-- Tick 2 paints fallback base and drains completely (done-2 never painted).
assert(ui_spy.drain(10) == 1, "expected only fallback base tick after bad A rejection")
assert(ui_spy.canvases["bot:bot-01:photo"] == 2, "expected fallback base to paint")
assert(ui_spy.canvases["bot:bot-01:photo-b"] == 1, "valid B must remain blocked after bad A")
-- Subsequent update with the same bad A must NOT re-enqueue bad A or B.
activity_ui.update(ui_spy.ui, m_bad_a)
assert(ui_spy.drain(10) == 0, "subsequent update must not re-enqueue rejected bad A")

-- Bad A when base is also unavailable/bad: clears old A, restores monogram, blocks B, no re-enqueue.
local m_bad_base_spy = make_ui_spy()
activity_ui.mount(m_bad_base_spy.ui, m_good)
assert(m_bad_base_spy.drain(10) == 2)
table.clear(m_bad_base_spy.removed)
local m_bad_base = {
	bots = {
		{ name = "bot-01", status = "idle", phase = 0, frame_a = "base", frame_b = "blink", sessions = {} },
	},
	feishu = 0,
	tasks = 0,
	pixels = { ["bot-01"] = bad_hex_a },
	frames = { ["bot-01"] = { ["blink"] = good_b2 } },
}
activity_ui.update(m_bad_base_spy.ui, m_bad_base)
assert(m_bad_base_spy.drain(10) == 1, "bad base rejection must not paint blink B")
assert(table.find(m_bad_base_spy.removed, "bot:bot-01:photo") ~= nil)
assert(table.find(m_bad_base_spy.removed, "bot:bot-01:photo-b") ~= nil)
assert(m_bad_base_spy.canvases["bot:bot-01:photo-b"] == 1)
activity_ui.update(m_bad_base_spy.ui, m_bad_base)
assert(m_bad_base_spy.drain(10) == 0, "subsequent update must not re-enqueue rejected bad base")

-- Bad B (equal-length invalid hex): clears old B, leaves valid A intact, drains, does not re-enqueue, recovers on fixed hex.
local b_spy = make_ui_spy()
activity_ui.mount(b_spy.ui, m_good)
assert(b_spy.drain(10) == 2)
table.clear(b_spy.removed)
local m_bad_b = {
	bots = {
		{ name = "bot-01", status = "working", phase = 0, frame_a = "work-1", frame_b = "talk", sessions = {} },
	},
	feishu = 0,
	tasks = 0,
	pixels = { ["bot-01"] = good_base },
	frames = { ["bot-01"] = { ["work-1"] = good_a, ["talk"] = bad_hex_b } },
}
activity_ui.update(b_spy.ui, m_bad_b)
assert(b_spy.drain(10) == 1)
assert(table.find(b_spy.removed, "bot:bot-01:photo-b") ~= nil, "bad B must remove old B")
assert(b_spy.canvases["bot:bot-01:photo"] == 1, "bad B must leave valid A untouched")
assert(b_spy.canvases["bot:bot-01:photo-b"] == 1, "bad B must not draw invalid B")
activity_ui.update(b_spy.ui, m_bad_b)
assert(b_spy.drain(10) == 0, "subsequent update must not re-enqueue rejected bad B")
-- Fixed valid hex for the same frame_b ("talk") recovers cleanly.
local m_fixed_b = {
	bots = {
		{ name = "bot-01", status = "working", phase = 0, frame_a = "work-1", frame_b = "talk", sessions = {} },
	},
	feishu = 0,
	tasks = 0,
	pixels = { ["bot-01"] = good_base },
	frames = { ["bot-01"] = { ["work-1"] = good_a, ["talk"] = good_b2 } },
}
activity_ui.update(b_spy.ui, m_fixed_b)
assert(b_spy.drain(10) == 1)
assert(b_spy.canvases["bot:bot-01:photo-b"] == 2, "fixed valid hex for same frame_b must recover")

-- 5e. Global MAX_CANVAS_ITEMS = 34000 budget guard: 32 worst-case noisy 42×42 bots never exceed 34000,
-- frame_a takes priority over frame_b, removing bots frees budget to reclaim deferred avatars, and no loop occurs.
local noisy_bots = {}
local noisy_pixels = {}
local noisy_frames = {}
for i = 1, 32 do
	local name = string.format("nb-%02d", i)
	local h1 = noisy_hex(i * 3, SIZE)
	local h2 = noisy_hex(i * 3 + 1, SIZE)
	noisy_pixels[name] = h1
	noisy_frames[name] = { ["work-1"] = h1, ["work-2"] = h2 }
	table.insert(noisy_bots, {
		name = name,
		status = "working",
		phase = i % 5,
		frame_a = "work-1",
		frame_b = "work-2",
		sessions = {},
	})
end
local m_noisy = { bots = noisy_bots, feishu = 0, tasks = 0, pixels = noisy_pixels, frames = noisy_frames }
local bud_spy = make_ui_spy()
activity_ui.mount(bud_spy.ui, m_noisy)
bud_spy.drain(200)
assert(bud_spy.peak_items() <= MAX_CANVAS_ITEMS, "budget guard peak exceeded 34000: " .. tostring(bud_spy.peak_items()))
assert(
	bud_spy.total_retained() <= MAX_CANVAS_ITEMS,
	"budget guard total exceeded 34000: " .. tostring(bud_spy.total_retained())
)
local painted_a, painted_b = 0, 0
for i = 1, 32 do
	local key = "bot:" .. string.format("nb-%02d", i)
	if bud_spy.retained_items[key .. ":photo"] then
		painted_a += 1
	end
	if bud_spy.retained_items[key .. ":photo-b"] then
		painted_b += 1
	end
end
assert(painted_a == 19, "expected 19 worst-case 42×42 frame_a (19*1766=33554<=34000), got " .. tostring(painted_a))
assert(painted_b == 0, "all frame_b must yield when frame_a saturates budget, got " .. tostring(painted_b))
-- Repeating update with identical overloaded model must NOT re-enqueue or ping-pong.
activity_ui.update(bud_spy.ui, m_noisy)
assert(bud_spy.drain(50) == 0, "overloaded budget guard must not ping-pong re-enqueue")

-- Eviction test: 18 noisy bots with frame_a + 1 bot (nb-01) with frame_b (= 19 slots = 33554).
-- Adding nb-19's frame_a must evict nb-01's frame_b so frame_a always wins.
local ev_bots = {}
local ev_pixels = {}
local ev_frames = {}
for i = 1, 18 do
	local name = string.format("ev-%02d", i)
	local h1 = noisy_hex(100 + i * 2, SIZE)
	ev_pixels[name] = h1
	ev_frames[name] = { ["work-1"] = h1, ["work-2"] = noisy_hex(100 + i * 2 + 1, SIZE) }
	table.insert(ev_bots, {
		name = name,
		status = "working",
		phase = 0,
		frame_a = "work-1",
		frame_b = if i == 1 then "work-2" else nil,
		sessions = {},
	})
end
local ev_spy = make_ui_spy()
activity_ui.mount(ev_spy.ui, { bots = ev_bots, feishu = 0, tasks = 0, pixels = ev_pixels, frames = ev_frames })
assert(ev_spy.drain(50) == 19)
assert(ev_spy.retained_items["bot:ev-01:photo-b"] ~= nil, "ev-01 frame_b should fit initially")
local ev19_name = "ev-19"
ev_pixels[ev19_name] = noisy_hex(199, SIZE)
ev_frames[ev19_name] = { ["work-1"] = noisy_hex(199, SIZE) }
table.insert(ev_bots, {
	name = ev19_name,
	status = "working",
	phase = 0,
	frame_a = "work-1",
	sessions = {},
})
local m_ev19 = { bots = ev_bots, feishu = 0, tasks = 0, pixels = ev_pixels, frames = ev_frames }
activity_ui.update(ev_spy.ui, m_ev19)
assert(ev_spy.drain(20) == 1)
assert(ev_spy.retained_items["bot:ev-19:photo"] ~= nil, "ev-19 frame_a must evict ev-01 frame_b")
assert(ev_spy.retained_items["bot:ev-01:photo-b"] == nil, "ev-01 frame_b must be evicted")
assert(ev_spy.peak_items() <= MAX_CANVAS_ITEMS)
-- Repeat update must not ping-pong ev-01 frame_b back in.
activity_ui.update(ev_spy.ui, m_ev19)
assert(ev_spy.drain(20) == 0, "evicted frame_b must not ping-pong re-enqueue")
-- Removing ev-19 frees budget; next update reclaims ev-01's frame_b cleanly.
table.remove(ev_bots)
activity_ui.update(ev_spy.ui, { bots = ev_bots, feishu = 0, tasks = 0, pixels = ev_pixels, frames = ev_frames })
assert(ev_spy.drain(20) == 1, "freed budget must allow reclaiming ev-01 frame_b")
assert(ev_spy.retained_items["bot:ev-01:photo-b"] ~= nil)
assert(ev_spy.total_retained() <= MAX_CANVAS_ITEMS)

-- Redraw-frees-budget test: 19 noisy frame_a saturate budget so #20 is deferred.
-- Redrawing #01 to a solid 42×42 frame (44 items vs 1766) must automatically wake and paint #20 without changing #20's hex.
local sh_bots, sh_pixels, sh_frames = {}, {}, {}
for i = 1, 20 do
	local name = string.format("sh-%02d", i)
	local h = noisy_hex(200 + i, SIZE)
	sh_pixels[name] = h
	sh_frames[name] = { ["work-1"] = h }
	table.insert(sh_bots, { name = name, status = "working", phase = 0, frame_a = "work-1", sessions = {} })
end
local sh_spy = make_ui_spy()
activity_ui.mount(sh_spy.ui, { bots = sh_bots, feishu = 0, tasks = 0, pixels = sh_pixels, frames = sh_frames })
assert(sh_spy.drain(50) == 20)
assert(sh_spy.retained_items["bot:sh-20:photo"] == nil, "sh-20 must be deferred when 19 noisy frame_a fill budget")
-- Shrink sh-01 only (use a different frame id so shown_a ~= want_a triggers redraw). sh-20 hex is untouched.
sh_frames["sh-01"]["done-1"] = solid("22aa44ff", SIZE)
sh_bots[1] = { name = "sh-01", status = "done", phase = 0, frame_a = "done-1", sessions = {} }
activity_ui.update(sh_spy.ui, { bots = sh_bots, feishu = 0, tasks = 0, pixels = sh_pixels, frames = sh_frames })
assert(sh_spy.drain(20) == 2, "shrinking sh-01 must wake and paint deferred sh-20")
assert(sh_spy.retained_items["bot:sh-20:photo"] ~= nil, "deferred sh-20 must automatically recover on freed budget")
assert(sh_spy.total_retained() <= MAX_CANVAS_ITEMS)

-- Redraw-frees-budget test for B slot: 17 noisy frame_a + 2 noisy frame_b fill 33,554 items so 3rd frame_b is deferred.
-- Replacing 1st frame_b with a 44-item solid frame must wake and paint the 3rd frame_b without changing its hex.
local sb_bots, sb_pixels, sb_frames = {}, {}, {}
for i = 1, 17 do
	local name = string.format("sb-%02d", i)
	local ha = noisy_hex(300 + i * 2, SIZE)
	local hb = noisy_hex(300 + i * 2 + 1, SIZE)
	sb_pixels[name] = ha
	sb_frames[name] = { ["work-1"] = ha, ["work-2"] = hb }
	table.insert(sb_bots, {
		name = name,
		status = "working",
		phase = 0,
		frame_a = "work-1",
		frame_b = if i <= 3 then "work-2" else nil,
		sessions = {},
	})
end
local sb_spy = make_ui_spy()
activity_ui.mount(sb_spy.ui, { bots = sb_bots, feishu = 0, tasks = 0, pixels = sb_pixels, frames = sb_frames })
assert(sb_spy.drain(50) == 20)
assert(sb_spy.total_retained() == 33554)
assert(sb_spy.retained_items["bot:sb-01:photo-b"] == 1766)
assert(sb_spy.retained_items["bot:sb-02:photo-b"] == 1766)
assert(sb_spy.retained_items["bot:sb-03:photo-b"] == nil, "3rd frame_b must be deferred at 33554 items")
-- Replace sb-01's frame_b with a 44-item solid frame; sb-03's frame_b hex stays untouched.
sb_frames["sb-01"]["done-2"] = solid("33bb55ff", SIZE)
sb_bots[1].frame_b = "done-2"
local m_sb_shrunk = { bots = sb_bots, feishu = 0, tasks = 0, pixels = sb_pixels, frames = sb_frames }
activity_ui.update(sb_spy.ui, m_sb_shrunk)
assert(sb_spy.drain(20) == 2, "shrinking sb-01 frame_b must wake and paint deferred sb-03 frame_b")
assert(sb_spy.retained_items["bot:sb-01:photo-b"] == 44)
assert(sb_spy.retained_items["bot:sb-03:photo-b"] == 1766, "deferred 3rd frame_b must recover on B-slot budget release")
assert(sb_spy.total_retained() == 33598 and sb_spy.total_retained() <= MAX_CANVAS_ITEMS)
-- Repeat unchanged update must not ping-pong.
activity_ui.update(sb_spy.ui, m_sb_shrunk)
assert(sb_spy.drain(10) == 0, "settled B-slot recovery must not re-enqueue")

-- 6. CSS explicitly supports prefers-reduced-motion and hides frame B overlay without touching panel transitions.
local css = fs.readFile("blocks/activity.css")
assert(css:find("@media %(prefers%-reduced%-motion: reduce%)") ~= nil)
assert(css:find("%.tb%-rail%-stage") ~= nil and css:find("%.tb%-rail%-frame%-b") ~= nil)
assert(css:find("display:%s*none%s*!important") ~= nil, "reduced motion must hide frame-b overlay")
for _, name in ipairs({
	"tb-rail-expr-blink",
	"tb-rail-expr-work",
	"tb-rail-expr-wait",
	"tb-rail-expr-talk",
	"tb-rail-expr-done",
}) do
	assert(css:find(name, 1, true) ~= nil, "missing animation keyframe " .. name)
end

-- Check PIXEL_BYTES constant consistency
assert(PIXEL_BYTES == 14112 and LEGACY_PIXEL_BYTES == 7200)

print("activity_rail_anim tests: 42×42 retina, budget guard, 30×30 compat, 32-bot async validation OK")
