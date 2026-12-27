local intercom = require("../lib/intercom")

local function assert_eq(got, want, label)
	if got ~= want then error(string.format("%s: got %q, want %q", label, tostring(got), tostring(want))) end
end

local function assert_true(cond, label)
	if not cond then error(label) end
end

-- preview truncates on UTF-8 boundaries and collapses whitespace
assert_eq(intercom.preview("  hello \n  world  ", 40), "hello world", "collapse whitespace")
local zh = "一二三四五六七八九十"
local truncated = intercom.preview(zh, 10)
assert_true(#truncated <= 13, "utf8 bounded preview")
assert_eq(string.sub(truncated, -3), "…", "ellipsis suffix")
assert_eq(truncated, "一二三…", "clean utf8 boundary")

-- thread ID validation blocks shell-unsafe characters
assert_true(intercom.is_valid_thread_id("ic12ab34"), "valid thread id")
assert_true(not intercom.is_valid_thread_id("bad id"), "reject whitespace thread id")
assert_true(not intercom.is_valid_thread_id('x";rm -rf /'), "reject punctuation thread id")

-- pick_target enforces same-tab by default, rejects parked/dispatch/self, prefers idle non-busy
local peers = {
	{ pane = 10, tab = 1, bot = "嘎子", state = "idle" },
	{ pane = 11, tab = 2, bot = "铁柱", state = "idle" },
	{ pane = 12, tab = 1, bot = "铁柱", state = "idle", busy = true },
	{ pane = 13, tab = 1, bot = "铁柱", state = "idle" },
	{ pane = 14, tab = 1, bot = "翠花", state = "idle", parked = true },
	{ pane = 15, tab = 1, bot = "老蔫", state = "idle", dispatch = true },
}
local picked, err = intercom.pick_target(peers, "铁柱", 10, 1)
assert_eq(err, nil, "pick_target ok")
assert_eq(picked and picked.pane, 13, "same tab idle non-busy preferred")

local _, self_err = intercom.pick_target(peers, "10", 10, 1)
assert_true(self_err ~= nil, "reject self pane")

local _, parked_err = intercom.pick_target(peers, "14", 10, 1)
assert_true(parked_err ~= nil, "reject parked pane")

local _, disp_err = intercom.pick_target(peers, "15", 10, 1)
assert_true(disp_err ~= nil, "reject background dispatch pane")

local _, miss_tab_err = intercom.pick_target(peers, "11", 10, 1)
assert_true(miss_tab_err ~= nil, "reject cross-tab pane by default")

local _, no_anchor_pane_err = intercom.pick_target(peers, "11", nil, nil, false)
assert_true(no_anchor_pane_err ~= nil, "reject numeric pane without anchor_tab unless cross-tab")

local cross_ok, cross_err = intercom.pick_target(peers, "11", 10, 1, true)
assert_eq(cross_err, nil, "allow explicit cross-tab pane")
assert_eq(cross_ok and cross_ok.pane, 11, "explicit cross-tab target")

local _, no_anchor_err = intercom.pick_target(peers, "铁柱", nil, nil, false)
assert_true(no_anchor_err ~= nil, "reject name lookup without anchor tab")

-- store: server-bound thread participants, hop guard, pair rate limit, session isolation
local store = intercom.new_store()
local ok, tid, hop, hop_err = store.check_hop(nil, "铁柱", "翠花", 12, 16, 1000)
assert_true(ok and hop_err == nil and hop == 1, "first hop allowed")
local req1 = store.record({
	session = 100,
	tab = 1,
	from_bot = "铁柱",
	from_pane = 12,
	to_bot = "翠花",
	to_pane = 16,
	thread_id = tid :: string,
	hop = 1,
	text = "第42行已修复",
	now_ms = 1000,
	ttl_ms = 18000,
})

-- unknown or non-participant thread ID is rejected
local unk_ok = store.check_hop("unknown1", "铁柱", "翠花", 12, 16, 1100)
assert_true(not unk_ok, "reject unknown thread id")
local intruder_ok = store.check_hop(tid, "栓子", "翠花", 19, 16, 1100)
assert_true(not intruder_ok, "reject non-participant pane")

-- session and multi-pane isolation: keys are per session+pane so same-name bots never overwrite
store.record({
	session = 200,
	tab = 9,
	from_bot = "铁柱",
	from_pane = 91,
	to_bot = "翠花",
	to_pane = 92,
	thread_id = "icsess2b",
	hop = 1,
	text = "other session",
	now_ms = 1500,
	ttl_ms = 18000,
})
store.record({
	session = 100,
	tab = 1,
	from_bot = "铁柱",
	from_pane = 112,
	to_bot = "老蔫",
	to_pane = 115,
	thread_id = "icpane2b",
	hop = 1,
	text = "second pane",
	now_ms = 1600,
	ttl_ms = 18000,
})
assert_eq(store.snapshot(2000, 200)["12"], nil, "session 100 pane hidden from session 200")
assert_eq(store.snapshot(2000, 200)["91"].dir, "out", "session 200 pane visible")
assert_eq(store.snapshot(2000, 100)["12"].dir, "out", "session 100 pane 12 preserved despite session 200 and pane 112")
assert_eq(store.snapshot(2000, 100)["112"].dir, "out", "session 100 pane 112 independently tracked")
assert_eq(store.snapshot(2000, 100)["16"].dir, "in", "receiver dir in in same session")

-- clear_request only removes matching request, never newer activity on same thread
local req2 = store.record({
	session = 100,
	tab = 1,
	from_bot = "翠花",
	from_pane = 16,
	to_bot = "铁柱",
	to_pane = 12,
	thread_id = tid :: string,
	hop = 2,
	text = "收到正在看",
	now_ms = 2000,
	ttl_ms = 60000,
})
store.clear_request(req1)
assert_eq(store.snapshot(2500, 100)["16"].req_id, req2, "newer request survives stale clear")
store.clear_request(req2)
assert_eq(store.snapshot(2500, 100)["16"], nil, "matching request cleared")

-- next_expiry returns earliest deadline across interleaved TTLs
local tstore = intercom.new_store()
local r_short = tstore.record({
	session = 100,
	tab = 1,
	from_bot = "嘎子",
	from_pane = 1,
	to_bot = "老蔫",
	to_pane = 2,
	thread_id = "icshort1",
	hop = 1,
	text = "short",
	now_ms = 3000,
	ttl_ms = 5000,
})
tstore.record({
	session = 100,
	tab = 1,
	from_bot = "二丫",
	from_pane = 3,
	to_bot = "顺子",
	to_pane = 4,
	thread_id = "iclong01",
	hop = 1,
	text = "long",
	now_ms = 3100,
	ttl_ms = 60000,
})
assert_eq(tstore.next_expiry(3200), 8000, "earliest expiry wins")
tstore.clear_request(r_short)
assert_eq(tstore.next_expiry(3200), 63100, "updates after clear")

-- hop guard blocks beyond MAX_HOPS
local h_ok, h_tid = store.check_hop(nil, "铁柱", "翠花", 22, 26, 10000)
assert_true(h_ok and h_tid ~= nil, "hop thread start")
store.record({
	session = 100,
	tab = 1,
	from_bot = "铁柱",
	from_pane = 22,
	to_bot = "翠花",
	to_pane = 26,
	thread_id = h_tid :: string,
	hop = 1,
	text = "m1",
	now_ms = 10000,
})
for h = 2, intercom.MAX_HOPS do
	local hok, _, next_h = store.check_hop(h_tid, "翠花", "铁柱", 26, 22, 10000 + h)
	assert_true(hok and next_h == h, "hop " .. tostring(h))
	store.record({
		session = 100,
		tab = 1,
		from_bot = "翠花",
		from_pane = 26,
		to_bot = "铁柱",
		to_pane = 22,
		thread_id = h_tid :: string,
		hop = h,
		text = "m" .. tostring(h),
		now_ms = 10000 + h,
	})
end
local blocked = store.check_hop(h_tid, "铁柱", "翠花", 22, 26, 11000)
assert_true(not blocked, "loop guard blocks beyond MAX_HOPS")

-- pair sliding-window limit stops rotating thread IDs
local pstore = intercom.new_store()
for i = 1, intercom.PAIR_MAX_MSGS do
	local pok, ptid, phop = pstore.check_hop(nil, "甲", "乙", 31, 32, 20000 + i)
	assert_true(pok and ptid ~= nil and phop == 1, "pair msg " .. tostring(i))
	pstore.record({
		session = 1,
		tab = 1,
		from_bot = "甲",
		from_pane = 31,
		to_bot = "乙",
		to_pane = 32,
		thread_id = ptid :: string,
		hop = 1,
		text = "spam",
		now_ms = 20000 + i,
	})
end
local spam_ok = pstore.check_hop(nil, "甲", "乙", 31, 32, 25000)
assert_true(not spam_ok, "pair window limiter blocks rotated thread spam")
local after_win = pstore.check_hop(nil, "甲", "乙", 31, 32, 20000 + intercom.PAIR_WINDOW_MS + 100)
assert_true(after_win, "pair window limiter resets after window")

-- format_message includes source header and reply hint for async say (with --cross-tab when needed)
local msg = intercom.format_message("铁柱", 17, "ic0001", 2, 8, "帮看 diff", false, false)
assert_true(string.find(msg, "来自 铁柱 %(pane 17%)", 1, false) ~= nil, "source header")
assert_true(string.find(msg, "botctl%.sh say 17", 1, false) ~= nil, "reply hint")
assert_true(string.find(msg, "--cross-tab", 1, true) == nil, "no cross-tab flag for same-tab")
local cmsg = intercom.format_message("铁柱", 17, "ic0001", 2, 8, "跨标签", false, true)
assert_true(string.find(cmsg, "--cross-tab", 1, true) ~= nil, "cross-tab reply hint includes flag")

-- collision-free new thread IDs even at identical timestamp
local col_store = intercom.new_store()
local _, id_a = col_store.check_hop(nil, "甲", "乙", 1, 2, 50000)
col_store.record({
	session = 1,
	tab = 1,
	from_bot = "甲",
	from_pane = 1,
	to_bot = "乙",
	to_pane = 2,
	thread_id = id_a :: string,
	hop = 1,
	text = "a",
	now_ms = 50000,
})
local _, id_b = col_store.check_hop(nil, "丙", "丁", 3, 4, 50000)
assert_true(id_a ~= id_b, "new thread ids never collide at same timestamp")

-- force an actual candidate ID collision to verify the retry loop
local retry_store = intercom.new_store()
local expected_first = intercom.new_thread_id(70000, 1)
retry_store.record({
	session = 1,
	tab = 1,
	from_bot = "甲",
	from_pane = 1,
	to_bot = "乙",
	to_pane = 2,
	thread_id = expected_first,
	hop = 1,
	text = "seed",
	now_ms = 70000,
})
local rok, retried_id = retry_store.check_hop(nil, "丙", "丁", 3, 4, 70000)
assert_true(rok and retried_id ~= nil and retried_id ~= expected_first, "retry loop skips colliding thread id")

-- family dispatch/parked peers (parent<->child and siblings) are allowed; unrelated background dispatch stays blocked
local family_peers = {
	{ pane = 100, tab = 1, bot = "嘎子", state = "working" },
	{ pane = 101, tab = 1, parent = 100, bot = "铁柱", state = "idle", dispatch = true, parked = true },
	{ pane = 102, tab = 1, parent = 100, bot = "翠花", state = "idle", dispatch = true, parked = true },
	{ pane = 201, tab = 2, parent = 200, bot = "老蔫", state = "idle", dispatch = true, parked = true },
}
local sib, sib_err = intercom.pick_target(family_peers, "翠花", 101, nil, false, 100)
assert_eq(sib_err, nil, "sibling dispatch intercom allowed")
assert_eq(sib and sib.pane, 102, "picked sibling Cuihua")
local child_from_parent, p_err = intercom.pick_target(family_peers, "铁柱", 100, 1, false, nil)
assert_eq(p_err, nil, "parent to child dispatch intercom allowed")
assert_eq(child_from_parent and child_from_parent.pane, 101, "picked child Tiezhu")
local parent_from_child, c_err = intercom.pick_target(family_peers, "嘎子", 101, nil, false, 100)
assert_eq(c_err, nil, "child to parent intercom allowed")
assert_eq(parent_from_child and parent_from_child.pane, 100, "picked parent Gazi")
local _, unrelated_err = intercom.pick_target(family_peers, "201", 101, nil, false, 100)
assert_true(unrelated_err ~= nil, "unrelated background dispatch still blocked")

print("intercom_test: ok")
