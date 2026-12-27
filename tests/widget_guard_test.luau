--!strict
local mock = require("./mock_tern")
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local state = require("../lib/window-state")

local passed = 0
local function test(name: string, fn: () -> ())
	mock.reset()
	local ok, err = pcall(fn)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

local function is_recent(f: any): boolean return type(f) == "table" and type(f.at) == "number" and f.at >= 1000 end

test("M1 background failure does not hijack active session and evictions clean buckets", function()
	local cache = state.new_widget_cache()
	local changed = state.widget_set_live(cache, 1, {
		{ pane = 10, bot = "铁柱", cwd = "/w", state = "idle" },
	}, true, is_recent)
	assert(changed == true)
	assert(cache.active_session == 1)

	-- Background session 2 emits a failure: must NOT switch active_session or report active change.
	local bg_changed =
		state.widget_set_failure(cache, 2, { pane = 20, line = "boom", status = 2, at = 2000 }, "翠花", is_recent)
	assert(bg_changed == false, "background failure must not mark active widget changed")
	assert(cache.active_session == 1, "active_session must stay on 1")
	local active_view = state.widget_view(cache, nil, is_recent)
	assert(active_view.session == 1 and active_view.fail == nil and #active_view.live == 1)

	-- Background session bucket itself holds the failure when explicitly queried.
	local s2_view = state.widget_view(cache, 2, is_recent)
	assert(s2_view.session == 2 and s2_view.fail ~= nil and s2_view.watcher == "翠花")

	-- Evicting a pane from non-active session 2 cleans that bucket without affecting active session 1.
	assert(
		state.widget_set_live(
			cache,
			2,
			{ { pane = 20, bot = "翠花", cwd = "/w2", state = "working" } },
			false,
			is_recent
		) == false
	)
	assert(state.widget_evict_pane(cache, 20, is_recent) == false)
	assert(#state.widget_view(cache, 2, is_recent).live == 0)
	assert(#state.widget_view(cache, 1, is_recent).live == 1)

	-- Evicting background session 2 removes the bucket entirely.
	assert(state.widget_evict_session(cache, 2, is_recent) == false)
	assert(cache.buckets["2"] == nil)
	assert(cache.active_session == 1)

	-- Evicting active session 1 removes bucket and clears active_session.
	assert(state.widget_evict_session(cache, 1, is_recent) == true)
	assert(cache.buckets["1"] == nil and cache.active_session == nil)
end)

test("M2 immutable unread patch and failure clear refresh independently of snapshot equality", function()
	local cache = state.new_widget_cache()
	local original_live = {
		{ pane = 10, bot = "铁柱", cwd = "/w", state = "idle", unread = nil },
	}
	local snapshot_live = state.clone_entries(original_live)
	local last_written_snapshot = { session = 1, live = snapshot_live }

	state.widget_set_live(cache, 1, original_live, true, is_recent)
	-- Patch unread only: must report active widget change and must NOT mutate snapshot_live.
	local unread_changed = state.widget_patch_pane(cache, 10, nil, "done", false, is_recent)
	assert(unread_changed == true, "only-unread change must trigger widget refresh")
	assert(last_written_snapshot.live[1].unread == nil, "shared snapshot entry must never be mutated")
	assert(state.widget_view(cache, nil, is_recent).live[1].unread == "done")

	local next_snapshot = {
		session = 1,
		live = state.clone_entries({ { pane = 10, bot = "铁柱", cwd = "/w", state = "idle", unread = "done" } }),
	}
	assert(state.equal(last_written_snapshot, next_snapshot) == false, "snapshot diff must detect unread change")

	-- Clearing unread only: also reports widget change.
	assert(state.widget_patch_pane(cache, 10, nil, nil, true, is_recent) == true)
	assert(state.widget_view(cache, nil, is_recent).live[1].unread == nil)

	-- Only failure cleared: reports widget change even though live snapshot is unchanged.
	assert(
		state.widget_set_failure(cache, 1, { pane = 11, line = "err", status = 1, at = 2000 }, "翠花", is_recent)
			== true
	)
	assert(state.widget_view(cache, nil, is_recent).fail ~= nil)
	assert(state.widget_set_failure(cache, 1, nil, nil, is_recent) == true)
	assert(state.widget_view(cache, nil, is_recent).fail == nil)
end)

test("M4 pick_attention_target skips focused waiting_input and picks next priority item", function()
	local list = {
		{ pane = 10, state = "waiting_input" },
		{ pane = 20, state = "idle", unread = "failed" },
		{ pane = 30, state = "idle", unread = "done" },
	}
	-- Focused on the only waiting_input pane: must NOT get stuck on pane 10!
	local target, reason = state.pick_attention_target(list, 10)
	assert(target ~= nil and target.pane == 20 and reason == nil)

	-- Focused on pane 20: jumps back to higher-priority pane 10.
	local t2, r2 = state.pick_attention_target(list, 20)
	assert(t2 ~= nil and t2.pane == 10 and r2 == nil)

	-- Only one attention item and it is focused: reports "current".
	local t3, r3 = state.pick_attention_target({ { pane = 10, state = "waiting_input" } }, 10)
	assert(t3 == nil and r3 == "current")

	-- No attention items: reports "none".
	local t4, r4 = state.pick_attention_target({ { pane = 10, state = "working" } }, 10)
	assert(t4 == nil and r4 == "none")
end)

test("M2 failure TTL expiration triggers widget refresh even when snapshot is unchanged", function()
	local now = 1000
	local ttl = 86400
	local function recent_at_now(f: any): boolean
		return type(f) == "table" and type(f.at) == "number" and (now - f.at) < ttl
	end

	local cache = state.new_widget_cache()
	local live = { { pane = 10, bot = "铁柱", cwd = "/w", state = "idle" } }
	assert(state.widget_set_live(cache, 1, live, true, recent_at_now) == true)

	-- Publish a non-expired failure and render it.
	assert(
		state.widget_set_failure(cache, 1, { pane = 11, line = "err", status = 1, at = now }, "翠花", recent_at_now)
			== true
	)
	local v1 = state.widget_view(cache, nil, recent_at_now)
	assert(v1.fail ~= nil and v1.watcher == "翠花")

	-- Advance clock past TTL with identical live snapshot; cleanup MUST report changed = true!
	now = now + ttl + 60
	local expired_changed = state.widget_set_failure(cache, 1, nil, nil, recent_at_now)
	assert(expired_changed == true, "crossing TTL expiry must trigger widget refresh")
	local v2 = state.widget_view(cache, nil, recent_at_now)
	assert(v2.fail == nil and v2.watcher == nil)

	-- Subsequent identical poll reports no change.
	assert(state.widget_set_live(cache, 1, live, true, recent_at_now) == false)
	assert(state.widget_set_failure(cache, 1, nil, nil, recent_at_now) == false)
end)

print("widget_guard tests: " .. tostring(passed) .. " passed")
