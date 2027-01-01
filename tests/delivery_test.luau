--!strict
local delivery = require("../lib/delivery")
local profiles = require("../lib/profiles")

local passed = 0
local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

test("parse_receipt never guesses from prose and handles corrupt receipts", function()
	local old_task = { reply = "审查通过，LGTM，完全没问题！" }
	local r1 = delivery.parse_receipt(old_task)
	assert(r1.status == "undetermined" and r1.label == "未判定")

	local chat_task = { task_type = "chat", reply = "好的" }
	local r2 = delivery.parse_receipt(chat_task)
	assert(r2.status == "not_required" and r2.label == "无需验收")

	local corrupt1 = { delivery = "passed", reply = "原文保留" }
	assert(delivery.parse_receipt(corrupt1).status == "undetermined")
	assert(delivery.parse_receipt(corrupt1).error ~= nil)

	local corrupt2 = { delivery = { status = "bogus" } }
	assert(delivery.parse_receipt(corrupt2).status == "undetermined")

	local corrupt3 = { delivery = { status = "passed", blockers = { { severity = "high" } } } }
	assert(delivery.parse_receipt(corrupt3).status == "undetermined")
end)

test("parse_receipt handles blockers, static review runtime gate, and version mismatch", function()
	local blocked = delivery.parse_receipt({
		version = "v1",
		delivery = {
			status = "review_blocked",
			check_type = "static_review",
			version = "v1",
			source = { kind = "bot", name = "B", role = "review" },
			blockers = {
				{ id = "b1", severity = "medium", summary = "边界空值未判", status = "open" },
				{ id = "b2", severity = "medium", summary = "错误未回传", status = "open" },
			},
			next_owner = "A",
		},
	})
	assert(blocked.status == "review_blocked")
	assert(blocked.open_blocking_count == 2)
	assert(blocked.label == "审查阻塞 2 项")
	assert(blocked.next_owner == "A")

	local pending_rt = delivery.parse_receipt({
		version = "v2",
		delivery = {
			status = "passed",
			check_type = "static_review",
			version = "v2",
			requires_runtime_test = true,
			runtime_test_done = false,
			model_check = { status = "ok" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(pending_rt.status == "pending_verification" and pending_rt.label == "待实测")

	local stale_ver = delivery.parse_receipt({
		version = "v2",
		delivery = {
			status = "passed",
			check_type = "static_review",
			version = "v1",
			model_check = { status = "ok" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(stale_ver.status == "pending_review" and stale_ver.label == "待复核")

	local unverified = delivery.parse_receipt({
		version = "v2",
		review_of = { job_id = "impl", index = 1, version = "v2" },
		delivery = {
			status = "passed",
			check_type = "static_review",
			version = "v2",
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(unverified.status == "unverified" and unverified.label == "待核实")

	-- Spoofed runtime_test check_type / runtime_test_done on a review task stays pending_verification.
	local spoof_review = delivery.parse_receipt({
		task_type = "review",
		version = "v2",
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			version = "v2",
			model_check = { status = "ok" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(spoof_review.check_type == "static_review")
	assert(spoof_review.runtime_test_done == false)
	assert(spoof_review.status == "pending_verification" and spoof_review.label == "待实测")

	-- Verify task requires verify_of/review_of + attempt + runtime_test_done=true + runtime_test_result=passed + verifiable evidence.
	local verify_no_rt = delivery.parse_receipt({
		task_type = "verify",
		version = "v2",
		review_of = { job_id = "impl", index = 1, version = "v2" },
		verify_of = { job_id = "rev", index = 1, version = "v2", attempt = 1 },
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = false,
			version = "v2",
			model_check = { status = "ok" },
			verify_check = { status = "ok" },
			evidence = { { label = "实测报告", ref = "verify-1#1" } },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(verify_no_rt.status == "unverified")
	local verify_no_bind = delivery.parse_receipt({
		task_type = "verify",
		version = "v2",
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			runtime_test_result = "passed",
			version = "v2",
			model_check = { status = "ok" },
			verify_check = { status = "ok" },
			evidence = { { label = "实测报告", ref = "verify-1#1" } },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(verify_no_bind.status == "unverified")
	local verify_ok = delivery.parse_receipt({
		task_type = "verify",
		version = "v2",
		review_of = { job_id = "impl", index = 1, version = "v2" },
		verify_of = { job_id = "rev", index = 1, version = "v2", attempt = 1 },
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			runtime_test_result = "passed",
			version = "v2",
			model_check = { status = "ok" },
			verify_check = { status = "ok" },
			evidence = { { label = "实测报告", ref = "verify-1#1" } },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(verify_ok.status == "passed" and verify_ok.label == "通过")

	-- Precedence: observed collision / open blocker > unverified > pending_verification!
	local col_over_pending = delivery.parse_receipt({
		task_type = "review",
		version = "v2",
		delivery = {
			status = "pending_verification",
			check_type = "static_review",
			version = "v2",
			model_check = { status = "blocked" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(col_over_pending.status == "review_blocked")
	local unv_over_pending = delivery.parse_receipt({
		task_type = "review",
		version = "v2",
		delivery = {
			status = "pending_verification",
			check_type = "static_review",
			version = "v2",
			model_check = { status = "unverified" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(unv_over_pending.status == "unverified")
	local blk_over_unv = delivery.parse_receipt({
		task_type = "review",
		version = "v2",
		delivery = {
			status = "unverified",
			check_type = "static_review",
			version = "v2",
			blockers = { { id = "b1", severity = "medium", summary = "开放阻塞", status = "open" } },
			model_check = { status = "unverified" },
			source = { kind = "bot", name = "B", role = "review" },
		},
	})
	assert(blk_over_unv.status == "review_blocked")

	-- Superseded verify check stays unverified (not active red review_blocked and not passed);
	-- normal blocked verify_check or failed runtime_test_result still yields review_blocked.
	local sup_ver = delivery.parse_receipt({
		task_type = "verify",
		version = "v1",
		review_of = { job_id = "impl", index = 1, version = "v1" },
		verify_of = { job_id = "rev1", index = 1, version = "v1", attempt = 1 },
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			runtime_test_result = "passed",
			version = "v1",
			model_check = { status = "ok" },
			verify_check = { status = "blocked", code = "VERIFY_REVIEW_SUPERSEDED" },
			evidence = { { label = "旧轮次实测", ref = "verify-1#1" } },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(sup_ver.status == "unverified")
	local sup_ver_failed = delivery.parse_receipt({
		task_type = "verify",
		version = "v1",
		review_of = { job_id = "impl", index = 1, version = "v1" },
		verify_of = { job_id = "rev1", index = 1, version = "v1", attempt = 1 },
		delivery = {
			status = "review_blocked",
			check_type = "runtime_test",
			runtime_test_done = true,
			runtime_test_result = "failed",
			version = "v1",
			model_check = { status = "ok" },
			verify_check = { status = "blocked", code = "VERIFY_REVIEW_SUPERSEDED" },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(sup_ver_failed.status == "review_blocked")
	local attempt_mismatch = delivery.parse_receipt({
		task_type = "verify",
		version = "v1",
		review_of = { job_id = "impl", index = 1, version = "v1" },
		verify_of = { job_id = "rev1", index = 1, version = "v1", attempt = 1 },
		delivery = {
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			runtime_test_result = "passed",
			version = "v1",
			model_check = { status = "ok" },
			verify_check = { status = "blocked", code = "VERIFY_ATTEMPT_MISMATCH" },
			evidence = { { label = "旧轮次实测", ref = "verify-1#1" } },
			source = { kind = "bot", name = "QA", role = "verify" },
		},
	})
	assert(attempt_mismatch.status == "review_blocked")
end)

test(
	"diagnose_profiles detects conflict, soft readonly, gateways, missing fallback, stale sessions without guessing roles",
	function()
		local store: profiles.Store = {
			version = 1,
			active = "bad-mix",
			order = { "bad-mix", "good-mix" },
			profiles = {
				["bad-mix"] = {
					name = "撞模方案",
					overrides = {
						["BotA"] = { agent = "omp", model = "envision/gpt-6.2-sol", fallbackModel = "envision/other" },
						["BotB"] = { agent = "agy", model = "envision_xbpm/gpt-6.2-sol" },
					},
				},
				["good-mix"] = {
					name = "合格路线",
					overrides = {
						["BotA"] = {
							agent = "omp",
							model = "envision/gpt-6.2-sol",
							fallbackModel = "alt/gpt-6.3-astra",
						},
						["BotB"] = { agent = "omp", model = "envision/glm-5.3", fallbackModel = "alt/deepseek-v4" },
					},
				},
			},
		}
		local raw_bots: { [string]: { [string]: any } } = {
			["BotA"] = { role = "实现", agent = "omp", model = "envision/gpt-6.2-sol" },
			["BotB"] = { role = "代码审查", agent = "omp", model = "envision/glm-5.3", readOnly = true, mcps = {} },
			["BotQA"] = { role = "QA 验收", agent = "omp", model = "envision/deepseek-v4" },
			["BotLead"] = { role = "统筹", agent = "omp", model = "envision/gpt-6.2-sol" },
			["BotNoRole"] = { agent = "omp", model = "envision/glm-5.3" },
		}
		local live_entries = {
			{ pane = 11, bot = "BotB", launched_model = "envision/glm-5.3", agent = "omp", profile_id = "good-mix" },
		}
		local diag = delivery.diagnose_profiles(store, raw_bots, live_entries)
		assert(not diag.active_review_available)
		assert(diag.active_status_label == "审查受限")
		assert(diag.recommended_profile_id == "good-mix")
		assert(#diag.stale_sessions == 1)
		assert(diag.stale_sessions[1].pane == 11)

		local bad_prof: any = nil
		local good_prof: any = nil
		for _, p in diag.profiles do
			if p.id == "bad-mix" then bad_prof = p end
			if p.id == "good-mix" then good_prof = p end
		end
		assert(bad_prof.conflict_count == 1)
		assert(bad_prof.stale_session_count == #diag.stale_sessions)
		assert(#bad_prof.soft_readonly_bots == 1 and bad_prof.soft_readonly_bots[1] == "BotB")
		assert(#bad_prof.no_fallback_bots >= 1)
		assert(#bad_prof.same_gateway_bots == 1 and bad_prof.same_gateway_bots[1] == "BotA")
		assert(good_prof.review_available)
		for _, r in good_prof.rows do
			if r.bot == "BotNoRole" then assert(r.role_key == "unspecified") end
			if r.bot == "BotB" then assert(r.role_key == "review" and r.role_label == "代码审查") end
			if r.bot == "BotQA" then assert(r.role_key == "verify" and r.role_label == "QA 验收") end
			if r.bot == "BotLead" then assert(r.role_key == "coordinate" and r.role_label == "统筹") end
		end
		assert(#good_prof.unknown_gateway_bots >= 1)

		-- BotNoRole must stay unspecified (never guessed from name).
		for _, r in good_prof.rows do
			if r.bot == "BotNoRole" then assert(r.role_key == "unspecified") end
		end

		-- Candidate routes never mutate store.active.
		local cands = delivery.candidate_routes(store, raw_bots, "BotA", "BotB", { skip_ref_check = true })
		assert(#cands >= 1)
		assert(store.active == "bad-mix")

		-- Board summary aggregates unfiltered rows accurately.
		local sum = delivery.summarize_board(diag, {
			{
				key = "j1:1",
				job_id = "j1",
				index = 1,
				bot = "BotB",
				delivery_status = "review_blocked",
				delivery_receipt = { open_blocking_count = 2, next_owner = "BotA" },
			},
			{
				key = "j2:1",
				job_id = "j2",
				index = 1,
				bot = "BotB",
				delivery_status = "pending_verification",
				delivery_receipt = { open_blocking_count = 0, next_owner = "用户" },
			},
			{
				key = "j3:1",
				job_id = "j3",
				index = 1,
				bot = "BotA",
				delivery_status = "not_required",
			},
		})
		assert(sum.shield_tone == "err")
		assert(sum.review_label == "审查受限")
		assert(sum.blocker_count == 1)
		assert(sum.open_blocker_items == 2)
		assert(sum.pending_accept == 1)
		assert(sum.stale_session_count == 1)
	end
)

test("parse_receipt sanitizes sensitive evidence refs, paths, and labels", function()
	local r = delivery.parse_receipt({
		version = "v1",
		delivery = {
			status = "review_blocked",
			check_type = "static_review",
			version = "v1",
			source = { kind = "bot", name = "B", role = "review" },
			evidence = {
				{ label = "正常引用", ref = "job-abc123#1", path = "src/a.luau" },
				{ label = "token=supersecret", ref = "https://example.com/r?token=xyz", path = "../.env" },
				{ label = "私钥", ref = "https://user:pass@example.com/x", path = "/home/u/.ssh/id_rsa" },
				{ label = "sk-abcdefghijklmnop1234", ref = "job-[已脱敏]#1", path = "[已拦截敏感路径]" },
			},
		},
	})
	assert(#r.evidence == 4)
	assert(r.evidence[1].label == "正常引用")
	assert(r.evidence[1].ref == "job-abc123#1")
	assert(r.evidence[1].path == "src/a.luau" and r.evidence[1].path_safe == true)
	assert(r.evidence[2].label == "[已脱敏标签]")
	assert(r.evidence[2].ref == "[已拦截敏感引用]")
	assert(r.evidence[2].path == "[已拦截敏感路径]" and r.evidence[2].path_safe == false)
	assert(r.evidence[3].ref == "[已拦截敏感引用]")
	assert(r.evidence[3].path == "[已拦截敏感路径]" and r.evidence[3].path_safe == false)
	assert(r.evidence[4].label == "[已脱敏标签]")
	assert(r.evidence[4].ref == "job-[已脱敏]#1")
	assert(r.evidence[4].path == "[已拦截敏感路径]" and r.evidence[4].path_safe == false)
end)

test("parse_receipt enforces blocker id format ^[A-Za-z0-9_.-]{1,64}$", function()
	local max64 = string.rep("a", 64)
	local over65 = string.rep("a", 65)
	local ok_rcpt = delivery.parse_receipt({
		version = "v1",
		delivery = {
			status = "review_blocked",
			check_type = "static_review",
			version = "v1",
			source = { kind = "bot", name = "B", role = "review" },
			blockers = {
				{ id = "b1", severity = "medium", summary = "ok1", status = "open" },
				{ id = "BLK_2027-01.a", severity = "medium", summary = "ok2", status = "open" },
				{ id = max64, severity = "low", summary = "ok64", status = "open" },
				{ severity = "low", summary = "omitted id defaults to b4", status = "open" },
			},
		},
	})
	assert(ok_rcpt.error == nil, "valid blocker IDs should pass: " .. tostring(ok_rcpt.error))
	assert(ok_rcpt.status == "review_blocked")
	assert(ok_rcpt.blockers[1].id == "b1")
	assert(ok_rcpt.blockers[2].id == "BLK_2027-01.a")
	assert(ok_rcpt.blockers[3].id == max64)
	assert(ok_rcpt.blockers[4].id == "b4")

	local bad_ids: { any } = {
		"b1\ninjected",
		"b1\n",
		"b1\r\nx",
		"b1 2",
		"阻塞1",
		"",
		"   ",
		over65,
		"b1/slash",
		123,
	}
	for _, bad in bad_ids do
		local r = delivery.parse_receipt({
			version = "v1",
			delivery = {
				status = "review_blocked",
				check_type = "static_review",
				version = "v1",
				source = { kind = "bot", name = "B", role = "review" },
				blockers = {
					{ id = bad, severity = "medium", summary = "bad id test", status = "open" },
				},
			},
		})
		assert(r.status == "undetermined", "expected undetermined for bad blocker id: " .. tostring(bad))
		assert(r.error ~= nil, "expected error for bad blocker id: " .. tostring(bad))
	end
end)

print("delivery tests passed: " .. tostring(passed))
