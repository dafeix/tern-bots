--!strict
-- Tests for P1 hot-session auto-reuse, review isolation, prompt compaction, and observability.
-- selene: allow(global_usage)
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local policy = require("../lib/team_policy")

-- ============================================================================
-- 1. Pure unit tests: policy.is_review_isolation & policy.select_reuse_candidate
-- ============================================================================

assert(policy.is_review_isolation({ task_type = "review" }) == true, "review task_type is isolated")
assert(
	policy.is_review_isolation({ review_of = { job_id = "j1", index = 1 } }) == true,
	"review_of without verify_of is isolated"
)
assert(policy.is_review_isolation({ independent_review = true }) == true, "independent_review flag is isolated")
assert(policy.is_review_isolation({
	task_type = "review",
	rework_of = { job_id = "j0", index = 1 },
}) == true, "review task_type stays isolated even if rework_of is set")
assert(policy.is_review_isolation({
	task_type = "verify",
	review_of = { job_id = "j1", index = 1 },
	verify_of = { job_id = "r1", index = 1, attempt = 1 },
}) == false, "verify task with both review_of and verify_of is NOT treated as first-round review")
assert(policy.is_review_isolation({
	task_type = "implement",
	rework_of = { job_id = "r1", index = 1 },
}) == false, "rework implement task is NOT isolated")
assert(policy.is_review_isolation({ task_type = "chat" }) == false, "plain chat is NOT isolated")

local function make_cand(overrides: any?): policy.ReuseCandidate
	local live: any = {
		pane = 10,
		bot = "铁柱",
		cwd = "/repo",
		state = "idle",
		state_ts = 1000,
		owned = true,
		parked = true,
		pinned = false,
		busy = false,
		launched_model = "model-a",
	}
	local meta: any = {
		bot = "铁柱",
		dispatch = true,
		profile_id = "prof-1",
		launched_model = "model-a",
		effective_mcp_policy = "disabled",
		auto_fallback_enabled = false,
		auto_chain = {},
		task_type = "implement",
		job_id = "job-prev",
		policy = { agent = "omp", readOnly = false, model = "model-a" },
	}
	local cand: policy.ReuseCandidate = {
		live = live,
		meta = meta,
		reserved = false,
		policy_match = true,
	}
	if overrides then
		if overrides.live then
			for k, v in overrides.live do
				live[k] = v
			end
		end
		if overrides.meta then
			for k, v in overrides.meta do
				meta[k] = v
			end
		end
		if overrides.reserved ~= nil then cand.reserved = overrides.reserved end
		if overrides.policy_match ~= nil then cand.policy_match = overrides.policy_match end
		if overrides.policy_reason ~= nil then cand.policy_reason = overrides.policy_reason end
	end
	return cand
end

local base_req: any = {
	bot = "铁柱",
	cwd = "/repo",
	agent = "omp",
	readOnly = false,
	profile_id = "prof-1",
	expected_model = "model-a",
	auto_fallback_enabled = false,
	auto_chain = {},
	effective_mcp_policy = "disabled",
}

local rework_task: any = {
	bot = "铁柱",
	task_type = "implement",
	rework_of = { job_id = "rev-1", index = 1, version = "v1" },
}

-- 1a. Preferred linked pane is selected when eligible.
local c_old = make_cand({ live = { pane = 10, state_ts = 2000 } })
local c_linked = make_cand({ live = { pane = 20, state_ts = 1000 } })
local sel_linked = policy.select_reuse_candidate(rework_task, base_req, { c_old, c_linked }, { 20 }, nil, nil)
assert(sel_linked.eligible == true, "rework_of is auto-reuse eligible")
assert(sel_linked.pane == 20, "preferred linked pane wins over newer pool pane")
assert(sel_linked.source == "linked_task", "source is linked_task")
assert(sel_linked.reason == nil, "no fallback reason on reuse hit")
assert(#sel_linked.hints == 2 and sel_linked.hints[1].pane == 10, "hints sorted by newest state_ts")

-- 1b. Linked pane busy -> falls back to matching idle pool pane (same bot+cwd+profile+policy).
local c_busy = make_cand({ live = { pane = 20, state = "working" } })
local sel_pool = policy.select_reuse_candidate(rework_task, base_req, { c_old, c_busy }, { 20 }, nil, nil)
assert(sel_pool.eligible == true and sel_pool.pane == 10 and sel_pool.source == "matching_pool")

-- 1c. Linked pane closed (not in candidates) and no pool -> safe fallback with explicit reason.
local sel_closed = policy.select_reuse_candidate(rework_task, base_req, {}, { 99 }, nil, nil)
assert(sel_closed.eligible == true and sel_closed.pane == nil)
assert(
	type(sel_closed.reason) == "string" and string.find(sel_closed.reason, "已关闭或失联", 1, true) ~= nil,
	"closed linked pane reports clear fallback reason"
)

-- 1d. Busy / reserved / policy changed / model changed / profile changed / readOnly / non-dispatch / pi all reject.
do
	local c_w = make_cand({ live = { pane = 20, state = "working" } })
	local s = policy.select_reuse_candidate(rework_task, base_req, { c_w }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "working", 1, true) ~= nil, "working pane falls back")

	local c_r = make_cand({ live = { pane = 20 }, reserved = true })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_r }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "占用", 1, true) ~= nil, "reserved pane falls back")

	local c_pol = make_cand({ live = { pane = 20 }, policy_match = false })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_pol }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "策略", 1, true) ~= nil, "policy change falls back")

	local c_mod = make_cand({ live = { pane = 20, launched_model = "model-b" }, meta = { launched_model = "model-b" } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_mod }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "模型", 1, true) ~= nil, "model change falls back")

	local c_prof = make_cand({ live = { pane = 20 }, meta = { profile_id = "prof-other" } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_prof }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "预设", 1, true) ~= nil, "profile change falls back")

	-- Nil profile_id vs non-nil meta.profile_id must ALSO reject on auto-reuse.
	local req_no_prof = table.clone(base_req)
	req_no_prof.profile_id = nil
	s = policy.select_reuse_candidate(
		rework_task,
		req_no_prof,
		{ make_cand({ live = { pane = 20 } }) },
		{ 20 },
		nil,
		nil
	)
	assert(s.pane == nil and string.find(s.reason or "", "预设", 1, true) ~= nil, "nil vs non-nil profile falls back")

	local c_ro =
		make_cand({ live = { pane = 20 }, meta = { policy = { agent = "omp", readOnly = true, model = "model-a" } } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_ro }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "只读", 1, true) ~= nil, "readOnly change falls back")

	local c_nd = make_cand({ live = { pane = 20 }, meta = { dispatch = false } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_nd }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "dispatch", 1, true) ~= nil, "non-dispatch falls back")

	local req_pi = table.clone(base_req)
	req_pi.agent = "pi"
	local c_pi =
		make_cand({ live = { pane = 20 }, meta = { policy = { agent = "pi", readOnly = false, model = "model-a" } } })
	s = policy.select_reuse_candidate(rework_task, req_pi, { c_pi }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "Pi", 1, true) ~= nil, "pi agent falls back")

	local c_mcp = make_cand({ live = { pane = 20 }, meta = { effective_mcp_policy = "allowlist" } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_mcp }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "MCP", 1, true) ~= nil, "mcp policy change falls back")

	local c_chain = make_cand({ live = { pane = 20 }, meta = { auto_chain = { "backup-1" } } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_chain }, { 20 }, nil, nil)
	assert(s.pane == nil and string.find(s.reason or "", "备用链", 1, true) ~= nil, "auto_chain change falls back")

	local c_fb = make_cand({ live = { pane = 20 }, meta = { auto_fallback_enabled = true } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_fb }, { 20 }, nil, nil)
	assert(
		s.pane == nil and string.find(s.reason or "", "自动回退", 1, true) ~= nil,
		"auto_fallback_enabled change falls back"
	)

	local c_batch = make_cand({ live = { pane = 20 } })
	s = policy.select_reuse_candidate(rework_task, base_req, { c_batch }, { 20 }, { [20] = true }, nil)
	assert(s.pane == nil and string.find(s.reason or "", "同批", 1, true) ~= nil, "batch reserved pane falls back")
end

-- 1e. review_of first round NEVER auto-reuses, only returns read-only hints (excluding implementer pane).
local review_task: any = {
	bot = "翠花",
	task_type = "review",
	review_of = { job_id = "impl-1", index = 1, version = "v1" },
}
local rev_req: any = {
	bot = "翠花",
	cwd = "/repo",
	agent = "omp",
	readOnly = true,
	profile_id = "prof-1",
	expected_model = "model-rev",
	auto_fallback_enabled = false,
	auto_chain = {},
	effective_mcp_policy = "disabled",
}
local c_rev = make_cand({
	live = { pane = 30, bot = "翠花", launched_model = "model-rev" },
	meta = {
		bot = "翠花",
		launched_model = "model-rev",
		policy = { agent = "omp", readOnly = true, model = "model-rev" },
	},
})
local c_impl = make_cand({ live = { pane = 31, bot = "铁柱" }, meta = { bot = "铁柱" } })
local sel_rev = policy.select_reuse_candidate(review_task, rev_req, { c_rev, c_impl }, { 30 }, nil, { [31] = true })
assert(sel_rev.eligible == false, "review_of first round is NOT auto-reuse eligible")
assert(sel_rev.pane == nil, "review_of first round NEVER selects a pane automatically")
assert(sel_rev.source == "review_isolated", "source marks review_isolated")
assert(
	type(sel_rev.reason) == "string" and string.find(sel_rev.reason, "独立审查首轮", 1, true) ~= nil,
	"review isolation reason is recorded"
)
assert(#sel_rev.hints == 1 and sel_rev.hints[1].pane == 30, "read-only hint exposes matching reviewer pane only")

-- 1f. Plain implement/chat without rework_of/verify_of does NOT auto-reuse.
local plain_task: any = { bot = "铁柱", task_type = "implement" }
local sel_plain = policy.select_reuse_candidate(plain_task, base_req, { c_old }, nil, nil, nil)
assert(sel_plain.eligible == false and sel_plain.pane == nil and sel_plain.reason == nil)

-- 1g. Explicit pane skips auto-reuse selection.
local explicit_task: any = {
	bot = "铁柱",
	task_type = "implement",
	rework_of = { job_id = "rev-1", index = 1, version = "v1" },
	pane = 10,
}
local sel_exp = policy.select_reuse_candidate(explicit_task, base_req, { c_old }, { 10 }, nil, nil)
assert(sel_exp.eligible == false and sel_exp.pane == nil)

-- 1h. M2: Phase 2 pool filtering by lineage / task_type, and Phase 1 job_id mismatch guard.
do
	-- Verify task MUST NOT fall back to implement, review, chat, or unknown task_type panes.
	local ver_task: any = {
		bot = "验证员",
		task_type = "verify",
		review_of = { job_id = "impl-v1", index = 1, version = "v1" },
		verify_of = { job_id = "rev-v1", index = 1, version = "v1", attempt = 1 },
	}
	local ver_req: any = {
		bot = "验证员",
		cwd = "/repo",
		agent = "omp",
		readOnly = true,
		profile_id = "prof-1",
		expected_model = "model-a",
		auto_fallback_enabled = false,
		auto_chain = {},
		effective_mcp_policy = "disabled",
	}
	local c_impl_same_bot = make_cand({
		live = { pane = 50, bot = "验证员" },
		meta = {
			bot = "验证员",
			job_id = "unrelated-impl",
			task_type = "implement",
			policy = { agent = "omp", readOnly = true, model = "model-a" },
		},
	})
	local s_ver_impl = policy.select_reuse_candidate(
		ver_task,
		ver_req,
		{ c_impl_same_bot },
		nil,
		nil,
		nil,
		{ ["rev-v1"] = true },
		nil
	)
	assert(s_ver_impl.pane == nil, "verify must never fall back to implement pane")
	assert(
		type(s_ver_impl.reason) == "string" and string.find(s_ver_impl.reason, "实现任务分块", 1, true) ~= nil,
		"verify fallback reason explains implement rejection"
	)

	-- Rework task MUST NOT fall back to unrelated review/chat/unknown task_type panes.
	local c_rev_pool = make_cand({
		live = { pane = 51 },
		meta = { job_id = "unrelated-rev", task_type = "review" },
	})
	local s_rwk_rev = policy.select_reuse_candidate(
		rework_task,
		base_req,
		{ c_rev_pool },
		nil,
		nil,
		nil,
		{ ["impl-v1"] = true },
		nil
	)
	assert(s_rwk_rev.pane == nil, "rework must never fall back to review pane")
	assert(
		type(s_rwk_rev.reason) == "string" and string.find(s_rwk_rev.reason, "同类型分块", 1, true) ~= nil,
		"rework fallback reason explains task_type rejection"
	)

	local c_untyped_pool = make_cand({
		live = { pane = 52 },
		meta = { job_id = "unrelated-legacy" },
	})
	c_untyped_pool.meta.task_type = nil
	local s_rwk_untyped = policy.select_reuse_candidate(
		rework_task,
		base_req,
		{ c_untyped_pool },
		nil,
		nil,
		nil,
		{ ["impl-v1"] = true },
		nil
	)
	assert(s_rwk_untyped.pane == nil, "rework must not fall back to unrelated untyped pane")
	assert(type(s_rwk_untyped.reason) == "string", "rework untyped fallback records reason")

	-- Phase 2 prefers lineage job_id over newer non-lineage same-task_type pane.
	local c_lineage = make_cand({
		live = { pane = 60, state_ts = 1000 },
		meta = { job_id = "impl-v1", task_type = "implement" },
	})
	local c_other_impl = make_cand({
		live = { pane = 61, state_ts = 9999 },
		meta = { job_id = "other-impl", task_type = "implement" },
	})
	local s_pref_lin = policy.select_reuse_candidate(
		rework_task,
		base_req,
		{ c_lineage, c_other_impl },
		nil,
		nil,
		nil,
		{ ["impl-v1"] = true },
		nil
	)
	assert(s_pref_lin.pane == 60, "Phase 2 prefers linked lineage job over newer unrelated implement pane")

	-- Phase 1 rejects preferred pane when meta.job_id is present and mismatches expected job_id (recycled pane ID),
	-- and Phase 2 MUST NOT re-pick that same rejected pane even if task_type matches!
	local c_recycled = make_cand({
		live = { pane = 20 },
		meta = { job_id = "recycled-other-job", task_type = "implement" },
	})
	local s_mismatch = policy.select_reuse_candidate(
		rework_task,
		base_req,
		{ c_recycled },
		{ 20 },
		nil,
		nil,
		{ ["impl-v1"] = true },
		{ [20] = "impl-v1" }
	)
	assert(s_mismatch.pane == nil, "Phase 1 must reject recycled pane with mismatched meta.job_id")
	assert(
		type(s_mismatch.reason) == "string" and string.find(s_mismatch.reason, "不符", 1, true) ~= nil,
		"Phase 1 mismatch reason recorded"
	)
end

-- ============================================================================
-- 2. Pure unit tests: policy.format_dispatch_prompt (cold vs reused)
-- ============================================================================

local body = "实现缓存命中优化，仅改 lib/cache.luau，版本 v2.1。"
local cold_impl = policy.format_dispatch_prompt(body, {
	reused = false,
	read_only_intent = false,
	output_file = "/tmp/job-1-1-铁柱.md",
})
local reuse_impl = policy.format_dispatch_prompt(body, {
	reused = true,
	read_only_intent = false,
	output_file = "/tmp/job-1-1-铁柱.md",
})
assert(#reuse_impl < #cold_impl, "reused async writable prompt must be strictly shorter than cold start")
assert(string.find(reuse_impl, body, 1, true) ~= nil, "task body & version/scope preserved")
assert(string.find(reuse_impl, "/tmp/job-1-1-铁柱.md", 1, true) ~= nil, "output_file preserved")
assert(string.find(reuse_impl, "异步派单", 1, true) ~= nil, "async marker preserved")
assert(string.find(reuse_impl, "摘要", 1, true) ~= nil, "completion marker preserved")

local cold_ro = policy.format_dispatch_prompt("审查版本 v2.1。", {
	reused = false,
	read_only_intent = true,
	job_id = "rev-1",
	index = 1,
	task_type = "review",
	version = "v2.1",
	review_of = { job_id = "impl-1", index = 1, version = "v2.1" },
	open_blockers_note = "\n- 既有开放阻塞：\n  - b1（high）：空值检查缺失",
})
local reuse_ro = policy.format_dispatch_prompt("审查版本 v2.1。", {
	reused = true,
	read_only_intent = true,
	job_id = "rev-1",
	index = 1,
	task_type = "review",
	version = "v2.1",
	review_of = { job_id = "impl-1", index = 1, version = "v2.1" },
	open_blockers_note = "\n- 既有开放阻塞：\n  - b1（high）：空值检查缺失",
})
local EXACT_RO_CONTRACT =
	"【只读派单契约】禁止创建、修改、删除任何文件或执行写入操作；直接回复完整结论，无需写文件。"
assert(#reuse_ro < #cold_ro, "reused review prompt compacts non-safety boilerplate")
assert(string.find(cold_ro, EXACT_RO_CONTRACT, 1, true) ~= nil, "cold review keeps exact readonly contract")
assert(string.find(reuse_ro, EXACT_RO_CONTRACT, 1, true) ~= nil, "reused review keeps exact readonly contract")
assert(
	string.find(cold_ro, "【交付回执契约】终态回复末尾须附单个", 1, true) ~= nil,
	"cold review keeps receipt wording"
)
assert(
	string.find(cold_ro, "末行单独 ``` 闭合", 1, true) ~= nil,
	"cold review requires closing fence on its own last line"
)
assert(
	string.find(reuse_ro, "【交付回执契约·复用】终态回复末尾须附单个", 1, true) ~= nil,
	"reused review keeps 须 and 终态回复末尾"
)
assert(string.find(cold_ro, "\n- job_id:", 1, true) == nil, "cold review drops redundant job_id bullet")
for _, required_token in
	{
		"审查版本 v2.1。",
		EXACT_RO_CONTRACT,
		"终态回复末尾",
		"须附单个",
		"tern-delivery",
		"末行单独 ``` 闭合",
		"不含密钥",
		'"job_id":"rev-1"',
		'"index":1',
		'"version":"v2.1"',
		"impl-1 #1",
		"b1（high）：空值检查缺失",
	}
do
	assert(
		string.find(reuse_ro, required_token, 1, true) ~= nil,
		"reused review prompt must retain safety token: " .. required_token
	)
end

local cold_ver = policy.format_dispatch_prompt("实测验证版本 v2.1。", {
	reused = false,
	read_only_intent = true,
	job_id = "ver-1",
	index = 1,
	task_type = "verify",
	version = "v2.1",
	review_of = { job_id = "impl-1", index = 1, version = "v2.1" },
	verify_of = { job_id = "rev-1", index = 1, version = "v2.1", attempt = 2 },
})
local reuse_ver = policy.format_dispatch_prompt("实测验证版本 v2.1。", {
	reused = true,
	read_only_intent = true,
	job_id = "ver-1",
	index = 1,
	task_type = "verify",
	version = "v2.1",
	review_of = { job_id = "impl-1", index = 1, version = "v2.1" },
	verify_of = { job_id = "rev-1", index = 1, version = "v2.1", attempt = 2 },
})
assert(#reuse_ver < #cold_ver, "reused verify prompt must be strictly shorter than cold start")
assert(string.find(reuse_ver, EXACT_RO_CONTRACT, 1, true) ~= nil, "reused verify keeps exact readonly contract")
assert(string.find(reuse_ver, "终态回复末尾须附单个", 1, true) ~= nil, "reused verify keeps receipt wording")
assert(string.find(reuse_ver, "runtime_test_result", 1, true) ~= nil, "verify schema retained")
assert(string.find(reuse_ver, "attempt 2", 1, true) ~= nil, "verify attempt ref retained")

local cold_sync =
	policy.format_dispatch_prompt("问个问题", { reused = false, read_only_intent = true, sync = true })
local reuse_sync =
	policy.format_dispatch_prompt("问个问题", { reused = true, read_only_intent = true, sync = true })
assert(reuse_sync == cold_sync, "sync read-only contract must be identical for reused and cold")
assert(string.find(reuse_sync, EXACT_RO_CONTRACT, 1, true) ~= nil, "sync reused keeps exact readonly contract")

-- ============================================================================
-- 3. End-to-end integration: team-jobs.luau + real job_store.py persistence
-- ============================================================================

local tmp_root = "/tmp/tern-bots-reuse-test-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local bots_dir = tmp_root .. "/bots"
local jobs_dir = bots_dir .. "/.jobs"
local repo_dir = tmp_root .. "/repo"
fs.writeDir(tmp_root)
fs.writeDir(bots_dir)
fs.writeDir(jobs_dir)
fs.writeDir(repo_dir)
fs.writeDir(bots_dir .. "/铁柱")
fs.writeDir(bots_dir .. "/翠花")
fs.writeDir(bots_dir .. "/验证员")

fs.writeFile(
	bots_dir .. "/铁柱/bot.json",
	serde.encode("json", { agent = "omp", model = "gw/impl-model", readOnly = false, mcps = {} })
)
fs.writeFile(
	bots_dir .. "/翠花/bot.json",
	serde.encode("json", { agent = "omp", model = "gw/rev-model", readOnly = true, mcps = {} })
)
fs.writeFile(
	bots_dir .. "/验证员/bot.json",
	serde.encode("json", { agent = "omp", model = "gw/ver-model", readOnly = true, mcps = {} })
)

local ok_e2e, err_e2e = pcall(function()
	local fake_cx = {
		window_key = function() return "win-1" end,
		toast = function() end,
		agents = {
			list = function() return {} end,
			transcript = function() return {} end,
		},
	}

	local mock_tern: any = {
		plugin = { dir = process.cwd },
		getenv = function(name: string)
			if name == "HOME" then return tmp_root end
			return nil
		end,
		json = {
			encode = function(v) return serde.encode("json", v) end,
			decode = function(s) return serde.decode("json", s) end,
			array = function(t) return t or {} end,
		},
		fs = {
			read = function(p) return fs.readFile(p) end,
			list = function(p) return fs.readDir(p) end,
			exists = function(p) return fs.isFile(p) or fs.isDir(p) end,
		},
		process = {
			run = function(cmd, opts)
				local args = {}
				for i = 2, #cmd do
					table.insert(args, cmd[i])
				end
				local res = process.exec(cmd[1], args, {
					env = { HOME = tmp_root },
					stdio = if opts and opts.stdin then { stdin = opts.stdin } else nil,
				})
				return {
					next = function(_self, cb)
						cb({ status = res.code, stdout = res.stdout, stderr = res.stderr }, nil, fake_cx)
					end,
				}
			end,
		},
		timer = function(ms: number, fn: ((any) -> ())?)
			if ms == 1 and type(fn) == "function" then fn(fake_cx) end
			return { cancel = function() end }
		end,
		now = function() return os.time() * 1000 end,
		kv = { get = function() return nil end, set = function() return true end },
	}
	-- selene: allow(incorrect_standard_library_use)
	tern = mock_tern

	local jobs = require("../blocks/team-jobs")

	local live_cands: { policy.ReuseCandidate } = {}
	local pane_seq = 100
	local start_calls: { { pane: number, reused: boolean, reopened: boolean, reopen_sid: string?, prompt: string, bot: string } } =
		{}
	local fail_next_reuse_before_attempt: string? = nil
	local existing_sids: { [string]: boolean } = {}

	jobs.init({
		session = function() return 1 end,
		sync = function() end,
		anchor = function() return true end,
		matches = function() return true end,
		saved = function() end,
		session_exists = function(bot_name, sid, agent, _tsid)
			if agent ~= "omp" and agent ~= "pi" then return true, nil end
			if existing_sids[bot_name .. ":" .. sid] == true then return true, nil end
			return false,
				"未在会话目录找到 sid=" .. tostring(sid) .. " 的历史会话文件，已安全回退新开"
		end,
		select_reuse = function(
			_cx,
			t,
			lc,
			preferred_panes,
			batch_reserved,
			excluded_panes,
			linked_jobs,
			preferred_job_by_pane
		)
			return policy.select_reuse_candidate(t, {
				bot = t.bot,
				cwd = t.cwd,
				agent = lc.route.agent,
				readOnly = lc.config.readOnly == true,
				require_hard_readonly = t.require_hard_readonly == true,
				profile_id = lc.profile_id,
				expected_model = lc.route.model,
				model = t.explicit_model,
				expected_thinking = lc.route.thinking,
				thinking = t.explicit_thinking or t.thinking,
				auto_fallback_enabled = lc.route.auto_fallback_enabled,
				auto_chain = lc.route.auto_chain,
				effective_mcp_policy = lc.route.effective_mcp_policy,
			}, live_cands, preferred_panes, batch_reserved, excluded_panes, linked_jobs, preferred_job_by_pane)
		end,
		start = function(_cx, t, prompt, _anchor, tr, _lc)
			if t.reuse_pane ~= nil then
				if fail_next_reuse_before_attempt then
					local msg = fail_next_reuse_before_attempt
					fail_next_reuse_before_attempt = nil
					error(msg, 0)
				end
				tr.attempted = true
				tr.pane = t.reuse_pane
				table.insert(start_calls, {
					pane = t.reuse_pane,
					reused = true,
					reopened = false,
					reopen_sid = nil,
					prompt = prompt,
					bot = t.bot,
				})
				return "sid-reuse-" .. tostring(t.reuse_pane)
			end
			pane_seq += 1
			tr.attempted = true
			tr.pane = pane_seq
			local is_reopen = t.reopened == true and type(t.reopen_sid) == "string" and t.reopen_sid ~= ""
			table.insert(start_calls, {
				pane = pane_seq,
				reused = false,
				reopened = is_reopen,
				reopen_sid = if is_reopen then t.reopen_sid else nil,
				prompt = prompt,
				bot = t.bot,
			})
			return if is_reopen then t.reopen_sid else "sid-new-" .. tostring(pane_seq)
		end,
	})

	local function launch_sync(req: any): any
		local got = nil
		jobs.launch(fake_cx, req, "本机用户", "tok-" .. req.job_id, function() return true end, function(res)
			got = res
			return true
		end)
		return got
	end

	local function status_of(jid: string): any
		local res = process.exec("python3", { "-I", process.cwd .. "/lib/job_store.py", "status", jid }, {
			env = { HOME = tmp_root },
		})
		assert(res.code == 0, "status failed: " .. res.stderr)
		return serde.decode("json", res.stdout)
	end

	local function seed_job(jid: string, data: any)
		fs.writeFile(jobs_dir .. "/" .. jid .. ".json", serde.encode("json", data))
	end

	-- Seed impl v1 (pane 201) -> blocked review v1 (pane 301)
	seed_job("impl-v1", {
		job_id = "impl-v1",
		token = "tok-impl-v1",
		window = "win-1",
		session = 1,
		created_at = 1000,
		updated_at = 1000,
		done = true,
		tasks = {
			{
				bot = "铁柱",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/impl-model",
				actual_model = "gw/impl-model",
				model_chain = { "gw/impl-model" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				pane = 201,
				updated_at = 1000,
			},
		},
	})
	seed_job("rev-v1", {
		job_id = "rev-v1",
		token = "tok-rev-v1",
		window = "win-1",
		session = 1,
		created_at = 1010,
		updated_at = 1010,
		done = true,
		tasks = {
			{
				bot = "翠花",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/rev-model",
				actual_model = "gw/rev-model",
				model_chain = { "gw/rev-model" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				task_type = "review",
				version = "v1",
				read_only_intent = true,
				read_only_enforcement = "tool_restricted",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				state = "succeeded",
				done = true,
				pane = 301,
				delivery_rev = 1,
				delivery_status = "review_blocked",
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					source = { kind = "bot", name = "翠花", role = "review", job_id = "rev-v1", index = 1 },
					blockers = { { id = "b1", severity = "high", status = "open", summary = "边界条件缺失" } },
					evidence = {},
					requires_runtime_test = true,
					runtime_test_done = false,
					recorded_at = 1010,
					revision = 1,
				},
				updated_at = 1010,
			},
		},
	})

	-- Put impl pane 201 (idle) and reviewer pane 301 (idle) into live_cands.
	live_cands = {
		{
			live = {
				pane = 201,
				bot = "铁柱",
				cwd = repo_dir,
				state = "idle",
				state_ts = 1020,
				owned = true,
				parked = true,
				pinned = false,
				busy = false,
				launched_model = "gw/impl-model",
			},
			meta = {
				bot = "铁柱",
				dispatch = true,
				profile_id = "__none__",
				launched_model = "gw/impl-model",
				effective_mcp_policy = "inherit",
				auto_fallback_enabled = false,
				auto_chain = {},
				task_type = "implement",
				job_id = "impl-v1",
				policy = { agent = "omp", readOnly = false, mcps = {}, model = "gw/impl-model" },
			},
			reserved = false,
			policy_match = true,
		},
		{
			live = {
				pane = 301,
				bot = "翠花",
				cwd = repo_dir,
				state = "idle",
				state_ts = 1025,
				owned = true,
				parked = true,
				pinned = false,
				busy = false,
				launched_model = "gw/rev-model",
			},
			meta = {
				bot = "翠花",
				dispatch = true,
				profile_id = "__none__",
				launched_model = "gw/rev-model",
				effective_mcp_policy = "disabled",
				auto_fallback_enabled = false,
				auto_chain = {},
				task_type = "review",
				job_id = "rev-v1",
				policy = { agent = "omp", readOnly = true, mcps = {}, model = "gw/rev-model" },
			},
			reserved = false,
			policy_match = true,
		},
	}

	-- 3a. rework_of hits safe auto-reuse on impl pane 201, compacts prompt, persists reused=true.
	local rwk1 = launch_sync({
		job_id = "rwk-hit",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修 b1（版本 v2）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(
		rwk1 and rwk1.results and rwk1.results[1].reused == true,
		"rework_of should auto-reuse pane 201: "
			.. serde.encode("json", if rwk1 and rwk1.results then rwk1.results[1] else rwk1)
	)
	assert(rwk1.results[1].pane == 201, "rework_of should bind linked impl pane 201")
	assert(rwk1.results[1].reuse_fallback_reason == nil, "no fallback reason when reused")
	local st_rwk1 = status_of("rwk-hit")
	assert(st_rwk1.tasks[1].reused == true and st_rwk1.tasks[1].reuse_pane == 201, "status exports reused=true")
	assert(
		string.find(start_calls[#start_calls].prompt, "【异步派单·复用】", 1, true) ~= nil,
		"reused rework uses compact prompt"
	)

	-- 3b. rework_of falls back cleanly when linked pane is busy.
	live_cands[1].live.state = "working"
	local rwk_busy = launch_sync({
		job_id = "rwk-busy",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修 b1（版本 v2）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(rwk_busy.results[1].reused == false, "busy pane must fall back to fresh pane")
	assert(rwk_busy.results[1].pane ~= 201, "fallback must allocate new pane")
	assert(
		type(rwk_busy.results[1].reuse_fallback_reason) == "string"
			and string.find(rwk_busy.results[1].reuse_fallback_reason, "working", 1, true) ~= nil,
		"fallback reason records working state"
	)
	local st_busy = status_of("rwk-busy")
	assert(st_busy.tasks[1].reused == false, "status records reused=false on fallback")
	assert(type(st_busy.tasks[1].reuse_fallback_reason) == "string", "status records reuse_fallback_reason on fallback")
	assert(
		string.find(start_calls[#start_calls].prompt, "【异步派单】", 1, true) ~= nil,
		"fallback uses cold-start prompt"
	)

	-- 3c. Race-condition fallback: auto-reuse throws BEFORE tr.attempted -> safely opens fresh pane with cold prompt!
	live_cands[1].live.state = "idle"
	fail_next_reuse_before_attempt = "分块刚刚被关闭"
	local rwk_race = launch_sync({
		job_id = "rwk-race",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修竞态（版本 v2）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(rwk_race.results[1].reused == false, "race fallback sets reused=false")
	assert(rwk_race.results[1].pane ~= 201, "race fallback opens fresh pane")
	assert(
		string.find(rwk_race.results[1].reuse_fallback_reason or "", "分块刚刚被关闭", 1, true) ~= nil,
		"race fallback preserves error reason"
	)

	-- 3d. review_of first round MUST NOT auto-reuse even when reviewer pane 301 is idle!
	local rev_iso = launch_sync({
		job_id = "rev-iso",
		tasks = {
			{
				bot = "翠花",
				cwd = repo_dir,
				prompt = "首轮独立审查 v1",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(rev_iso.results[1].reused == false, "review_of first round must NOT auto-reuse")
	assert(rev_iso.results[1].pane ~= 301 and rev_iso.results[1].pane ~= 201, "review gets fresh pane")
	assert(
		string.find(rev_iso.results[1].reuse_fallback_reason or "", "独立审查首轮", 1, true) ~= nil,
		"review records isolation reason"
	)
	assert(rev_iso.results[1].reusable_pane_hint == 301, "review exposes read-only reusable_pane_hint")
	local st_rev = status_of("rev-iso")
	assert(st_rev.tasks[1].reused == false, "status records review reused=false")
	assert(st_rev.tasks[1].reusable_pane_hint == 301, "status exposes reusable_pane_hint")
	assert(
		type(st_rev.tasks[1].reuse_candidates) == "table" and st_rev.tasks[1].reuse_candidates[1].pane == 301,
		"status exposes sanitized reuse_candidates"
	)

	-- 3e. verify_of auto-reuses verifier pane (never implementer pane 201).
	-- Write rev-pass as raw JSON so empty blockers stays a JSON array (Lune encodes {} as object).
	fs.writeFile(
		jobs_dir .. "/rev-pass.json",
		string.gsub(
			serde.encode("json", {
				job_id = "rev-pass",
				token = "tok-rev-pass",
				window = "win-1",
				session = 1,
				created_at = 1050,
				updated_at = 1050,
				done = true,
				tasks = {
					{
						bot = "翠花",
						agent = "omp",
						cwd = repo_dir,
						model = "gw/rev-model",
						actual_model = "gw/rev-model",
						model_chain = { "gw/rev-model" },
						model_evidence_source = "runner_chain",
						model_evidence_complete = true,
						task_type = "review",
						version = "v1",
						read_only_intent = true,
						read_only_enforcement = "tool_restricted",
						review_of = { job_id = "impl-v1", index = 1, version = "v1" },
						state = "succeeded",
						done = true,
						pane = 301,
						delivery_rev = 1,
						delivery_status = "pending_verification",
						delivery = {
							status = "pending_verification",
							check_type = "static_review",
							version = "v1",
							source = { kind = "bot", name = "翠花", role = "review", job_id = "rev-pass", index = 1 },
							blockers = {},
							evidence = { { label = "ok", ref = "rev-pass#1" } },
							requires_runtime_test = true,
							runtime_test_done = false,
							recorded_at = 1050,
							revision = 1,
						},
						updated_at = 1050,
					},
				},
			}),
			'"blockers":{}',
			'"blockers":[]'
		)
	)
	table.insert(live_cands, {
		live = {
			pane = 401,
			bot = "验证员",
			cwd = repo_dir,
			state = "idle",
			state_ts = 1060,
			owned = true,
			parked = true,
			pinned = false,
			busy = false,
			launched_model = "gw/ver-model",
		},
		meta = {
			bot = "验证员",
			dispatch = true,
			profile_id = "__none__",
			launched_model = "gw/ver-model",
			effective_mcp_policy = "disabled",
			auto_fallback_enabled = false,
			auto_chain = {},
			task_type = "verify",
			job_id = "ver-prev",
			policy = { agent = "omp", readOnly = true, mcps = {}, model = "gw/ver-model" },
		},
		reserved = false,
		policy_match = true,
	})
	local ver_res = launch_sync({
		job_id = "ver-hit",
		tasks = {
			{
				bot = "验证员",
				cwd = repo_dir,
				prompt = "运行实测验收 v1",
				task_type = "verify",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
			},
		},
	})
	assert(
		ver_res and ver_res.results and ver_res.results[1].reused == true,
		"verify_of should auto-reuse matching idle verifier pane: " .. serde.encode("json", ver_res)
	)
	assert(ver_res.results[1].pane == 401, "verify_of picks verifier pane 401, never impl 201 or rev 301")
	assert(
		string.find(start_calls[#start_calls].prompt, EXACT_RO_CONTRACT, 1, true) ~= nil
			and string.find(
					start_calls[#start_calls].prompt,
					"【交付回执契约·复用】终态回复末尾须附单个",
					1,
					true
				)
				~= nil,
		"reused verify keeps exact readonly contract and compacted receipt boilerplate"
	)

	-- 3g. M2: resolve_linked_panes excludes implementer pane via verify_of -> rev_task.review_of even with same bot and omitted review_of.
	local pref_v, excl_v, lin_v, pref_jid_v = jobs._resolve_linked_panes({
		bot = "铁柱",
		task_type = "verify",
		verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
	})
	assert(excl_v[201] == true, "verify_of must exclude impl pane 201 via rev_task.review_of even for same bot")
	assert(excl_v[301] == true, "verify_of must exclude different-bot reviewer pane 301")
	assert(#pref_v == 0 and next(lin_v) == nil and next(pref_jid_v) == nil, "no preferred pane for unrelated bot")

	local pref_r, excl_r, lin_r, pref_jid_r = jobs._resolve_linked_panes({
		bot = "铁柱",
		task_type = "implement",
		rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
	})
	assert(pref_r[1] == 201 and pref_jid_r[201] == "impl-v1", "rework_of binds expected job_id for pane 201")
	assert(lin_r["impl-v1"] == true and excl_r[301] == true, "rework_of populates linked_jobs and excludes reviewer")

	-- 3f. job_store rejects invalid reused type and scrubs secret in reuse_fallback_reason.
	local bad_create = process.exec("python3", { "-I", process.cwd .. "/lib/job_store.py", "create" }, {
		env = { HOME = tmp_root },
		stdio = {
			stdin = serde.encode("json", {
				job_id = "bad-reused",
				token = "secret-tok-12345",
				window = "win-1",
				created_at = 2000,
				tasks = {
					{
						bot = "铁柱",
						agent = "omp",
						cwd = repo_dir,
						state = "queued",
						done = false,
						reused = "yes",
					},
				},
			}),
		},
	})
	assert(bad_create.code ~= 0, "job_store must reject non-boolean reused")

	local scrub_create = process.exec("python3", { "-I", process.cwd .. "/lib/job_store.py", "create" }, {
		env = { HOME = tmp_root },
		stdio = {
			stdin = serde.encode("json", {
				job_id = "scrub-reason",
				token = "super-secret-xyz",
				window = "win-1",
				created_at = 2000,
				tasks = {
					{
						bot = "铁柱",
						agent = "omp",
						cwd = repo_dir,
						state = "queued",
						done = false,
						reused = false,
						reuse_fallback_reason = "failed with token super-secret-xyz",
					},
				},
			}),
		},
	})
	assert(scrub_create.code == 0, "scrub create should succeed: " .. scrub_create.stderr)
	local st_scrub = status_of("scrub-reason")
	assert(
		st_scrub.tasks[1].reused == false
			and string.find(st_scrub.tasks[1].reuse_fallback_reason or "", "super-secret-xyz", 1, true) == nil,
		"token must be scrubbed from reuse_fallback_reason"
	)

	-- 3g-th. thinking validation, persistence, and hot-reuse mismatch protection.
	assert(policy.thinking(nil) == true)
	assert(policy.thinking("high") == true)
	for _, bad_th in { "", "   ", "bogus", " high ", 99 :: any, true :: any } do
		assert(policy.thinking(bad_th) == false, "policy.thinking must reject " .. tostring(bad_th))
		local ok_bad = pcall(
			function()
				launch_sync({
					job_id = "bad-th-test",
					window = "win-1",
					tasks = {
						{ bot = "铁柱", cwd = repo_dir, prompt = "test", thinking = bad_th },
					},
				})
			end
		)
		assert(not ok_bad, "jobs.launch must reject invalid thinking=" .. tostring(bad_th))
	end

	-- Matching thinking allows reuse; mismatch (low vs high, nil vs high, high vs nil) rejects reuse.
	local c_th_low = make_cand({
		live = { pane = 20, launched_thinking = "low" },
		meta = { launched_thinking = "low" },
	})
	local req_th_high = table.clone(base_req)
	req_th_high.expected_thinking = "high"
	req_th_high.thinking = "high"
	local ok_th_mis, why_th_mis = policy.can_reuse_pane(c_th_low.live, c_th_low.meta, req_th_high)
	assert(not ok_th_mis and string.find(why_th_mis or "", "thinking", 1, true) ~= nil, "low vs high must reject")

	local req_th_low = table.clone(base_req)
	req_th_low.expected_thinking = "low"
	local ok_th_same = policy.can_reuse_pane(c_th_low.live, c_th_low.meta, req_th_low)
	assert(ok_th_same == true, "matching thinking must allow reuse")

	local c_th_nil = make_cand({ live = { pane = 21 } })
	local ok_nil_vs_high = policy.can_reuse_pane(c_th_nil.live, c_th_nil.meta, req_th_high)
	assert(not ok_nil_vs_high, "nil vs high thinking must reject")

	local req_th_nil = table.clone(base_req)
	local ok_low_vs_nil = policy.can_reuse_pane(c_th_low.live, c_th_low.meta, req_th_nil)
	assert(not ok_low_vs_nil, "low vs nil thinking must reject")

	-- E2E: rework_of with thinking="high" must NOT reuse linked pane launched with thinking="low", and persists thinking.
	live_cands = {
		make_cand({
			live = {
				pane = 201,
				cwd = repo_dir,
				state = "idle",
				state_ts = 1500,
				launched_model = "gw/impl-model",
				launched_thinking = "low",
			},
			meta = {
				bot = "铁柱",
				dispatch = true,
				profile_id = "__none__",
				launched_model = "gw/impl-model",
				launched_thinking = "low",
				effective_mcp_policy = "inherit",
				auto_fallback_enabled = false,
				auto_chain = {},
				task_type = "implement",
				job_id = "impl-v1",
				policy = { agent = "omp", readOnly = false, model = "gw/impl-model" },
			},
		}),
	}
	local before_th_calls = #start_calls
	local th_res = launch_sync({
		job_id = "rework-th-high",
		window = "win-1",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "fix with high thinking",
				task_type = "implement",
				version = "v2",
				thinking = "high",
				rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(th_res and th_res.job_id == "rework-th-high", "rework-th-high should launch")
	assert(
		#start_calls == before_th_calls + 1 and start_calls[#start_calls].reused == false,
		"must fall back to new pane"
	)
	local st_th = status_of("rework-th-high")
	assert(st_th.tasks[1].thinking == "high", "persisted task must retain thinking=high")
	assert(st_th.tasks[1].reused == false)
	assert(string.find(st_th.tasks[1].reuse_fallback_reason or "", "thinking", 1, true) ~= nil)

	-- ============================================================================
	-- 4. Closed-session reopen E2E tests (auto 2nd-level + explicit resume_of)
	-- ============================================================================
	local impl_sid = "02825d8b-0001-7000-8000-000000000001"
	local rev_sid = "02825d8b-0002-7000-8000-000000000002"
	local ver_sid = "02825d8b-0003-7000-8000-000000000003"
	existing_sids["铁柱:" .. impl_sid] = true
	existing_sids["翠花:" .. rev_sid] = true
	existing_sids["验证员:" .. ver_sid] = true

	seed_job("impl-reopen-src", {
		job_id = "impl-reopen-src",
		token = "tok-impl-rs",
		window = "win-1",
		session = 1,
		created_at = 2100,
		updated_at = 2100,
		done = true,
		tasks = {
			{
				bot = "铁柱",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/impl-model",
				actual_model = "gw/impl-model",
				model_chain = { "gw/impl-model" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				read_only_intent = false,
				read_only = false,
				read_only_enforcement = "none",
				effective_mcp_policy = "inherit",
				auto_fallback_enabled = false,
				auto_chain = {},
				profile_id = "__none__",
				task_type = "implement",
				version = "v1",
				state = "succeeded",
				done = true,
				pane = 901,
				sid = impl_sid,
				updated_at = 2100,
			},
		},
	})
	seed_job("rev-reopen-src", {
		job_id = "rev-reopen-src",
		token = "tok-rev-rs",
		window = "win-1",
		session = 1,
		created_at = 2110,
		updated_at = 2110,
		done = true,
		tasks = {
			{
				bot = "翠花",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/rev-model",
				actual_model = "gw/rev-model",
				model_chain = { "gw/rev-model" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				read_only_intent = true,
				read_only = true,
				read_only_enforcement = "tool_restricted",
				effective_mcp_policy = "disabled",
				effective_tools = { "read", "grep", "find", "ls" },
				auto_fallback_enabled = false,
				auto_chain = {},
				profile_id = "__none__",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
				state = "succeeded",
				done = true,
				pane = 902,
				sid = rev_sid,
				delivery_rev = 1,
				delivery_status = "review_blocked",
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					source = { kind = "bot", name = "翠花", role = "review", job_id = "rev-reopen-src", index = 1 },
					blockers = { { id = "b1", severity = "medium", status = "open", summary = "fix reopen" } },
					evidence = { { label = "e1", ref = "rev-reopen-src#1" } },
					requires_runtime_test = true,
					runtime_test_done = false,
					recorded_at = 2110,
					revision = 1,
				},
				updated_at = 2110,
			},
		},
	})
	seed_job("ver-reopen-src", {
		job_id = "ver-reopen-src",
		token = "tok-ver-rs",
		window = "win-1",
		session = 1,
		created_at = 2120,
		updated_at = 2120,
		done = true,
		tasks = {
			{
				bot = "验证员",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/ver-model",
				actual_model = "gw/ver-model",
				model_chain = { "gw/ver-model" },
				model_evidence_source = "runner_chain",
				model_evidence_complete = true,
				read_only_intent = true,
				read_only = true,
				read_only_enforcement = "tool_restricted",
				effective_mcp_policy = "disabled",
				effective_tools = { "read", "grep", "find", "ls" },
				auto_fallback_enabled = false,
				auto_chain = {},
				profile_id = "__none__",
				task_type = "verify",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
				state = "succeeded",
				done = true,
				pane = 903,
				sid = ver_sid,
				updated_at = 2120,
			},
		},
	})

	-- 4a. Live pane alive -> priority reused=true, reopened=false (even when closed impl-reopen-src exists).
	live_cands = {
		make_cand({
			live = { pane = 901, cwd = repo_dir, state = "idle", state_ts = 2200, launched_model = "gw/impl-model" },
			meta = {
				bot = "铁柱",
				dispatch = true,
				profile_id = "__none__",
				launched_model = "gw/impl-model",
				effective_mcp_policy = "inherit",
				auto_fallback_enabled = false,
				auto_chain = {},
				task_type = "implement",
				job_id = "impl-reopen-src",
				policy = { agent = "omp", readOnly = false, model = "gw/impl-model" },
			},
		}),
	}
	local r4a = launch_sync({
		job_id = "rwk-live-first",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修 b1（热分块存活）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4a.results[1].reused == true and r4a.results[1].reopened == false, "live pane must win over reopen")

	-- 4b. No live pane -> rework_of auto triggers reopened=true with original impl_sid and cold-identical prompt!
	live_cands = {}
	local r4b = launch_sync({
		job_id = "rwk-auto-reopen",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修 b1（原分块已关闭）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4b.results[1].reused == false and r4b.results[1].reopened == true, "rework_of must auto reopen closed impl")
	assert(start_calls[#start_calls].reopened == true and start_calls[#start_calls].reopen_sid == impl_sid)
	assert(
		string.find(start_calls[#start_calls].prompt, "【异步派单】", 1, true) ~= nil,
		"reopened prompt must match cold start"
	)
	local st4b = status_of("rwk-auto-reopen")
	assert(st4b.tasks[1].reopened == true)
	assert(
		st4b.tasks[1].reopened_from.job_id == "impl-reopen-src"
			and st4b.tasks[1].reopened_from.index == 1
			and st4b.tasks[1].reopened_from.sid == impl_sid,
		"reopened_from persisted and exposed"
	)
	-- Simulate rwk-auto-reopen reaching terminal state and closing its pane before next independent scenario.
	jobs._clear_tracks_for_test()
	do
		local j = serde.decode("json", fs.readFile(jobs_dir .. "/rwk-auto-reopen.json"))
		j.done = true
		j.tasks[1].done = true
		j.tasks[1].state = "succeeded"
		fs.writeFile(jobs_dir .. "/rwk-auto-reopen.json", serde.encode("json", j))
	end

	-- 4c. No live pane -> verify_of auto triggers reopened=true using prior verify task ver_sid (never impl/review).
	local r4c = launch_sync({
		job_id = "ver-auto-reopen",
		tasks = {
			{
				bot = "验证员",
				cwd = repo_dir,
				prompt = "实测验收 v1（原分块已关闭）",
				task_type = "verify",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
			},
		},
	})
	assert(
		r4c.results[1].reused == false and r4c.results[1].reopened == true,
		"verify_of must auto reopen prior verify session: " .. serde.encode("json", r4c)
	)
	assert(start_calls[#start_calls].reopen_sid == ver_sid, "verify_of must reopen verify sid, never impl/review")
	assert(string.find(start_calls[#start_calls].prompt, EXACT_RO_CONTRACT, 1, true) ~= nil)
	assert(string.find(start_calls[#start_calls].prompt, "不含密钥/凭据", 1, true) ~= nil)

	-- 4d. review_of first round MUST NOT auto-reopen even with valid closed reviewer session.
	local r4d = launch_sync({
		job_id = "rev-no-auto-reopen",
		tasks = {
			{
				bot = "翠花",
				cwd = repo_dir,
				prompt = "首轮独立审查 v1（不自动 reopen）",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(
		r4d.results[1].reused == false and r4d.results[1].reopened == false,
		"review first round must not auto reopen"
	)
	assert(start_calls[#start_calls].reopened == false and start_calls[#start_calls].reopen_sid == nil)
	assert(string.find(r4d.results[1].reopen_fallback_reason or "", "独立审查首轮", 1, true) ~= nil)

	-- 4e. Explicit resume_of on 2nd-round review succeeds and keeps exact cold-start readonly prompt!
	local r4e = launch_sync({
		job_id = "rev-explicit-resume",
		tasks = {
			{
				bot = "翠花",
				cwd = repo_dir,
				prompt = "二轮复审 v1",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
				resume_of = { job_id = "rev-reopen-src", index = 1 },
			},
		},
	})
	assert(
		r4e.results[1].reopened == true and start_calls[#start_calls].reopen_sid == rev_sid,
		"explicit resume_of on 2nd-round review must succeed: " .. serde.encode("json", r4e)
	)
	local expected_rev_prompt = policy.format_dispatch_prompt("二轮复审 v1", {
		reused = false,
		reopened = false,
		read_only_intent = true,
		job_id = "rev-explicit-resume",
		index = 1,
		task_type = "review",
		version = "v1",
		review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
		open_blockers_note = jobs._format_open_blockers_note({
			task_type = "review",
			cwd = repo_dir,
			review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
		}, "rev-explicit-resume"),
	})
	assert(
		start_calls[#start_calls].prompt == expected_rev_prompt,
		"reopened review prompt must equal cold start byte-for-byte"
	)

	-- 4f. Explicit resume_of targeting implementer MUST fail-closed for review task.
	local r4f = launch_sync({
		job_id = "rev-bad-resume-impl",
		tasks = {
			{
				bot = "翠花",
				cwd = repo_dir,
				prompt = "越权续聊实现者",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-reopen-src", index = 1, version = "v1" },
				resume_of = { job_id = "impl-reopen-src", index = 1 },
			},
		},
	})
	assert(
		r4f.results[1].state == "failed" and r4f.results[1].reopened == false,
		"review resuming impl must fail-closed"
	)
	assert(r4f.results[1].not_started == true)

	-- 4g. Simultaneous pane + resume_of MUST be rejected by jobs.launch.
	local ok_both = pcall(
		function()
			launch_sync({
				job_id = "both-pane-resume",
				tasks = {
					{
						bot = "铁柱",
						cwd = repo_dir,
						prompt = "冲突参数",
						pane = 201,
						resume_of = { job_id = "impl-reopen-src", index = 1 },
					},
				},
			})
		end
	)
	assert(not ok_both, "pane + resume_of must be rejected")

	-- 4h. Auto-reopen fallback when session file is missing -> cold start with reopen_fallback_reason.
	existing_sids["铁柱:" .. impl_sid] = false
	local r4h = launch_sync({
		job_id = "rwk-missing-sess",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "返修 b1（会话文件已删）",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4h.results[1].reopened == false and r4h.results[1].reused == false, "missing session file must fall back")
	assert(string.find(r4h.results[1].reopen_fallback_reason or "", "未在会话目录找到", 1, true) ~= nil)
	local st4h = status_of("rwk-missing-sess")
	assert(st4h.tasks[1].reopened == false and type(st4h.tasks[1].reopen_fallback_reason) == "string")

	-- 4i. Same-batch collision guard: two rework tasks in one batch must NOT both reopen the same impl_sid.
	existing_sids["铁柱:" .. impl_sid] = true
	local r4i = launch_sync({
		job_id = "rwk-batch-collide",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "并发返修 1",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "并发返修 2",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	local reopen_count = (if r4i.results[1].reopened then 1 else 0) + (if r4i.results[2].reopened then 1 else 0)
	assert(reopen_count == 1, "only one task in batch may reopen the same sid, got " .. tostring(reopen_count))

	-- Reset in-memory tracks and mark r4i tasks terminal for round-2 b1 regression scenarios.
	jobs._clear_tracks_for_test()
	do
		local j = serde.decode("json", fs.readFile(jobs_dir .. "/rwk-batch-collide.json"))
		j.done = true
		for _, task_rec in j.tasks do
			task_rec.done = true
			task_rec.state = "succeeded"
		end
		fs.writeFile(jobs_dir .. "/rwk-batch-collide.json", serde.encode("json", j))
	end
	for _, jid in { "ver-auto-reopen", "rev-explicit-resume" } do
		local p = jobs_dir .. "/" .. jid .. ".json"
		if fs.isFile(p) then
			local j = serde.decode("json", fs.readFile(p))
			j.done = true
			for _, task_rec in j.tasks do
				task_rec.done = true
				task_rec.state = "succeeded"
			end
			fs.writeFile(p, serde.encode("json", j))
		end
	end

	-- 4j (b1-a): non-terminal source task (working, done=false) rejected for BOTH explicit resume_of and auto rework_of.
	local nt_sid = "02825d8b-000a-7000-8000-000000000010"
	existing_sids["铁柱:" .. nt_sid] = true
	seed_job("impl-nonterm", {
		job_id = "impl-nonterm",
		token = "tok-impl-nt",
		window = "win-1",
		session = 1,
		created_at = 2500,
		updated_at = 2500,
		done = false,
		tasks = {
			{
				bot = "铁柱",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/impl-model",
				actual_model = "gw/impl-model",
				read_only_intent = false,
				read_only = false,
				read_only_enforcement = "none",
				effective_mcp_policy = "inherit",
				auto_fallback_enabled = false,
				auto_chain = {},
				profile_id = "__none__",
				task_type = "implement",
				version = "v1",
				state = "working",
				done = false,
				pane = 910,
				sid = nt_sid,
				updated_at = 2500,
			},
		},
	})
	seed_job("rev-nonterm-src", {
		job_id = "rev-nonterm-src",
		token = "tok-rev-nt",
		window = "win-1",
		session = 1,
		created_at = 2510,
		updated_at = 2510,
		done = true,
		tasks = {
			{
				bot = "翠花",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/rev-model",
				actual_model = "gw/rev-model",
				task_type = "review",
				version = "v1",
				review_of = { job_id = "impl-nonterm", index = 1, version = "v1" },
				state = "succeeded",
				done = true,
				pane = 911,
				sid = rev_sid,
				delivery_rev = 1,
				delivery_status = "review_blocked",
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v1",
					source = { kind = "bot", name = "翠花", role = "review", job_id = "rev-nonterm-src", index = 1 },
					blockers = { { id = "b1", severity = "medium", status = "open", summary = "nonterm" } },
					evidence = { { label = "e1", ref = "rev-nonterm-src#1" } },
					requires_runtime_test = true,
					runtime_test_done = false,
					recorded_at = 2510,
					revision = 1,
				},
				updated_at = 2510,
			},
		},
	})
	local r4j_exp = launch_sync({
		job_id = "rwk-nt-explicit",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "显式续聊非终态源任务",
				task_type = "implement",
				resume_of = { job_id = "impl-nonterm", index = 1 },
			},
		},
	})
	assert(r4j_exp.results[1].state == "failed" and r4j_exp.results[1].reopened == false)
	assert(string.find(r4j_exp.results[1].reopen_fallback_reason or "", "未到终态", 1, true) ~= nil)

	local r4j_auto = launch_sync({
		job_id = "rwk-nt-auto",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "自动返修非终态源任务",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-nonterm-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4j_auto.results[1].reopened == false and r4j_auto.results[1].reused == false)
	assert(string.find(r4j_auto.results[1].reopen_fallback_reason or "", "未到终态", 1, true) ~= nil)
	jobs._clear_tracks_for_test()
	do
		local j = serde.decode("json", fs.readFile(jobs_dir .. "/rwk-nt-auto.json"))
		j.done = true
		j.tasks[1].done = true
		j.tasks[1].state = "succeeded"
		fs.writeFile(jobs_dir .. "/rwk-nt-auto.json", serde.encode("json", j))
	end

	-- 4k (b1-b): terminal source task, but sid is still held by a live pane (e.g. keep_pane=true / working).
	-- Simulate window.luau's live_sids guard via active_sids in policy.select_reopen_candidate AND via tracks in team-jobs.
	jobs._set_track_for_test(920, { id = "live-holder", index = 1, sid = impl_sid, terminal = false })
	local r4k_blocked = launch_sync({
		job_id = "rwk-live-sid-block",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "源分块仍活着持有 sid",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4k_blocked.results[1].reopened == false, "must not reopen while live pane holds sid")
	assert(string.find(r4k_blocked.results[1].reopen_fallback_reason or "", "占用", 1, true) ~= nil)
	-- Once the live pane closes, reopen succeeds cleanly.
	jobs._clear_tracks_for_test()
	do
		local j = serde.decode("json", fs.readFile(jobs_dir .. "/rwk-live-sid-block.json"))
		j.done = true
		j.tasks[1].done = true
		j.tasks[1].state = "succeeded"
		fs.writeFile(jobs_dir .. "/rwk-live-sid-block.json", serde.encode("json", j))
	end
	local r4k_ok = launch_sync({
		job_id = "rwk-after-close-ok",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "源分块关闭后安全续聊",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4k_ok.results[1].reopened == true and start_calls[#start_calls].reopen_sid == impl_sid)
	jobs._clear_tracks_for_test()
	do
		local j = serde.decode("json", fs.readFile(jobs_dir .. "/rwk-after-close-ok.json"))
		j.done = true
		j.tasks[1].done = true
		j.tasks[1].state = "succeeded"
		fs.writeFile(jobs_dir .. "/rwk-after-close-ok.json", serde.encode("json", j))
	end

	-- 4l (b1-c): cross-batch non-terminal job on disk occupying the same sid blocks reopen with reason.
	seed_job("other-batch-active", {
		job_id = "other-batch-active",
		token = "tok-other-act",
		window = "win-1",
		session = 1,
		created_at = 2600,
		updated_at = 2600,
		done = false,
		tasks = {
			{
				bot = "铁柱",
				agent = "omp",
				cwd = repo_dir,
				task_type = "implement",
				state = "working",
				done = false,
				pane = 930,
				sid = impl_sid,
				updated_at = 2600,
			},
		},
	})
	local r4l = launch_sync({
		job_id = "rwk-xbatch-block",
		tasks = {
			{
				bot = "铁柱",
				cwd = repo_dir,
				prompt = "跨批次占用同 sid",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-reopen-src", index = 1, version = "v1" },
			},
		},
	})
	assert(r4l.results[1].reopened == false, "cross-batch non-terminal task must block reopen")
	assert(string.find(r4l.results[1].reopen_fallback_reason or "", "other-batch-active", 1, true) ~= nil)
	local st4l = status_of("rwk-xbatch-block")
	assert(st4l.tasks[1].reopened == false and type(st4l.tasks[1].reopen_fallback_reason) == "string")

	-- 4m (b1-d): auto verify_of scan skips newer non-terminal verify task and safely reopens older terminal verify task.
	local ver_run_sid = "02825d8b-000d-7000-8000-000000000013"
	existing_sids["验证员:" .. ver_run_sid] = true
	seed_job("ver-newer-running", {
		job_id = "ver-newer-running",
		token = "tok-ver-run",
		window = "win-1",
		session = 1,
		created_at = 9999,
		updated_at = 9999,
		done = false,
		tasks = {
			{
				bot = "验证员",
				agent = "omp",
				cwd = repo_dir,
				model = "gw/ver-model",
				actual_model = "gw/ver-model",
				read_only_intent = true,
				read_only = true,
				read_only_enforcement = "tool_restricted",
				effective_mcp_policy = "disabled",
				effective_tools = { "read", "grep", "find", "ls" },
				auto_fallback_enabled = false,
				auto_chain = {},
				profile_id = "__none__",
				task_type = "verify",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
				state = "working",
				done = false,
				pane = 940,
				sid = ver_run_sid,
				updated_at = 9999,
			},
		},
	})
	jobs._clear_tracks_for_test()
	local r4m = launch_sync({
		job_id = "ver-skip-running",
		tasks = {
			{
				bot = "验证员",
				cwd = repo_dir,
				prompt = "实测验收跳过运行中任务",
				task_type = "verify",
				version = "v1",
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
				verify_of = { job_id = "rev-pass", index = 1, version = "v1", attempt = 1 },
			},
		},
	})
	assert(
		r4m.results[1].reopened == true and start_calls[#start_calls].reopen_sid == ver_sid,
		"auto verify_of must skip non-terminal verify task and reopen terminal ver_sid"
	)
end)

fs.removeDir(tmp_root)
if not ok_e2e then error(err_e2e) end

print("dispatch_reuse_test passed")
