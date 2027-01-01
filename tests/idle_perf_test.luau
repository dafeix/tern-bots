--!nonstrict
-- Targeted boundary regressions for P0 idle performance optimizations.
-- Isolated synthetic data only; touches no real jobs, windows, or user config.
local process = require("@lune/process")
local mock: any = require("./mock_tern")

local mode = process.args[1] or "all"
if mode == "all" then
	local passed_modes = 0
	for _, m in { "tasks", "panel", "window" } do
		local res = process.exec("lune", { "run", "tests/idle_perf_test.luau", m })
		if res.stdout ~= "" then print((res.stdout:gsub("%s+$", ""))) end
		if res.stderr ~= "" then print((res.stderr:gsub("%s+$", ""))) end
		assert(res.ok, "idle_perf_test failed in mode: " .. m)
		passed_modes += 1
	end
	print("idle_perf_test: all " .. tostring(passed_modes) .. " suites passed")
	return
end

local ROOT = "/mock home/bots"
local JOBS_DIR = ROOT .. "/.jobs"
local MATTERS_DIR = JOBS_DIR .. "/matters"
local IC_QUEUE_DIR = ROOT .. "/.ic-queue"
local PROFILES_FILE = ROOT .. "/profiles.json"
local DAY = 86400

local BASE_EPOCH = os.time()
local now_ms = BASE_EPOCH * 1000
local stats: { [string]: { mtime: number, size: number }? } = {}
local reads: { [string]: number } = {}
local decodes: { [string]: number } = {}
local timers: { { due: number, fn: (any?) -> (), handle: any } } = {}
local kv_get_err: { [string]: boolean } = {}
local kv_set_fail: { [string]: boolean } = {}
local kv_get_count: { [string]: number } = {}
local kv_set_count: { [string]: number } = {}
local list_count: { [string]: number } = {}

local passed = 0
local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

local function make_ui()
	local function node(kind: string, props: any, children: { any }?): any
		return { kind = kind, props = props or {}, children = children or {} }
	end
	return {
		el = node,
		node = node,
		button = function(text: string, props: any?): any
			local p = if type(props) == "table" then table.clone(props) else {}
			p.text = text
			return node("button", p, {})
		end,
		col = function(children: { any }, props: any?): any return node("col", props, children) end,
		row = function(children: { any }, props: any?): any return node("row", props, children) end,
	}
end

local function reset(with_stat: boolean)
	mock.reset()
	stats = {}
	reads = {}
	decodes = {}
	timers = {}
	kv_get_err = {}
	kv_set_fail = {}
	kv_get_count = {}
	kv_set_count = {}
	list_count = {}
	now_ms = BASE_EPOCH * 1000
	mock.api.now = function() return now_ms end
	mock.api.ui = make_ui()
	mock.api.runtime = { os = "macos" }
	local orig_list = mock.api.fs.list
	mock.api.fs.list = function(path: string): { string }
		list_count[path] = (list_count[path] or 0) + 1
		return orig_list(path)
	end
	mock.api.fs.read = function(path: string, max: number?): string
		reads[path] = (reads[path] or 0) + 1
		local raw = mock.files[path]
		if raw == nil then error("missing: " .. path, 0) end
		if max and #raw > max then return string.sub(raw, 1, max) end
		return raw
	end
	mock.api.fs.stat = if with_stat then function(path: string): any return stats[path] end else nil
	local orig_decode = mock.api.json.decode
	mock.api.json.decode = function(text: string): any
		local parsed = orig_decode(text)
		local tag = if type(parsed) == "table" and parsed.job_id
			then "job:" .. tostring(parsed.job_id)
			elseif type(parsed) == "table" and parsed.id then "matter:" .. tostring(parsed.id)
			else "other"
		decodes[tag] = (decodes[tag] or 0) + 1
		return parsed
	end
	local orig_kv_get = mock.api.kv.get
	mock.api.kv.get = function(k: string): any
		kv_get_count[k] = (kv_get_count[k] or 0) + 1
		if kv_get_err[k] then error("kv read error: " .. k, 0) end
		return orig_kv_get(k)
	end
	mock.api.kv.set = function(k: string, v: any): boolean
		kv_set_count[k] = (kv_set_count[k] or 0) + 1
		if kv_set_fail[k] then error("kv write error: " .. k, 0) end
		mock.kv[k] = v
		return true
	end
	mock.api.timer = function(ms: number, fn: (any?) -> ())
		local handle = { cancelled = false }
		local entry = { due = now_ms + ms, fn = fn, handle = handle }
		function handle:cancel() self.cancelled = true end
		table.insert(timers, entry)
		return handle
	end
	mock.api.process = {
		run = function(_argv, _opts, cb)
			if cb then cb({ status = 1, stdout = "", stderr = "mock" }) end
			return { next = function(_, _) end }
		end,
		spawn = function()
			return { write = function() end, kill = function() end }
		end,
	}
	-- selene: allow(incorrect_standard_library_use)
	-- luau-analyze: ignore BuiltinGlobalWrite
	tern = mock.api
end

local function put(dir: string, name: string, data: any, mtime: number?)
	local path = dir .. "/" .. name
	local raw = if type(data) == "string" then data else mock.encode(data)
	mock.files[path] = raw
	stats[path] = { mtime = mtime or BASE_EPOCH, size = #raw }
	mock.directories[dir] = mock.directories[dir] or {}
	if not table.find(mock.directories[dir], name) then table.insert(mock.directories[dir], name) end
end

local function remove_file(dir: string, name: string)
	local path = dir .. "/" .. name
	mock.files[path] = nil
	stats[path] = nil
	local d = mock.directories[dir]
	if d then
		local out = {}
		for _, item in d do
			if item ~= name then table.insert(out, item) end
		end
		mock.directories[dir] = out
	end
end

local function advance_ms(delta: number, arg: any?)
	local target = now_ms + delta
	while true do
		local best_idx: number? = nil
		local best_due = target + 1
		for i, t in timers do
			if not t.handle.cancelled and t.due <= target and t.due < best_due then
				best_due = t.due
				best_idx = i
			end
		end
		if not best_idx then break end
		local t = table.remove(timers, best_idx)
		now_ms = t.due
		t.fn(arg)
	end
	now_ms = target
end

local function job_data(id: string, state: string, done: boolean, extra: any?): any
	local e = extra or {}
	return {
		job_id = id,
		dispatcher = e.dispatcher or "嘎子",
		created_at = e.created_at or (BASE_EPOCH - 120),
		updated_at = e.updated_at or (BASE_EPOCH - 60),
		done = done,
		tasks = {
			{
				bot = e.bot or "铁柱",
				cwd = e.cwd or "/work/demo",
				state = state,
				done = done,
				error = e.error,
				started_at = e.started_at or (BASE_EPOCH - 100),
				updated_at = e.updated_at or (BASE_EPOCH - 60),
			},
		},
	}
end

local function matter_data(id: string, job_id: string, extra: any?): any
	local e = extra or {}
	return {
		version = 1,
		id = id,
		title = e.title or ("事项 " .. id),
		project = "/work/demo",
		goals = { "g" },
		non_goals = {},
		dependencies = {},
		criteria = {
			{ id = "c1", text = "完成", kind = "implement", task_ref = { job_id = job_id, index = 1 } },
		},
		tasks = { { job_id = job_id, index = 1 } },
		archived = e.archived == true,
		created_at = BASE_EPOCH - 120,
		updated_at = e.updated_at or (BASE_EPOCH - 60),
	}
end

if mode == "tasks" then
	reset(true)
	local task_view = require("../lib/task_view")
	local matters = require("../lib/matters")
	local eval_count = 0
	local orig_eval = matters.evaluate
	matters.evaluate = function(...)
		eval_count += 1
		return orig_eval(...)
	end

	test("stat host: idle refresh returns false and skips decode/eval; edits return true", function()
		reset(true)
		mock.directories[JOBS_DIR] = {}
		mock.directories[MATTERS_DIR] = {}
		put(JOBS_DIR, "j1.json", job_data("j1", "working", false), 10)
		put(MATTERS_DIR, "m1.json", matter_data("m1", "j1"), 10)
		local s = {}
		task_view.init(s)
		eval_count = 0
		assert(task_view.refresh(s) == true)
		assert(eval_count == 1)
		table.clear(reads)
		table.clear(decodes)
		eval_count = 0
		for _ = 1, 5 do
			assert(task_view.refresh(s) == false)
		end
		assert((reads[JOBS_DIR .. "/j1.json"] or 0) == 0)
		assert((reads[MATTERS_DIR .. "/m1.json"] or 0) == 0)
		assert(eval_count == 0)
		-- Matter-only edit triggers refresh and re-eval.
		put(MATTERS_DIR, "m1.json", matter_data("m1", "j1", { title = "新标题" }), 11)
		assert(task_view.refresh(s) == true)
		assert(eval_count == 1)
		assert(s.tasks.matters.by_id["m1"].title == "新标题")
		-- Explicit task-refresh bypasses stat cache and returns true even with no edits.
		table.clear(reads)
		assert(task_view.event(s, { act = "task-refresh" }, function() return true end, function() end) == true)
		assert((reads[JOBS_DIR .. "/j1.json"] or 0) == 1)
		assert((reads[MATTERS_DIR .. "/m1.json"] or 0) == 1)
		assert(eval_count == 2)
	end)

	test("no-stat host: unchanged running job & matter skip decode/eval; same-length edit caught", function()
		reset(false)
		mock.directories[JOBS_DIR] = {}
		mock.directories[MATTERS_DIR] = {}
		put(JOBS_DIR, "j1.json", job_data("j1", "working", false))
		put(JOBS_DIR, "j2.json", job_data("j2", "succeeded", true))
		put(MATTERS_DIR, "m1.json", matter_data("m1", "j1"))
		local s = {}
		task_view.init(s)
		eval_count = 0
		assert(task_view.refresh(s) == true)
		assert(eval_count == 1)
		table.clear(reads)
		table.clear(decodes)
		eval_count = 0
		assert(task_view.refresh(s) == false)
		assert((reads[JOBS_DIR .. "/j1.json"] or 0) == 1, "running job must be reread on no-stat host")
		assert((reads[JOBS_DIR .. "/j2.json"] or 0) == 0, "done job stays cached within 30s")
		assert((decodes["job:j1"] or 0) == 0, "unchanged bytes must skip decode")
		assert((decodes["matter:m1"] or 0) == 0, "unchanged matter bytes must skip decode")
		assert(eval_count == 0, "unchanged bytes must skip matters.evaluate")
		-- Same-length change in running job bot name must be detected by raw_sig.
		put(JOBS_DIR, "j1.json", job_data("j1", "working", false, { bot = "小满" }))
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "j1", 1).bot == "小满")
		assert(eval_count == 1)
		-- After 30s, done job is revalidated; unchanged bytes skip decode and return false.
		now_ms += 31_000
		table.clear(reads)
		table.clear(decodes)
		eval_count = 0
		assert(task_view.refresh(s) == false)
		assert((reads[JOBS_DIR .. "/j2.json"] or 0) == 1)
		assert((decodes["job:j2"] or 0) == 0)
		assert(eval_count == 0)
		-- After another 30s, changed done job is detected.
		now_ms += 31_000
		put(JOBS_DIR, "j2.json", job_data("j2", "failed", true, { error = "boom" }))
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "j2", 1).state == "failed")
		-- Oversize (>256 KiB) running job without stat does not skip decode via nil raw_sig.
		local big_note = string.rep("x", 270 * 1024)
		local big = job_data("jbig", "working", false)
		big.tasks[1].reply = big_note
		put(JOBS_DIR, "jbig.json", big)
		assert(task_view.refresh(s) == true)
		table.clear(decodes)
		assert(task_view.refresh(s) == true, "oversize job without stat must conservatively re-eval")
		assert((decodes["job:jbig"] or 0) == 1)
	end)

	test("fault states: missing dir, partial job JSON, corrupt matter, and unreadable overrides stabilize", function()
		reset(true)
		-- Missing jobs directory: first load true, transition message true, steady missing false, recovery true.
		local s = {}
		task_view.init(s)
		assert(task_view.refresh(s) == true)
		assert(task_view.refresh(s) == true)
		assert(task_view.refresh(s) == false)
		mock.directories[JOBS_DIR] = {}
		put(JOBS_DIR, "j1.json", job_data("j1", "working", false), 10)
		assert(task_view.refresh(s) == true)
		assert(s.tasks.load_error == nil and s.tasks.total == 1)
		-- Partial job JSON: first failure true (keeps snapshot), steady failure false, recovery true.
		put(JOBS_DIR, "j1.json", "{", 11)
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "j1", 1) ~= nil)
		assert(task_view.refresh(s) == false)
		put(JOBS_DIR, "j1.json", job_data("j1", "succeeded", true), 12)
		assert(task_view.refresh(s) == true)
		assert(s.tasks.error == nil and task_view.locate(s, "j1", 1).state == "succeeded")
		-- Unreadable overrides KV: first failure true, steady failure false, recovery true.
		kv_get_err["team_task_archive"] = true
		assert(task_view.refresh(s) == true)
		assert(s.tasks.error ~= nil)
		assert(task_view.refresh(s) == false)
		kv_get_err["team_task_archive"] = nil
		assert(task_view.refresh(s) == true)
		assert(s.tasks.error == nil)
		-- Corrupt matter file: first failure true, steady failure false, fix true, delete dir true, steady missing false.
		mock.directories[MATTERS_DIR] = {}
		put(MATTERS_DIR, "bad.json", "{broken", 10)
		eval_count = 0
		assert(task_view.refresh(s) == true)
		assert(s.tasks.matters.corrupt_count == 1 and eval_count == 1)
		eval_count = 0
		assert(task_view.refresh(s) == false)
		assert(eval_count == 0)
		put(MATTERS_DIR, "bad.json", matter_data("bad", "j1"), 11)
		assert(task_view.refresh(s) == true)
		assert(s.tasks.matters.corrupt_count == 0 and s.tasks.matters.error == nil)
		remove_file(MATTERS_DIR, "bad.json")
		mock.directories[MATTERS_DIR] = nil
		assert(task_view.refresh(s) == true)
		assert(task_view.refresh(s) == false)
	end)

	test("archive overrides, days setting, archive expiry boundary, and time filter expiry", function()
		reset(true)
		mock.directories[JOBS_DIR] = {}
		local old_ts = BASE_EPOCH - 2 * DAY
		put(JOBS_DIR, "old.json", job_data("old", "succeeded", true, { updated_at = old_ts, started_at = old_ts }), 10)
		put(
			JOBS_DIR,
			"cur.json",
			job_data("cur", "working", false, { updated_at = BASE_EPOCH, started_at = BASE_EPOCH }),
			10
		)
		mock.kv["team_archive_days"] = 30
		local s = {}
		task_view.init(s)
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == false)
		-- External team_archive_days change 30 -> 1 archives old job immediately.
		mock.kv["team_archive_days"] = 1
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == true)
		-- Next idle refresh returns false.
		assert(task_view.refresh(s) == false)
		-- Manual restore override (false) keeps old record visible.
		mock.kv["team_task_archive"] = { ["old:1"] = false }
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == false)
		assert(task_view.refresh(s) == false)
		-- Identical cloned overrides table returns false.
		mock.kv["team_task_archive"] = { ["old:1"] = false }
		assert(task_view.refresh(s) == false)
		-- Removing override re-archives.
		mock.kv["team_task_archive"] = {}
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == true)
		-- Setting days = 0 disables auto archive.
		mock.kv["team_archive_days"] = 0
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == false)
		-- Simulated archive expiry clock crossing triggers recompute.
		mock.kv["team_archive_days"] = 1
		assert(task_view.refresh(s) == true)
		s.tasks.jobs["old"].archived = false
		s.tasks.by_key["old:1"].archived = false
		s.tasks.next_archive_at = BASE_EPOCH - 1
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "old", 1).archived == true)
		-- Simulated backward clock jump triggers recompute cleanly:
		-- no-flip case resets last_archive_epoch and returns false.
		s.tasks.last_archive_epoch = BASE_EPOCH + 100
		assert(task_view.refresh(s) == false)
		assert(s.tasks.last_archive_epoch <= BASE_EPOCH + 5)
		-- Flip case: if a job was previously archived under the future clock, rolling back un-archives it.
		put(
			JOBS_DIR,
			"border.json",
			job_data(
				"border",
				"succeeded",
				true,
				{ updated_at = BASE_EPOCH - DAY + 30, started_at = BASE_EPOCH - DAY + 30 }
			),
			10
		)
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "border", 1).archived == false)
		s.tasks.jobs["border"].archived = true
		s.tasks.by_key["border:1"].archived = true
		s.tasks.last_archive_epoch = BASE_EPOCH + 100
		assert(task_view.refresh(s) == true)
		assert(task_view.locate(s, "border", 1).archived == false)
		-- Time filter expiry boundary arming & firing.
		s.tasks.filters.time = "day"
		assert(task_view.refresh(s) == false) -- arms next_time_expire_at
		assert(s.tasks.next_time_expire_at ~= nil)
		s.tasks.next_time_expire_at = BASE_EPOCH - 1
		assert(task_view.refresh(s) == true)
		-- Backward clock jump on time filter triggers refresh.
		s.tasks.last_time_epoch = BASE_EPOCH + 100
		assert(task_view.refresh(s) == true)
	end)

	print("idle_perf_test[tasks]: " .. tostring(passed) .. " passed")
elseif mode == "panel" then
	reset(true)
	mock.directories[ROOT] = { "铁柱", "翠花", ".jobs" }
	mock.directories[JOBS_DIR] = {}
	mock.directories[MATTERS_DIR] = {}
	for _, name in { "铁柱", "翠花" } do
		local dir = ROOT .. "/" .. name
		mock.directories[dir] = { "SOUL.md", "MEMORY.md", "bot.json" }
		mock.directories[dir .. "/memory"] = {}
		mock.directories[dir .. "/skills"] = {}
		mock.files[dir .. "/SOUL.md"] = "# " .. name
		mock.files[dir .. "/MEMORY.md"] = "# mem"
		mock.files[dir .. "/bot.json"] = mock.encode({ name = name, agent = "omp", model = "gw/m1" })
	end
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "p1",
		order = { "p1" },
		profiles = { p1 = { name = "P1", overrides = {} } },
	})
	put(JOBS_DIR, "j1.json", job_data("j1", "working", false), 10)
	mock.api.pane = { list = function() return { { pane = 101, title = "Bots" } } end }
	mock.kv["window_state:w1"] = {
		session = 1,
		panels = { ["101"] = 1 },
		activity_rail = false,
		window_os = "macos",
		live = {},
		intercom = {},
		nav = {},
		feishu = {},
	}
	local panel = require("../blocks/panel")
	local task_view = require("../lib/task_view")
	local cx = {
		pane = 101,
		renders = 0,
		render = function(self)
			self.renders += 1
		end,
	}
	local s = panel.init(cx, { "w1", "tasks", "铁柱" }, nil)
	s.page = "tasks"
	task_view.refresh(s)

	test("tasks page idle produces 0 renders; working bot still renders for elapsed timer", function()
		local r0 = cx.renders
		advance_ms(12_500, nil)
		assert(cx.renders == r0, "idle tasks page must not render")
		-- Job change renders within 2.5s.
		put(JOBS_DIR, "j1.json", job_data("j1", "succeeded", true), 11)
		advance_ms(2500, nil)
		assert(cx.renders == r0 + 1, "changed job must render promptly")
		-- Live working bot still renders on 2.5s tick to update elapsed time.
		mock.kv["window_state:w1"].live =
			{ { pane = 9, bot = "铁柱", cwd = "/work/demo", state = "working", state_ts = BASE_EPOCH } }
		advance_ms(2500, nil)
		assert(cx.renders == r0 + 2)
		advance_ms(2500, nil)
		assert(cx.renders == r0 + 3, "working live bot must keep ticking elapsed timer")
		mock.kv["window_state:w1"].live = {}
		advance_ms(2500, nil)
		local r_idle = cx.renders
		advance_ms(10_000, nil)
		assert(cx.renders == r_idle, "returning to idle stops renders")
	end)

	test("tasks page idle: 60s bots_due reload_bots reports health_summary change and re-renders", function()
		local function tree_has_text(node: any, needle: string): boolean
			if type(node) ~= "table" then return false end
			local props = node.props
			if type(props) == "table" then
				if type(props.text) == "string" and string.find(props.text, needle, 1, true) then return true end
				if type(props.title) == "string" and string.find(props.title, needle, 1, true) then return true end
			end
			for _, child in (node.children or {}) do
				if tree_has_text(child, needle) then return true end
			end
			return false
		end
		s.page = "tasks"
		s.health_expanded = true
		s.bots_due = now_ms + 60_000
		mock.kv["window_state:w1"].live = {}
		advance_ms(2500, nil)
		-- Ensure health_summary starts at 0 stale sessions.
		assert((s.health_summary and s.health_summary.stale_session_count or 0) == 0)
		-- Inject an idle stale-route session (model differs from bot.json gw/m1, state="idle" so has_timed=false).
		mock.kv["window_state:w1"].live = {
			{
				pane = 12,
				bot = "铁柱",
				cwd = "/work/demo",
				agent = "omp",
				model = "gw/old",
				launched_model = "gw/old",
				state = "idle",
			},
		}
		advance_ms(2500, nil)
		-- Tasks page skips refresh_health_cache, so health_summary is still stale (0) after refresh_window.
		assert(
			s.health_summary.stale_session_count == 0,
			"tasks tick should not recompute health_summary before bots_due"
		)
		-- Idle ticks before bots_due produce 0 renders.
		local r_before = cx.renders
		advance_ms(50_000, nil)
		assert(cx.renders == r_before, "idle tasks page before bots_due must not render")
		-- Crossing bots_due runs reload_bots(s, true), recomputes health_summary, returns true, and renders.
		advance_ms(7500, nil)
		assert(s.health_summary.stale_session_count == 1, "reload_bots must update stale_session_count to 1")
		assert(cx.renders == r_before + 1, "health_summary change in reload_bots must trigger exactly 1 render")
		-- Rendered health strip reflects the updated stale session count.
		local saved_page = s.page
		s.page = "team"
		local view = panel.view(s, cx)
		s.page = saved_page
		assert(
			tree_has_text(view.main, "1 个活动会话仍沿用旧路由"),
			"health strip must render updated stale session count"
		)
		-- Subsequent idle ticks (including next 60s bots_due with no change) produce 0 renders.
		local r_steady = cx.renders
		advance_ms(65_000, nil)
		assert(cx.renders == r_steady, "steady stale state on next 60s bots_due must not re-render")
		-- Clean up live state and synced health cache for subsequent tests.
		mock.kv["window_state:w1"].live = {}
		s.health_expanded = false
		s.bots_due = now_ms
		advance_ms(2500, nil)
		assert(s.health_summary.stale_session_count == 0, "cleanup must clear stale_session_count back to 0")
	end)

	test("non-tasks page skips 15s forced render and bot.json reads; explicit health-check-refresh runs", function()
		s.page = "team"
		s.bots_due = now_ms + 60_000
		s.health_due = now_ms + 15_000
		local r0 = cx.renders
		local b0 = reads[ROOT .. "/铁柱/bot.json"] or 0
		advance_ms(30_000, nil)
		assert(cx.renders == r0, "idle team page must not force render on 15s health_due")
		assert((reads[ROOT .. "/铁柱/bot.json"] or 0) == b0, "idle 15s health_due must not re-read bot.json")
		-- Change a job; picked up on next 15s health_due tick.
		put(JOBS_DIR, "j1.json", job_data("j1", "failed", true, { error = "err" }), 12)
		advance_ms(15_000, nil)
		assert(cx.renders > r0, "job change on team page must render on health_due")
		-- Explicit health-check-refresh forces re-read of job and bot.json.
		s.dialog = {
			kind = "health-check",
			tab = "profiles",
			selected_profile = "p1",
			version = { text = "" },
			prompt = { text = "" },
		}
		local jb0 = reads[JOBS_DIR .. "/j1.json"] or 0
		local bt0 = reads[ROOT .. "/铁柱/bot.json"] or 0
		panel.event(s, { ev = "action", act = "health-check-refresh", window = "w1" }, cx)
		assert((reads[JOBS_DIR .. "/j1.json"] or 0) == jb0 + 1, "explicit health-check-refresh must re-read jobs")
		assert(
			(reads[ROOT .. "/铁柱/bot.json"] or 0) >= bt0 + 1,
			"explicit health-check-refresh must re-read bot.json"
		)
	end)

	print("idle_perf_test[panel]: " .. tostring(passed) .. " passed")
elseif mode == "window" then
	reset(true)
	mock.directories[ROOT] = { "铁柱", ".ic-queue" }
	mock.directories[ROOT .. "/铁柱"] = { "SOUL.md", "MEMORY.md", "bot.json" }
	mock.files[ROOT .. "/铁柱/SOUL.md"] = "# 铁柱"
	mock.files[ROOT .. "/铁柱/bot.json"] = mock.encode({ name = "铁柱", agent = "omp", model = "gw/m1" })
	mock.directories[IC_QUEUE_DIR] = {}
	mock.api.route = { open = function() end, link = function() end }
	mock.api.chrome = { tab_title = function() end, widget = function() end, refresh = function() end }
	mock.api.command = function() end
	mock.api.override = function() end
	mock.api.on = function() end
	mock.api.carly = { export = function() end, context = function() end, schedule = function() return "s1" end }
	local win_cx = {
		window_key = function() return "w1" end,
		sessions = { current = function() return { id = 1 } end, switch = function() end },
		session = {
			panes = function() return {} end,
			tabs = function() return { { id = 1, session = 1, title = "Main" } } end,
			focused = function() return nil end,
			sessions = function() return { { id = 1, current = true } } end,
			tab_of = function() return nil end,
			event = function() end,
		},
		agents = { list = function() return {} end, ask = function() end },
		hosts = {
			list = function() return {} end,
			current = function() return { kind = "local" } end,
			send = function()
				return { next = function() end }
			end,
		},
		layout = { focus = function() end, move_to_tab = function() return false end, close = function() end },
		git = {
			repo = function()
				return { next = function() end }
			end,
		},
		toast = function() end,
	}
	require("../window")
	advance_ms(0, win_cx)
	advance_ms(2500, win_cx)

	test("ic queue backs off when empty, ignores stale claimed dirs, resets to 180ms on unhandled request", function()
		-- Put a stale already-claimed dir; must still back off to 720ms.
		local stale = IC_QUEUE_DIR .. "/ic-stale"
		mock.directories[IC_QUEUE_DIR] = { "ic-stale" }
		mock.directories[stale] = { "request.json", "claimed", "result.json" }
		mock.files[stale .. "/request.json"] = mock.encode({ op = "peers" })
		mock.files[stale .. "/claimed"] = "1"
		mock.files[stale .. "/result.json"] = "{}"
		list_count[IC_QUEUE_DIR] = 0
		advance_ms(60_000, win_cx)
		local idle_polls = list_count[IC_QUEUE_DIR] or 0
		assert(
			idle_polls >= 80 and idle_polls <= 90,
			"expected ~84 backed-off polls in 60s, got " .. tostring(idle_polls)
		)
		-- New unhandled request resets delay to 180ms.
		local req = IC_QUEUE_DIR .. "/ic-live"
		table.insert(mock.directories[IC_QUEUE_DIR], "ic-live")
		mock.directories[req] = { "request.json" }
		mock.files[req .. "/request.json"] = mock.encode({ op = "peers" })
		advance_ms(720, win_cx)
		assert(
			mock.files[req .. "/result.json"] ~= nil or mock.files[req .. "/claimed"] ~= nil,
			"request must be picked up within 720ms"
		)
		list_count[IC_QUEUE_DIR] = 0
		advance_ms(180, win_cx)
		assert((list_count[IC_QUEUE_DIR] or 0) >= 1, "busy poll must reset to 180ms")
	end)

	test("refresh_snapshot skips redundant kv.get when unchanged and retries after kv.set failure", function()
		kv_get_count["window_state:w1"] = 0
		kv_set_count["window_state:w1"] = 0
		advance_ms(10_000, win_cx)
		assert((kv_get_count["window_state:w1"] or 0) == 0, "idle refresh_snapshot must skip kv.get")
		assert((kv_set_count["window_state:w1"] or 0) == 0, "idle refresh_snapshot must skip kv.set")
		-- Force a snapshot change while kv.set fails, then verify next tick retries and succeeds.
		win_cx.session.focused = function() return 99 end
		kv_set_fail["window_state:w1"] = true
		advance_ms(2500, win_cx)
		assert((kv_set_count["window_state:w1"] or 0) == 1)
		kv_set_fail["window_state:w1"] = nil
		advance_ms(2500, win_cx)
		assert((kv_set_count["window_state:w1"] or 0) == 2, "failed write must clear last_written and retry")
		assert(mock.kv["window_state:w1"].focused_pane == 99)
	end)

	print("idle_perf_test[window]: " .. tostring(passed) .. " passed")
else
	error("unknown mode: " .. tostring(mode))
end
