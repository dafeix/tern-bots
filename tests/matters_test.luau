--!nonstrict
-- Isolated tests for lib/matters.luau and the tasks page matter view.
-- Uses the exact same tests/fixtures/matters_fixture.json dataset as tests/matter_store_test.py.
local fs = require("@lune/fs")
local mock: any = require("./mock_tern")

local NOW = 1700001000 * 1000
local JOBS_DIR = "/mock home/bots/.jobs"
local MATTERS_DIR = JOBS_DIR .. "/matters"
local FIXTURE_PATH = "tests/fixtures/matters_fixture.json"

local function ui_el(kind: string, props: any, children: { any }?): any
	return { kind = kind, props = props or {}, children = children or {} }
end

local function reset()
	mock.reset()
	mock.directories[JOBS_DIR] = {}
	mock.kv["team_archive_days"] = 0
	mock.api.now = function() return NOW end
	mock.api.ui = {
		el = ui_el,
		node = ui_el,
		col = function(children: { any }): any return { kind = "col", children = children, props = {} } end,
		row = function(children: { any }): any return { kind = "row", children = children, props = {} } end,
	}
	mock.api.kv.set = function(k: string, v: any)
		mock.kv[k] = v
		return true
	end
	-- selene: allow(incorrect_standard_library_use)
	-- luau-analyze: ignore BuiltinGlobalWrite
	tern = mock.api
end

reset()
local matters = require("../lib/matters")
local view = require("../lib/task_view")
local tasks = require("../blocks/tasks")

local fixture = mock.api.json.decode(fs.readFile(FIXTURE_PATH))
local passed = 0

local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

local function load_fixture_into_mock(include_matters: boolean)
	mock.directories[JOBS_DIR] = {}
	for _, j in fixture.jobs do
		local name = j.job_id .. ".json"
		mock.files[JOBS_DIR .. "/" .. name] = mock.encode(j)
		table.insert(mock.directories[JOBS_DIR], name)
	end
	if include_matters then
		mock.directories[MATTERS_DIR] = {}
		table.insert(mock.directories[JOBS_DIR], "matters")
		for _, m in fixture.matters do
			local name = m.id .. ".json"
			mock.files[MATTERS_DIR .. "/" .. name] = mock.encode(m)
			table.insert(mock.directories[MATTERS_DIR], name)
		end
	end
end

local function collect_text(node: any, out: { string })
	if type(node) ~= "table" then return end
	if type(node.props) == "table" then
		if type(node.props.text) == "string" then table.insert(out, node.props.text) end
		if type(node.props.title) == "string" then table.insert(out, node.props.title) end
	end
	if type(node.children) == "table" then
		for _, c in node.children do
			collect_text(c, out)
		end
	end
end

local function tree_text(node: any): string
	local parts: { string } = {}
	collect_text(node, parts)
	return table.concat(parts, "\n")
end

test("shared fixture parity with Python matter_store", function()
	reset()
	load_fixture_into_mock(true)
	local s: any = {}
	view.init(s)
	assert(tasks.refresh(s) == true)
	local ms = s.tasks.matters
	assert(ms.corrupt_count == 0, "expected 0 corrupt")

	local alpha = ms.by_id["m-alpha"]
	local beta = ms.by_id["m-beta"]
	assert(alpha and beta, "missing alpha or beta")
	assert(alpha.project == "/synth/alpha/webapp", "alpha project mismatch")
	assert(beta.project == "/synth/beta/webapp", "beta project mismatch")
	assert(alpha.project ~= beta.project, "same-name projects must not collide")

	-- Disambiguated display label shows full path when basenames collide.
	local disp_a = matters.project_display(alpha.project, ms.items)
	local disp_b = matters.project_display(beta.project, ms.items)
	assert(string.find(disp_a, "/synth/alpha/webapp", 1, true), "alpha display must include full path")
	assert(string.find(disp_b, "/synth/beta/webapp", 1, true), "beta display must include full path")

	-- Alpha rounds: v1 blocked -> rework -> v2 pending_verification.
	assert(alpha.current_round == 2, "expected 2 rounds, got " .. tostring(alpha.current_round))
	assert(alpha.current_version == "v2", "expected current_version v2")
	assert(alpha.next_owner == "飞哥", "expected next_owner 飞哥, got " .. tostring(alpha.next_owner))
	assert(
		alpha.status == "undetermined",
		"expected undetermined due to unauthorized bot signoff, got " .. alpha.status
	)
	assert(#alpha.rounds == 2, "expected 2 round groups")
	local r1_by_key: { [string]: any } = {}
	for _, st in alpha.rounds[1].steps do
		r1_by_key[st.key] = st
	end
	local r2_by_key: { [string]: any } = {}
	for _, st in alpha.rounds[2].steps do
		r2_by_key[st.key] = st
	end
	assert(r1_by_key["job-rev-v1:1"].superseded == true, "v1 review should be superseded")
	assert(r1_by_key["job-rev-v1:1"].superseded_by == "job-rev-v2:1", "v1 review superseded_by mismatch")
	assert(alpha.rounds[2].rework_from[1] == 1, "round 2 should rework_from round 1")
	assert(r1_by_key["job-impl-v1:1"].diff.label == "本次 Diff", "expected exclusive diff label")
	assert(r1_by_key["job-impl-v1:1"].diff.ref == "commit:aaa1111", "expected diff ref")
	assert(r2_by_key["job-impl-v2:1"].diff.label == "项目当前 Diff", "expected project current diff label")

	local a_crit: { [string]: any } = {}
	for _, c in alpha.criteria_eval do
		a_crit[c.id] = c
	end
	assert(a_crit["ac-1"].status == "pending_verification", "ac-1 status mismatch: " .. tostring(a_crit["ac-1"].status))
	assert(a_crit["ac-1"].source_kind == "derived", "ac-1 should be derived")
	assert(a_crit["ac-2"].status == "undetermined", "ac-2 must fail closed on bot signoff")
	assert(a_crit["ac-2"].unauthorized == true, "ac-2 should flag unauthorized")
	assert(a_crit["ac-3"].status == "undetermined", "ac-3 must fail closed on source.kind=bot")
	assert(a_crit["ac-3"].unauthorized == true, "ac-3 should flag unauthorized")
	assert(a_crit["ac-4"].status == "passed", "ac-4 non-manual matches Python read-side")
	assert(a_crit["ac-4"].unauthorized == false, "ac-4 should not flag unauthorized")

	-- Beta: retry replaces ONLY the explicitly failed step.
	local b_by_key: { [string]: any } = {}
	for _, st in beta.rounds[1].steps do
		b_by_key[st.key] = st
	end
	assert(b_by_key["job-beta-batch:1"].is_replaced_retry == false, "succeeded sibling must NOT be replaced")
	assert(b_by_key["job-beta-batch:2"].is_replaced_retry == true, "failed step MUST be replaced")
	assert(b_by_key["job-beta-batch:2"].replaced_by_retry == "job-beta-retry:1", "replaced_by_retry mismatch")
	assert(b_by_key["job-beta-retry:1"].replaces_retry == "job-beta-batch:2", "replaces_retry mismatch")
	assert(b_by_key["job-beta-bad-retry:1"].invalid_retry ~= nil, "non-failed retry must be flagged invalid")
	assert(b_by_key["job-beta-bad-retry:1"].replaces_retry == nil, "non-failed retry must not replace")

	local b_crit: { [string]: any } = {}
	for _, c in beta.criteria_eval do
		b_crit[c.id] = c
	end
	assert(b_crit["ac-1"].status == "pending_verification", "beta ac-1 follows retry chain")
	assert(b_crit["ac-2"].status == "passed", "beta owner manual annotation allowed")
	assert(b_crit["ac-2"].unauthorized == false, "owner annotation not unauthorized")

	-- Dependency on alpha blocks child.
	local child = ms.by_id["m-dep-child"]
	assert(child.status == "blocked", "child must be blocked by alpha")
	assert(child.dependencies_eval[1].blocking == true, "child dep must be blocking")

	-- Duplicate ownership conflict detected deterministically.
	local conflict_ids = ms.conflicts["job-conflict:1"]
	assert(conflict_ids and #conflict_ids == 2, "expected conflict on job-conflict:1")
	assert(conflict_ids[1] == "m-conflict-a" and conflict_ids[2] == "m-conflict-b", "conflict sort mismatch")
	assert(ms.by_id["m-conflict-a"].has_conflict == true, "conflict-a flagged")
	assert(ms.by_id["m-conflict-a"].status == "undetermined", "conflict-a undetermined")
	assert(ms.task_to_matter["job-conflict:1"] == nil, "conflicted task must not silently map to one matter")

	-- Read-side fallback: manual criterion ignores persisted task_ref and evaluates by manual_status only.
	local manual_ref = ms.by_id["m-manual-ref"]
	assert(manual_ref, "missing m-manual-ref")
	local mr_crit: { [string]: any } = {}
	for _, c in manual_ref.criteria_eval do
		mr_crit[c.id] = c
	end
	assert(mr_crit["ac-control"].status == "passed", "control non-manual derives passed")
	assert(mr_crit["ac-control"].source_kind == "derived", "control source_kind derived")
	assert(
		mr_crit["ac-manual-no-status"].status == "pending",
		"manual with task_ref and no manual_status stays pending"
	)
	assert(mr_crit["ac-manual-no-status"].source_kind == "none", "manual with task_ref must not be derived")
	assert(mr_crit["ac-manual-no-status"].unauthorized == false, "no-status fallback not unauthorized")
	assert(mr_crit["ac-manual-owner"].status == "passed", "manual with task_ref uses owner manual_status")
	assert(mr_crit["ac-manual-owner"].source_kind == "manual", "manual with task_ref must have source_kind manual")
	assert(mr_crit["ac-manual-owner"].unauthorized == false, "owner signoff not unauthorized")
	assert(mr_crit["ac-manual-bot"].status == "undetermined", "manual with task_ref still blocks bot signoff")
	assert(mr_crit["ac-manual-bot"].source_kind == "manual", "bot signoff source_kind manual")
	assert(mr_crit["ac-manual-bot"].unauthorized == true, "bot signoff flagged unauthorized")
	assert(mr_crit["ac-manual-blocked"].status == "blocked", "manual with task_ref uses owner blocked status")
	assert(mr_crit["ac-manual-blocked"].source_kind == "manual", "blocked status source_kind manual")
	assert(mr_crit["ac-manual-blocked"].unauthorized == false, "owner blocked signoff not unauthorized")
end)

test("legacy records without matters directory keep job view working", function()
	reset()
	load_fixture_into_mock(false)
	local s: any = {}
	view.init(s)
	assert(tasks.refresh(s) == true)
	assert(s.tasks.view_mode == "jobs", "default view must stay jobs")
	assert(s.tasks.matters.total == 0, "no matters expected")
	assert(s.tasks.matters.error == nil, "no error without matters dir")
	assert(s.tasks.by_key["job-legacy:1"] ~= nil, "legacy job must load")
	local rendered = tasks.render(s)
	local txt = tree_text(rendered)
	assert(string.find(txt, "Job 列表", 1, true), "job list toggle missing")
	assert(string.find(txt, "job-legacy", 1, true), "legacy job row missing")
end)

test("corrupt matter file does not affect other matters or job list", function()
	reset()
	load_fixture_into_mock(true)
	mock.files[MATTERS_DIR .. "/broken.json"] = "{invalid json"
	table.insert(mock.directories[MATTERS_DIR], "broken.json")
	mock.files[MATTERS_DIR .. "/bad-ver.json"] = mock.encode({
		version = 2,
		id = "bad-ver",
		title = "bad",
		project = "/synth/alpha/webapp",
		created_at = 1700000100,
		updated_at = 1700000100,
	})
	table.insert(mock.directories[MATTERS_DIR], "bad-ver.json")

	local s: any = {}
	view.init(s)
	assert(tasks.refresh(s) == true)
	local ms = s.tasks.matters
	assert(ms.corrupt_count == 2, "expected 2 corrupt matters")
	assert(ms.by_id["broken"].corrupt == true and ms.by_id["broken"].status == "undetermined")
	assert(ms.by_id["bad-ver"].corrupt == true and ms.by_id["bad-ver"].status == "undetermined")
	assert(ms.by_id["m-alpha"].current_round == 2, "valid matter unaffected")
	assert(s.tasks.by_key["job-legacy:1"] ~= nil, "job list unaffected")

	assert(tasks.event(s, { act = "task-view-mode=matters" }, nil, nil) == true)
	local txt = tree_text(tasks.render(s))
	assert(string.find(txt, "损坏事项", 1, true), "corrupt warning banner should show")
	assert(string.find(txt, "Alpha 登录修复", 1, true), "valid matter should still render")
end)

test("archived matters hidden by default and visible when toggled", function()
	reset()
	load_fixture_into_mock(true)
	local s: any = {}
	view.init(s)
	assert(tasks.refresh(s) == true)
	assert(tasks.event(s, { act = "task-view-mode=matters" }, nil, nil) == true)
	local txt_default = tree_text(tasks.render(s))
	assert(not string.find(txt_default, "已归档旧事项", 1, true), "archived matter must be hidden by default")

	assert(tasks.event(s, { act = "matter-toggle-archived" }, nil, nil) == true)
	local txt_all = tree_text(tasks.render(s))
	assert(string.find(txt_all, "已归档旧事项", 1, true), "archived matter must show after toggle")
end)

test("matter detail and join/create UI actions emit correct window ops", function()
	reset()
	load_fixture_into_mock(true)
	local s: any = {}
	view.init(s)
	assert(tasks.refresh(s) == true)
	local sent: { any } = {}
	local function capture_dispatch(_st: any, payload: any)
		table.insert(sent, payload)
		return true
	end

	-- Select m-alpha detail and verify handoff content.
	assert(tasks.event(s, { act = "matter-select=m-alpha" }, capture_dispatch, nil) == true)
	local detail_txt = tree_text(tasks.render(s))
	assert(string.find(detail_txt, "修复空指针并完成复审", 1, true), "goal missing")
	assert(string.find(detail_txt, "不重构鉴权模块", 1, true), "non-goal missing")
	assert(string.find(detail_txt, "未授权角色不能代签业务验收", 1, true), "unauthorized label missing")
	assert(string.find(detail_txt, "本次 Diff", 1, true), "exclusive diff label missing")
	assert(string.find(detail_txt, "项目当前 Diff", 1, true), "project current diff label missing")

	-- Jump to task detail from matter.
	assert(tasks.event(s, { act = "matter-open-task=job-legacy:1" }, capture_dispatch, nil) == true)
	assert(s.tasks.view_mode == "jobs" and s.tasks.selected == "job-legacy:1")
	local task_txt = tree_text(tasks.render(s))
	assert(string.find(task_txt, "加入事项", 1, true), "join button missing")
	assert(string.find(task_txt, "新建事项", 1, true), "create button missing")
	assert(string.find(task_txt, "项目当前 Diff", 1, true), "legacy task must show project current diff")

	-- Join picker only lists unarchived matters in the exact same full project path.
	assert(tasks.event(s, { act = "matter-join-open" }, capture_dispatch, nil) == true)
	local pick_txt = tree_text(tasks.render(s))
	assert(string.find(pick_txt, "Alpha 登录修复", 1, true), "same-project matter should appear")
	assert(not string.find(pick_txt, "Beta 表单校验", 1, true), "other same-named project must NOT appear")
	assert(not string.find(pick_txt, "已归档旧事项", 1, true), "archived matter must NOT appear")

	assert(tasks.event(s, { act = "matter-join-pick=m-alpha" }, capture_dispatch, nil) == true)
	assert(#sent == 1 and sent[1].op == "matter" and sent[1].sub == "link" and sent[1].body.id == "m-alpha")

	-- Create new matter flow from unlinked task.
	assert(tasks.event(s, { act = "matter-create-open" }, capture_dispatch, nil) == true)
	assert(
		tasks.event(
			s,
			{ ev = "edit", id = "matter-create-title", from = 0, to = 0, text = "新跟进事项", cursor = 5 },
			capture_dispatch,
			nil
		) == true
	)
	assert(tasks.event(s, { act = "matter-create-submit" }, capture_dispatch, nil) == true)
	assert(
		#sent == 2
			and sent[2].op == "matter"
			and sent[2].sub == "create"
			and sent[2].body.title == "新跟进事项"
			and sent[2].body.project == "/synth/alpha/webapp"
			and sent[2].body.tasks[1].job_id == "job-legacy"
	)

	-- Cross-project join attempt fails closed even via synthetic event.
	assert(tasks.event(s, { act = "matter-join-open" }, capture_dispatch, nil) == true)
	assert(tasks.event(s, { act = "matter-join-pick=m-beta" }, capture_dispatch, nil) == true)
	assert(#sent == 2, "cross-project link must not dispatch")
	assert(string.find(s.tasks.error or "", "跨项目", 1, true), "cross-project error expected")
end)

test("criterion auth rejects bot signoff when existing_kind or kind is manual", function()
	local ok_rewritten, err_rewritten = matters.check_criterion_auth({
		id = "ac-2",
		kind = "review",
		manual_status = "passed",
		source = { kind = "manual", by = "铁柱", role = "implement" },
	}, "manual")
	assert(ok_rewritten == false, "rewritten kind must still be rejected when existing_kind is manual")
	assert(string.find(err_rewritten or "", "未授权角色", 1, true), "expected unauthorized role message")

	local ok_spoofed, err_spoofed = matters.check_criterion_auth({
		id = "ac-3",
		kind = "review",
		manual_status = "passed",
		source = { kind = "bot", by = "铁柱", role = "owner" },
	}, "manual")
	assert(ok_spoofed == false, "source.kind=bot must be rejected when existing_kind is manual")
	assert(string.find(err_spoofed or "", "未授权角色", 1, true), "expected unauthorized role message")

	local ok_owner = matters.check_criterion_auth({
		id = "ac-2",
		kind = "manual",
		manual_status = "passed",
		source = { kind = "manual", by = "飞哥", role = "owner" },
	}, "manual")
	assert(ok_owner == true, "owner signoff on manual criterion should pass")

	local ok_non_manual = matters.check_criterion_auth({
		id = "ac-4",
		kind = "review",
		manual_status = "passed",
		source = { kind = "manual", by = "铁柱", role = "implement" },
	}, "review")
	assert(ok_non_manual == true, "non-manual criterion matches Python auth semantics")

	local ok_manual_ref, err_manual_ref = matters.check_criterion_auth({
		id = "ac-bad",
		kind = "manual",
		task_ref = { job_id = "job-manual-pass", index = 1, version = "v1" },
	}, nil, true)
	assert(ok_manual_ref == false, "write-side auth must reject kind=manual with task_ref")
	assert(string.find(err_manual_ref or "", "task_ref", 1, true), "expected task_ref error message")

	local ok_existing_manual_ref, err_existing_manual_ref = matters.check_criterion_auth({
		id = "ac-bad",
		kind = "review",
		task_ref = { job_id = "job-manual-pass", index = 1, version = "v1" },
	}, "manual", true)
	assert(ok_existing_manual_ref == false, "write-side auth must reject existing_kind=manual with task_ref")
	assert(string.find(err_existing_manual_ref or "", "task_ref", 1, true), "expected task_ref error message")
end)

print("matters_test: " .. tostring(passed) .. " passed")
