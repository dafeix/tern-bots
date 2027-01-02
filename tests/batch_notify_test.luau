--!strict
-- Tests for batch job terminal notification gating, parent target verification,
-- retry/defer/abandon bounds, and receipt_pending deferral in blocks/team-jobs.luau.
-- selene: allow(global_usage)
local serde = require("@lune/serde")
local mock = require("./mock_tern")

type ProcessCall = { cmd: { string }, stdin: string, op: string, payload: any }
type TimerCall = { delay: number, fn: (any) -> () }

local process_calls: { ProcessCall } = {}
local pending_timers: { TimerCall } = {}
local next_process_handler: ((string, any) -> (number, string))? = nil

local outer_cx = { id = "outer-stale" }
local fresh_cx = { id = "fresh-callback" }

mock.api.process = {
	run = function(cmd: { string }, opts: any)
		local op = cmd[4] or ""
		local stdin = if opts and type(opts.stdin) == "string" then opts.stdin else "{}"
		local ok_d, payload = pcall(serde.decode, "json", stdin)
		table.insert(process_calls, {
			cmd = cmd,
			stdin = stdin,
			op = op,
			payload = if ok_d then payload else nil,
		})
		return {
			next = function(_, cb)
				local status, stdout = 0, "{}"
				if next_process_handler then
					status, stdout = next_process_handler(op, payload)
				end
				cb({ status = status, stdout = stdout }, nil, fresh_cx)
			end,
		}
	end,
}

mock.api.timer = function(delay: number, fn: (any) -> ()) table.insert(pending_timers, { delay = delay, fn = fn }) end

-- selene: allow(incorrect_standard_library_use)
tern = mock.api

local jobs = require("../blocks/team-jobs")

-- ============================================================================
-- 1. Pure parent target classification tests
-- ============================================================================

local classify = jobs._classify_parent_target

assert(classify(nil, "嘎子", "sid-1").status == "gone", "nil snapshot is gone")
assert(classify({ alive = false }, "嘎子", "sid-1").status == "gone", "dead pane is gone")
assert(classify({ alive = true, state = "exited", owned = true }, "嘎子", "sid-1").status == "gone", "exited is gone")
assert(classify({ alive = true, state = "closed", owned = true }, "嘎子", "sid-1").status == "gone", "closed is gone")
assert(
	classify({ alive = true, owned = false, bot = "嘎子", sid = "sid-1", state = "idle" }, "嘎子", "sid-1").status
		== "mismatch",
	"non-owned manual terminal must not receive notify"
)
assert(
	classify({ alive = true, owned = true, bot = "铁柱", sid = "sid-1", state = "idle" }, "嘎子", "sid-1").status
		== "mismatch",
	"reused pane with different bot must mismatch"
)
assert(
	classify({ alive = true, owned = true, bot = "嘎子", sid = "sid-other", state = "idle" }, "嘎子", "sid-1").status
		== "mismatch",
	"reused pane with different sid must mismatch"
)
assert(
	classify({ alive = true, owned = true, bot = "嘎子", sid = "sid-1", state = "waiting_input" }, "嘎子", "sid-1").status
		== "busy",
	"waiting_input must defer without interrupting"
)
assert(
	classify({ alive = true, owned = true, bot = "嘎子", sid = "sid-1", state = "working" }, "嘎子", "sid-1").status
		== "busy",
	"working must defer without interrupting"
)
assert(
	classify(
		{ alive = true, owned = true, bot = "嘎子", sid = "sid-1", state = "idle", busy = true },
		"嘎子",
		"sid-1"
	).status == "busy",
	"reserved busy pane must defer"
)
local ready_parked = classify(
	{ alive = true, owned = true, bot = "嘎子", sid = "sid-1", state = "idle", busy = false, parked = true },
	"嘎子",
	"sid-1"
)
assert(ready_parked.status == "ready" and ready_parked.parked == true, "idle owned matching pane is ready")

-- When expected_sid is absent (legacy/custom), owned + bot still suffices.
assert(
	classify({ alive = true, owned = true, bot = "嘎子", state = "idle" }, "嘎子", nil).status == "ready",
	"nil expected_sid allowed when owned and bot matches"
)

-- ============================================================================
-- 2. Orchestration tests: gating, receipt_pending, fresh cx, retry/abandon
-- ============================================================================

local current_snap: any = nil
local sent_messages: { { cx: any, pane: number, text: string } } = {}
local log_entries: { any } = {}
local send_result_ok = true
local send_result_err: string? = nil

jobs.init({
	parent_snapshot = function(_cx, _pane) return current_snap end,
	send_parent_notify = function(cx, pane, text)
		table.insert(sent_messages, { cx = cx, pane = pane, text = text })
		return send_result_ok, send_result_err
	end,
	log_notify = function(entry) table.insert(log_entries, entry) end,
})

local function reset()
	jobs._reset_notify_states()
	jobs._clear_tracks_for_test()
	table.clear(process_calls)
	table.clear(pending_timers)
	table.clear(sent_messages)
	table.clear(log_entries)
	send_result_ok = true
	send_result_err = nil
	next_process_handler = nil
	current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "idle", busy = false }
end

local function make_job(overrides: any?): any
	local j: any = {
		job_id = "job-test-1",
		token = "tok-1",
		done = true,
		notify_parent = true,
		parent_notified = false,
		parent_pane = 42,
		parent_bot = "嘎子",
		parent_sid = "sid-parent",
		tasks = { { bot = "铁柱", state = "succeeded" } },
	}
	if overrides then
		for k, v in overrides do
			j[k] = v
		end
	end
	return j
end

local function ops_of(): { string }
	local out = {}
	for _, c in process_calls do
		table.insert(out, c.op)
	end
	return out
end

-- 2a. Gating: incomplete / disabled / legacy / already notified / receipt_pending do nothing.
reset()
jobs._maybe_notify_parent(outer_cx, make_job({ done = false }), "tok-1")
jobs._maybe_notify_parent(outer_cx, make_job({ notify_parent = false }), "tok-1")
local legacy_job = make_job()
legacy_job.notify_parent = nil
jobs._maybe_notify_parent(outer_cx, legacy_job, "tok-1")
jobs._maybe_notify_parent(outer_cx, make_job({ parent_notified = true }), "tok-1")
jobs._set_track_for_test(99, { id = "job-test-1", awaiting_receipt = true, receipt_saved = false })
assert(jobs._has_pending_receipt("job-test-1") == true, "pending receipt detected")
jobs._maybe_notify_parent(outer_cx, make_job(), "tok-1")
assert(#process_calls == 0 and #sent_messages == 0, "gated jobs must not claim or send")

-- 2b. Happy path: claims once, delivers using FRESH callback cx, marks delivered.
reset()
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-1",
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "[派单终态汇总 · 系统自动通知] job=job-test-1",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job(), "tok-1")
assert(#sent_messages == 1, "exactly one message delivered")
assert(sent_messages[1].cx == fresh_cx, "must deliver using fresh callback cx, never outer cx")
assert(sent_messages[1].pane == 42, "delivered to parent pane")
local ops = ops_of()
assert(ops[1] == "claim_notify" and ops[2] == "release_notify", "claim then delivered ack")
assert(process_calls[2].payload.action == "delivered", "marks delivered after send succeeds")

-- Calling again does not duplicate.
jobs._maybe_notify_parent(outer_cx, make_job(), "tok-1")
assert(#sent_messages == 1, "must not send twice")

-- 2c. Parent waiting_input -> defers without calling claim_notify; sends once idle on retry.
reset()
current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "waiting_input" }
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-retry",
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "summary after idle",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-busy" }), "tok-1")
assert(#process_calls == 0 and #sent_messages == 0, "waiting_input must not claim or send")
assert(#pending_timers == 1, "schedules retry timer")
current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "idle" }
pending_timers[1].fn(fresh_cx)
assert(#sent_messages == 1 and sent_messages[1].text == "summary after idle", "delivers once parent turns idle")

-- 2d. Permanently busy parent stops after bounded retries (10 retries, ~3-5 min window) and abandons cleanly.
reset()
current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "working" }
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-stuck" }), "tok-1")
local fires = 0
local total_delay_ms = 0
while #pending_timers > 0 and fires < 20 do
	local t = table.remove(pending_timers, 1)
	fires += 1
	if t then
		total_delay_ms += t.delay
		t.fn(fresh_cx)
	end
end
assert(fires == 10, "bounded retry count must be exact (10)")
assert(total_delay_ms >= 180000 and total_delay_ms <= 300000, "retry window must span ~3-5 minutes")
assert(#sent_messages == 0, "never interrupts busy parent")
assert(#process_calls == 1 and process_calls[1].op == "release_notify", "abandons once retries exhausted")
assert(process_calls[1].payload.action == "abandoned", "marks abandoned")

-- 2e. Parent pane ID reused (sid mismatch) discovered post-claim -> abandons without sending.
reset()
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-reused", state = "idle" }
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-race",
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "must not leak",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-sid-race" }), "tok-1")
assert(#sent_messages == 0, "must never send to reused pane with mismatched sid")
assert(process_calls[2].op == "release_notify" and process_calls[2].payload.action == "abandoned")

-- 2f. wait_active defers with bounded retry; already_notified stops cleanly without sending.
reset()
local claim_count = 0
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		claim_count += 1
		if claim_count == 1 then
			return 0, serde.encode("json", { claimed = false, reason = "wait_active", retry_after_ms = 2000 })
		end
		return 0, serde.encode("json", { claimed = false, reason = "already_notified" })
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-wait-active" }), "tok-1")
assert(#sent_messages == 0 and #pending_timers == 1, "wait_active schedules recheck")
local wait_timer = table.remove(pending_timers, 1)
if wait_timer then wait_timer.fn(fresh_cx) end
assert(claim_count == 2 and #sent_messages == 0 and #pending_timers == 0, "wait suppressed cleanly")

-- 2g. Transient send failure releases claim with claim_id and retries.
reset()
local send_attempt = 0
send_result_ok = false
send_result_err = "transient error"
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		send_attempt += 1
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-s" .. tostring(send_attempt),
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "retry me",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-send-fail" }), "tok-1")
assert(#sent_messages == 1, "first send attempted")
assert(process_calls[2].op == "release_notify" and process_calls[2].payload.action == "release")
assert(process_calls[2].payload.claim_id == "c-s1")
send_result_ok = true
send_result_err = nil
pending_timers[1].fn(fresh_cx)
assert(#sent_messages == 2, "retried send succeeded")
assert(process_calls[#process_calls].payload.action == "delivered")

-- 2h. Post-claim parent becoming waiting_input releases claim instead of interrupting.
reset()
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "waiting_input" }
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-busy-race",
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "do not interrupt",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-busy-race" }), "tok-1")
assert(#sent_messages == 0, "must not interrupt when parent turned waiting_input mid-claim")
assert(process_calls[2].op == "release_notify" and process_calls[2].payload.action == "release")
assert(process_calls[2].payload.claim_id == "c-busy-race")
assert(#pending_timers == 1, "schedules retry after releasing claim")

-- 2i. Post-claim exception in parent_snapshot / delivery releases claim with claim_id and schedules retry.
reset()
local snap_calls = 0
jobs.init({
	parent_snapshot = function(_cx, _pane)
		snap_calls += 1
		if snap_calls == 2 then error("cx.agents:list failed post-claim") end
		return current_snap
	end,
	send_parent_notify = function(cx, pane, text)
		table.insert(sent_messages, { cx = cx, pane = pane, text = text })
		return send_result_ok, send_result_err
	end,
	log_notify = function(entry) table.insert(log_entries, entry) end,
})
local exc_claim = 0
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		exc_claim += 1
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-exc-" .. tostring(exc_claim),
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "survive exception",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-exc" }), "tok-1")
assert(#sent_messages == 0, "exception before send must not send")
assert(process_calls[2].op == "release_notify", "exception must call release_notify")
assert(process_calls[2].payload.action == "release", "exception must release claim")
assert(process_calls[2].payload.claim_id == "c-exc-1", "exception must release matching claim_id")
assert(#log_entries >= 1 and log_entries[1].event == "notify_drop", "logs exception drop")
assert(#pending_timers == 1, "schedules retry after releasing claim")
pending_timers[1].fn(fresh_cx)
assert(#sent_messages == 1 and sent_messages[1].text == "survive exception", "recovers on retry after release")
assert(process_calls[#process_calls].payload.action == "delivered")

-- 2j. Timer firing with nil cx explicitly closes out (notify_drop + abandoned) instead of silently hanging.
reset()
jobs.init({
	parent_snapshot = function(_cx, _pane) return current_snap end,
	send_parent_notify = function(cx, pane, text)
		table.insert(sent_messages, { cx = cx, pane = pane, text = text })
		return send_result_ok, send_result_err
	end,
	log_notify = function(entry) table.insert(log_entries, entry) end,
})
current_snap = { alive = true, owned = true, bot = "嘎子", sid = "sid-parent", state = "working" }
jobs._maybe_notify_parent(outer_cx, make_job({ job_id = "job-nil-cx" }), "tok-1")
assert(#pending_timers == 1, "schedules retry timer")
pending_timers[1].fn(nil)
assert(#process_calls == 1 and process_calls[1].op == "release_notify", "nil cx must abandon via release_notify")
assert(process_calls[1].payload.action == "abandoned")
assert(process_calls[1].payload.reason == "timer_nil_cx")
assert(#log_entries == 1 and log_entries[1].event == "notify_drop")
assert(log_entries[1].error == "timer_nil_cx")

-- 2k. Unexpired 'claimed', 'delivered', 'wait', and 'abandoned' remain gated in maybe_notify_parent.
reset()
local now_ts = os.time()
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-claim-live",
		parent_notified = true,
		parent_notify_reason = "claimed",
		parent_notify_claim_until = now_ts + 60,
	}),
	"tok-1"
)
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-claim-no-ttl",
		parent_notified = true,
		parent_notify_reason = "claimed",
	}),
	"tok-1"
)
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-delivered",
		parent_notified = true,
		parent_notify_reason = "delivered",
		parent_notify_claim_until = now_ts - 10,
	}),
	"tok-1"
)
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-wait",
		parent_notified = true,
		parent_notify_reason = "wait",
		parent_notify_claim_until = now_ts - 10,
	}),
	"tok-1"
)
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-abandoned",
		parent_notified = true,
		parent_notify_reason = "abandoned:busy",
		parent_notify_claim_until = now_ts - 10,
	}),
	"tok-1"
)
assert(#process_calls == 0 and #sent_messages == 0, "live claim and terminal notify reasons must stay gated")

-- 2l. Expired 'claimed' passes maybe_notify_parent into claim_notify for atomic re-claim.
reset()
next_process_handler = function(op, _payload)
	if op == "claim_notify" then
		return 0,
			serde.encode("json", {
				claimed = true,
				claim_id = "c-reclaim",
				parent_pane = 42,
				parent_bot = "嘎子",
				parent_sid = "sid-parent",
				message = "reclaimed after ttl",
			})
	end
	return 0, serde.encode("json", { updated = true })
end
jobs._maybe_notify_parent(
	outer_cx,
	make_job({
		job_id = "job-claim-expired",
		parent_notified = true,
		parent_notify_reason = "claimed",
		parent_notify_claim_until = now_ts - 1,
	}),
	"tok-1"
)
assert(#process_calls == 2 and process_calls[1].op == "claim_notify", "expired claimed must enter claim_notify")
assert(#sent_messages == 1 and sent_messages[1].text == "reclaimed after ttl", "reclaimed notification delivered")
assert(process_calls[2].op == "release_notify" and process_calls[2].payload.action == "delivered")

print("batch_notify_test ok")
