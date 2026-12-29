--!strict
local mock = require("./mock_tern")
local api: any = table.clone(mock.api)
api.runtime = { os = "macos" }
api.kv = {
	get = function(key: string) return mock.kv[key] end,
	set = function(key: string, value: any) mock.kv[key] = value end,
}
local pane_list_hook: (() -> { any })? = nil
local timer_hook: ((number, () -> ()) -> any)? = nil
local now_hook: (() -> number)? = nil
api.now = function(): number return if now_hook then now_hook() else 0 end
api.pane = { list = function() return if pane_list_hook then pane_list_hook() else {} end }
api.timer = function(ms: number, fn: () -> ())
	if timer_hook then return timer_hook(ms, fn) end
	return nil
end
api.ui = {
	el = function(tag: string, props: any?, kids: any?): any
		return { tag = tag, props = props or {}, children = kids or {} }
	end,
	node = function(kind: string, props: any?, kids: any?): any
		return { kind = kind, props = props or {}, children = kids or {} }
	end,
	col = function(kids: any): any return { kind = "col", props = {}, children = kids or {} } end,
	row = function(kids: any): any return { kind = "row", props = {}, children = kids or {} } end,
	button = function(label: string, props: any?): any return { kind = "button", label = label, props = props or {} } end,
}
-- selene: allow(incorrect_standard_library_use)
tern = api
local activity = require("../blocks/activity-window")
local panel = require("../blocks/panel")

local function reset()
	mock.reset()
	api.runtime.os = "macos"
	activity.take_folds("alpha", false)
end

local local_host = { { id = 1, name = "local", kind = "local", state = "connected" } }
local remote_host = {
	{ id = 1, name = "local", kind = "local", state = "connected" },
	{ id = 2, name = "devbox", kind = "remote", address = "rex@devbox", state = "connected" },
}
local connecting_remote = {
	{ id = 1, name = "local", kind = "local", state = "connected" },
	{ id = 2, name = "devbox", kind = "remote", address = "rex@devbox", state = "connecting" },
}
local sessions = {
	{ id = 10, name = "work", host = 1 },
	{ id = 20, name = "other", host = 1 },
	{ id = 30, name = "remote-work", host = 2 },
}
local EPOCH_A = "epoch-daemon-a"
local EPOCH_B = "epoch-daemon-b"
local EPOCH_R = "epoch-remote-r"
local epochs_a = { ["local"] = EPOCH_A }
local epochs_b = { ["local"] = EPOCH_B }
local epochs_ar = { ["local"] = EPOCH_A, ["remote:rex@devbox"] = EPOCH_R }

-- 1. Legacy reload handoff behavior (unidentified records never survive cold start).
reset()
activity.set_folded(7, "tasks")
activity.set_folded(9, "team", "Bot A")
activity.save_folds("alpha")
activity.take_folds("beta", false)
activity.take_folds("beta", true)
assert(activity.folded(7) == nil and activity.folded(9) == nil)
activity.take_folds("alpha", true)
assert(activity.folded(7).page == "tasks" and activity.folded(9).bot == "Bot A")
assert(activity.folded(8) == nil, "reload must not create an intent for a never-opened tab")
activity.take_folds("alpha", false)
assert(activity.folded(7) == nil, "an unidentified record must not be folded on a fresh window")
activity.take_folds("alpha", true)
assert(activity.folded(9) == nil, "a handoff is consumed once")

-- 2. Cold start (even without unload/save_folds) restores only when host epoch AND tab identity match.
reset()
local tabs = {
	{ id = 7, session = 10 },
	{ id = 8, session = 10 },
}
local panes = {
	{ pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" },
	{ pane = 102, tab = 8, kind = "terminal", cwd = "/Users/rex/never" },
}
local meta7 = activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a)
assert(meta7 ~= nil and meta7.epoch == EPOCH_A and meta7.host == "local")
activity.set_folded(7, "tasks", nil, meta7, "alpha")
assert(mock.kv["activity_rail_folds:alpha"] ~= nil, "fold must persist immediately")

activity.take_folds("alpha", false)
assert(activity.folded(7) == nil and activity.has_pending_for(7), "pending fold must not be exposed before reconcile")
-- Without host epoch yet, stay pending (fail closed).
assert(not activity.reconcile(tabs, panes, sessions, local_host, "alpha", {}))
assert(activity.folded(7) == nil and activity.has_pending_for(7), "missing host epoch must wait")
-- With matching host epoch, promote verified surviving tab.
assert(activity.reconcile(tabs, panes, sessions, local_host, "alpha", epochs_a))
assert(activity.folded(7) ~= nil and activity.folded(7).page == "tasks")
assert(activity.folded(8) == nil, "never-opened tab must stay unfolded")

-- 3. Reload WITHOUT handoff must stage persisted records into pending_folds (never straight into active).
activity.take_folds("alpha", true)
assert(
	activity.folded(7) == nil and activity.has_pending_for(7),
	"reload without handoff must NOT trust disk as active"
)
assert(activity.reconcile(tabs, panes, sessions, local_host, "alpha", epochs_a))
assert(activity.folded(7) ~= nil, "reconcile promotes once epoch matches")

-- 4. Different daemon epoch rejects even when numeric session/tab/pane/cwd/host all collide!
activity.take_folds("alpha", false)
activity.reconcile(tabs, panes, sessions, local_host, "alpha", epochs_b)
assert(activity.folded(7) == nil and not activity.has_pending(), "different daemon epoch must reject reused IDs")
assert(mock.kv["activity_rail_folds:alpha"] == nil, "rejected collision must clean KV")

-- 5. Window isolation: another window with identical tab/session/pane/cwd/epoch does not inherit.
activity.set_folded(7, "tasks", nil, meta7, "alpha")
activity.take_folds("beta", false)
assert(activity.reconcile(tabs, panes, sessions, local_host, "beta", epochs_a) == false)
assert(activity.folded(7) == nil, "different window must not inherit fold")

-- 6. Session, host, pane ID, kind, block, cwd mismatch, and open sidebar all reject & clean KV.
local mismatch_cases = {
	{
		name = "different session",
		tabs = { { id = 7, session = 20 } },
		panes = { { pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" } },
		hosts = local_host,
		epochs = epochs_a,
	},
	{
		name = "different host",
		tabs = { { id = 7, session = 30 } },
		panes = { { pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" } },
		hosts = remote_host,
		epochs = epochs_ar,
	},
	{
		name = "reused tab ID with new pane ID",
		tabs = { { id = 7, session = 10 } },
		panes = { { pane = 999, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" } },
		hosts = local_host,
		epochs = epochs_a,
	},
	{
		name = "reused pane ID with different kind",
		tabs = { { id = 7, session = 10 } },
		panes = { { pane = 101, tab = 7, kind = "agent", cwd = "/Users/rex/proj" } },
		hosts = local_host,
		epochs = epochs_a,
	},
	{
		name = "reused pane ID with fresh default cwd",
		tabs = { { id = 7, session = 10 } },
		panes = { { pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex" } },
		hosts = local_host,
		epochs = epochs_a,
	},
	{
		name = "existing main sidebar already open",
		tabs = { { id = 7, session = 10 } },
		panes = {
			{ pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" },
			{ pane = 103, tab = 7, kind = "plugin", block = "tern-bots.panel", cwd = "" },
		},
		hosts = local_host,
		epochs = epochs_a,
	},
}
for _, tc in ipairs(mismatch_cases) do
	reset()
	local m = activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a)
	activity.set_folded(7, "team", "Bot A", m, "alpha")
	activity.take_folds("alpha", false)
	activity.reconcile(tc.tabs, tc.panes, sessions, tc.hosts, "alpha", tc.epochs)
	assert(activity.folded(7) == nil, "must reject mismatch: " .. tc.name)
	assert(not activity.has_pending(), "must clear rejected pending fold: " .. tc.name)
	assert(mock.kv["activity_rail_folds:alpha"] == nil, "must clean rejected KV record: " .. tc.name)
end

-- 7. Never prune missing local OR remote tabs solely by absence (bootstrap tab / offline remote host!).
reset()
local rtabs = { { id = 15, session = 30 } }
local rpanes = { { pane = 301, tab = 15, kind = "terminal", cwd = "/srv/app" } }
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.set_folded(
	15,
	"feishu",
	nil,
	activity.capture_tab(15, rtabs, rpanes, sessions, remote_host, epochs_ar),
	"alpha"
)
activity.take_folds("alpha", false)
-- Bootstrap window only sees tab 3 and only local host connected!
activity.reconcile(
	{ { id = 3, session = 10 } },
	{ { pane = 99, tab = 3, kind = "terminal", cwd = "/tmp" } },
	sessions,
	local_host,
	"alpha",
	epochs_a
)
assert(activity.has_pending_for(7), "bootstrap tab must NOT prune missing local fold 7")
assert(activity.has_pending_for(15), "local-only hosts list must NOT prune missing remote fold 15")
-- Local tab 7 connects and promotes; remote tab 15 stays pending while connecting.
assert(activity.reconcile(tabs, panes, sessions, connecting_remote, "alpha", epochs_a))
assert(activity.folded(7) ~= nil and activity.has_pending_for(15))

-- 8. Hot reload handoff preserves BOTH active local folds AND pending remote folds,
-- and stamps reloaded local host's new epoch without overwriting remote epoch!
activity.save_folds("alpha")
activity.take_folds("alpha", true)
assert(activity.folded(7) ~= nil, "reload handoff must restore active local fold 7")
assert(activity.has_pending_for(15), "reload handoff must preserve pending remote fold 15")
assert(activity.stamp_host_epoch("local", EPOCH_B, "alpha"))
-- Subsequent cold start sees local tab 7 with EPOCH_B and remote tab 15 with original EPOCH_R!
activity.take_folds("alpha", false)
assert(activity.reconcile({ { id = 7, session = 10 }, { id = 15, session = 30 } }, {
	{ pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" },
	{ pane = 301, tab = 15, kind = "terminal", cwd = "/srv/app" },
}, sessions, remote_host, "alpha", { ["local"] = EPOCH_B, ["remote:rex@devbox"] = EPOCH_R }))
assert(activity.folded(7) ~= nil and activity.folded(15) ~= nil, "both local and remote restored with distinct epochs")

-- 9. Ambiguous cwd == "" defers safely and promotes once populated.
reset()
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.take_folds("alpha", false)
activity.reconcile(
	tabs,
	{ { pane = 101, tab = 7, kind = "terminal", cwd = "" } },
	sessions,
	local_host,
	"alpha",
	epochs_a
)
assert(activity.folded(7) == nil and activity.has_pending_for(7), "loading cwd must stay pending")
assert(activity.reconcile(tabs, panes, sessions, local_host, "alpha", epochs_a))
assert(activity.folded(7) ~= nil)

-- 10. Hot reload after cd / split / closing original pane preserves identity.
reset()
activity.set_folded(7, "team", "Bot A", activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
local moved_panes = { { pane = 105, tab = 7, kind = "terminal", cwd = "/Users/rex/proj/sub" } }
activity.refresh_folds(tabs, moved_panes, sessions, local_host, "alpha", epochs_a)
activity.save_folds("alpha")
activity.take_folds("alpha", true)
assert(activity.folded(7) ~= nil and activity.folded(7).bot == "Bot A")
activity.take_folds("alpha", false)
assert(activity.reconcile(tabs, moved_panes, sessions, local_host, "alpha", epochs_a))
assert(activity.folded(7) ~= nil and activity.folded(7).page == "team")

-- 11. session_ended and explicit unfold clear both active & pending folds from KV.
reset()
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.clear_session(10, "alpha")
assert(activity.folded(7) == nil and mock.kv["activity_rail_folds:alpha"] == nil)
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.take_folds("alpha", false)
activity.set_folded(7, nil, nil, nil, "alpha")
assert(not activity.has_pending() and mock.kv["activity_rail_folds:alpha"] == nil)

-- 12. Panel cross-session activity_rail switch stays consistent on macOS without forcing collapse.
reset()
local function has_fold_button(node: any): boolean
	if type(node) ~= "table" then return false end
	local p = node.props
	if type(p) == "table" and p.actions and p.actions.click == "request-fold-sidebar" then return true end
	if type(p) == "table" and type(p.key) == "string" and p.key:find("request%-fold%-sidebar", 1, true) then
		return true
	end
	if type(p) == "table" and p.act == "request-fold-sidebar" then return true end
	if type(node.children) == "table" then
		for _, child in node.children do
			if has_fold_button(child) then return true end
		end
	end
	return false
end

local function make_panel(window_key: string, pane_id: number)
	local cx: any = {
		pane = pane_id,
		cols = 40,
		render = function() end,
		toast = function() end,
	}
	local s = panel.init(cx, { window_key }, nil)
	s.alive = false
	return s
end

mock.kv["activity_rail"] = { enabled = true }
mock.kv["window_state:stale-win"] = {
	session = 20,
	panels = { ["200"] = 20 },
	activity_rail = false,
	window_os = "macos",
	live = {},
	nav = {},
	intercom = {},
	feishu = {},
}
local s_other = make_panel("stale-win", 200)
assert(s_other.window_state.activity_rail == true)
assert(has_fold_button(panel.view(s_other, s_other.cx).main))

mock.kv["window_state:linux-win"] = {
	session = 21,
	panels = { ["201"] = 21 },
	activity_rail = false,
	window_os = "linux",
	live = {},
	nav = {},
	intercom = {},
	feishu = {},
}
local s_linux = make_panel("linux-win", 201)
assert(s_linux.window_state.activity_rail == false)
assert(not has_fold_button(panel.view(s_linux, s_linux.cx).main))

mock.kv["activity_rail"] = { enabled = false }
mock.kv["window_state:old-on"] = {
	session = 22,
	panels = { ["202"] = 22 },
	activity_rail = true,
	window_os = "macos",
	live = {},
	nav = {},
	intercom = {},
	feishu = {},
}
local s_off = make_panel("old-on", 202)
assert(s_off.window_state.activity_rail == false)
assert(not has_fold_button(panel.view(s_off, s_off.cx).main))

mock.kv["activity_rail"] = { enabled = true }
local s_missing = make_panel("unseen-win", 203)
assert(s_missing.window_state.activity_rail == true)
assert(has_fold_button(panel.view(s_missing, s_missing.cx).main))

-- 13. B1/B2: host disconnect/reconnect, host_id change, stale inflight replies,
-- and in-place VM reload (epoch change / has_rail == false) invalidate epoch,
-- active folds, last_host_rail, pending_host_rail, and panel_sync_key.
reset()
local rtabs_b = { { id = 15, session = 30 } }
local rpanes_b = { { pane = 301, tab = 15, kind = "terminal", cwd = "/srv/app" } }
local tracker = activity.new_host_tracker()
local rk = "alpha\0true\0macos"
local rkey_local = "local"
local rkey_remote = "remote:rex@devbox"

-- Connect both local and remote hosts, acquire epochs, sync rails and panel keys.
local inv, demoted = tracker:sync_hosts(remote_host)
assert(#inv == 0 and not demoted)
local gen_l = tracker:begin_epoch(rkey_local, 1000, 5000)
assert(gen_l ~= nil)
local fin_l = tracker:finish_epoch(
	rkey_local,
	1,
	gen_l :: number,
	{ epoch = EPOCH_A, has_rail = true },
	nil,
	1000,
	5000,
	true,
	rk
)
assert(not fin_l.stale and fin_l.epoch_updated and not fin_l.changed_epoch)
local gen_r = tracker:begin_epoch(rkey_remote, 1000, 5000)
assert(gen_r ~= nil)
local fin_r = tracker:finish_epoch(
	rkey_remote,
	2,
	gen_r :: number,
	{ epoch = EPOCH_R, has_rail = true },
	nil,
	1000,
	5000,
	true,
	rk
)
assert(not fin_r.stale and fin_r.epoch_updated and not fin_r.changed_epoch)

tracker:record_panel(1, 501)
tracker:record_panel(2, 601)
local rgen_l = tracker:begin_rail(1, rk)
assert(rgen_l ~= nil)
assert(tracker:finish_rail(1, rkey_local, rgen_l :: number, rk, { ok = true, epoch = EPOCH_A }, nil).ok)
tracker:mark_panel_synced(501, rk)

local rgen_r = tracker:begin_rail(2, rk)
assert(rgen_r ~= nil)
assert(tracker:finish_rail(2, rkey_remote, rgen_r :: number, rk, { ok = true, epoch = EPOCH_R }, nil).ok)
tracker:mark_panel_synced(601, rk)

-- Active folds exist on both local (tab 7) and remote (tab 15).
activity.set_folded(
	7,
	"tasks",
	nil,
	activity.capture_tab(7, tabs, panes, sessions, local_host, tracker.epochs),
	"alpha"
)
activity.set_folded(
	15,
	"feishu",
	nil,
	activity.capture_tab(15, rtabs_b, rpanes_b, sessions, remote_host, tracker.epochs),
	"alpha"
)
assert(activity.folded(7) ~= nil and activity.folded(15) ~= nil)

-- Start inflight epoch & rail requests for remote BEFORE disconnect.
local stale_ep_gen = tracker:begin_epoch(rkey_remote, 6500, 5000)
assert(stale_ep_gen ~= nil)
local rk2 = "alpha\0false\0macos"
local stale_rail_gen = tracker:begin_rail(2, rk2)
assert(stale_rail_gen ~= nil)

-- Remote host drops to "connecting"; local stays "connected".
inv, demoted = tracker:sync_hosts(connecting_remote)
assert(#inv == 1 and inv[1] == rkey_remote and demoted)
-- Remote epoch, rail, panel sync key cleared; remote active fold demoted to pending.
assert(tracker.epochs[rkey_remote] == nil)
assert(not tracker:rail_synced(2, rk))
assert(not tracker:panel_synced(601, rk))
assert(activity.folded(15) == nil and activity.has_pending_for(15))
-- Local host state is completely untouched.
assert(tracker.epochs[rkey_local] == EPOCH_A)
assert(tracker:rail_synced(1, rk))
assert(tracker:panel_synced(501, rk))
assert(activity.folded(7) ~= nil)

-- Late stale replies from before disconnect MUST be ignored.
local stale_ep_res =
	tracker:finish_epoch(rkey_remote, 2, stale_ep_gen :: number, { epoch = EPOCH_R }, nil, 7000, 5000, true, rk)
assert(stale_ep_res.stale and tracker.epochs[rkey_remote] == nil)
local stale_rail_res =
	tracker:finish_rail(2, rkey_remote, stale_rail_gen :: number, rk2, { ok = true, epoch = EPOCH_R }, nil)
assert(stale_rail_res.stale and not tracker:rail_synced(2, rk2))

-- Remote reconnects with the SAME epoch (transient network drop): re-verifies and promotes tab 15.
inv, demoted = tracker:sync_hosts(remote_host)
assert(#inv == 0 and not demoted)
assert(tracker:should_probe(rkey_remote, 7100, false))
local gen_r2 = tracker:begin_epoch(rkey_remote, 7100, 5000)
local fin_r2 = tracker:finish_epoch(
	rkey_remote,
	2,
	gen_r2 :: number,
	{ epoch = EPOCH_R, has_rail = false },
	nil,
	7100,
	5000,
	true,
	rk
)
assert(not fin_r2.stale and fin_r2.epoch_updated and not fin_r2.changed_epoch)
local promoted, rejected = activity.reconcile(rtabs_b, rpanes_b, sessions, remote_host, "alpha", tracker.epochs)
assert(promoted and #rejected == 0 and activity.folded(15) ~= nil)
-- Rail re-pushes cleanly after reconnect.
local rgen_r2 = tracker:begin_rail(2, rk)
assert(rgen_r2 ~= nil)
tracker:record_panel(2, 601)
assert(tracker:finish_rail(2, rkey_remote, rgen_r2 :: number, rk, { ok = true, epoch = EPOCH_R }, nil).ok)
tracker:mark_panel_synced(601, rk)
assert(tracker:rail_synced(2, rk) and tracker:panel_synced(601, rk))

-- 14. B1/B2: Remote host VM/plugin hot reload while state stays "connected".
-- 14a) Probe detects has_rail == false with SAME epoch -> clears rail & panel key only.
assert(not tracker:should_probe(rkey_remote, 8000, true), "must respect probe cooldown")
assert(tracker:should_probe(rkey_remote, 13000, true), "probe fires after cooldown")
local gen_r3 = tracker:begin_epoch(rkey_remote, 13000, 5000)
local fin_r3 = tracker:finish_epoch(
	rkey_remote,
	2,
	gen_r3 :: number,
	{ epoch = EPOCH_R, has_rail = false },
	nil,
	13000,
	5000,
	true,
	rk
)
assert(not fin_r3.changed_epoch and fin_r3.need_rail_resync)
assert(not tracker:rail_synced(2, rk) and not tracker:panel_synced(601, rk))
assert(tracker.epochs[rkey_remote] == EPOCH_R and activity.folded(15) ~= nil)
-- Re-push rail.
tracker:record_panel(2, 601)
local rgen_r3 = tracker:begin_rail(2, rk)
assert(tracker:finish_rail(2, rkey_remote, rgen_r3 :: number, rk, { ok = true, epoch = EPOCH_R }, nil).ok)
tracker:mark_panel_synced(601, rk)

-- 14b) Probe detects NEW epoch while state stays "connected" -> invalidates rail, panel key, AND demotes active fold -> reject!
local EPOCH_R2 = "epoch-remote-r2"
local gen_r4 = tracker:begin_epoch(rkey_remote, 19000, 5000)
local fin_r4 = tracker:finish_epoch(
	rkey_remote,
	2,
	gen_r4 :: number,
	{ epoch = EPOCH_R2, has_rail = false },
	nil,
	19000,
	5000,
	true,
	rk
)
assert(fin_r4.changed_epoch and fin_r4.demoted and fin_r4.need_rail_resync)
assert(tracker.epochs[rkey_remote] == EPOCH_R2)
assert(not tracker:rail_synced(2, rk) and not tracker:panel_synced(601, rk))
assert(activity.folded(15) == nil and activity.has_pending_for(15))
local chg_r, rej_r = activity.reconcile(rtabs_b, rpanes_b, sessions, remote_host, "alpha", tracker.epochs)
assert(not chg_r and #rej_r == 1 and rej_r[1] == 15)
assert(not activity.has_pending_for(15))

-- 14c) window_rail piggyback detects NEW epoch while state stays "connected" -> keeps newly pushed rail, clears old panel sync key, demotes active fold.
activity.set_folded(
	15,
	"feishu",
	nil,
	activity.capture_tab(15, rtabs_b, rpanes_b, sessions, remote_host, tracker.epochs),
	"alpha"
)
tracker:record_panel(2, 601)
tracker:mark_panel_synced(601, rk)
local EPOCH_R3 = "epoch-remote-r3"
local rgen_r4 = tracker:begin_rail(2, rk2)
local fin_r4_rail = tracker:finish_rail(2, rkey_remote, rgen_r4 :: number, rk2, { ok = true, epoch = EPOCH_R3 }, nil)
assert(fin_r4_rail.ok and fin_r4_rail.changed_epoch and fin_r4_rail.demoted)
assert(tracker.epochs[rkey_remote] == EPOCH_R3)
assert(tracker:rail_synced(2, rk2), "newly pushed rail on new VM is preserved")
assert(not tracker:panel_synced(601, rk), "old panel sync key must be cleared for fanout")
assert(activity.folded(15) == nil and activity.has_pending_for(15))
local _, rej_r3 = activity.reconcile(rtabs_b, rpanes_b, sessions, remote_host, "alpha", tracker.epochs)
assert(#rej_r3 == 1 and rej_r3[1] == 15)

-- 14d) host_id change for same host_key invalidates old epoch/rail/panels and guards new hid.
local moved_remote = {
	{ id = 1, name = "local", kind = "local", state = "connected" },
	{ id = 9, name = "devbox", kind = "remote", address = "rex@devbox", state = "connected" },
}
tracker:record_panel(2, 601)
tracker:mark_panel_synced(601, rk2)
inv, _ = tracker:sync_hosts(moved_remote)
assert(#inv == 1 and inv[1] == rkey_remote)
assert(tracker.epochs[rkey_remote] == nil)
assert(not tracker:rail_synced(2, rk2) and not tracker:panel_synced(601, rk2))

-- 15. L2: cold-start epoch reject returns only surviving unfolded epoch-rejected tabs.
reset()
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.take_folds("alpha", false)
-- Tab 8 has no fold record (never opened / manually closed) -> must NOT appear in rejected list.
local chg_l2, rej_l2 = activity.reconcile(tabs, panes, sessions, local_host, "alpha", epochs_b)
assert(not chg_l2 and #rej_l2 == 1 and rej_l2[1] == 7, "epoch mismatch must return tab 7 for sidebar recovery")
assert(mock.kv["activity_rail_folds:alpha"] == nil)

-- Already-open main sidebar rejects with reason "panel", NOT "epoch".
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.take_folds("alpha", false)
local _, rej_panel = activity.reconcile(tabs, {
	{ pane = 101, tab = 7, kind = "terminal", cwd = "/Users/rex/proj" },
	{ pane = 103, tab = 7, kind = "plugin", block = "tern-bots.panel", cwd = "" },
}, sessions, local_host, "alpha", epochs_b)
assert(#rej_panel == 0, "tab already having a main sidebar must not be re-initialized")

-- Non-epoch mismatch (session mismatch) must NOT trigger epoch sidebar recovery.
activity.set_folded(7, "tasks", nil, activity.capture_tab(7, tabs, panes, sessions, local_host, epochs_a), "alpha")
activity.take_folds("alpha", false)
local _, rej_sess = activity.reconcile({ { id = 7, session = 20 } }, panes, sessions, local_host, "alpha", epochs_a)
assert(#rej_sess == 0, "session mismatch must not trigger epoch recovery")

-- 16. Sidebar expand first-frame live status via args[4] (expected_sid), with strict session isolation.
mock.reset()
mock.directories["/mock home/bots"] = { "alpha" }
mock.directories["/mock home/bots/alpha"] = { "SOUL.md", "bot.json" }
mock.files["/mock home/bots/alpha/SOUL.md"] = "# alpha"
mock.files["/mock home/bots/alpha/bot.json"] = "{}"
mock.kv["window_state:win-a"] = {
	session = 7,
	panels = {}, -- New pane 901 is NOT written yet (simulates panel.init racing open_sidebar).
	live = { { bot = "alpha", pane = 50, state = "working", cwd = "/w" } },
	nav = {},
	feishu = {},
}
local function panel_cx(pane_id: number): any
	return {
		pane = pane_id,
		cols = 42,
		render = function() end,
		focus = function() end,
	}
end
local prev_timer = timer_hook
timer_hook = function()
	return { cancel = function() end }
end
local s_fresh = panel.init(panel_cx(901), { "win-a", "team", nil, 7 }, nil)
assert(
	s_fresh.live["alpha"] ~= nil and s_fresh.live["alpha"][1].state == "working",
	"first frame must see live status via expected_sid"
)
assert(s_fresh.initial_sid == 7)
-- Real Tern cx:new_block stringifies args; decimal string "7" must work and invalid strings must be ignored.
local s_str = panel.init(panel_cx(905), { "win-a", "", "", "7" }, nil)
assert(
	s_str.live["alpha"] ~= nil and s_str.live["alpha"][1].state == "working",
	"first frame must accept stringified expected_sid from Tern new_block"
)
assert(s_str.initial_sid == 7)
local s_bad = panel.init(panel_cx(906), { "win-a", "", "", "7abc" }, nil)
assert(next(s_bad.live) == nil and s_bad.initial_sid == nil, "invalid string args[4] must be ignored")
-- Cross-session isolation: when window snapshot belongs to session 99 ~= expected_sid 7, stay empty.
mock.kv["window_state:win-b"] = {
	session = 99,
	panels = {},
	live = { { bot = "alpha", pane = 60, state = "working", cwd = "/w" } },
	nav = {},
	feishu = {},
}
local s_iso = panel.init(panel_cx(902), { "win-b", "team", nil, 7 }, nil)
assert(next(s_iso.live) == nil, "expected_sid must never leak a different session's live state")
-- Restored panel (saved ~= nil) ignores args[4].
local s_restored = panel.init(panel_cx(903), { "win-a", "team", nil, 7 }, { source = "team" })
assert(next(s_restored.live) == nil, "restored panel must ignore args[4] when panel mapping is absent")
-- Legacy panel without args[4] keeps existing behavior.
local s_legacy = panel.init(panel_cx(904), { "win-a", "team", nil }, nil)
assert(next(s_legacy.live) == nil, "legacy panel without args[4] must not guess session")
-- Once authoritative raw.panels[pane] appears, initial_sid/initial_window are cleared and never resurrect on later removal.
-- First verify an event from another window (even same session!) never rewrites s.window or leaks data.
mock.kv["window_state:win-other"] = {
	session = 7,
	panels = {},
	live = { { bot = "alpha", pane = 777, state = "working", cwd = "/other" } },
	nav = { { id = 9, title = "other", active = true, panes = { { pane = 777, title = "other" } } } },
	focused_pane = 777,
	feishu = {},
}
panel.event(s_fresh, { ev = "action", act = "window-state-changed", value = "win-other" }, panel_cx(901))
assert(s_fresh.window == "win-a", "event from another window without authoritative mapping must not rewrite s.window")
assert(s_fresh.focused_pane ~= 777, "must not leak other window focus")
mock.kv["window_state:win-a"].live = {}
mock.kv["window_state:win-a"].focused_pane = nil
panel.event(s_fresh, { ev = "action", act = "window-state-changed", value = "win-a" }, panel_cx(901))
assert(s_fresh.focused_pane ~= 777 and s_fresh.window == "win-a")

-- Authoritative mapping found via stored_keys() (both event path and from_event == nil discovery poll) clears initial_window / initial_sid.
mock.kv["window_state:win-a"].live = { { bot = "alpha", pane = 50, state = "working", cwd = "/w" } }
local s_disc = panel.init(panel_cx(907), { "win-miss", "", "", "7" }, nil)
assert(s_disc.initial_window == "win-miss" and s_disc.initial_sid == 7)
mock.kv["window_state:win-a"].panels["907"] = 7
mock.files["/mock data/kv.json"] = mock.encode({ ["window_state:win-a"] = mock.kv["window_state:win-a"] })
panel.event(s_disc, { ev = "action", act = "window-state-changed", value = "win-a" }, panel_cx(907))
assert(
	s_disc.initial_sid == nil and s_disc.initial_window == nil,
	"stored/authoritative mapping must clear initial_sid"
)
mock.kv["window_state:win-a"].panels["907"] = nil
panel.event(s_disc, { ev = "action", act = "window-state-changed", value = "win-a" }, panel_cx(907))
assert(next(s_disc.live) == nil, "removed panel mapping must not resurrect cleared initial_sid")

-- Exercise the from_event == nil stored_keys() discovery branch via panel's timer tick.
local tick_fn: (() -> ())? = nil
local fake_now_fold = 0
now_hook = function(): number return fake_now_fold end
timer_hook = function(_ms: number, fn: () -> ())
	tick_fn = fn
	return { cancel = function() end }
end
pane_list_hook = function() return { { pane = 908 } } end
mock.files["/mock data/kv.json"] = mock.encode({})
local s_poll = panel.init(panel_cx(908), { "win-miss", "", "", "7" }, nil)
assert(s_poll.initial_window == "win-miss" and s_poll.initial_sid == 7)
assert(next(s_poll.live) == nil and tick_fn ~= nil)
mock.kv["window_state:win-a"].panels["908"] = 7
mock.files["/mock data/kv.json"] = mock.encode({ ["window_state:win-a"] = mock.kv["window_state:win-a"] })
fake_now_fold = 20000
local run_tick = tick_fn :: () -> ()
run_tick()
assert(
	s_poll.window == "win-a" and s_poll.initial_window == nil and s_poll.initial_sid == nil,
	"from_event == nil stored_keys() discovery must bind authoritative window and clear initial fallback"
)
assert(s_poll.live["alpha"] ~= nil and s_poll.live["alpha"][1].state == "working")
mock.kv["window_state:win-a"].panels["908"] = nil
local run_tick2 = tick_fn :: () -> ()
run_tick2()
assert(next(s_poll.live) == nil, "removed mapping after stored_keys() discovery must not resurrect initial_sid")
pane_list_hook = nil
now_hook = nil
timer_hook = function()
	return { cancel = function() end }
end

-- Authoritative mapping on s_fresh clears initial_sid/initial_window.
mock.kv["window_state:win-a"].panels["901"] = 7
panel.event(s_fresh, { ev = "action", act = "window-state-changed", value = "win-a" }, panel_cx(901))
assert(
	s_fresh.initial_sid == nil and s_fresh.initial_window == nil,
	"authoritative panel mapping must clear initial_sid"
)
mock.kv["window_state:win-a"].panels["901"] = nil
panel.event(s_fresh, { ev = "action", act = "window-state-changed", value = "win-a" }, panel_cx(901))
assert(next(s_fresh.live) == nil, "removed panel mapping must not resurrect cleared initial_sid")

-- 17. Dispatch tree stem propagation: parent(working) -> child1(idle) -> child2(working)
-- child1's vertical stem carries stem-flow (without lighting its horizontal arm); child2 keeps last + flow.
mock.kv["window_state:win-tree"] = {
	session = 1,
	panels = { ["910"] = 1 },
	live = {
		{ bot = "alpha", pane = 1, state = "working", cwd = "/w" },
		{ bot = "alpha", pane = 2, state = "idle", cwd = "/w" },
		{ bot = "alpha", pane = 3, state = "working", cwd = "/w" },
	},
	nav = {
		{
			id = 1,
			title = "Main",
			active = true,
			panes = {
				{ pane = 1, bot = "alpha", state = "working", title = "嘎子", cwd = "/w" },
				{ pane = 2, bot = "alpha", state = "idle", title = "铁柱", cwd = "/w", parent = 1 },
				{ pane = 3, bot = "alpha", state = "working", title = "翠花", cwd = "/w", parent = 1 },
			},
		},
	},
	feishu = {},
}
local s_tree = panel.init(panel_cx(910), { "win-tree", "team", "", "1" }, nil)
local tree_view = panel.view(s_tree, panel_cx(910))
local found_classes: { [string]: string } = {}
local function walk_view(node: any)
	if type(node) ~= "table" then return end
	local props = if type(node.props) == "table" then node.props else nil
	if props and type(props.key) == "string" and props.key:match("^navw:") and type(node.children) == "table" then
		for _, ch in ipairs(node.children) do
			local cprops = if type(ch) == "table" and type(ch.props) == "table" then ch.props else nil
			if cprops and cprops.key == "arm" and type(cprops.class) == "string" then
				found_classes[props.key] = cprops.class
			end
		end
	end
	for _, v in node do
		if type(v) == "table" then walk_view(v) end
	end
end
walk_view(tree_view)
assert(found_classes["navw:2"] ~= nil, "expected navw:2 arm class")
assert(found_classes["navw:2"]:find("stem%-flow") ~= nil, "idle sibling above working sibling must carry stem-flow")
assert(found_classes["navw:2"]:find(" flow") == nil, "idle sibling arm must NOT carry flow class")
assert(
	found_classes["navw:3"] ~= nil
		and found_classes["navw:3"]:find("last") ~= nil
		and found_classes["navw:3"]:find(" flow") ~= nil
)
timer_hook = prev_timer

print("activity_fold tests: epoch continuity, host invalidation, rail resync, L2 recovery, expand, tree stems OK")
