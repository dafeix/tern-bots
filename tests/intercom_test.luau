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

-- pick_target prefers same tab, idle over working, rejects self and parked
local peers = {
	{ pane = 10, tab = 1, bot = "嘎子", state = "idle" },
	{ pane = 11, tab = 2, bot = "铁柱", state = "idle" },
	{ pane = 12, tab = 1, bot = "铁柱", state = "working" },
	{ pane = 13, tab = 1, bot = "铁柱", state = "idle" },
	{ pane = 14, tab = 1, bot = "翠花", state = "idle", parked = true },
}
local picked, err = intercom.pick_target(peers, "铁柱", 10, 1)
assert_eq(err, nil, "pick_target ok")
assert_eq(picked and picked.pane, 13, "same tab idle preferred")

local _, self_err = intercom.pick_target(peers, "10", 10, 1)
assert_true(self_err ~= nil, "reject self pane")

local _, parked_err = intercom.pick_target(peers, "14", 10, 1)
assert_true(parked_err ~= nil, "reject parked pane")

local _, miss_tab_err = intercom.pick_target({
	{ pane = 10, tab = 1, bot = "嘎子", state = "idle" },
	{ pane = 20, tab = 2, bot = "栓子", state = "idle" },
}, "栓子", 10, 1)
assert_true(miss_tab_err ~= nil, "reject cross-tab name lookup")

local cross_by_pane, cross_err = intercom.pick_target({
	{ pane = 10, tab = 1, bot = "嘎子", state = "idle" },
	{ pane = 20, tab = 2, bot = "栓子", state = "idle" },
}, "20", 10, 1)
assert_eq(cross_err, nil, "explicit pane lookup ok")
assert_eq(cross_by_pane and cross_by_pane.pane, 20, "explicit pane target")

-- store: hop guard, reply recognition, activity TTL expiry
local store = intercom.new_store()
local ok, tid, hop, hop_err = store.check_hop(nil, "铁柱", "翠花", 1000)
assert_true(ok and hop_err == nil and hop == 1, "first hop allowed")
store.record({
	from_bot = "铁柱",
	from_pane = 12,
	to_bot = "翠花",
	to_pane = 15,
	thread_id = tid :: string,
	hop = 1,
	text = "第42行已修复",
	now_ms = 1000,
})
assert_true(store.is_reply(tid, "翠花", "铁柱", 1500), "thread reply recognized")
assert_true(not store.is_reply(tid, "翠花", "栓子", 1500), "non-participant rejected")

local snap = store.snapshot(2000)
assert_eq(snap["铁柱"].dir, "out", "sender dir out")
assert_eq(snap["铁柱"].peer, "翠花", "sender peer")
assert_eq(snap["翠花"].dir, "in", "receiver dir in")
assert_eq(snap["翠花"].peer, "铁柱", "receiver peer")

for h = 2, intercom.MAX_HOPS do
	local hok, _, next_h, herr = store.check_hop(tid, "翠花", "铁柱", 2000 + h)
	assert_true(hok and herr == nil and next_h == h, "hop " .. tostring(h))
	store.record({
		from_bot = "翠花",
		from_pane = 15,
		to_bot = "铁柱",
		to_pane = 12,
		thread_id = tid :: string,
		hop = h,
		text = "reply " .. tostring(h),
		now_ms = 2000 + h,
	})
end
local blocked, _, _, block_err = store.check_hop(tid, "铁柱", "翠花", 3000)
assert_true(not blocked and block_err ~= nil, "loop guard blocks beyond MAX_HOPS")

-- expiry clears activity cleanly
local after = store.snapshot(3000 + intercom.ACTIVITY_TTL_MS + 10)
assert_eq(after["铁柱"], nil, "expired sender cleared")
assert_eq(after["翠花"], nil, "expired receiver cleared")

-- clear_thread clears active animation immediately on timeout/abort
local c_ok, c_tid = store.check_hop(nil, "嘎子", "铁柱", 50000)
assert_true(c_ok and c_tid ~= nil, "clear thread created")
store.record({
	from_bot = "嘎子",
	from_pane = 1,
	to_bot = "铁柱",
	to_pane = 2,
	thread_id = c_tid :: string,
	hop = 1,
	text = "wait",
	now_ms = 50000,
	ttl_ms = 60000,
})
store.clear_thread(c_tid :: string)
local cleared = store.snapshot(50100)
assert_eq(cleared["嘎子"], nil, "clear_thread cleared sender")
assert_eq(cleared["铁柱"], nil, "clear_thread cleared receiver")

-- format_message includes source header and reply hint for async say
local msg = intercom.format_message("铁柱", 17, "ic0001", 2, 8, "帮看 diff", false)
assert_true(string.find(msg, "来自 铁柱 %(pane 17%)", 1, false) ~= nil, "source header")
assert_true(string.find(msg, "botctl%.sh say 17", 1, false) ~= nil, "reply hint")

print("intercom_test: ok")
