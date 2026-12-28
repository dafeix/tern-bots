--!strict
local mock = require("./mock_tern")
local api: any = table.clone(mock.api)
api.kv = {
	get = function(key: string) return mock.kv[key] end,
	set = function(key: string, value: any) mock.kv[key] = value end,
}
-- selene: allow(incorrect_standard_library_use)
tern = api
local activity = require("../blocks/activity-window")

activity.set_folded(7, "tasks")
activity.set_folded(9, "team", "Bot A")
activity.save_folds("alpha")

-- A different window can contain the same tab IDs without inheriting them.
activity.take_folds("beta", false)
activity.take_folds("beta", true)
assert(activity.folded(7) == nil and activity.folded(9) == nil)
activity.take_folds("alpha", true)
assert(activity.folded(7).page == "tasks" and activity.folded(9).bot == "Bot A")
assert(activity.folded(8) == nil, "reload must not create an intent for a never-opened tab")

-- Cold startup invalidates a handoff even if a zero timer read it first.
activity.take_folds("alpha", false)
assert(activity.folded(7) == nil, "a reused tab ID must not be folded on a fresh window")
activity.take_folds("alpha", true)
assert(activity.folded(9) == nil, "a handoff is consumed once")

print("activity_fold tests: reload preserves only explicit window-local folds; cold startup rejects reused tabs")
