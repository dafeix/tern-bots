--!strict
local policy = require("../lib/team_policy")
local original: any = {
	pane = 5,
	bot = "helper",
	cwd = "/a",
	state = "idle",
	reusable = true,
	owned = true,
	identity = "first",
	sid = "run",
}
local function changed(patch: any): any
	local entry = table.clone(original)
	for k, v in patch do
		entry[k] = v
	end
	return entry
end
for _, patch in
	{
		{ state = "working" },
		{ state = "waiting_input" },
		{ state = "exited" },
		{ cwd = "/b" },
		{ reusable = false },
		{ pinned = true },
		{ parked = true },
	}
do
	assert(not policy.reusable({ changed(patch) }, "helper", "/a", {}))
end
assert(not policy.reusable({ original }, "helper", "/a", { [5] = true }))
assert(policy.reusable({ original }, "helper", "/a", {}) == original)
local claim = changed({ finished = true, saved = true, deadline = 100 })
local live = changed({ parked = true, saved = true, dispatch = true })
assert(policy.can_close(claim, live, 90, 8, false))
assert(not policy.can_close(claim, live, 100, 8, false))
assert(not policy.can_close(claim, live, 90, 5, false))
assert(not policy.can_close(claim, live, 90, 8, true))
for _, patch in
	{
		{ state = "working" },
		{ state = "waiting_input" },
		{ owned = false },
		{ identity = "new" },
		{ sid = "other" },
		{ pinned = true },
		{ parked = false },
	}
do
	local other = table.clone(live)
	for k, v in patch do
		other[k] = v
	end
	assert(not policy.can_close(claim, other, 90, 8, false))
end
assert(policy.batch("clean-jobs", live, "/a", nil))
assert(not policy.batch("clean-jobs", live, "/b", nil))
assert(not policy.batch("close-others", live, "/a", "another"))
assert(not policy.batch("close-others", original, "/a", "helper"))
assert(policy.batch("close-others", original, "/a", "another"))
assert(not policy.batch("stop-all", changed({ state = "working", owned = false }), "/a", nil))
assert(policy.model("test/v1.2:dev") and not policy.model("--unsafe") and not policy.model("x\ncmd"))

-- explicit pane reuse validation
local base_meta: any = {
	bot = "铁柱",
	dispatch = true,
	launched_model = "gemini-helium-high",
	policy = { agent = "agy", readOnly = false, model = "gemini-helium-high" },
}
local base_live: any = {
	pane = 42,
	bot = "铁柱",
	cwd = "/repo",
	state = "idle",
	state_ts = 1000,
	owned = true,
	parked = true,
	pinned = false,
	busy = false,
	launched_model = "gemini-helium-high",
}
local ok_reuse, reuse_err = policy.can_reuse_pane(base_live, base_meta, {
	bot = "铁柱",
	cwd = "/repo",
	agent = "agy",
	readOnly = false,
	model = "gemini-helium-high",
	reserved = false,
})
assert(ok_reuse and reuse_err == nil, "idle matching dispatch pane is reusable")
local non_dispatch_meta = table.clone(base_meta)
non_dispatch_meta.dispatch = false
assert(
	not policy.can_reuse_pane(
		base_live,
		non_dispatch_meta,
		{ bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = false }
	),
	"non-dispatch manual pane must never be reused by dispatch"
)
local legacy_meta = table.clone(base_meta)
legacy_meta.dispatch = nil
assert(
	not policy.can_reuse_pane(
		base_live,
		legacy_meta,
		{ bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = false }
	),
	"legacy meta without dispatch flag must not be reused by dispatch"
)
assert(
	not policy.can_reuse_pane(base_live, base_meta, { bot = "翠花", cwd = "/repo", agent = "agy", readOnly = false })
)
assert(
	not policy.can_reuse_pane(base_live, base_meta, { bot = "铁柱", cwd = "/other", agent = "agy", readOnly = false })
)
assert(
	not policy.can_reuse_pane(base_live, base_meta, { bot = "铁柱", cwd = "/repo", agent = "omp", readOnly = false })
)
assert(
	not policy.can_reuse_pane(base_live, base_meta, { bot = "铁柱", cwd = "/repo", agent = "pi", readOnly = false })
)
assert(
	not policy.can_reuse_pane(base_live, base_meta, { bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = true })
)
assert(
	not policy.can_reuse_pane(
		base_live,
		base_meta,
		{ bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = false, model = "other-model" }
	)
)
assert(
	not policy.can_reuse_pane(
		base_live,
		base_meta,
		{ bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = false, reserved = true }
	)
)
local working_live = table.clone(base_live)
working_live.state = "working"
assert(
	not policy.can_reuse_pane(
		working_live,
		base_meta,
		{ bot = "铁柱", cwd = "/repo", agent = "agy", readOnly = false }
	)
)

-- idle GC validation
assert(policy.IDLE_GC_SEC == 900, "default idle GC TTL is 15 minutes (900s)")
assert(
	not policy.can_gc_idle(base_live, base_meta, 1000 + 899, policy.IDLE_GC_SEC, 99, nil),
	"14m59s idle is not GC-eligible"
)
assert(policy.can_gc_idle(base_live, base_meta, 1000 + 900, policy.IDLE_GC_SEC, 99, nil), "15m00s idle is GC-eligible")
assert(policy.can_gc_idle(base_live, base_meta, 4600, 3600, 99, nil), "explicit 3600s TTL still respected")
assert(not policy.can_gc_idle(base_live, base_meta, 4599, 3600, 99, nil), "below explicit TTL is not GC-eligible")
assert(
	policy.can_gc_idle(base_live, base_meta, 1005, 0, 99, "铁柱"),
	"idle_sec=0 with matching bot filter GC-eligible"
)
assert(not policy.can_gc_idle(base_live, base_meta, 1005, 0, 99, "翠花"), "mismatched bot filter skipped")
assert(not policy.can_gc_idle(base_live, base_meta, 9999, policy.IDLE_GC_SEC, 42, nil), "focused pane never GC'd")
local manual_meta = table.clone(base_meta)
manual_meta.dispatch = false
assert(not policy.can_gc_idle(base_live, manual_meta, 9999, 0, 99, nil), "non-dispatch pane never GC'd")
local unparked_live = table.clone(base_live)
unparked_live.parked = false
assert(not policy.can_gc_idle(unparked_live, base_meta, 9999, 0, 99, nil), "visible unparked pane never GC'd")
local busy_live = table.clone(base_live)
busy_live.busy = true
assert(not policy.can_gc_idle(busy_live, base_meta, 9999, 0, 99, nil), "busy/reserved pane never GC'd")
local pinned_live_gc = table.clone(base_live)
pinned_live_gc.pinned = true
assert(not policy.can_gc_idle(pinned_live_gc, base_meta, 9999, 0, 99, nil), "pinned pane never GC'd")
assert(not policy.can_gc_idle(working_live, base_meta, 9999, 0, 99, nil), "working pane never GC'd")
local waiting_live = table.clone(base_live)
waiting_live.state = "waiting_input"
assert(not policy.can_gc_idle(waiting_live, base_meta, 9999, 0, 99, nil), "waiting_input pane never GC'd")
local exited_live = table.clone(base_live)
exited_live.state = "exited"
assert(not policy.can_gc_idle(exited_live, base_meta, 9999, 0, 99, nil), "exited pane never GC'd")
local unowned_live = table.clone(base_live)
unowned_live.owned = false
assert(not policy.can_gc_idle(unowned_live, base_meta, 9999, 0, 99, nil), "unowned pane never GC'd")
local no_ts_live = table.clone(base_live)
no_ts_live.state_ts = nil
assert(not policy.can_gc_idle(no_ts_live, base_meta, 9999, policy.IDLE_GC_SEC, 99, nil), "missing state_ts skipped")

-- pane state_ts refresh on delivery and state transitions (prevents GC right after reuse/delivery)
do
	local cache: { [number]: { state: string, ts: number } } = {}
	local rec1 = policy.record_pane_state(cache, 42, "idle", 1000, false)
	assert(rec1.state == "idle" and rec1.ts == 1000, "initial idle recorded")
	-- Unchanged poll keeps original idle timestamp.
	local rec_same = policy.record_pane_state(cache, 42, "idle", 2000, false)
	assert(rec_same.ts == 1000, "poll with unchanged idle state keeps original ts")
	-- Forced refresh on reuse/delivery resets state_ts even before adapter flips to working.
	local rec_deliver = policy.record_pane_state(cache, 42, "idle", 2000, true)
	assert(rec_deliver.state == "idle" and rec_deliver.ts == 2000, "delivery force-refreshes state_ts")
	local delivered_live = table.clone(base_live)
	delivered_live.state_ts = rec_deliver.ts
	assert(
		not policy.can_gc_idle(delivered_live, base_meta, 2005, policy.IDLE_GC_SEC, 99, nil),
		"just-delivered pane is not GC-eligible"
	)
	assert(
		not policy.can_gc_idle(delivered_live, base_meta, 2899, policy.IDLE_GC_SEC, 99, nil),
		"delivered pane at 14m59s is not GC-eligible"
	)
	assert(
		policy.can_gc_idle(delivered_live, base_meta, 2900, policy.IDLE_GC_SEC, 99, nil),
		"delivered pane at 15m00s is GC-eligible"
	)
	-- Fast working -> idle transition also advances state_ts.
	local rec_work = policy.record_pane_state(cache, 42, "working", 2100, false)
	assert(rec_work.state == "working" and rec_work.ts == 2100, "working transition recorded")
	local rec_idle2 = policy.record_pane_state(cache, 42, "idle", 2101, false)
	assert(rec_idle2.state == "idle" and rec_idle2.ts == 2101, "idle transition refreshes ts")
	delivered_live.state_ts = rec_idle2.ts
	assert(
		not policy.can_gc_idle(delivered_live, base_meta, 2999, policy.IDLE_GC_SEC, 99, nil),
		"pane idle 898s after fast turn is not GC-eligible"
	)
	assert(
		policy.can_gc_idle(delivered_live, base_meta, 3001, policy.IDLE_GC_SEC, 99, nil),
		"pane idle 900s after fast turn is GC-eligible"
	)
end

-- explicit close validation
assert(policy.can_explicit_close(base_live, base_meta, 99, false), "idle dispatch pane can be explicitly closed")
assert(not policy.can_explicit_close(base_live, manual_meta, 99, true), "manual pane protected even with --force")
assert(not policy.can_explicit_close(base_live, base_meta, 42, true), "focused pane protected even with --force")
assert(not policy.can_explicit_close(working_live, base_meta, 99, false), "working pane blocked without --force")
assert(policy.can_explicit_close(working_live, base_meta, 99, true), "working dispatch pane allowed with --force")
local pinned_live = table.clone(base_live)
pinned_live.pinned = true
assert(not policy.can_explicit_close(pinned_live, base_meta, 99, true), "pinned pane protected even with --force")

-- P0-1: model identity & gateway relation
do
	local a = policy.model_identity("envision/gpt-6.2-sol")
	local b = policy.model_identity("envision_xbpm/gpt-6.2-sol")
	local c = policy.model_identity("aiclient2api-codex/gpt-6.2-sol")
	assert(a.known and b.known and c.known)
	assert(a.canonical == b.canonical and b.canonical == c.canonical)

	local u1 = policy.model_identity("default")
	local u2 = policy.model_identity(nil)
	local u3 = policy.model_identity("   ")
	assert(not u1.known and not u2.known and not u3.known)

	local aliased = policy.model_identity("vendor/my-sol-alias", { ["my-sol-alias"] = "gpt-6.2-sol" })
	assert(aliased.known and aliased.aliased and aliased.canonical == "gpt-6.2-sol")

	assert(policy.gateway_relation("envision/a", "envision/b") == "same_origin")
	assert(policy.gateway_relation("envision/a", "envision_xbpm/b") == "unknown")
	assert(policy.gateway_relation("envision/a", nil) == "missing")
	assert(policy.gateway_relation("envision/a", "envision_xbpm/b", {
		envision = "gw-main",
		envision_xbpm = "gw-main",
	}) == "same_origin")
	assert(policy.gateway_relation("envision/a", "other/b", {
		envision = "gw-main",
		other = "gw-second",
	}) == "distinct")
end

-- P0-1: read-only intent vs effective tools & MCP policy vs task requirement
do
	local hard = policy.readonly_status("omp", true, true, "read,grep,glob,web_search,todo,ask", "disabled")
	assert(hard.allowed and hard.read_only_enforcement == "tool_restricted" and hard.prompt_mode == "direct_reply")
	assert(string.find(hard.enforcement_note, "非系统沙箱", 1, true) ~= nil)

	-- lsp in tool list must degrade to soft_only even on omp!
	local lsp_deg = policy.readonly_status("omp", true, true, "read,grep,lsp", "disabled")
	assert(not lsp_deg.allowed and lsp_deg.read_only_enforcement == "soft_only")

	-- inherited or unverified allowlist MCP must degrade to soft_only even on omp/pi!
	local mcp_inh = policy.readonly_status("pi", true, true, "read,grep,find,ls", "inherit")
	assert(not mcp_inh.allowed and mcp_inh.read_only_enforcement == "soft_only")
	local mcp_allow = policy.readonly_status("omp", true, true, "read,grep,glob", "allowlist")
	assert(not mcp_allow.allowed and mcp_allow.read_only_enforcement == "soft_only")

	local soft_ok = policy.readonly_status("agy", true, false, nil, "inherit")
	assert(soft_ok.allowed and soft_ok.read_only_enforcement == "soft_only" and soft_ok.prompt_mode == "direct_reply")

	local soft_block = policy.readonly_status("agy", true, true, nil, "inherit")
	assert(not soft_block.allowed and soft_block.code == "READONLY_ENFORCEMENT_REQUIRED")
	assert(soft_block.prompt_mode == "direct_reply")

	-- Read-only prompt conflict rejected
	local bad_prompt = policy.check_dispatch_preflight({
		task_type = "chat",
		bot = "审查员",
		agent = "omp",
		read_only_intent = true,
		effective_tools = "read,grep,glob",
		effective_mcp_policy = "disabled",
		prompt = "请把完整交付写入 /tmp/out.md",
	})
	assert(not bad_prompt.allowed and bad_prompt.code == "READONLY_PROMPT_CONFLICT")
end

-- P0-1: unified dispatch preflight for independent review vs ordinary chat
do
	-- Ordinary chat unaffected by same model
	local chat = policy.check_dispatch_preflight({
		task_type = "chat",
		bot = "审查员",
		agent = "omp",
		model = "envision/gpt-6.2-sol",
		impl_model = "envision_xbpm/gpt-6.2-sol",
	})
	assert(chat.allowed and chat.status == "not_applicable")

	-- Same model different gateway rejected
	local same_gw = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v1" },
		impl_bot = "实现者",
		impl_model = "envision/gpt-6.2-sol",
		impl_model_source = "actual",
		bot = "审查者",
		agent = "omp",
		model = "envision_xbpm/gpt-6.2-sol",
		read_only_intent = true,
		require_hard_readonly = true,
		effective_tools = "read,grep,glob",
		effective_mcp_policy = "disabled",
	})
	assert(not same_gw.allowed and same_gw.code == "REVIEW_MODEL_CONFLICT")

	-- Different models pass preflight (with verified tools & disabled MCP)
	local diff = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v1" },
		impl_exists = true,
		impl_state = "succeeded",
		impl_done = true,
		impl_task_type = "implement",
		impl_cwd = "/repo",
		impl_version = "v1",
		cwd = "/repo",
		impl_bot = "实现者",
		impl_model = "envision/gpt-6.2-sol",
		impl_model_source = "actual",
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		fallback_model = "envision/deepseek-v4-pro",
		fallback_auto = true,
		read_only_intent = true,
		require_hard_readonly = true,
		effective_tools = "read,grep,glob,web_search,todo,ask",
		effective_mcp_policy = "disabled",
	})
	assert(diff.allowed and diff.status == "ok")

	-- Review targeting non-existent or unfinished or version-mismatched impl rejected
	local bad_ref = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "missing", index = 1, version = "v1" },
		impl_exists = false,
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		impl_model = "envision/gpt-6.2-sol",
	})
	assert(not bad_ref.allowed and bad_ref.code == "REVIEW_REF_INVALID")

	local ver_mismatch = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v2" },
		impl_exists = true,
		impl_state = "succeeded",
		impl_done = true,
		impl_task_type = "implement",
		impl_version = "v1",
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		impl_model = "envision/gpt-6.2-sol",
	})
	assert(not ver_mismatch.allowed and ver_mismatch.code == "REVIEW_VERSION_MISMATCH")

	-- Auto-fallback colliding with impl model rejected
	local fb_clash = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v1" },
		impl_bot = "实现者",
		impl_model = "envision/gpt-6.2-sol",
		impl_model_source = "actual",
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		fallback_model = "envision_xbpm/gpt-6.2-sol",
		fallback_auto = true,
		read_only_intent = true,
	})
	assert(not fb_clash.allowed and fb_clash.code == "REVIEW_FALLBACK_CONFLICT")

	-- Unknown model rejected as unverified
	local unk = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v1" },
		impl_bot = "实现者",
		impl_model = "default",
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
	})
	assert(not unk.allowed and unk.status == "unverified" and unk.code == "REVIEW_MODEL_UNKNOWN")

	-- Missing review_of or version rejected
	local no_ref = policy.check_dispatch_preflight({
		task_type = "review",
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		impl_model = "envision/gpt-6.2-sol",
	})
	assert(not no_ref.allowed and no_ref.code == "REVIEW_REF_MISSING")

	local no_ver = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1 },
		bot = "审查者",
		agent = "omp",
		model = "envision/glm-5.3",
		impl_model = "envision/gpt-6.2-sol",
	})
	assert(not no_ver.allowed and no_ver.code == "REVIEW_VERSION_MISSING")

	-- Self review rejected
	local self_rev = policy.check_dispatch_preflight({
		task_type = "review",
		review_of = { job_id = "impl-1", index = 1, version = "v1" },
		impl_bot = "X",
		bot = "X",
		agent = "omp",
		model = "envision/glm-5.3",
		impl_model = "envision/gpt-6.2-sol",
	})
	assert(not self_rev.allowed and self_rev.code == "REVIEW_SAME_BOT")
end

-- P0-1: post-run verification of actual models & fallback chain
do
	local ok_v = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		model_chain = { "envision/glm-5.3" },
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
	}, {
		actual_model = "envision/gpt-6.2-sol",
		model_chain = { "envision/gpt-6.2-sol" },
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
	})
	assert(ok_v.verified and ok_v.status == "ok")

	local clash_v = policy.verify_review_result({
		actual_model = "envision_xbpm/gpt-6.2-sol",
		model_chain = { "envision/glm-5.3", "envision_xbpm/gpt-6.2-sol" },
	}, { actual_model = "envision/gpt-6.2-sol" })
	assert(not clash_v.verified and clash_v.status == "blocked" and clash_v.code == "REVIEW_RUNTIME_MODEL_CONFLICT")

	local miss_v = policy.verify_review_result(
		{ actual_model = "envision/glm-5.3" },
		{ model = "envision/gpt-6.2-sol" }
	)
	assert(not miss_v.verified and miss_v.status == "unverified" and miss_v.code == "REVIEW_EVIDENCE_MISSING")

	local incomplete_chain = policy.verify_review_result(
		{ actual_model = "envision/glm-5.3", fallback_used = true, model_chain = { "envision/glm-5.3" } },
		{ actual_model = "envision/gpt-6.2-sol" }
	)
	assert(not incomplete_chain.verified and incomplete_chain.status == "unverified")

	-- Mid-run A -> B -> A collision caught even when ending model looks distinct!
	local aba = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		model_chain = { "envision/glm-5.3", "envision_xbpm/gpt-6.2-sol", "envision/glm-5.3" },
		fallback_used = true,
		model_evidence_complete = true,
	}, { actual_model = "envision/gpt-6.2-sol", model_evidence_complete = true })
	assert(not aba.verified and aba.status == "blocked" and aba.code == "REVIEW_RUNTIME_MODEL_CONFLICT")

	-- Auto-fallback enabled without complete chain must stay unverified!
	local unverified_auto = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		auto_fallback_enabled = true,
		model_evidence_complete = false,
	}, { actual_model = "envision/gpt-6.2-sol", model_evidence_complete = true })
	assert(not unverified_auto.verified and unverified_auto.status == "unverified")

	-- host_snapshot, runner_partial, pi_branch_observation, none, and missing source always stay unverified.
	for _, src in { "host_snapshot", "runner_partial", "pi_branch_observation", "none" } do
		local snap = policy.verify_review_result({
			actual_model = "envision/glm-5.3",
			model_chain = { "envision/glm-5.3" },
			model_evidence_source = src,
			model_evidence_complete = true,
		}, {
			actual_model = "envision/gpt-6.2-sol",
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
		})
		assert(not snap.verified and snap.status == "unverified", src)
	end
	local no_src = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		model_chain = { "envision/glm-5.3" },
		model_evidence_complete = true,
	}, {
		actual_model = "envision/gpt-6.2-sol",
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
	})
	assert(not no_src.verified and no_src.status == "unverified", "missing model_evidence_source")
	local with_gap = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		model_chain = { "envision/glm-5.3" },
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
		model_evidence_gap = "缺少 user 边界",
	}, {
		actual_model = "envision/gpt-6.2-sol",
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
	})
	assert(not with_gap.verified and with_gap.status == "unverified")

	-- Colliding non-init host_observed_models blocks even when runner_chain looks clean.
	local shadow = policy.verify_review_result({
		actual_model = "envision/glm-5.3",
		model_chain = { "envision/glm-5.3" },
		model_evidence_source = "runner_chain",
		model_evidence_complete = true,
		host_init_model = "Adapter Title",
		host_observed_models = { "Adapter Title", "envision_xbpm/gpt-6.2-sol", "envision/glm-5.3" },
	}, { actual_model = "envision/gpt-6.2-sol", model_evidence_complete = true })
	assert(not shadow.verified and shadow.status == "blocked" and shadow.code == "REVIEW_RUNTIME_MODEL_CONFLICT")
end

-- P0-1: profile switch blocks reusing stale pane
do
	local stale_meta: any = {
		bot = "铁柱",
		dispatch = true,
		profile_id = "old-prof",
		launched_model = "envision/gpt-6.2-sol",
		policy = { agent = "omp", readOnly = false, model = "envision/gpt-6.2-sol" },
	}
	local stale_live: any = {
		pane = 9,
		bot = "铁柱",
		cwd = "/repo",
		state = "idle",
		owned = true,
		parked = true,
		launched_model = "envision/gpt-6.2-sol",
	}
	local ok_p, err_p = policy.can_reuse_pane(stale_live, stale_meta, {
		bot = "铁柱",
		cwd = "/repo",
		agent = "omp",
		readOnly = false,
		profile_id = "new-prof",
		expected_model = "envision/gpt-6.3-astra",
	})
	assert(not ok_p and type(err_p) == "string")
end

-- ============================================================================
-- Closed-session reopen policy tests
-- ============================================================================
do
	-- sid validation
	assert(policy.is_valid_session_id("02825d8b-63a2-7fa2-9c94-24f18bab694e") == true, "valid uuid sid")
	assert(policy.is_valid_session_id("persisted-id") == true, "valid simple sid")
	for _, bad in
		{
			"",
			"   ",
			"sid with space",
			"sid\nline",
			"sid\0nul",
			"../escape",
			"a/b",
			"a\\b",
			".hidden",
			"a..b",
			123 :: any,
			nil :: any,
		}
	do
		assert(policy.is_valid_session_id(bad) == false, "invalid sid must be rejected: " .. tostring(bad))
	end

	-- task ref validation
	assert(policy.is_valid_task_ref({ job_id = "job-1", index = 1 }) == true)
	assert(policy.is_valid_task_ref({ job_id = "", index = 1 }) == false)
	assert(policy.is_valid_task_ref({ job_id = "bad/id", index = 1 }) == false)
	assert(policy.is_valid_task_ref({ job_id = "job-1", index = 0 }) == false)
	assert(policy.is_valid_task_ref({ job_id = "job-1", index = 1.5 }) == false)
	assert(policy.is_valid_task_ref("job-1#1") == false)

	-- cwd normalization
	assert(policy.normalize_cwd("/repo/") == "/repo")
	assert(policy.normalize_cwd("/repo//sub/./x/../") == "/repo/sub")
	assert(policy.normalize_cwd("/") == "/")
	assert(policy.normalize_cwd("/repo\n") == nil)

	-- agent recoverability
	assert(policy.is_reopenable_agent("omp") == true)
	assert(policy.is_reopenable_agent("pi") == true)
	assert(policy.is_reopenable_agent("claude") == true)
	assert(policy.is_reopenable_agent("codex") == true)
	local agy_ok, agy_why = policy.is_reopenable_agent("agy")
	assert(not agy_ok and string.find(agy_why or "", "agy", 1, true) ~= nil, "agy must be rejected")

	local function make_hist(overrides: any?): policy.ReopenCandidate
		local task_rec: any = {
			bot = "铁柱",
			cwd = "/repo/",
			agent = "omp",
			sid = "02825d8b-63a2-7fa2-9c94-24f18bab694e",
			task_type = "implement",
			done = true,
			state = "succeeded",
			model = "gw/impl-model",
			actual_model = "gw/impl-model",
			thinking = "medium",
			read_only_intent = false,
			read_only = false,
			read_only_enforcement = "none",
			effective_mcp_policy = "inherit",
			auto_fallback_enabled = false,
			auto_chain = {},
			profile_id = "prof-1",
		}
		local cand: policy.ReopenCandidate = {
			job_id = "impl-v1",
			index = 1,
			task = task_rec,
			source = "linked_task",
			done = task_rec.done,
			state = task_rec.state,
			session_exists = true,
		}
		if overrides then
			if overrides.job_id then cand.job_id = overrides.job_id end
			if overrides.index then cand.index = overrides.index end
			if overrides.done ~= nil then cand.done = overrides.done end
			if overrides.state ~= nil then cand.state = overrides.state end
			if overrides.sid_in_use ~= nil then cand.sid_in_use = overrides.sid_in_use end
			if overrides.sid_in_use_reason ~= nil then cand.sid_in_use_reason = overrides.sid_in_use_reason end
			if overrides.session_exists ~= nil then cand.session_exists = overrides.session_exists end
			if overrides.session_check_reason ~= nil then cand.session_check_reason = overrides.session_check_reason end
			if overrides.task then
				for k, v in overrides.task do
					if v == "__NIL__" then
						task_rec[k] = nil
					else
						task_rec[k] = v
					end
				end
			end
		end
		return cand
	end

	local base_ro_req: any = {
		bot = "铁柱",
		cwd = "/repo",
		agent = "omp",
		task_type = "implement",
		expected_model = "gw/impl-model",
		expected_thinking = "medium",
		readOnly = false,
		read_only_intent = false,
		read_only_enforcement = "none",
		effective_mcp_policy = "inherit",
		auto_fallback_enabled = false,
		auto_chain = {},
		profile_id = "prof-1",
	}

	-- Happy path (with normalized cwd /repo/ == /repo)
	local ok_h, why_h = policy.can_reopen_session(make_hist(), base_ro_req)
	assert(ok_h == true and why_h == nil, "matching omp task must reopen: " .. tostring(why_h))

	-- b1: Terminal state & active/live sid concurrency guards (both explicit and auto).
	for _, non_term in
		{
			{ done = false, state = "working" },
			{ done = true, state = "working" },
			{ done = false, state = "succeeded" },
			{ done = false, state = "queued" },
			{ done = false, state = "pending" },
		}
	do
		local ok_nt, why_nt =
			policy.can_reopen_session(make_hist({ done = non_term.done, state = non_term.state }), base_ro_req)
		assert(not ok_nt and string.find(why_nt or "", "未到终态", 1, true) ~= nil, "non-terminal must reject")
		local exp_nt = policy.select_reopen_candidate(
			{ bot = "铁柱", task_type = "implement", resume_of = { job_id = "impl-v1", index = 1 } },
			base_ro_req,
			{ make_hist({ done = non_term.done, state = non_term.state }) }
		)
		assert(not exp_nt.reopen and string.find(exp_nt.reason or "", "未到终态", 1, true) ~= nil)
	end

	local ok_in_use, why_in_use = policy.can_reopen_session(
		make_hist({ sid_in_use = true, sid_in_use_reason = "活跃分块 #201 占用" }),
		base_ro_req
	)
	assert(not ok_in_use and string.find(why_in_use or "", "201", 1, true) ~= nil, "sid_in_use must reject")

	local live_sid_req = table.clone(base_ro_req)
	live_sid_req.active_sids = { ["02825d8b-63a2-7fa2-9c94-24f18bab694e"] = true }
	local ok_live_sid, why_live_sid = policy.can_reopen_session(make_hist(), live_sid_req)
	assert(not ok_live_sid and string.find(why_live_sid or "", "占用", 1, true) ~= nil, "active_sids must reject")
	local exp_live_sid = policy.select_reopen_candidate(
		{ bot = "铁柱", task_type = "implement", resume_of = { job_id = "impl-v1", index = 1 } },
		live_sid_req,
		{ make_hist() }
	)
	assert(not exp_live_sid.reopen and string.find(exp_live_sid.reason or "", "占用", 1, true) ~= nil)

	-- Missing / invalid sid
	local ok_nosid = policy.can_reopen_session(make_hist({ task = { sid = "__NIL__" } }), base_ro_req)
	assert(not ok_nosid)
	local ok_badsid = policy.can_reopen_session(make_hist({ task = { sid = "../bad" } }), base_ro_req)
	assert(not ok_badsid)

	-- bot / cwd / agent / agy mismatch
	assert(not policy.can_reopen_session(make_hist({ task = { bot = "翠花" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { cwd = "/other" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { agent = "claude" } }), base_ro_req))
	local agy_req = table.clone(base_ro_req)
	agy_req.agent = "agy"
	local ok_agy_reopen, why_agy = policy.can_reopen_session(make_hist({ task = { agent = "agy" } }), agy_req)
	assert(not ok_agy_reopen and string.find(why_agy or "", "agy", 1, true) ~= nil)

	-- Security & routing parity
	assert(
		not policy.can_reopen_session(make_hist({ task = { read_only_intent = true, read_only = true } }), base_ro_req)
	)
	assert(not policy.can_reopen_session(make_hist({ task = { read_only_enforcement = "soft_only" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { thinking = "low" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { thinking = "__NIL__" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { actual_model = "gw/other-model" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { profile_id = "prof-2" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { profile_id = "__NIL__" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { effective_mcp_policy = "disabled" } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { auto_fallback_enabled = true } }), base_ro_req))
	assert(not policy.can_reopen_session(make_hist({ task = { auto_chain = { "gw/fb" } } }), base_ro_req))

	local explicit_model_req = table.clone(base_ro_req)
	explicit_model_req.model = "gw/override-model"
	assert(not policy.can_reopen_session(make_hist(), explicit_model_req))

	-- Missing OMP/Pi session file MUST reject; claude/codex nil is allowed, false rejects.
	assert(not policy.can_reopen_session(make_hist({ session_exists = false }), base_ro_req))
	local omp_unknown_sess = make_hist()
	omp_unknown_sess.session_exists = nil
	assert(not policy.can_reopen_session(omp_unknown_sess, base_ro_req))
	local claude_req = table.clone(base_ro_req)
	claude_req.agent = "claude"
	claude_req.expected_thinking = nil
	local claude_cand = make_hist({ task = { agent = "claude", thinking = "__NIL__" } })
	claude_cand.session_exists = nil
	assert(policy.can_reopen_session(claude_cand, claude_req) == true)
	assert(
		not policy.can_reopen_session(
			make_hist({ task = { agent = "claude", thinking = "__NIL__" }, session_exists = false }),
			claude_req
		)
	)

	-- Lineage anti-privilege-escalation
	local rev_req = table.clone(base_ro_req)
	rev_req.task_type = "review"
	rev_req.review_of = { job_id = "impl-v1", index = 1 }
	assert(not policy.can_reopen_session(make_hist(), rev_req), "review must never reopen implementer")
	local ver_req = table.clone(base_ro_req)
	ver_req.task_type = "verify"
	ver_req.verify_of = { job_id = "rev-v1", index = 1, attempt = 1 }
	assert(not policy.can_reopen_session(make_hist(), ver_req), "verify must never reopen implementer")
	assert(
		not policy.can_reopen_session(make_hist({ task = { task_type = "review" } }), ver_req),
		"verify must never reopen review"
	)

	-- select_reopen_candidate: mutual exclusion, review isolation, explicit resume_of on 2nd-round review
	local both_sel = policy.select_reopen_candidate(
		{ pane = 10, resume_of = { job_id = "impl-v1", index = 1 } },
		base_ro_req,
		{ make_hist() }
	)
	assert(not both_sel.reopen and string.find(both_sel.reason or "", "不能同时指定", 1, true) ~= nil)

	local iso_sel = policy.select_reopen_candidate(
		{ bot = "铁柱", task_type = "review", review_of = { job_id = "impl-v1", index = 1 } },
		rev_req,
		{ make_hist({ job_id = "rev-v0", task = { task_type = "review" } }) }
	)
	assert(not iso_sel.reopen and iso_sel.source == "review_isolated")

	local exp_rev_sel = policy.select_reopen_candidate({
		bot = "铁柱",
		task_type = "review",
		review_of = { job_id = "impl-v2", index = 1 },
		resume_of = { job_id = "rev-v1", index = 1 },
	}, rev_req, { make_hist({ job_id = "rev-v1", task = { task_type = "review" } }) })
	assert(exp_rev_sel.reopen == true and exp_rev_sel.source == "explicit_resume" and exp_rev_sel.reopened_from ~= nil)
	assert(exp_rev_sel.reopened_from.job_id == "rev-v1" and exp_rev_sel.reopened_from.index == 1)

	-- Prompt byte-for-byte parity between cold start and reopened=true
	local ro_cold = policy.format_dispatch_prompt("审查本次变更", {
		reused = false,
		reopened = false,
		read_only_intent = true,
		job_id = "rev-2",
		index = 1,
		task_type = "review",
		version = "v2",
		review_of = { job_id = "impl-v2", index = 1, version = "v2" },
	})
	local ro_reopen = policy.format_dispatch_prompt("审查本次变更", {
		reused = false,
		reopened = true,
		read_only_intent = true,
		job_id = "rev-2",
		index = 1,
		task_type = "review",
		version = "v2",
		review_of = { job_id = "impl-v2", index = 1, version = "v2" },
	})
	assert(ro_reopen == ro_cold, "reopened read-only review prompt must match cold start byte-for-byte")

	local rw_cold = policy.format_dispatch_prompt("返修 b1", {
		reused = false,
		reopened = false,
		read_only_intent = false,
		output_file = "/tmp/out.md",
	})
	local rw_reopen = policy.format_dispatch_prompt("返修 b1", {
		reused = false,
		reopened = true,
		read_only_intent = false,
		output_file = "/tmp/out.md",
	})
	assert(rw_reopen == rw_cold, "reopened writable prompt must match cold start byte-for-byte")
end

print("PASS team session selection, ownership, wait, expiry, manual restore, pinning, batch isolation, P0-1 policy")
