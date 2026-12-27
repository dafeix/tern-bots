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
assert(policy.can_gc_idle(base_live, base_meta, 4600, 3600, 99, nil), "parked idle dispatch past TTL is GC-eligible")
assert(not policy.can_gc_idle(base_live, base_meta, 4599, 3600, 99, nil), "below TTL is not GC-eligible")
assert(
	policy.can_gc_idle(base_live, base_meta, 1005, 0, 99, "铁柱"),
	"idle_sec=0 with matching bot filter GC-eligible"
)
assert(not policy.can_gc_idle(base_live, base_meta, 1005, 0, 99, "翠花"), "mismatched bot filter skipped")
assert(not policy.can_gc_idle(base_live, base_meta, 9999, 3600, 42, nil), "focused pane never GC'd")
local manual_meta = table.clone(base_meta)
manual_meta.dispatch = false
assert(not policy.can_gc_idle(base_live, manual_meta, 9999, 0, 99, nil), "non-dispatch pane never GC'd")
local unparked_live = table.clone(base_live)
unparked_live.parked = false
assert(not policy.can_gc_idle(unparked_live, base_meta, 9999, 0, 99, nil), "visible unparked pane never GC'd")

-- explicit close validation
assert(policy.can_explicit_close(base_live, base_meta, 99, false), "idle dispatch pane can be explicitly closed")
assert(not policy.can_explicit_close(base_live, manual_meta, 99, true), "manual pane protected even with --force")
assert(not policy.can_explicit_close(base_live, base_meta, 42, true), "focused pane protected even with --force")
assert(not policy.can_explicit_close(working_live, base_meta, 99, false), "working pane blocked without --force")
assert(policy.can_explicit_close(working_live, base_meta, 99, true), "working dispatch pane allowed with --force")
local pinned_live = table.clone(base_live)
pinned_live.pinned = true
assert(not policy.can_explicit_close(pinned_live, base_meta, 99, true), "pinned pane protected even with --force")

print("PASS team session selection, ownership, wait, expiry, manual restore, pinning and batch isolation")
