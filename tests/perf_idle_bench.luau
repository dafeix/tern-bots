--!nonstrict
-- Reproducible idle-performance benchmark using isolated synthetic data.
-- Run: lune run tests/perf_idle_bench.luau [all|panel-stat|panel-nostat|team-stat|team-nostat|window]
local process = require("@lune/process")
local mock: any = require("./mock_tern")

local mode = process.args[1] or "all"
if mode == "all" then
	local modes = { "tasks-stat", "tasks-nostat", "team-stat", "team-nostat", "window" }
	for _, m in modes do
		local res = process.exec("lune", { "run", "tests/perf_idle_bench.luau", m })
		if res.stdout ~= "" then print((res.stdout:gsub("%s+$", ""))) end
		if res.stderr ~= "" then print((res.stderr:gsub("%s+$", ""))) end
		assert(res.ok, "bench mode failed: " .. m)
	end
	return
end

local ROOT = "/mock home/bots"
local JOBS_DIR = ROOT .. "/.jobs"
local MATTERS_DIR = JOBS_DIR .. "/matters"
local IC_QUEUE_DIR = ROOT .. "/.ic-queue"
local PROFILES_FILE = ROOT .. "/profiles.json"

local BASE_EPOCH = os.time()
local now_ms = BASE_EPOCH * 1000
local timers: { { due: number, fn: (any?) -> (), handle: any } } = {}
local stats: { [string]: { mtime: number, size: number }? } = {}

local c = {
	list_jobs = 0,
	list_matters = 0,
	list_ic = 0,
	list_other = 0,
	read_jobs = 0,
	read_matters = 0,
	read_bots = 0,
	read_profiles = 0,
	read_other = 0,
	decode_jobs = 0,
	decode_matters = 0,
	decode_other = 0,
	eval_matters = 0,
	board_summary = 0,
	refresh_true = 0,
	kv_get_window = 0,
	kv_set_window = 0,
	chrome_refresh = 0,
	ic_handled = 0,
	ic_timer_fires = 0,
	snapshot_timer_fires = 0,
}

local function reset_counts()
	for k in c do
		c[k] = 0
	end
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

local function setup_mock(with_stat: boolean)
	mock.reset()
	stats = {}
	timers = {}
	mock.api.now = function() return now_ms end
	mock.api.ui = make_ui()
	mock.api.runtime = { os = "macos" }
	local orig_list = mock.api.fs.list
	mock.api.fs.list = function(path: string): { string }
		if path == JOBS_DIR then
			c.list_jobs += 1
		elseif path == MATTERS_DIR then
			c.list_matters += 1
		elseif path == IC_QUEUE_DIR then
			c.list_ic += 1
		else
			c.list_other += 1
		end
		return orig_list(path)
	end
	mock.api.fs.read = function(path: string, max: number?): string
		if path == PROFILES_FILE then
			c.read_profiles += 1
		elseif string.sub(path, 1, #MATTERS_DIR + 1) == MATTERS_DIR .. "/" then
			c.read_matters += 1
		elseif string.sub(path, 1, #JOBS_DIR + 1) == JOBS_DIR .. "/" then
			c.read_jobs += 1
		elseif string.match(path, "/bot%.json$") then
			c.read_bots += 1
		else
			c.read_other += 1
		end
		local raw = mock.files[path]
		if raw == nil then error("missing file: " .. path, 0) end
		if max and #raw > max then return string.sub(raw, 1, max) end
		return raw
	end
	mock.api.fs.stat = if with_stat then function(path: string): any return stats[path] end else nil
	local orig_decode = mock.api.json.decode
	mock.api.json.decode = function(text: string): any
		local parsed = orig_decode(text)
		if type(parsed) == "table" and parsed.job_id ~= nil then
			c.decode_jobs += 1
		elseif type(parsed) == "table" and parsed.criteria ~= nil and parsed.version == 1 then
			c.decode_matters += 1
		else
			c.decode_other += 1
		end
		return parsed
	end
	local orig_kv_get = mock.api.kv.get
	mock.api.kv.get = function(k: string): any
		if string.sub(k, 1, 13) == "window_state:" then
			c.kv_get_window += 1
		end
		return orig_kv_get(k)
	end
	mock.api.kv.set = function(k: string, v: any): boolean
		if string.sub(k, 1, 13) == "window_state:" then
			c.kv_set_window += 1
		end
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

local function seed_bots()
	mock.directories[ROOT] = { "铁柱", "翠花", ".jobs", ".ic-queue" }
	for _, name in { "铁柱", "翠花" } do
		local dir = ROOT .. "/" .. name
		mock.directories[dir] = { "SOUL.md", "MEMORY.md", "bot.json" }
		mock.directories[dir .. "/memory"] = {}
		mock.directories[dir .. "/skills"] = {}
		mock.files[dir .. "/SOUL.md"] = "# " .. name .. "\n"
		mock.files[dir .. "/MEMORY.md"] = "# Memory\n"
		mock.files[dir .. "/bot.json"] = mock.encode({
			name = name,
			agent = "omp",
			model = if name == "铁柱" then "gw/m1" else "gw/m2",
			readOnly = name == "翠花",
		})
	end
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "p1",
		order = { "p1" },
		profiles = {
			p1 = {
				name = "P1",
				overrides = {
					["铁柱"] = { agent = "omp", model = "gw/m1" },
					["翠花"] = { agent = "omp", model = "gw/m2" },
				},
			},
		},
	})
end

local function put_file(dir: string, name: string, data: any, mtime: number)
	local path = dir .. "/" .. name
	local raw = mock.encode(data)
	mock.files[path] = raw
	stats[path] = { mtime = mtime, size = #raw }
	mock.directories[dir] = mock.directories[dir] or {}
	if not table.find(mock.directories[dir], name) then table.insert(mock.directories[dir], name) end
end

local function seed_jobs_and_matters()
	mock.directories[JOBS_DIR] = {}
	mock.directories[MATTERS_DIR] = {}
	-- 2 running jobs + 8 done jobs
	for i = 1, 10 do
		local id = string.format("job-%02d", i)
		local running = i <= 2
		put_file(JOBS_DIR, id .. ".json", {
			job_id = id,
			dispatcher = "嘎子",
			created_at = BASE_EPOCH - 120,
			updated_at = BASE_EPOCH - 60,
			done = not running,
			tasks = {
				{
					bot = if i % 2 == 0 then "翠花" else "铁柱",
					cwd = "/work/demo",
					agent = "omp",
					model = if i % 2 == 0 then "gw/m2" else "gw/m1",
					state = if running then "working" else "succeeded",
					done = not running,
					started_at = BASE_EPOCH - 100,
					updated_at = BASE_EPOCH - 60,
				},
			},
		}, BASE_EPOCH - 60)
	end
	-- 3 matters linking jobs
	for i = 1, 3 do
		local mid = string.format("matter-%02d", i)
		put_file(MATTERS_DIR, mid .. ".json", {
			version = 1,
			id = mid,
			title = "事项 " .. tostring(i),
			project = "/work/demo",
			goals = { "验证" },
			non_goals = {},
			dependencies = {},
			criteria = {
				{
					id = "c1",
					text = "完成",
					kind = "implement",
					task_ref = { job_id = string.format("job-%02d", i), index = 1 },
				},
			},
			tasks = { { job_id = string.format("job-%02d", i), index = 1 } },
			archived = false,
			created_at = BASE_EPOCH - 120,
			updated_at = BASE_EPOCH - 60,
		}, BASE_EPOCH - 60)
	end
end

local function advance_ms(delta: number, cb_arg: any?)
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
		t.fn(cb_arg)
	end
	now_ms = target
end

if mode == "tasks-stat" or mode == "tasks-nostat" or mode == "team-stat" or mode == "team-nostat" then
	local with_stat = string.find(mode, "-stat", 1, true) ~= nil
	local start_page = if string.sub(mode, 1, 5) == "tasks" then "tasks" else "team"
	setup_mock(with_stat)
	seed_bots()
	seed_jobs_and_matters()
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
	local matters = require("../lib/matters")
	local orig_refresh = task_view.refresh
	task_view.refresh = function(...)
		local r = orig_refresh(...)
		if r then
			c.refresh_true += 1
		end
		return r
	end
	local orig_eval = matters.evaluate
	matters.evaluate = function(...)
		c.eval_matters += 1
		return orig_eval(...)
	end
	local orig_summary = task_view.board_summary
	task_view.board_summary = function(...)
		c.board_summary += 1
		return orig_summary(...)
	end
	local cx = {
		pane = 101,
		renders = 0,
		render = function(self)
			self.renders += 1
		end,
	}
	local s = panel.init(cx, { "w1", start_page, "铁柱" }, nil)
	s.page = start_page
	if start_page == "tasks" then task_view.refresh(s) end

	-- 60s idle (24 ticks of 2.5s; hits 4x 15s health_due and 1x 60s bots_due)
	reset_counts()
	local renders_before = cx.renders
	local summary_before = s.health_summary
	advance_ms(60_000, nil)
	local idle_renders = cx.renders - renders_before
	local idle_line = string.format(
		"[%s] idle 60s: renders=%d refresh_true=%d eval_matters=%d board_summary=%d list_jobs=%d list_matters=%d read_jobs=%d read_matters=%d decode_jobs=%d decode_matters=%d read_bots=%d read_profiles=%d",
		mode,
		idle_renders,
		c.refresh_true,
		c.eval_matters,
		c.board_summary,
		c.list_jobs,
		c.list_matters,
		c.read_jobs,
		c.read_matters,
		c.decode_jobs,
		c.decode_matters,
		c.read_bots,
		c.read_profiles
	)
	print(idle_line)

	-- Change detection: update job-01 and advance one refresh cycle
	put_file(JOBS_DIR, "job-01.json", {
		job_id = "job-01",
		dispatcher = "嘎子",
		created_at = BASE_EPOCH - 120,
		updated_at = BASE_EPOCH + 61,
		done = true,
		tasks = {
			{
				bot = "铁柱",
				cwd = "/work/demo",
				agent = "omp",
				model = "gw/m1",
				state = "succeeded",
				done = true,
				started_at = BASE_EPOCH - 100,
				updated_at = BASE_EPOCH + 61,
			},
		},
	}, BASE_EPOCH + 61)
	local r_chg_before = cx.renders
	local step = if start_page == "tasks" then 2500 else 15000
	advance_ms(step, nil)
	local job = task_view.locate(s, "job-01", 1)
	assert(job and job.state == "succeeded", mode .. ": job update not picked up")
	assert(cx.renders > r_chg_before, mode .. ": job update must trigger render")
	print(string.format("[%s] change+%dms: renders=%d state=%s", mode, step, cx.renders - r_chg_before, job.state))
	local _ = summary_before
elseif mode == "window" then
	setup_mock(true)
	seed_bots()
	mock.directories[IC_QUEUE_DIR] = {}
	mock.api.route = {
		open = function() end,
		link = function() end,
	}
	mock.api.chrome = {
		tab_title = function() end,
		widget = function() end,
		refresh = function()
			c.chrome_refresh += 1
		end,
	}
	mock.api.command = function() end
	mock.api.override = function() end
	mock.api.on = function() end
	mock.api.carly = {
		export = function() end,
		context = function() end,
		schedule = function() return "sched-1" end,
	}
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
	local orig_timer = mock.api.timer
	mock.api.timer = function(ms: number, fn: (any?) -> ())
		local wrapped = function(arg: any?)
			if ms == 180 or ms == 360 or ms == 720 then
				c.ic_timer_fires += 1
			end
			if ms == 2500 then
				c.snapshot_timer_fires += 1
			end
			fn(arg)
		end
		return orig_timer(ms, wrapped)
	end
	require("../window")
	-- Run initial timer(0) callbacks
	advance_ms(0, win_cx)
	-- Prime one snapshot write
	advance_ms(2500, win_cx)

	reset_counts()
	advance_ms(60_000, win_cx)
	print(
		string.format(
			"[window] idle 60s: list_ic=%d ic_fires=%d snapshot_fires=%d kv_get_window=%d kv_set_window=%d chrome_refresh=%d",
			c.list_ic,
			c.ic_timer_fires,
			c.snapshot_timer_fires,
			c.kv_get_window,
			c.kv_set_window,
			c.chrome_refresh
		)
	)

	-- Measure single request pickup after idle backoff
	local req_dir = IC_QUEUE_DIR .. "/ic-bench1"
	mock.directories[IC_QUEUE_DIR] = { "ic-bench1" }
	mock.directories[req_dir] = { "request.json" }
	mock.files[req_dir .. "/request.json"] = mock.encode({ op = "peers" })
	local start_t = now_ms
	local pickup_ms: number? = nil
	for _ = 1, 20 do
		advance_ms(100, win_cx)
		if mock.files[req_dir .. "/result.json"] or mock.files[req_dir .. "/claimed"] then
			pickup_ms = now_ms - start_t
			break
		end
	end
	print(string.format("[window] ic pickup after idle: %s ms", tostring(pickup_ms)))

	-- Clear request and measure immediate next poll interval (busy stays 180ms)
	local t_after_req = now_ms
	reset_counts()
	advance_ms(180, win_cx)
	local busy_polls = c.list_ic
	advance_ms(0, win_cx)
	local _ = t_after_req
	print(string.format("[window] ic polls in next 180ms after request: %d", busy_polls))
else
	error("unknown mode: " .. tostring(mode))
end
