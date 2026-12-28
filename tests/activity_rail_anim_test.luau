--!strict
local fs = require("@lune/fs")
local mock = require("./mock_tern")

local SIZE = 30
local PIXEL_BYTES = SIZE * SIZE * 8

local function solid(tag: string): string return string.rep(tag, SIZE * SIZE) end

local HOME = "/mock home"
local PIXEL_PATH = HOME .. "/Library/Application Support/Tern Bots Local/activity-pixels-v1.json"
local EXPRS = { "blink", "work-1", "work-2", "wait-1", "wait-2", "done-1", "done-2", "talk", "error" }

local mounts: { [string]: any } = {}
local updates: { any } = {}
local api: any = table.clone(mock.api)
api.runtime = { os = "macos" }
api.kv = {
	get = function(key: string) return mock.kv[key] end,
	set = function(key: string, value: any) mock.kv[key] = value end,
}
api.ui = {
	mount = function(id: string, spec: any) mounts[id] = spec end,
	update = function(id: string, model: any) table.insert(updates, { id = id, model = model }) end,
	unmount = function(id: string) mounts[id] = nil end,
}
-- selene: allow(incorrect_standard_library_use)
tern = api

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
	local removed: { string } = {}
	local classes: { [string]: string } = {}
	local parents: { [string]: string } = {}
	local after_queue: { () -> () } = {}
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
		remove = function(key: string) table.insert(removed, key) end,
		canvas = function(key: string, _ops: any) canvases[key] = (canvases[key] or 0) + 1 end,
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
local m = mount_spec.model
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

-- 3. Old v1 cache (pixels only, no frames) falls back cleanly to static base image.
activity.unmount()
table.clear(updates)
mock.files[PIXEL_PATH] = mock.encode({ pixels = { ["bot-01"] = solid("abcdef11") } })
activity.render(
	1,
	snapshot({ { pane = 1, bot = "bot-01", cwd = "/w", state = "working" } }),
	function() end,
	function() end
)
local _, old_spec = next(mounts)
local r_old = find_row(old_spec.model, "bot-01")
assert(r_old.frame_a == "base" and r_old.frame_b == nil, "old v1 cache must fall back to static base")
assert(old_spec.model.frames == nil)

-- 4. Bad / corrupt / unknown expression frames fall back to static base without crashing.
activity.unmount()
mock.files[PIXEL_PATH] = mock.encode({
	pixels = { ["bot-01"] = solid("112233ff") },
	frames = {
		["bot-01"] = {
			["work-1"] = "NOT-VALID-HEX",
			["work-2"] = string.rep("ff", 10),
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
local _, bad_spec = next(mounts)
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
local _, part_spec = next(mounts)
local r_part = find_row(part_spec.model, "bot-01")
assert(
	r_part.frame_a == "base" and r_part.frame_b == "work-2",
	"missing frame A falls back to base while keeping frame B"
)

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
assert(PIXEL_BYTES == 7200)

print("activity_rail_anim tests: 10-bot frame bank, incremental painting, fallbacks, and reduced motion OK")
