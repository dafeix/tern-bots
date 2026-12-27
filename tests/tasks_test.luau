--!nonstrict
-- Isolated task-center tests: no real jobs, Tern panes, network or user configuration are touched.
local mock: any = require("./mock_tern")

local NOW = os.time() * 1000
local DIR = "/mock home/bots/.jobs"
local reads: { [string]: number } = {}
local stats: { [string]: { mtime: number, size: number }? } = {}
local saved: { [string]: any } = {}
local readonly = false

local function ui_el(kind: string, props: any, children: { any }?): any
	return { kind = kind, props = props or {}, children = children or {} }
end
local ui_node = ui_el

local function reset(stat_enabled: boolean?)
	mock.reset()
	table.clear(reads)
	table.clear(saved)
	readonly = false
	stats = {}
	mock.directories[DIR] = {}
	mock.api.now = function() return NOW end
	mock.api.kv.set = function(key: string, value: any)
		if readonly then error("read only") end
		saved[key] = value
		mock.kv[key] = value
		return true
	end
	local function ui_col(children: { any }): any return { kind = "col", children = children, props = {} } end
	mock.api.ui = { el = ui_el, node = ui_node, col = ui_col, row = ui_col }
	mock.api.fs.read = function(path: string, max: number?): string
		reads[path] = (reads[path] or 0) + 1
		local raw = assert(mock.files[path], "unexpected read: " .. path)
		if max and #raw > max then return string.sub(raw, 1, max) end
		return raw
	end
	mock.api.fs.stat = if stat_enabled then function(path: string): any return stats[path] end else nil
	-- selene: allow(incorrect_standard_library_use)
	-- luau-analyze: ignore BuiltinGlobalWrite (mock is intentionally injected, as in bots_test)
	tern = mock.api
end

reset(true)
local model = require("../lib/task_view")
local tasks = require("../blocks/tasks")
local passed = 0

local function test(name: string, run: () -> ())
	local ok, err = pcall(run)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

local function put(name: string, data: any, mtime: number?)
	local path = DIR .. "/" .. name
	local raw = if type(data) == "string" then data else mock.encode(data)
	mock.files[path] = raw
	stats[path] = { mtime = mtime or NOW / 1000, size = #raw }
	table.insert(mock.directories[DIR], name)
end

local function replace(name: string, data: any, mtime: number)
	local path = DIR .. "/" .. name
	mock.files[path] = mock.encode(data)
	stats[path] = { mtime = mtime, size = #mock.files[path] }
end

local function job(id: string, tasks_list: { any }, extra: any?): any
	local result = extra or {}
	result.job_id = id
	result.dispatcher = result.dispatcher or "飞哥"
	result.created_at = result.created_at or NOW / 1000 - 30
	result.updated_at = result.updated_at or NOW / 1000
	result.done = result.done
	result.tasks = tasks_list
	return result
end

local function task(overrides: any?): any
	local result = overrides or {}
	result.bot = result.bot or "小满"
	result.cwd = result.cwd or "/work/demo"
	result.state = result.state or "working"
	result.done = if result.done == nil then false else result.done
	result.started_at = result.started_at or NOW / 1000 - 20
	result.updated_at = result.updated_at or NOW / 1000
	return result
end

local function setup(): any
	local s = {}
	model.init(s)
	assert(tasks.refresh(s) == true)
	return s
end

local function noop_dispatch() return true end
local function noop_confirm() end

local function find_text(tree: any, needle: string): boolean
	if type(tree) ~= "table" then return false end
	local text = tree.props and tree.props.text
	if type(text) == "string" and string.find(text, needle, 1, true) then return true end
	for _, child in tree.children or {} do
		if find_text(child, needle) then return true end
	end
	return false
end

local function action(tree: any, name: string): any?
	if type(tree) ~= "table" then return nil end
	local actions = tree.props and tree.props.actions
	if actions and actions.click == name then return tree end
	if actions and actions.menu then
		for _, item in actions.menu do
			if item.id == name then return tree end
		end
	end
	for _, child in tree.children or {} do
		local found = action(child, name)
		if found then return found end
	end
	return nil
end

local function select_row(s: any, id: string, index: number)
	assert(tasks.event(s, { act = "task-detail=" .. id .. ":" .. index }, noop_dispatch, noop_confirm))
	return assert(model.selected(s))
end

local function capture(): ({ any }, any)
	local calls = {}
	local function dispatch(_s: any, payload: any)
		table.insert(calls, payload)
		return true
	end
	return calls, dispatch
end

local function confirm_now(_s: any, _title: string, _detail: string, _label: string, run: () -> ()) run() end

-- Safely ignore unrelated files and malformed records; valid jobs still render.
test("safe read ignores notes, malformed and non-job JSON", function()
	reset(true)
	put("readme.txt", "not a job")
	put("bad.json", "{")
	put("unrelated.json", { hello = "world" })
	put("valid.json", job("valid", { task({ state = "idle", done = true, reply = "完成" }) }))
	local s = setup()
	assert(s.tasks.total == 1)
	assert(reads[DIR .. "/readme.txt"] == nil)
	assert(reads[DIR .. "/unrelated.json"] ~= nil)
	assert(reads[DIR .. "/bad.json"] ~= nil)
	assert(model.locate(s, "valid", 1).state == "succeeded")
	local rendered = tasks.render(s)
	assert(find_text(rendered, "小满"))
end)

test("legacy state and missing fields are normalized without inventing metadata", function()
	reset(true)
	put("legacy.json", { tasks = { { bot = "旧 Bot", state = "error", done = true, error = "失败" } } })
	local s = setup()
	local row = assert(model.locate(s, "legacy", 1))
	assert(row.state == "failed" and row.can_retry == false)
	assert(row.done and row.job.done)
	assert(row.cwd == nil and row.started_at == nil and row.actual_model == nil)
	assert(model.stamp(row.started_at) == "时间未知")
	assert(model.duration(row.started_at, row.updated_at) == "耗时未知")
	local rendered = tasks.render(s)
	assert(find_text(rendered, "项目未知"))
	select_row(s, "legacy", 1)
	local detail = tasks.render(s)
	assert(action(detail, "task-retry") == nil)
	assert(action(detail, "task-open-diff") == nil)
end)

test("file stat avoids unchanged full reads and notices changes and deletions", function()
	reset(true)
	put("live.json", job("live", { task({ state = "working" }) }), 10)
	put("done.json", job("done", { task({ state = "succeeded", done = true }) }, { done = true }), 10)
	local s = setup()
	assert(reads[DIR .. "/live.json"] == 1 and reads[DIR .. "/done.json"] == 1)
	tasks.refresh(s)
	assert(reads[DIR .. "/live.json"] == 1 and reads[DIR .. "/done.json"] == 1)
	replace("live.json", job("live", { task({ state = "failed", done = true, can_retry = true, pane = 4 }) }), 11)
	tasks.refresh(s)
	assert(reads[DIR .. "/live.json"] == 2 and reads[DIR .. "/done.json"] == 1)
	assert(model.locate(s, "live", 1).can_retry)
	mock.files[DIR .. "/done.json"] = nil
	stats[DIR .. "/done.json"] = nil
	local remaining = {}
	for _, name in mock.directories[DIR] do
		if name ~= "done.json" then table.insert(remaining, name) end
	end
	mock.directories[DIR] = remaining
	tasks.refresh(s)
	assert(model.locate(s, "done", 1) == nil and s.tasks.total == 1)
end)

test("without stat running records are reread and terminal cache is bounded", function()
	reset(false)
	put("running.json", job("running", { task({ state = "working" }) }))
	put("terminal.json", job("terminal", { task({ state = "succeeded", done = true }) }, { done = true }))
	local s = setup()
	tasks.refresh(s)
	assert(reads[DIR .. "/running.json"] == 2)
	assert(reads[DIR .. "/terminal.json"] == 1)
	-- Manual refresh explicitly bypasses the bounded terminal cache.
	assert(tasks.event(s, { act = "task-refresh" }, noop_dispatch, noop_confirm))
	assert(reads[DIR .. "/terminal.json"] == 2)
	mock.api.now = function() return NOW + 31000 end
	tasks.refresh(s)
	assert(reads[DIR .. "/terminal.json"] == 3)
end)

test("partial JSON keeps last valid snapshot and reports the read failure", function()
	reset(true)
	put("atomic.json", job("atomic", { task({ state = "working" }) }), 10)
	local s = setup()
	mock.files[DIR .. "/atomic.json"] = "{"
	stats[DIR .. "/atomic.json"] = { mtime = 11, size = 1 }
	tasks.refresh(s)
	assert(model.locate(s, "atomic", 1) ~= nil)
	assert(s.tasks.total == 1)
	assert(string.find(s.tasks.error, "暂时保留", 1, true) ~= nil)
end)

test("missing directory has empty state and recovery preserves valid snapshots", function()
	reset(true)
	mock.directories[DIR] = nil
	local s = setup()
	assert(s.tasks.total == 0 and s.tasks.loaded)
	assert(find_text(tasks.render(s), "目录不可读"))
	mock.directories[DIR] = {}
	put("new.json", job("new", { task() }))
	tasks.refresh(s)
	assert(s.tasks.total == 1 and s.tasks.load_error == nil)
end)

test("pagination, compound filters and empty filter recovery", function()
	reset(true)
	local many = {}
	for i = 1, 25 do
		table.insert(
			many,
			task({
				bot = if i % 2 == 0 then "小满" else "嘎子",
				state = if i % 3 == 0 then "failed" else "working",
				index = i,
			})
		)
	end
	put("many.json", job("many", many))
	put("other.json", job("other", { task({ bot = "铁柱", cwd = "/work/other", dispatcher = "x" }) }))
	local s = setup()
	assert(#model.visible(s) == 26)
	assert(#model.page_rows(s) == model.PAGE_SIZE)
	assert(s.tasks.pages == 3)
	assert(tasks.event(s, { act = "task-page-next" }, noop_dispatch, noop_confirm))
	assert(s.tasks.page == 2 and #model.page_rows(s) == model.PAGE_SIZE)
	assert(tasks.event(s, { act = "task-filter-bot=小满" }, noop_dispatch, noop_confirm))
	assert(s.tasks.page == 1 and #model.visible(s) == 12)
	assert(tasks.event(s, { act = "task-filter-state=failed" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 4)
	assert(tasks.event(s, { act = "task-filter-project=nope" }, noop_dispatch, noop_confirm) == false)
	assert(tasks.event(s, { act = "task-filter-state=bogus" }, noop_dispatch, noop_confirm) == false)
	assert(tasks.event(s, { act = "task-filter-clear" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 26 and s.tasks.filters.archive == "active")
end)

test("missing project and dispatcher are selectable without inventing a workspace", function()
	reset(true)
	put("legacy.json", { job_id = "legacy", tasks = { { bot = "翠花", done = true, state = "idle" } } })
	put("recent.json", job("recent", { task({ cwd = "/work/a=b" }) }))
	local s = setup()
	for _, kind in { "project", "dispatcher" } do
		assert(tasks.event(s, { act = "task-picker=" .. kind }, noop_dispatch, noop_confirm))
		assert(find_text(tasks.render(s), "未知"))
		assert(tasks.event(s, { act = "task-filter-" .. kind .. "=未知" }, noop_dispatch, noop_confirm))
		local rows = model.visible(s)
		assert(#rows == 1 and rows[1].job_id == "legacy" and rows[1].cwd == nil)
		assert(tasks.event(s, { act = "task-filter-clear" }, noop_dispatch, noop_confirm))
	end
	assert(tasks.event(s, { act = "task-filter-project=/work/a=b" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 1 and model.visible(s)[1].job_id == "recent")
end)

local function click(s: any, act: string, confirm: any?)
	assert(tasks.event(s, { act = act }, function() error("archive must not dispatch") end, confirm or noop_confirm))
end

test("filtered cross-page selection archives only checked items and restores them after reload", function()
	reset(true)
	local many = {}
	for _ = 1, 14 do
		table.insert(many, task({ done = true, state = "succeeded" }))
	end
	table.insert(many, task({ done = true, state = "failed", bot = "铁柱" }))
	put("many.json", job("many", many))
	local original = mock.files[DIR .. "/many.json"]
	local s = setup()
	click(s, "task-multi")
	click(s, "task-check=many:15")
	click(s, "task-filter-bot=小满")
	assert(find_text(tasks.render(s), "已选 0 / 14"))
	click(s, "task-select-all")
	click(s, "task-page-next")
	assert(action(tasks.render(s), "task-check=many:14"))
	click(s, "task-check=many:14")
	assert(find_text(tasks.render(s), "已选 13 / 14"))
	click(s, "task-archive")
	assert(#model.visible(s) == 14 and next(saved) == nil)
	click(s, "task-archive", confirm_now)
	s = setup()
	local active = model.visible(s)
	assert(#active == 2 and active[1].index == 14 and active[2].bot == "铁柱")
	click(s, "task-filter-archive=archived")
	assert(#model.visible(s) == 13)
	click(s, "task-multi")
	click(s, "task-select-all")
	click(s, "task-restore", confirm_now)
	assert(#model.visible(s) == 0 and #model.visible(setup()) == 15)
	assert(mock.files[DIR .. "/many.json"] == original)
end)

test("one-click counts and skips unresolved siblings and freezes the confirmed scope", function()
	reset(false)
	put(
		"mixed.json",
		job("mixed", {
			task({ done = true, state = "succeeded" }),
			task({ done = true, state = "failed" }),
			task(),
			task({ state = "waiting_input" }),
			task({ state = "queued" }),
			task({ done = true, state = "unknown" }),
			task({ done = false, state = "timeout" }),
			task({ done = true, state = "timeout" }),
			task({ done = true, state = "lost" }),
		})
	)
	local s = setup()
	click(s, "task-archive-all", function(_, title, detail, _, run)
		assert(title == "归档 2 条任务？" and detail:find("跳过 7 条"))
		put("later.json", job("later", { task({ done = true, state = "succeeded" }) }))
		run()
	end)
	assert(#model.visible(s) == 8 and not model.locate(s, "later", 1).archived)
	click(s, "task-multi")
	assert(not action(tasks.render(s), "task-check=mixed:4"))
	click(s, "task-select-all")
	assert(find_text(tasks.render(s), "已选 3 / 3"))
end)

test("restored old records remain visible while manual archives survive zero days", function()
	reset(true)
	put(
		"old.json",
		job("old", { task({ done = true, state = "succeeded" }) }, { updated_at = NOW / 1000 - 40 * 86400 })
	)
	local s = setup()
	assert(#model.visible(s) == 0)
	click(s, "task-filter-archive=archived")
	click(s, "task-multi")
	click(s, "task-check=old:1")
	click(s, "task-restore", confirm_now)
	s = setup()
	assert(#model.visible(s) == 1)
	click(s, "task-archive-all", confirm_now)
	click(s, "task-settings")
	click(s, "task-archive-edit=0")
	assert(#model.visible(setup()) == 0)
end)

test("stale confirmation or failed persistence leaves the entire batch untouched", function()
	reset(false)
	local done = task({ done = true, state = "succeeded" })
	put("pair.json", job("pair", { done, done }))
	local s = setup()
	click(s, "task-archive-all", function(_, _, _, _, run)
		replace("pair.json", job("pair", { done, task() }), NOW)
		run()
	end)
	assert(s.tasks.error:find("状态已变化") and next(saved) == nil and #model.visible(s) == 2)
	readonly = true
	click(s, "task-archive-all", confirm_now)
	assert(s.tasks.error:find("未保存") and #model.visible(s) == 2)
end)

test("explicit logical archive is viewable and zero disables archiving without deletion", function()
	reset(true)
	put(
		"explicit.json",
		job("explicit", { task({ state = "succeeded", done = true, output_file = "/deliverable.md" }) }, {
			done = true,
			archived = true,
		})
	)
	local s = setup()
	assert(#model.visible(s) == 0)
	assert(tasks.event(s, { act = "task-filter-archive=archived" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 1 and model.locate(s, "explicit", 1).job.archived)
	assert(tasks.event(s, { act = "task-settings" }, noop_dispatch, noop_confirm))
	assert(tasks.event(s, { act = "task-archive-edit", value = 0 }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 0)
	assert(tasks.event(s, { act = "task-filter-archive=active" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 1 and not model.locate(s, "explicit", 1).job.archived)
	assert(mock.files[DIR .. "/explicit.json"] ~= nil)
end)

test("time filters exclude unknown dates and archived view remains accessible", function()
	reset(true)
	put(
		"old.json",
		job("old", {
			task({
				state = "succeeded",
				done = true,
				output_file = "/deliverable.md",
				started_at = NOW / 1000 - 31 * 86400,
				updated_at = NOW / 1000 - 31 * 86400,
			}),
		}, {
			done = true,
			created_at = NOW / 1000 - 31 * 86400,
			updated_at = NOW / 1000 - 31 * 86400,
		})
	)
	put("unknown.json", { job_id = "unknown", tasks = { { bot = "无时间任务", state = "working" } } })
	local s = setup()
	assert(#model.visible(s) == 1 and model.locate(s, "old", 1) ~= nil)
	assert(model.locate(s, "old", 1).job.archived)
	assert(mock.files[DIR .. "/old.json"] ~= nil)
	assert(tasks.event(s, { act = "task-filter-archive=archived" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 1 and model.visible(s)[1].job_id == "old")
	assert(tasks.event(s, { act = "task-filter-archive=all" }, noop_dispatch, noop_confirm))
	assert(tasks.event(s, { act = "task-filter-time=day" }, noop_dispatch, noop_confirm))
	assert(#model.visible(s) == 0)
end)

test("archive setting persists default, zero disable and invalid rejection", function()
	reset(true)
	put(
		"old.json",
		job("old", { task({ state = "succeeded", done = true }) }, {
			done = true,
			created_at = NOW / 1000 - 31 * 86400,
			updated_at = NOW / 1000 - 31 * 86400,
		})
	)
	local s = setup()
	assert(model.archive_days(s) == 30 and #model.visible(s) == 0)
	assert(tasks.event(s, { act = "task-settings" }, noop_dispatch, noop_confirm))
	assert(tasks.event(s, { act = "task-archive-edit", value = 0 }, noop_dispatch, noop_confirm))
	assert(saved.team_archive_days == 0)
	assert(#model.visible(s) == 1)
	local count = reads[DIR .. "/old.json"]
	assert(tasks.event(s, { act = "task-archive-edit", value = "bad" }, noop_dispatch, noop_confirm))
	assert(saved.team_archive_days == 0 and reads[DIR .. "/old.json"] == count)
	assert(tasks.event(s, { act = "task-archive-edit", value = -1 }, noop_dispatch, noop_confirm))
	assert(saved.team_archive_days == 0)
end)

test("task actions require confirmation and emit exact one-based payload", function()
	reset(true)
	put("live.json", job("live", { task({ state = "working", pane = 42 }) }))
	local s = setup()
	select_row(s, "live", 1)
	local calls, dispatch = capture()
	local confirmation
	assert(tasks.event(s, { act = "task-interrupt" }, dispatch, function(_s, title, _detail, _label, run)
		assert(string.find(title, "中断", 1, true))
		confirmation = run
	end))
	assert(#calls == 0)
	confirmation()
	assert(#calls == 1)
	local payload = calls[1]
	assert(payload.op == "task_action" and payload.action == "interrupt")
	assert(payload.job_id == "live" and payload.index == 1 and payload.prompt == nil)
	assert(tasks.event(s, { act = "task-jump" }, dispatch, confirm_now))
	assert(calls[2].action == "jump")
end)

test("stale confirmation rechecks state instead of interrupting completed task", function()
	reset(true)
	put("live.json", job("live", { task({ state = "working" }) }), 10)
	local s = setup()
	select_row(s, "live", 1)
	local calls, dispatch = capture()
	local run
	tasks.event(s, { act = "task-interrupt" }, dispatch, function(_s, _title, _detail, _label, cb) run = cb end)
	replace("live.json", job("live", { task({ state = "succeeded", done = true }) }, { done = true }), 11)
	tasks.refresh(s)
	run()
	assert(#calls == 0)
	assert(string.find(s.tasks.error, "更新", 1, true) ~= nil)
end)

test("unbound legacy launch cannot retry or enter completed-only archive", function()
	reset(true)
	put("lost.json", job("lost", { task({ state = "failed", done = true, can_retry = true }) }))
	local s = setup()
	local row = model.locate(s, "lost", 1)
	assert(row.state == "lost" and not row.can_retry and not row.resolved)
	select_row(s, "lost", 1)
	local calls, dispatch = capture()
	tasks.event(s, { act = "task-retry" }, dispatch, confirm_now)
	assert(s.tasks.retry_target == nil and #calls == 0)
end)

test("only retryable failed jobs can retry; confirmation creates blank fresh prompt", function()
	reset(true)
	put(
		"fail.json",
		job("fail", {
			task({ state = "failed", done = true, can_retry = true, pane = 5, fallback_model = "sonnet" }),
			task({ state = "failed", done = true, can_retry = false, error = "no" }),
		})
	)
	local s = setup()
	select_row(s, "fail", 2)
	local calls, dispatch = capture()
	tasks.event(s, { act = "task-retry" }, dispatch, confirm_now)
	assert(s.tasks.retry_target == nil and #calls == 0)
	select_row(s, "fail", 1)
	assert(tasks.event(s, { act = "task-retry" }, dispatch, confirm_now))
	assert(s.tasks.retry_target == "fail:1" and s.tasks.retry_prompt.text == "")
	assert(not s.tasks.use_fallback and tasks.event(s, { act = "task-use-fallback" }, dispatch, noop_confirm))
	tasks.event(s, { act = "task-retry-submit" }, dispatch, noop_confirm)
	assert(#calls == 0 and s.tasks.retry_target == "fail:1")
	assert(tasks.event(s, {
		ev = "edit",
		id = "tasks.task-retry-prompt",
		from = 0,
		to = 0,
		text = "  请重新实现并验证🙂  ",
		cursor = 14,
	}, dispatch, noop_confirm))
	assert(tasks.event(s, { act = "task-retry-submit" }, dispatch, noop_confirm))
	assert(#calls == 1)
	local payload = calls[1]
	assert(payload.op == "task_action" and payload.action == "retry")
	assert(payload.job_id == "fail" and payload.index == 1)
	assert(payload.use_fallback == true)
	assert(payload.prompt == "请重新实现并验证🙂")
	assert(mock.files[DIR .. "/fail.json"]:find("请重新实现", 1, true) == nil)
end)

test("retry target state is rechecked at final submission", function()
	reset(true)
	put("fail.json", job("fail", { task({ state = "failed", done = true, can_retry = true, not_started = true }) }), 10)
	local s = setup()
	select_row(s, "fail", 1)
	local calls, dispatch = capture()
	tasks.event(s, { act = "task-retry" }, dispatch, confirm_now)
	s.tasks.retry_prompt.text = "new instruction"
	replace("fail.json", job("fail", { task({ state = "failed", done = true, can_retry = false }) }), 11)
	tasks.refresh(s)
	tasks.event(s, { act = "task-retry-submit" }, dispatch, noop_confirm)
	assert(#calls == 0)
end)

test("resume is confirmed and blocked for missing legacy session", function()
	reset(true)
	put(
		"sessions.json",
		job("sessions", {
			task({ state = "lost", done = true, sid = "session-id" }),
			task({ state = "lost", done = true, sid = false }),
		}, { session = "job-session" })
	)
	local s = setup()
	select_row(s, "sessions", 1)
	local calls, dispatch = capture()
	assert(tasks.event(s, { act = "task-resume" }, dispatch, confirm_now))
	assert(#calls == 1 and calls[1].op == "task_action" and calls[1].action == "resume")
	select_row(s, "sessions", 2)
	assert(tasks.event(s, { act = "task-resume" }, dispatch, confirm_now))
	assert(#calls == 2 and calls[2].index == 2)
	put("no-session.json", { job_id = "no-session", tasks = { { bot = "旧 Bot", state = "lost", done = true } } })
	tasks.refresh(s)
	select_row(s, "no-session", 1)
	assert(tasks.event(s, { act = "task-resume" }, dispatch, confirm_now))
	assert(#calls == 2)
	assert(string.find(s.tasks.error, "没有会话编号", 1, true) ~= nil)
end)

test("archive edit input saves valid values and retains unsaved invalid input", function()
	reset(true)
	local s = setup()
	assert(tasks.event(s, { act = "task-settings" }, noop_dispatch, noop_confirm))
	assert(
		tasks.event(
			s,
			{ ev = "edit", id = "task-archive-days", from = 0, to = 2, text = "0", cursor = 1 },
			noop_dispatch,
			noop_confirm
		)
	)
	assert(saved.team_archive_days == 0)
	assert(
		tasks.event(
			s,
			{ ev = "edit", id = "task-archive-days", from = 0, to = 1, text = "bad", cursor = 3 },
			noop_dispatch,
			noop_confirm
		)
	)
	assert(saved.team_archive_days == 0 and s.tasks.archive_input.text == "bad")
	assert(string.find(s.tasks.error, "尚未保存", 1, true) ~= nil)
end)

test("artifact and diff use existing open payloads without confirmation or file access", function()
	reset(true)
	put(
		"done.json",
		job("done", {
			task({
				state = "succeeded",
				done = true,
				output_file = "/work/demo/result.md",
				artifact_exists = true,
			}),
		}, { done = true })
	)
	local s = setup()
	select_row(s, "done", 1)
	local calls, dispatch = capture()
	assert(tasks.event(s, { act = "task-open-artifact" }, dispatch, noop_confirm))
	assert(calls[1].op == "open" and calls[1].path == "/work/demo/result.md")
	assert(tasks.event(s, { act = "task-open-diff" }, dispatch, noop_confirm))
	assert(calls[2].op == "open_diff" and calls[2].cwd == "/work/demo")
	local path = DIR .. "/done.json"
	mock.files[path] = nil -- The operation must not inspect or mutate an artifact.
	assert(tasks.event(s, { act = "task-open-artifact" }, dispatch, noop_confirm))
	assert(#calls == 3)
end)

test("renderer supplies filters, empty state and no actions for missing confirm integration", function()
	reset(true)
	local s = setup()
	local tree = tasks.render(s)
	assert(find_text(tree, "暂无任务记录"))
	assert(action(tree, "task-refresh") ~= nil)
	assert(tasks.event(s, { ev = "edit", id = "other", text = "x" }, noop_dispatch, noop_confirm) == false)
	assert(tasks.event(s, { act = "unknown" }, noop_dispatch, noop_confirm) == false)
end)

test("facet counts respect non-state filters and match clicked state filter results", function()
	reset(true)
	put(
		"facets.json",
		job("facets", {
			task({ bot = "小满", cwd = "/work/a", state = "working" }),
			task({ bot = "小满", cwd = "/work/a", state = "queued" }),
			task({ bot = "小满", cwd = "/work/a", state = "waiting_input" }),
			task({ bot = "小满", cwd = "/work/a", state = "failed", done = true, error = "boom" }),
			task({ bot = "小满", cwd = "/work/a", state = "timeout", done = true }),
			task({ bot = "小满", cwd = "/work/a", state = "lost", done = true }),
			task({ bot = "铁柱", cwd = "/work/b", state = "working" }),
			task({ bot = "铁柱", cwd = "/work/b", state = "failed", done = true, error = "other" }),
		})
	)
	put(
		"old-archived.json",
		job("old-archived", {
			task({ bot = "小满", cwd = "/work/a", state = "failed", done = true, error = "archived" }),
		}, { updated_at = NOW / 1000 - 40 * 86400 })
	)
	local s = setup()
	assert(tasks.event(s, { act = "task-filter-project=/work/a" }, noop_dispatch, noop_confirm))
	local counts = model.facet_counts(s)
	assert(counts.all == 6 and counts.working == 1 and counts.queued == 1 and counts.waiting_input == 1)
	assert(counts.failed == 1 and counts.timeout == 1 and counts.lost == 1 and counts.abnormal == 2)

	for _, st in { "all", "working", "waiting_input", "failed", "timeout", "lost" } do
		assert(tasks.event(s, { act = "task-filter-state=" .. st }, noop_dispatch, noop_confirm))
		local visible = model.visible(s)
		assert(#visible == (counts :: any)[st], "state " .. st .. " count mismatch: " .. tostring(#visible))
	end

	-- Verify rendered facet chips match active filter counts.
	assert(tasks.event(s, { act = "task-filter-state=all" }, noop_dispatch, noop_confirm))
	local rendered = tasks.render(s)
	assert(find_text(rendered, "全部 6"))
	assert(find_text(rendered, "运行中 1"))
	assert(find_text(rendered, "待确认 1"))
	assert(find_text(rendered, "失败 1"))
	assert(find_text(rendered, "超时 1"))
	assert(find_text(rendered, "失联 1"))

	-- When waiting_input == 0 (no hole in Lua array), failed/timeout/lost chips must still render.
	assert(tasks.event(s, { act = "task-filter-project=/work/b" }, noop_dispatch, noop_confirm))
	local rendered_no_wait = tasks.render(s)
	assert(find_text(rendered_no_wait, "失败 1"))
	assert(find_text(rendered_no_wait, "超时 0"))
	assert(find_text(rendered_no_wait, "失联 0"))
end)

mock.reset()
print("tasks tests: " .. passed .. " passed")
