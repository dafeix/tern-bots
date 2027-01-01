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

test(
	"P0-2 separates execution returned from delivery conclusions and handles corrupt/stale/runtime-collision",
	function()
		reset(true)
		local s = setup()
		put(
			"impl.json",
			job("impl", {
				task({
					bot = "impl-bot",
					state = "succeeded",
					done = true,
					model = "envision/gpt-6.2-sol",
					actual_model = "envision/gpt-6.2-sol",
					version = "v2",
					reply = "已修复",
				}),
			}, { done = true })
		)
		put(
			"rev_blocked.json",
			job("rev_blocked", {
				task({
					bot = "rev-bot",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision/glm-5.3",
					version = "v1",
					reply = "发现两项中风险",
					delivery = {
						status = "review_blocked",
						check_type = "static_review",
						version = "v1",
						source = { kind = "bot", name = "rev-bot", role = "review" },
						blockers = {
							{ id = "b1", severity = "medium", summary = "问题1", status = "open" },
							{ id = "b2", severity = "medium", summary = "问题2", status = "open" },
						},
						next_owner = "impl-bot",
					},
					delivery_history = {
						{ status = "passed", version = "v0", stale = true, stale_reason = "version_mismatch" },
					},
				}),
			}, { done = true })
		)
		put(
			"rev_pending_rt.json",
			job("rev_pending_rt", {
				task({
					bot = "rev-bot",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision/glm-5.3",
					version = "v2",
					reply = "静态审查通过",
					delivery = {
						status = "passed",
						check_type = "static_review",
						version = "v2",
						requires_runtime_test = true,
						runtime_test_done = false,
						model_check = { status = "ok" },
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		put(
			"rev_clash.json",
			job("rev_clash", {
				task({
					bot = "rev-bot",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision_xbpm/gpt-6.2-sol",
					model_chain = { "envision/glm-5.3", "envision_xbpm/gpt-6.2-sol" },
					fallback_used = true,
					version = "v2",
					review_of = { job_id = "impl", index = 1, version = "v2" },
					delivery = {
						status = "passed",
						check_type = "static_review",
						version = "v2",
						model_check = { status = "ok" },
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		put(
			"corrupt_delivery.json",
			job("corrupt_delivery", {
				task({
					bot = "old-bot",
					state = "succeeded",
					done = true,
					reply = "原始回复仍可读",
					delivery = { status = "not-a-valid-status" },
				}),
			}, { done = true })
		)
		assert(tasks.refresh(s))
		local rb = model.locate(s, "rev_blocked", 1)
		assert(rb.state == "succeeded" and rb.execution_label == "执行已返回")
		assert(rb.delivery_status == "review_blocked" and rb.delivery_label == "审查阻塞 2 项")

		local prt = model.locate(s, "rev_pending_rt", 1)
		assert(prt.delivery_status == "pending_verification" and prt.delivery_label == "待实测")

		-- Cross-check downgrades fake passed receipt when runtime fallback collided with impl model!
		local rc = model.locate(s, "rev_clash", 1)
		assert(rc.delivery_status == "review_blocked")

		local cd = model.locate(s, "corrupt_delivery", 1)
		assert(
			cd.reply == "原始回复仍可读" and cd.delivery_status == "undetermined" and cd.delivery_error ~= nil
		)

		-- Summary ignores task page filter!
		assert(tasks.event(s, { act = "task-filter-state=failed" }, noop_dispatch, noop_confirm))
		local sum = model.board_summary(s, nil)
		assert(sum.blocker_count == 2)
		assert(sum.pending_accept == 2) -- rev_pending_rt + corrupt_delivery

		-- Invalid rework_of (same version / wrong cwd / non-implement) must NOT supersede rev_blocked!
		put(
			"rework_bad_ver.json",
			job("rework_bad_ver", {
				task({
					bot = "impl-bot",
					task_type = "implement",
					version = "v1",
					state = "succeeded",
					done = true,
					rework_of = { job_id = "rev_blocked", index = 1, version = "v1" },
				}),
			}, { done = true })
		)
		put(
			"rereview_bad_ver.json",
			job("rereview_bad_ver", {
				task({
					bot = "rev-bot",
					task_type = "review",
					version = "v1",
					state = "succeeded",
					done = true,
					review_of = { job_id = "rework_bad_ver", index = 1, version = "v1" },
					delivery = {
						status = "pending_verification",
						check_type = "static_review",
						version = "v1",
						model_check = { status = "ok" },
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		put(
			"rework_bad_cwd.json",
			job("rework_bad_cwd", {
				task({
					bot = "impl-bot",
					task_type = "implement",
					cwd = "/other/repo",
					version = "v2",
					state = "succeeded",
					done = true,
					rework_of = { job_id = "rev_blocked", index = 1, version = "v1" },
				}),
			}, { done = true })
		)
		put(
			"rereview_bad_cwd.json",
			job("rereview_bad_cwd", {
				task({
					bot = "rev-bot",
					task_type = "review",
					cwd = "/other/repo",
					version = "v2",
					state = "succeeded",
					done = true,
					review_of = { job_id = "rework_bad_cwd", index = 1, version = "v2" },
					delivery = {
						status = "pending_verification",
						check_type = "static_review",
						version = "v2",
						model_check = { status = "ok" },
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		assert(tasks.refresh(s))
		local still_rb = model.locate(s, "rev_blocked", 1)
		assert(still_rb.superseded ~= true, "unverified rework_of must NOT supersede blocked review")

		-- Unreturned, unverified, and blocker-omitting new-version reviews MUST NOT supersede rev_blocked!
		put(
			"rework_v2.json",
			job("rework_v2", {
				task({
					bot = "impl-bot",
					task_type = "implement",
					version = "v2",
					state = "succeeded",
					done = true,
					model = "envision/gpt-6.2-sol",
					actual_model = "envision/gpt-6.2-sol",
					model_chain = { "envision/gpt-6.2-sol" },
					model_evidence_source = "runner_chain",
					model_evidence_complete = true,
					rework_of = { job_id = "rev_blocked", index = 1, version = "v1" },
				}),
			}, { done = true })
		)
		put(
			"rereview_v2_working.json",
			job("rereview_v2_working", {
				task({
					bot = "rev-bot",
					task_type = "review",
					version = "v2",
					state = "working",
					done = false,
					review_of = { job_id = "rework_v2", index = 1, version = "v2" },
				}),
			}, { done = false })
		)
		put(
			"rereview_v2_unverified.json",
			job("rereview_v2_unverified", {
				task({
					bot = "rev-bot",
					task_type = "review",
					version = "v2",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision/glm-5.3",
					model_chain = { "envision/glm-5.3" },
					model_evidence_source = "host_snapshot",
					model_evidence_complete = false,
					review_of = { job_id = "rework_v2", index = 1, version = "v2" },
					delivery = {
						status = "pending_verification",
						check_type = "static_review",
						version = "v2",
						model_check = { status = "ok" },
						blockers = {
							{ id = "b1", severity = "medium", summary = "问题1", status = "resolved" },
							{ id = "b2", severity = "medium", summary = "问题2", status = "resolved" },
						},
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		put(
			"rereview_v2_omit.json",
			job("rereview_v2_omit", {
				task({
					bot = "rev-bot",
					task_type = "review",
					version = "v2",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision/glm-5.3",
					model_chain = { "envision/glm-5.3" },
					model_evidence_source = "runner_chain",
					model_evidence_complete = true,
					review_of = { job_id = "rework_v2", index = 1, version = "v2" },
					delivery = {
						status = "pending_verification",
						check_type = "static_review",
						version = "v2",
						model_check = { status = "ok" },
						blockers = {},
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		assert(tasks.refresh(s))
		local unv_rev = model.locate(s, "rereview_v2_unverified", 1)
		assert(
			unv_rev.delivery_status == "unverified",
			"pending_verification with host_snapshot must downgrade to unverified"
		)
		assert(
			model.locate(s, "rev_blocked", 1).superseded ~= true,
			"unreturned/unverified/blocker-omitting review must NOT supersede rev_blocked"
		)

		-- Trusted, linked, new-version review that explicitly disposes b1 & b2 supersedes rev_blocked!
		put(
			"rereview_v2.json",
			job("rereview_v2", {
				task({
					bot = "rev-bot",
					task_type = "review",
					version = "v2",
					state = "succeeded",
					done = true,
					model = "envision/glm-5.3",
					actual_model = "envision/glm-5.3",
					model_chain = { "envision/glm-5.3" },
					model_evidence_source = "runner_chain",
					model_evidence_complete = true,
					review_of = { job_id = "rework_v2", index = 1, version = "v2" },
					delivery = {
						status = "pending_verification",
						check_type = "static_review",
						version = "v2",
						model_check = { status = "ok" },
						blockers = {
							{ id = "b1", severity = "medium", summary = "问题1", status = "resolved" },
							{ id = "b2", severity = "medium", summary = "问题2", status = "resolved" },
						},
						source = { kind = "bot", name = "rev-bot", role = "review" },
					},
				}),
			}, { done = true })
		)
		assert(tasks.refresh(s))
		local old_rb = model.locate(s, "rev_blocked", 1)
		assert(old_rb.superseded == true and old_rb.superseded_by == "rereview_v2:1")
		local sum_after = model.board_summary(s, nil)
		assert(sum_after.blocker_count == 1) -- rev_clash only; rev_blocked is superseded!

		-- Verify detail panel keeps close button [title="关闭任务详情"] outside the scroll container!
		assert(tasks.event(s, { act = "task-filter-clear" }, noop_dispatch, noop_confirm))
		assert(tasks.event(s, { act = "task-detail=rev_blocked:1" }, noop_dispatch, noop_confirm))
		local tree = tasks.render(s)
		assert(find_text(tree, "执行已返回"))
		assert(find_text(tree, "审查阻塞 2 项"))
		assert(find_text(tree, "旧版/迟到证据"))
		assert(find_text(tree, "已被新版替代"))
		local found_pinned_head, found_in_scroll = false, false
		local function walk_head(node: any, in_scroll: boolean)
			if type(node) ~= "table" then return end
			local next_scroll = in_scroll or node.kind == "scroll"
			if node.props and node.props.class == "tb-task-detail-head" then
				if in_scroll then
					found_in_scroll = true
				else
					found_pinned_head = true
				end
			end
			for _, child in (node.children or {}) do
				walk_head(child, next_scroll)
			end
		end
		walk_head(tree, false)
		assert(
			found_pinned_head and not found_in_scroll,
			"detail header with close button must be pinned outside scroll container"
		)

		-- Manual confirm actions fail closed without sending host_user_confirm / manual_accept.
		local sent_confirm = false
		for _, act in { "task-confirm-passed", "task-confirm-pending-verify", "task-confirm-resolve-blockers" } do
			assert(tasks.event(s, { act = act }, function()
				sent_confirm = true
				return true
			end, function() sent_confirm = true end))
			assert(not sent_confirm, act .. " must fail closed")
			assert(type(s.tasks.error) == "string" and string.find(s.tasks.error, "人工确认", 1, true) ~= nil)
		end
	end
)

test("superseded review marks linked verify superseded without rework button or active blocker", function()
	reset(true)
	local ts_base = 1798700000
	put(
		"impl-v1.json",
		job("impl-v1", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_base - 10,
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts_base - 10, updated_at = ts_base - 10 })
	)
	put(
		"rev-v1.json",
		job("rev-v1", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_base,
				delivery_rev = 1,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_base, updated_at = ts_base })
	)
	put(
		"verify-v1.json",
		job("verify-v1", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_base,
				delivery_rev = 1,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-v1", index = 1, version = "v1", attempt = 1 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "passed",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "passed",
					model_check = { status = "ok" },
					verify_check = { status = "ok" },
					evidence = { { label = "旧轮次实测", ref = "verify-v1#1", path = "tests/v1.log" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts_base, updated_at = ts_base })
	)
	-- Before any replacement: verify-v1 is passed and not superseded.
	local s = setup()
	local v1_before = assert(model.locate(s, "verify-v1", 1))
	assert(v1_before.delivery_status == "passed" and v1_before.superseded ~= true)

	-- An unverified newer review must NOT supersede rev-v1 or verify-v1.
	put(
		"rev-v1-unv.json",
		job("rev-v1-unv", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_base + 5,
				delivery_rev = 1,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "host_snapshot",
				model_evidence_complete = false,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_base + 5, updated_at = ts_base + 5 })
	)
	assert(tasks.refresh(s))
	assert(model.locate(s, "rev-v1", 1).superseded ~= true)
	assert(model.locate(s, "verify-v1", 1).superseded ~= true)
	assert(model.locate(s, "verify-v1", 1).delivery_status == "passed")

	-- Trusted newer review supersedes rev-v1 AND synchronously supersedes verify-v1 (no red review_blocked, no rework button).
	put(
		"rev-v1-b.json",
		job("rev-v1-b", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_base + 10,
				delivery_rev = 1,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_base + 10, updated_at = ts_base + 10 })
	)
	assert(tasks.refresh(s))
	local r1_after = assert(model.locate(s, "rev-v1", 1))
	local v1_after = assert(model.locate(s, "verify-v1", 1))
	assert(r1_after.superseded == true and r1_after.superseded_by == "rev-v1-b:1")
	assert(v1_after.superseded == true and v1_after.superseded_by == "rev-v1-b:1")
	assert(v1_after.delivery_status == "unverified", "got " .. tostring(v1_after.delivery_status))
	assert(v1_after.delivery_receipt.verify_check_status == "blocked")
	assert(#v1_after.delivery_receipt.evidence == 1 and v1_after.delivery_receipt.evidence[1].ref == "verify-v1#1")
	local sum = model.board_summary(s, nil)
	assert(sum.blocker_count == 0, "superseded verify must not enter active blockers")
	assert(tasks.event(s, { act = "task-detail=verify-v1:1" }, noop_dispatch, noop_confirm))
	local detail = tasks.render(s)
	assert(find_text(detail, "该轮次已被新版替代（rev-v1-b:1）"))
	assert(find_text(detail, "旧轮次实测"))
	assert(action(detail, "task-rework-open") == nil, "superseded verify must NOT show rework button")
	assert(action(detail, "task-confirm-resolve-blockers") == nil)
end)

test("same-second dual reviews use unified (ts, job_id, index) descending tie-break", function()
	reset(true)
	local ts_tie = 1798700000
	put(
		"impl-tie.json",
		job("impl-tie", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie - 10,
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts_tie - 10, updated_at = ts_tie - 10 })
	)
	put(
		"rev-tie-100.json",
		job("rev-tie-100", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie,
				delivery_rev = 2,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 2,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_tie, updated_at = ts_tie })
	)
	put(
		"rev-tie-200.json",
		job("rev-tie-200", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_tie, updated_at = ts_tie })
	)
	put(
		"verify-tie-100.json",
		job("verify-tie-100", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				verify_of = { job_id = "rev-tie-100", index = 1, version = "v1", attempt = 2 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "passed",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "passed",
					model_check = { status = "ok" },
					verify_check = { status = "ok" },
					evidence = { { label = "旧轮次实测", ref = "verify-tie-100#1", path = "tests/v1.log" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts_tie, updated_at = ts_tie })
	)
	put(
		"verify-tie-200.json",
		job("verify-tie-200", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				verify_of = { job_id = "rev-tie-200", index = 1, version = "v1", attempt = 1 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "passed",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "passed",
					model_check = { status = "ok" },
					verify_check = { status = "ok" },
					evidence = { { label = "新轮次实测", ref = "verify-tie-200#1", path = "tests/v1-b.log" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts_tie, updated_at = ts_tie })
	)
	put(
		"verify-tie-100-fail.json",
		job("verify-tie-100-fail", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				verify_of = { job_id = "rev-tie-100", index = 1, version = "v1", attempt = 2 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "review_blocked",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "failed",
					model_check = { status = "ok" },
					blockers = { { id = "vb1", severity = "medium", summary = "旧失败记录", status = "open" } },
					evidence = { { label = "旧失败日志", ref = "verify-tie-100-fail#1" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts_tie, updated_at = ts_tie })
	)
	local s = setup()
	local r100 = assert(model.locate(s, "rev-tie-100", 1))
	local r200 = assert(model.locate(s, "rev-tie-200", 1))
	local v100 = assert(model.locate(s, "verify-tie-100", 1))
	local v200 = assert(model.locate(s, "verify-tie-200", 1))
	local v100f = assert(model.locate(s, "verify-tie-100-fail", 1))
	assert(r100.superseded == true and r100.superseded_by == "rev-tie-200:1")
	assert(r200.superseded ~= true)
	assert(v100.superseded == true and v100.superseded_by == "rev-tie-200:1")
	assert(v100.delivery_status == "unverified")
	assert(v200.superseded ~= true and v200.delivery_status == "passed")
	assert(v100f.superseded ~= true, "same-version review replacement must NOT swallow active failed verify")
	assert(v100f.delivery_status == "review_blocked")
	local sum = model.board_summary(s, nil)
	assert(sum.blocker_count == 1, "active failed verify must remain in active blockers under same-version Case 1")
	assert(tasks.event(s, { act = "task-detail=verify-tie-100-fail:1" }, noop_dispatch, noop_confirm))
	local vf_detail = tasks.render(s)
	assert(action(vf_detail, "task-rework-open") ~= nil, "active failed verify must keep rework button")
	assert(find_text(vf_detail, "确认解除阻塞"), "active failed verify must keep resolve-blockers button")

	-- Same-job dual reviews in the same second: larger index wins!
	put(
		"rev-batch-tie.json",
		job("rev-batch-tie", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie + 20,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts_tie + 20,
				delivery_rev = 1,
				review_of = { job_id = "impl-tie", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts_tie + 20, updated_at = ts_tie + 20 })
	)
	assert(tasks.refresh(s))
	local b1 = assert(model.locate(s, "rev-batch-tie", 1))
	local b2 = assert(model.locate(s, "rev-batch-tie", 2))
	assert(b1.superseded == true and b1.superseded_by == "rev-batch-tie:2")
	assert(b2.superseded ~= true)
end)

test("B1: same-version re-review keeps failed verify active; cross-version rework propagates superseded", function()
	reset(true)
	local ts = 1798701000
	put(
		"impl-b1.json",
		job("impl-b1", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 20,
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts - 20, updated_at = ts - 20 })
	)
	put(
		"rev-b1-r1.json",
		job("rev-b1-r1", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 10,
				delivery_rev = 1,
				review_of = { job_id = "impl-b1", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "open" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts - 10, updated_at = ts - 10 })
	)
	put(
		"verify-b1-fail.json",
		job("verify-b1-fail", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 5,
				delivery_rev = 1,
				review_of = { job_id = "impl-b1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-b1-r1", index = 1, version = "v1", attempt = 1 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "review_blocked",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "failed",
					model_check = { status = "ok" },
					blockers = { { id = "vb1", severity = "medium", summary = "实测失败", status = "open" } },
					evidence = { { label = "失败日志", ref = "verify-b1-fail#1" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts - 5, updated_at = ts - 5 })
	)
	-- Case 1: same-version re-review supersedes rev-b1-r1, MUST NOT swallow verify-b1-fail!
	put(
		"rev-b1-r2.json",
		job("rev-b1-r2", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts,
				delivery_rev = 1,
				review_of = { job_id = "impl-b1", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts, updated_at = ts })
	)
	local s = setup()
	assert(model.locate(s, "rev-b1-r1", 1).superseded == true)
	assert(model.locate(s, "rev-b1-r1", 1).superseded_by == "rev-b1-r2:1")
	local vf1 = assert(model.locate(s, "verify-b1-fail", 1))
	assert(vf1.superseded ~= true and vf1.delivery_status == "review_blocked")
	assert(model.board_summary(s, nil).blocker_count == 1)
	assert(tasks.event(s, { act = "task-detail=verify-b1-fail:1" }, noop_dispatch, noop_confirm))
	assert(action(tasks.render(s), "task-rework-open") ~= nil)

	-- Case 2: cross-version rework v2 + trusted review v2 DOES propagate superseded to verify-b1-fail!
	put(
		"impl-b1-v2.json",
		job("impl-b1-v2", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 10,
				rework_of = { job_id = "rev-b1-r1", index = 1, version = "v1" },
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts + 10, updated_at = ts + 10 })
	)
	put(
		"rev-b1-v2.json",
		job("rev-b1-v2", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 20,
				delivery_rev = 1,
				review_of = { job_id = "impl-b1-v2", index = 1, version = "v2" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v2",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts + 20, updated_at = ts + 20 })
	)
	assert(tasks.refresh(s))
	assert(model.locate(s, "rev-b1-r1", 1).superseded_by == "rev-b1-v2:1")
	local vf2 = assert(model.locate(s, "verify-b1-fail", 1))
	assert(vf2.superseded == true and vf2.superseded_by == "rev-b1-v2:1")
	assert(vf2.delivery_status == "review_blocked")
	assert(model.board_summary(s, nil).blocker_count == 0)
	assert(tasks.event(s, { act = "task-detail=verify-b1-fail:1" }, noop_dispatch, noop_confirm))
	assert(action(tasks.render(s), "task-rework-open") == nil)
end)

test("LC: direct rework of failed verify supersedes only on trusted review disposing vb1", function()
	reset(true)
	local ts = 1798703000
	put(
		"impl-lc.json",
		job("impl-lc", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 20,
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts - 20, updated_at = ts - 20 })
	)
	put(
		"rev-lc-r1.json",
		job("rev-lc-r1", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 10,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "open" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts - 10, updated_at = ts - 10 })
	)
	put(
		"verify-lc-fail.json",
		job("verify-lc-fail", {
			task({
				bot = "qa-bot",
				cwd = "/work/demo",
				task_type = "verify",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts - 5,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc", index = 1, version = "v1" },
				verify_of = { job_id = "rev-lc-r1", index = 1, version = "v1", attempt = 1 },
				model = "envision/deepseek-v4",
				actual_model = "envision/deepseek-v4",
				model_chain = { "envision/deepseek-v4" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "review_blocked",
					check_type = "runtime_test",
					version = "v1",
					revision = 1,
					runtime_test_done = true,
					runtime_test_result = "failed",
					model_check = { status = "ok" },
					blockers = { { id = "vb1", severity = "medium", summary = "实测失败", status = "open" } },
					evidence = { { label = "失败日志", ref = "verify-lc-fail#1" } },
					source = { kind = "bot", name = "qa-bot", role = "verify" },
				},
			}),
		}, { done = true, created_at = ts - 5, updated_at = ts - 5 })
	)
	put(
		"rev-lc-r2.json",
		job("rev-lc-r2", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v1",
				state = "succeeded",
				done = true,
				updated_at = ts,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc", index = 1, version = "v1" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts, updated_at = ts })
	)
	-- Direct rework targeting verify-lc-fail itself!
	put(
		"impl-lc-v2.json",
		job("impl-lc-v2", {
			task({
				bot = "impl-bot",
				cwd = "/work/demo",
				task_type = "implement",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 10,
				rework_of = { job_id = "verify-lc-fail", index = 1, version = "v1" },
				model = "envision/gpt-6.2-sol",
				actual_model = "envision/gpt-6.2-sol",
				model_chain = { "envision/gpt-6.2-sol" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
			}),
		}, { done = true, created_at = ts + 10, updated_at = ts + 10 })
	)
	-- Untrusted re-review MUST NOT supersede verify-lc-fail.
	put(
		"rev-lc-unv.json",
		job("rev-lc-unv", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 12,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_evidence_source = "host_snapshot",
				model_evidence_complete = false,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v2",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "unverified" },
					blockers = { { id = "vb1", severity = "medium", summary = "实测失败", status = "resolved" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts + 12, updated_at = ts + 12 })
	)
	local s = setup()
	local vf_unv = assert(model.locate(s, "verify-lc-fail", 1))
	assert(vf_unv.superseded ~= true and vf_unv.delivery_status == "review_blocked")
	assert(model.board_summary(s, nil).blocker_count == 1)

	-- Trusted re-review omitting vb1 MUST NOT supersede verify-lc-fail.
	put(
		"rev-lc-omit.json",
		job("rev-lc-omit", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 15,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v2",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = {},
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts + 15, updated_at = ts + 15 })
	)
	assert(tasks.refresh(s))
	local vf_omit = assert(model.locate(s, "verify-lc-fail", 1))
	assert(vf_omit.superseded ~= true and vf_omit.delivery_status == "review_blocked")
	assert(model.board_summary(s, nil).blocker_count == 1)
	assert(tasks.event(s, { act = "task-detail=verify-lc-fail:1" }, noop_dispatch, noop_confirm))
	assert(action(tasks.render(s), "task-rework-open") ~= nil)

	-- Trusted re-review resolving vb1 DOES supersede verify-lc-fail, even with Case 1 on rev-lc-r1!
	put(
		"rev-lc-v2.json",
		job("rev-lc-v2", {
			task({
				bot = "rev-bot",
				cwd = "/work/demo",
				task_type = "review",
				version = "v2",
				state = "succeeded",
				done = true,
				updated_at = ts + 20,
				delivery_rev = 1,
				review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
				model = "envision/glm-5.3",
				actual_model = "envision/glm-5.3",
				model_chain = { "envision/glm-5.3" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v2",
					revision = 1,
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					blockers = { { id = "vb1", severity = "medium", summary = "实测失败", status = "resolved" } },
					source = { kind = "bot", name = "rev-bot", role = "review" },
				},
			}),
		}, { done = true, created_at = ts + 20, updated_at = ts + 20 })
	)
	assert(tasks.refresh(s))
	local vf_ok = assert(model.locate(s, "verify-lc-fail", 1))
	assert(vf_ok.superseded == true and vf_ok.superseded_by == "rev-lc-v2:1")
	assert(vf_ok.delivery_status == "review_blocked")
	assert(model.board_summary(s, nil).blocker_count == 0)
	assert(tasks.event(s, { act = "task-detail=verify-lc-fail:1" }, noop_dispatch, noop_confirm))
	assert(action(tasks.render(s), "task-rework-open") == nil)
end)

local function find_by_class(tree: any, class_name: string): { any }
	local out = {}
	local function walk(node: any)
		if type(node) ~= "table" then return end
		local cls = node.props and node.props.class
		if type(cls) == "string" then
			for token in string.gmatch(cls, "%S+") do
				if token == class_name then
					table.insert(out, node)
					break
				end
			end
		end
		for _, child in (node.children or {}) do
			walk(child)
		end
	end
	walk(tree)
	return out
end

test("one_line and row_text fold newlines, truncate by UTF-8 chars, fall back cleanly and prefer error", function()
	assert(
		model.one_line("第一行\r\n第二行\n  第三行\t结尾  ", 40) == "第一行 第二行 第三行 结尾"
	)
	assert(model.one_line("你好世界！", 3) == "你好世…")
	assert(model.one_line("你好世界", 4) == "你好世界")
	assert(model.one_line("a😀b😀c", 3) == "a😀b…")
	assert(model.one_line("abc", 3) == "abc")
	assert(model.one_line(nil, 10) == "尚无回复")
	assert(model.one_line("", 10) == "尚无回复")
	assert(model.one_line(" \r\n\t ", 10) == "尚无回复")
	-- Invalid UTF-8 bytes fall back without crashing.
	assert(model.one_line("\255\254\253\252", 2) == "\255\254…")

	assert(model.row_text({ error = "出错\n详情", reply = "完成" }) == "出错\n详情")
	assert(model.row_text({ error = "", reply = "完成" }) == "完成")
	assert(model.row_text({ error = "  \n\t ", reply = "完成" }) == "完成")
	assert(model.row_text({ error = nil, reply = nil }) == "尚无回复")
	assert(model.row_text({ error = "", reply = "   " }) == "尚无回复")
	assert(model.row_text(nil) == "尚无回复")
end)

test("compact two-line task cards keep hover metadata, state dot tones and batch archive mode", function()
	reset(true)
	local full_reply = "第一行修复完成\n第二行验证通过"
	put(
		"compact-pass.json",
		job("compact-pass", {
			task({
				bot = "铁柱",
				cwd = "/work/tern-bots/",
				state = "succeeded",
				done = true,
				model = "cfg-model",
				actual_model = "real-model-x",
				version = "v3",
				reply = full_reply,
				started_at = NOW / 1000 - 125,
				updated_at = NOW / 1000,
				delivery = {
					status = "passed",
					check_type = "implement",
					version = "v3",
					model_check = { status = "ok" },
					source = { kind = "bot", name = "铁柱", role = "implement" },
				},
			}),
		}, { done = true })
	)
	put(
		"compact-states.json",
		job("compact-states", {
			task({ bot = "A", state = "working", done = false }),
			task({ bot = "B", state = "waiting_input", done = false }),
			task({ bot = "C", state = "failed", done = true, error = "爆炸\n堆栈" }),
			task({ bot = "D", state = "timeout", done = true }),
			task({ bot = "E", state = "lost", done = true }),
			task({ bot = "F", state = "queued", done = false }),
			task({
				bot = "G",
				state = "succeeded",
				done = true,
				delivery = {
					status = "pending_verification",
					check_type = "static_review",
					version = "v1",
					requires_runtime_test = true,
					runtime_test_done = false,
					model_check = { status = "ok" },
					source = { kind = "bot", name = "rev", role = "review" },
				},
			}),
			task({
				bot = "H",
				state = "succeeded",
				done = true,
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					blockers = { { id = "b1", severity = "high", summary = "阻塞", status = "open" } },
					source = { kind = "bot", name = "rev", role = "review" },
				},
			}),
		})
	)
	put(
		"compact-arch.json",
		job("compact-arch", {
			task({ bot = "旧人", state = "succeeded", done = true }),
		}, { done = true, archived = true })
	)

	local s = setup()
	local tree = tasks.render(s)
	local cards = find_by_class(tree, "tb-task-row-compact")
	assert(#cards == 9, "expected 9 active compact cards, got " .. tostring(#cards))

	-- Inspect passed card structure and hidden metadata preserved in title.
	local pass_card = nil
	for _, c in cards do
		if c.props.actions and c.props.actions.click == "task-detail=compact-pass:1" then pass_card = c end
	end
	assert(pass_card, "compact-pass card missing")
	assert(#pass_card.children == 2, "compact card must have exactly 2 lines")
	local top, sub = pass_card.children[1], pass_card.children[2]
	assert(top.props.class == "tb-task-row-top")
	assert(sub.props.class == "tb-note tb-task-row-sub")
	assert(#top.children == 4) -- dot, title, badge, seq
	assert(top.children[1].props.class == "tb-task-dot ok")
	assert(top.children[2].props.text == "铁柱 · tern-bots")
	assert(top.children[3].props.class == "tb-badge tb-delivery-badge ok")
	assert(top.children[4].props.text == "#1")
	assert(sub.props.text == "2 分钟 · 第一行修复完成 第二行验证通过")

	-- Card text must not expose model/version/job_id/progress; title must keep all of them plus full reply.
	assert(not find_text(pass_card, "compact-pass"))
	assert(not find_text(pass_card, "real-model-x"))
	assert(not find_text(pass_card, "v:v3"))
	assert(not find_text(pass_card, "(1/1)"))
	local title = pass_card.props.title
	assert(string.find(title, "compact-pass", 1, true), "title missing job_id")
	assert(string.find(title, "real-model-x", 1, true), "title missing actual_model")
	assert(string.find(title, "v:v3", 1, true), "title missing version")
	assert(string.find(title, "(1/1)", 1, true), "title missing job progress")
	assert(string.find(title, full_reply, 1, true), "title missing full reply")

	-- Verify state dot tones across states and delivery verdicts.
	local expected_dots = {
		["compact-states:1"] = "tb-task-dot live",
		["compact-states:2"] = "tb-task-dot warn",
		["compact-states:3"] = "tb-task-dot err",
		["compact-states:4"] = "tb-task-dot warn",
		["compact-states:5"] = "tb-task-dot warn",
		["compact-states:6"] = "tb-task-dot info",
		["compact-states:7"] = "tb-task-dot warn",
		["compact-states:8"] = "tb-task-dot err",
	}
	for _, c in cards do
		local act = c.props.actions and c.props.actions.click
		local key = act and string.match(act, "^task%-detail=(.+)$")
		if key and expected_dots[key] then
			assert(c.children[1].children[1].props.class == expected_dots[key], key .. " dot mismatch")
		end
		if key == "compact-states:3" then
			assert(string.find(c.children[2].props.text, "爆炸 堆栈", 1, true), "error line must fold newlines")
		end
	end

	-- Verify archived suffix appears on #seq.
	click(s, "task-filter-archive=archived")
	local arch_cards = find_by_class(tasks.render(s), "tb-task-row-compact")
	assert(#arch_cards == 1 and arch_cards[1].children[1].children[4].props.text == "#1 · 已归档")
	assert(string.find(arch_cards[1].children[2].props.text, "尚无回复", 1, true))

	-- Verify batch archive mode keeps checkbox prefix first, classes, actions, aria and title hint.
	click(s, "task-filter-archive=active")
	click(s, "task-multi")
	click(s, "task-check=compact-pass:1")
	local batch_cards = find_by_class(tasks.render(s), "tb-task-row-compact")
	local by_aria_bot: { [string]: any } = {}
	for _, c in batch_cards do
		local name = string.match(c.props.aria, "^([^，]+)")
		if name then by_aria_bot[name] = c end
	end
	local checked_card = assert(by_aria_bot["铁柱"])
	assert(string.find(checked_card.props.class, "checked", 1, true))
	assert(checked_card.props.actions.click == "task-check=compact-pass:1")
	assert(checked_card.children[1].children[1].props.text == "☑")
	assert(checked_card.children[1].children[2].props.class == "tb-task-dot ok")
	assert(string.find(checked_card.props.title, "^取消勾选：") ~= nil)
	assert(string.find(checked_card.props.title, full_reply, 1, true) ~= nil)

	local unchecked_card = assert(by_aria_bot["C"])
	assert(unchecked_card.props.actions.click == "task-check=compact-states:3")
	assert(unchecked_card.children[1].children[1].props.text == "☐")
	assert(string.find(unchecked_card.props.title, "^勾选：") ~= nil)

	local unavailable_card = assert(by_aria_bot["A"])
	assert(string.find(unavailable_card.props.class, "unavailable", 1, true))
	assert(unavailable_card.props.actions == nil)
	assert(unavailable_card.children[1].children[1].props.text == "—")
	assert(string.find(unavailable_card.props.title, "^不可归档：") ~= nil)

	-- Verify matter cards do not receive compact task-row styling or lose their 3-block layout.
	s.tasks.matters = s.tasks.matters or {}
	s.tasks.matters.items = {
		{
			id = "m-1",
			title = "事项 A",
			project = "/work/tern-bots",
			status = "pending",
			tasks = {},
		},
	}
	s.tasks.matters.total = 1
	click(s, "task-view-mode=matters")
	local matter_cards = find_by_class(tasks.render(s), "tb-matter-card")
	assert(#matter_cards == 1)
	assert(not string.find(matter_cards[1].props.class, "tb-task-row-compact", 1, true))
	assert(#matter_cards[1].children == 3)
end)

mock.reset()
print("tasks tests: " .. passed .. " passed")
