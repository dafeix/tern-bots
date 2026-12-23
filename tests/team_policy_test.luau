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
print("PASS team session selection, ownership, wait, expiry, manual restore, pinning and batch isolation")
