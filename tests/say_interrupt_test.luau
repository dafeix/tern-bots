--!strict
-- Tests for `botctl.sh say --interrupt` CLI parsing, `intercom.plan_say_delivery` guards,
-- and `blocks/team-jobs.luau` steer protection state machine.
-- selene: allow(global_usage)
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local intercom = require("../lib/intercom")
local mock = require("./mock_tern")

type ProcessCall = { op: string, payload: any }
type TimerEntry = { delay: number, fn: (any) -> (), cancelled: boolean }

local process_calls: { ProcessCall } = {}
local pending_timers: { TimerEntry } = {}
local saved_events: { any } = {}
local mock_agents: { any } = {}
local mock_time = 1000
local fresh_cx = {
	agents = {
		list = function() return mock_agents end,
		transcript = function(_, _pane, _opts) return {} end,
	},
	window_key = function() return "win-1" end,
	toast = function() end,
}

mock.api.process = {
	run = function(cmd: { string }, opts: any)
		local op = cmd[4] or ""
		local stdin = if opts and type(opts.stdin) == "string" then opts.stdin else "{}"
		local ok_d, payload = pcall(serde.decode, "json", stdin)
		table.insert(process_calls, {
			op = op,
			payload = if ok_d then payload else nil,
		})
		return {
			next = function(_, cb)
				if op == "update" and ok_d and type(payload) == "table" and type(payload.patch) == "table" then
					table.insert(saved_events, payload.patch)
					local job = {
						job_id = payload.job_id,
						token = payload.token,
						done = payload.patch.done == true,
						tasks = {
							{
								pane = payload.patch.pane,
								state = payload.patch.state,
								done = payload.patch.done == true,
								reply = payload.patch.reply,
								error = payload.patch.error,
							},
						},
					}
					cb({ status = 0, stdout = serde.encode("json", job) }, nil, fresh_cx)
				else
					cb({ status = 0, stdout = "{}" }, nil, fresh_cx)
				end
			end,
		}
	end,
}

mock.api.timer = function(delay: number, fn: (any) -> ())
	local entry: TimerEntry = { delay = delay, fn = fn, cancelled = false }
	table.insert(pending_timers, entry)
	return {
		cancel = function() entry.cancelled = true end,
	}
end

-- selene: allow(incorrect_standard_library_use)
tern = mock.api

local jobs = require("../blocks/team-jobs")
jobs.init({
	matches = function() return true end,
	saved = function() end,
	sync = function() end,
})
jobs._set_steer_clock_for_test(function() return mock_time end)

local function reset_state()
	mock.reset()
	jobs._clear_tracks_for_test()
	table.clear(process_calls)
	table.clear(pending_timers)
	table.clear(saved_events)
	table.clear(mock_agents)
	mock_time = 1000
end

local function make_track(pane: number, overrides: any?): any
	local tr: any = {
		id = "job-steer-" .. tostring(pane),
		index = 1,
		token = "tok-job-" .. tostring(pane),
		deadline = os.time() + 600,
		pane = pane,
		bot = "铁柱",
		read_only_intent = true,
		output_file = "/mock/out.md",
		state = "working",
		delivery_rev = 0,
	}
	if overrides then
		for k, v in overrides do
			tr[k] = v
		end
	end
	jobs._set_track_for_test(pane, tr)
	return tr
end

local function last_patch(): any return saved_events[#saved_events] end

local function fire_last_timer(cx: any?)
	local entry = pending_timers[#pending_timers]
	assert(entry ~= nil, "expected a scheduled timer")
	if not entry.cancelled then entry.fn(cx or fresh_cx) end
end

local function test(name: string, fn: () -> ())
	reset_state()
	fn()
	print("ok - " .. name)
end

-- ============================================================================
-- 1. Pure delivery planning tests (lib/intercom.luau)
-- ============================================================================

test("plan_say_delivery guards waiting_input, ask --interrupt, concurrency, and idle smooth path", function()
	local waiting = intercom.plan_say_delivery(false, true, "waiting_input", false, false, "铁柱", 10)
	assert(waiting.action == "reject" and waiting.state == "waiting_input", "waiting_input must reject --interrupt")

	local waiting_busy = intercom.plan_say_delivery(false, true, "waiting_input", true, false, "铁柱", 10)
	assert(
		waiting_busy.action == "reject" and waiting_busy.state == "waiting_input",
		"waiting_input + busy must still reject --interrupt"
	)

	local ask_int = intercom.plan_say_delivery(true, true, "idle", false, false, "铁柱", 10)
	assert(ask_int.action == "reject", "ask --interrupt must reject")

	local idle_int = intercom.plan_say_delivery(false, true, "idle", false, false, "铁柱", 10)
	assert(idle_int.action == "direct", "idle non-busy say --interrupt must take smooth direct path")

	local working_int = intercom.plan_say_delivery(false, true, "working", false, false, "铁柱", 10)
	assert(working_int.action == "interrupt", "working non-sync-busy say --interrupt must interrupt")

	local busy_int = intercom.plan_say_delivery(false, true, "idle", true, false, "铁柱", 10)
	assert(
		busy_int.action == "reject"
			and busy_int.state == "busy"
			and string.find(tostring(busy_int.error), "同步 ask/dispatch", 1, true) ~= nil,
		"idle+busy say --interrupt must reject to avoid truncating sync ask/dispatch"
	)

	local working_and_busy = intercom.plan_say_delivery(false, true, "working", true, false, "铁柱", 10)
	assert(
		working_and_busy.action == "reject"
			and working_and_busy.state == "busy"
			and string.find(tostring(working_and_busy.error), "同步 ask/dispatch", 1, true) ~= nil,
		"working+busy say --interrupt must reject to avoid truncating sync ask/dispatch"
	)

	local reentrant = intercom.plan_say_delivery(false, true, "working", false, true, "铁柱", 10)
	assert(reentrant.action == "reject", "concurrent --interrupt while steering must reject")

	local normal_busy = intercom.plan_say_delivery(false, false, "idle", true, false, "铁柱", 10)
	assert(normal_busy.action == "reject" and normal_busy.state == "busy", "normal say on busy stays rejected")

	local normal_working = intercom.plan_say_delivery(false, false, "working", false, false, "铁柱", 10)
	assert(normal_working.action == "direct", "normal say on working non-busy stays direct")

	local ask_working = intercom.plan_say_delivery(true, false, "working", false, false, "铁柱", 10)
	assert(ask_working.action == "reject", "ask on working stays rejected")
end)

-- ============================================================================
-- 2. team-jobs steer protection state machine
-- ============================================================================

test("steer window suppresses idle/done/failed and harvests new turn reply after complete_steer", function()
	local tr = make_track(10)
	mock_agents = { { pane = 10, state = "idle", last_message = "TRUNCATED HALF TURN" } }

	local ok, err = jobs.begin_steer(10, "s-1", 8)
	assert(ok == true and err == nil, "begin_steer should succeed")
	assert(#pending_timers == 1 and pending_timers[1].delay == 8000, "TTL timer scheduled for 8s")

	-- Ctrl-C triggers idle, done, and/or failed while steer window is active: NONE may finalize the job.
	assert(jobs.event(fresh_cx, 10, "idle") == true)
	assert(jobs.has_active(10) == true and tr.terminal ~= true, "idle suppressed")
	assert(tr.steer_suppressed_event == "idle", "records idle")

	assert(jobs.event(fresh_cx, 10, "done") == true)
	assert(jobs.has_active(10) == true and tr.terminal ~= true, "done suppressed")
	assert(tr.steer_suppressed_event == "done", "upgrades to done")
	assert(tr.finished == nil, "must not stamp tr.finished during steer")

	assert(jobs.event(fresh_cx, 10, "failed") == true)
	assert(jobs.has_active(10) == true and tr.terminal ~= true, "failed suppressed")
	assert(tr.steer_suppressed_event == "failed", "upgrades to failed")
	assert(#saved_events == 0, "no terminal persistence during suppression")

	-- Injection succeeded: complete_steer exits suppression and cancels TTL timer.
	assert(jobs.complete_steer(10, "s-1") == true)
	assert(pending_timers[1].cancelled == true, "TTL timer cancelled on complete_steer")
	assert(tr.steer_token == nil and tr.steer_suppressed_event == nil, "steer state cleared")

	-- Brief post-steer grace window prevents reconcile from harvesting stale pre-steer message.
	tr.recovered = true
	jobs.reconcile(fresh_cx)
	assert(jobs.has_active(10) == true and #saved_events == 0, "reconcile waits during post-steer grace")

	-- New steered turn runs working -> done and harvests the NEW reply.
	mock_agents = { { pane = 10, state = "working", last_message = "TRUNCATED HALF TURN" } }
	assert(jobs.event(fresh_cx, 10, "working") == true)
	assert(jobs.has_active(10) == true and tr.steer_awaiting_turn == nil, "working clears post-steer grace")

	mock_agents = { { pane = 10, state = "idle", last_message = "STEERED FINAL REPLY" } }
	assert(jobs.event(fresh_cx, 10, "done") == true)
	assert(jobs.has_active(10) == false, "job finished after new turn")
	local p = last_patch()
	assert(p ~= nil and p.state == "succeeded" and p.done == true, "new turn persisted as succeeded")
	assert(p.reply == "STEERED FINAL REPLY", "harvested new reply, not truncated half turn")
end)

test("steer window never suppresses closed or exited events", function()
	for _, ev in { "closed", "exited" } do
		reset_state()
		local tr = make_track(11)
		local ok = jobs.begin_steer(11, "s-close-" .. ev, 8)
		assert(ok == true)
		assert(jobs.event(fresh_cx, 11, ev) == true)
		assert(jobs.has_active(11) == false and tr.terminal == true, ev .. " must immediately fail")
		assert(tr.steer_token == nil, "steer cleared on " .. ev)
		local p = last_patch()
		assert(p ~= nil and p.state == "lost" and p.done == true, ev .. " persisted as lost")
	end
end)

test("cancel_steer settles suppressed idle as lost and suppressed failed as failed", function()
	-- Suppressed idle -> cancel_steer -> lost
	local tr1 = make_track(12)
	mock_agents = { { pane = 12, state = "idle" } }
	assert(jobs.begin_steer(12, "s-idle", 8) == true)
	assert(jobs.event(fresh_cx, 12, "idle") == true)
	assert(jobs.cancel_steer(12, "s-idle", fresh_cx, "inject aborted", false) == true)
	assert(jobs.has_active(12) == false and tr1.terminal == true, "suppressed idle must settle on cancel")
	local p1 = last_patch()
	assert(p1 ~= nil and p1.state == "lost" and p1.error == "inject aborted", "lost with reason")

	-- Suppressed failed -> cancel_steer -> failed
	reset_state()
	local tr2 = make_track(13)
	mock_agents = { { pane = 13, state = "idle" } }
	assert(jobs.begin_steer(13, "s-fail", 8) == true)
	assert(jobs.event(fresh_cx, 13, "failed") == true)
	assert(jobs.cancel_steer(13, "s-fail", fresh_cx, "waiting_input appeared", false) == true)
	assert(jobs.has_active(13) == false and tr2.terminal == true, "suppressed failed must settle on cancel")
	local p2 = last_patch()
	assert(p2 ~= nil and p2.state == "failed" and p2.error == "waiting_input appeared", "failed with reason")
end)

test("cancel_steer without suppressed event leaves still-working job alive", function()
	local tr = make_track(14)
	mock_agents = { { pane = 14, state = "working" } }
	assert(jobs.begin_steer(14, "s-timeout", 8) == true)
	assert(jobs.cancel_steer(14, "s-timeout", fresh_cx, "5s poll timeout", false) == true)
	assert(jobs.has_active(14) == true and tr.terminal ~= true, "job stays active when original turn never stopped")
	assert(tr.steer_token == nil, "steer token cleared")
	assert(#saved_events == 0, "no failure persisted")

	-- Original turn finishes normally afterwards.
	mock_agents = { { pane = 14, state = "idle", last_message = "ORIGINAL COMPLETED" } }
	assert(jobs.event(fresh_cx, 14, "done") == true)
	assert(jobs.has_active(14) == false)
	assert(last_patch().state == "succeeded" and last_patch().reply == "ORIGINAL COMPLETED")
end)

test("cancel_steer with force_fail fails even if no suppressed event was recorded", function()
	local tr = make_track(15)
	mock_agents = { { pane = 15, state = "idle" } }
	assert(jobs.begin_steer(15, "s-force", 8) == true)
	assert(jobs.cancel_steer(15, "s-force", fresh_cx, "ask threw error", true) == true)
	assert(jobs.has_active(15) == false and tr.terminal == true, "force_fail must terminate task")
	assert(last_patch().state == "lost" and last_patch().error == "ask threw error")
end)

test("steer TTL expiry settles suppressed terminal event and ignores stale timers", function()
	-- Expiry via timer callback after suppressed idle -> lost
	local tr = make_track(16)
	mock_agents = { { pane = 16, state = "idle" } }
	assert(jobs.begin_steer(16, "s-ttl", 8) == true)
	assert(jobs.event(fresh_cx, 16, "idle") == true)
	fire_last_timer(fresh_cx)
	assert(jobs.has_active(16) == false and tr.terminal == true, "TTL timer settles suppressed idle")
	assert(last_patch().state == "lost")

	-- Expiry via clock check inside event after idle -> working -> done (re-entered turn also ended!)
	reset_state()
	local tr2 = make_track(17)
	mock_agents = { { pane = 17, state = "idle" } }
	assert(jobs.begin_steer(17, "s-ttl-2", 8) == true)
	assert(jobs.event(fresh_cx, 17, "idle") == true)
	assert(jobs.event(fresh_cx, 17, "working") == true)
	assert(tr2.steer_reentered == true, "working after idle marks reentered")
	assert(jobs.event(fresh_cx, 17, "done") == true)
	assert(tr2.steer_reentered == false, "done resets reentered flag")
	mock_time = 1009
	jobs.reconcile(fresh_cx)
	assert(jobs.has_active(17) == false and tr2.terminal == true, "expiry after second done fails safely")
	assert(last_patch().state == "lost")

	-- Expiry when working genuinely re-entered and is still running keeps job alive.
	reset_state()
	local tr3 = make_track(18)
	mock_agents = { { pane = 18, state = "working" } }
	assert(jobs.begin_steer(18, "s-ttl-3", 8) == true)
	assert(jobs.event(fresh_cx, 18, "idle") == true)
	assert(jobs.event(fresh_cx, 18, "working") == true)
	mock_time = 1009
	jobs.reconcile(fresh_cx)
	assert(jobs.has_active(18) == true and tr3.terminal ~= true, "genuinely running re-entered turn survives expiry")
	assert(tr3.steer_token == nil, "expired steer token cleared")

	-- Stale timer callback after complete_steer is a harmless no-op.
	reset_state()
	make_track(19)
	assert(jobs.begin_steer(19, "s-stale", 8) == true)
	local stale_cb = pending_timers[1].fn
	assert(jobs.complete_steer(19, "s-stale") == true)
	stale_cb(fresh_cx)
	assert(jobs.has_active(19) == true and #saved_events == 0, "stale timer must not affect completed steer")
end)

test("concurrent double begin_steer on same pane is rejected", function()
	make_track(20)
	make_track(21)
	local ok1, err1 = jobs.begin_steer(20, "tok-a", 8)
	assert(ok1 == true and err1 == nil, "first begin_steer succeeds")

	local ok2, err2 = jobs.begin_steer(20, "tok-b", 8)
	assert(ok2 == false and type(err2) == "string", "second concurrent begin_steer on same pane rejected")

	local ok_other = jobs.begin_steer(21, "tok-other", 8)
	assert(ok_other == true, "begin_steer on different pane unaffected")

	-- Wrong token cannot complete or cancel the active steer window.
	assert(jobs.complete_steer(20, "tok-b") == false, "wrong token cannot complete")
	assert(jobs.cancel_steer(20, "tok-b", fresh_cx) == false, "wrong token cannot cancel")

	-- Inactive / finished pane rejects begin_steer.
	local ok_missing = jobs.begin_steer(999, "tok-x", 8)
	assert(ok_missing == false, "inactive pane rejected")
	local tr_fin = make_track(22, { finished = 1000 })
	local ok_fin = jobs.begin_steer(22, "tok-fin", 8)
	assert(ok_fin == false and tr_fin.steer_token == nil, "already-finished pane rejected")
end)

test("reconcile suppresses idle during steer without advancing idle lost timer", function()
	local tr = make_track(23, { recovered = true })
	mock_agents = { { pane = 23, state = "idle", last_message = "OLD PRE-STEER MESSAGE" } }
	assert(jobs.begin_steer(23, "s-rec", 8) == true)
	jobs.reconcile(fresh_cx)
	assert(jobs.has_active(23) == true and tr.terminal ~= true, "reconcile must not finish during steer")
	assert(tr.idle == nil, "tr.idle must not advance during steer")
	assert(tr.steer_suppressed_event == "idle", "reconcile records suppressed idle")
	assert(#saved_events == 0)

	-- During post-steer grace window, reconcile still leaves tr.idle unset.
	assert(jobs.complete_steer(23, "s-rec") == true)
	mock_time = 1002
	jobs.reconcile(fresh_cx)
	assert(jobs.has_active(23) == true and tr.idle == nil and tr.steer_awaiting_turn == true, "grace keeps idle paused")

	-- After grace expires, normal reconcile resumes (clears grace, starts idle tracking).
	mock_time = 1006
	jobs.reconcile(fresh_cx)
	assert(tr.steer_awaiting_turn == nil and tr.idle ~= nil, "normal reconcile resumes after grace expires")
	assert(jobs.has_active(23) == true, "recovered track without finished/artifact does not harvest raw chat")

	-- Once the real done event arrives with the new reply, it settles as succeeded.
	mock_agents = { { pane = 23, state = "idle", last_message = "NEW RECOVERED REPLY" } }
	assert(jobs.event(fresh_cx, 23, "done") == true)
	assert(jobs.has_active(23) == false and last_patch().state == "succeeded")
	assert(last_patch().reply == "NEW RECOVERED REPLY")
end)

-- ============================================================================
-- 3. botctl.sh CLI parsing tests (isolated temp HOME)
-- ============================================================================

test("botctl.sh parses say --interrupt, rejects ask --interrupt, and formats log [interrupt]", function()
	local tmp = string.gsub(process.exec("mktemp", { "-d" }).stdout, "%s+$", "")
	local ok_cli, cli_err = pcall(function()
		local env = { HOME = tmp, PATH = process.env.PATH }
		local repo_root = process.cwd
		local botctl = repo_root .. "/botctl.sh"

		-- 1. ask --interrupt must fail with exit 2 and clear JSON error, creating no queue entry.
		local ask_res = process.exec("bash", { botctl, "ask", "铁柱", "hello", "--interrupt" }, { env = env })
		assert(ask_res.code == 2, "ask --interrupt exit code got " .. tostring(ask_res.code))
		local ask_json = serde.decode("json", ask_res.stdout)
		assert(string.find(tostring(ask_json.error), "ask 不支持 --interrupt", 1, true) ~= nil, "clear ask error")
		local queue_dir = tmp .. "/bots/.ic-queue"
		assert(not fs.isDir(queue_dir) or #fs.readDir(queue_dir) == 0, "ask --interrupt must not enqueue request")

		-- 2. say --interrupt sends `"interrupt": true` in request.json.
		local responder = table.concat({
			'q="$HOME/bots/.ic-queue"',
			"for _ in $(seq 1 80); do",
			'  d=$(find "$q" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1)',
			'  if [ -n "$d" ] && [ -s "$d/request.json" ]; then',
			'    cp "$d/request.json" "$HOME/captured_say_int.json"',
			'    printf \'{"ok":true,"interrupted":true,"steered":true,"pane":10}\\n\' > "$d/result.json"',
			"    exit 0",
			"  fi",
			"  sleep 0.05",
			"done",
			"exit 1",
		}, "\n")
		-- Use a clean helper script file so quoting is crystal clear.
		local helper = tmp .. "/respond.sh"
		fs.writeFile(helper, responder)
		local captured_int = tmp .. "/captured_say_int.json"
		if fs.isFile(captured_int) then fs.removeFile(captured_int) end
		local run_int = process.exec("bash", {
			"-c",
			string.format(
				'bash %q & rpid=$!; out=$(bash %q say 铁柱 "改走方案B" --interrupt --cc-parent); rc=$?; wait "$rpid" || true; printf "%%s" "$out"; exit "$rc"',
				helper,
				botctl
			),
		}, { env = env })
		assert(
			run_int.code == 0,
			"say --interrupt should exit 0, got " .. tostring(run_int.code) .. " " .. run_int.stderr
		)
		local req_int = serde.decode("json", fs.readFile(captured_int))
		assert(req_int.op == "say", "op is say")
		assert(req_int.interrupt == true, "interrupt flag forwarded as true")
		assert(req_int.cc_parent == true, "cc_parent preserved")
		assert(req_int.target == "铁柱", "target preserved")
		assert(req_int.prompt == "改走方案B", "prompt preserved")
		local res_int = serde.decode("json", run_int.stdout)
		assert(
			res_int.ok == true and res_int.interrupted == true and res_int.steered == true,
			"response passed through"
		)

		-- 3. plain say omits interrupt flag (not true).
		local responder_plain = string.gsub(responder, "captured_say_int%.json", "captured_say_plain.json")
		fs.writeFile(helper, responder_plain)
		local run_plain = process.exec("bash", {
			"-c",
			string.format(
				'bash %q & rpid=$!; out=$(bash %q say 铁柱 "普通消息"); rc=$?; wait "$rpid" || true; printf "%%s" "$out"; exit "$rc"',
				helper,
				botctl
			),
		}, { env = env })
		assert(run_plain.code == 0, "plain say should exit 0")
		local req_plain = serde.decode("json", fs.readFile(tmp .. "/captured_say_plain.json"))
		assert(req_plain.op == "say" and req_plain.interrupt == nil, "plain say omits interrupt field")

		-- 4. botctl.sh log displays [interrupt] flag.
		local log_dir = tmp .. "/bots/.intercom"
		fs.writeDir(log_dir)
		fs.writeFile(log_dir .. "/log.jsonl", serde.encode("json", {
			ts = 1700000000,
			event = "say",
			thread = "ic0001",
			hop = 1,
			max_hops = 8,
			from = "嘎子",
			to = "铁柱",
			interrupted = true,
			text = "实时纠偏",
		}) .. "\n")
		local log_res = process.exec("bash", { botctl, "log", "--limit", "5" }, { env = env })
		assert(log_res.code == 0, "botctl.sh log exit 0")
		assert(string.find(log_res.stdout, "[interrupt]", 1, true) ~= nil, "log shows [interrupt] flag")
	end)
	pcall(fs.removeDir, tmp)
	if not ok_cli then error(cli_err) end
end)

print("say_interrupt_test: ok")
