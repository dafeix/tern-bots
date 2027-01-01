--!nonstrict
-- Verifies that profile writes wait for Tern 1.0.8 Awaitable fs.write / fs.remove
-- settlement before readback verification, subsequent steps, journal removal, and completion.
local mock: any = require("./mock_tern")

local next_op_id = 0
local next_cx_id = 0
local pending: { { kind: string, path: string, flush: () -> (string?, any?), cb: ((any?, string?, any?) -> ())? } } = {}
local events: { string } = {}
local write_errors: { [string]: string } = {}
local remove_errors: { [string]: string } = {}

local function fresh_cx(): any
	next_cx_id += 1
	return { cx_id = next_cx_id }
end

local function enqueue(kind: string, path: string, flush: () -> (string?, any?)): any
	next_op_id += 1
	local op = {
		kind = kind,
		path = path,
		flush = flush,
		cb = nil,
		id = next_op_id,
	}
	table.insert(events, kind .. ":start:" .. path)
	table.insert(pending, op)
	return {
		kind = kind,
		id = op.id,
		next = function(_self: any, fn: (any?, string?, any?) -> ())
			assert(op.cb == nil, "duplicate :next registration for " .. path)
			op.cb = fn
		end,
	}
end

local function flush_one(): boolean
	local op = table.remove(pending, 1)
	if not op then return false end
	local err, cx = op.flush()
	table.insert(events, op.kind .. ":commit:" .. op.path)
	if op.cb then op.cb(nil, err, cx) end
	return true
end

local function flush_all(limit: number?)
	local max_steps = limit or 64
	local steps = 0
	while #pending > 0 do
		steps += 1
		assert(steps <= max_steps, "async mock exceeded flush step limit")
		flush_one()
	end
end

local orig_read = mock.api.fs.read
mock.api.fs.read = function(path: string, max_bytes: number?): string
	table.insert(events, "read:" .. path)
	return orig_read(path, max_bytes)
end
mock.api.fs.write = function(path: string, value: string): any
	return enqueue("write", path, function()
		local err = write_errors[path]
		if err then return err, fresh_cx() end
		local limit = mock.write_failures[path]
		mock.files[path] = if limit then string.sub(value, 1, limit) else value
		return nil, fresh_cx()
	end)
end
mock.api.fs.remove = function(path: string): any
	return enqueue("remove", path, function()
		local err = remove_errors[path]
		if err then return err, fresh_cx() end
		mock.files[path], mock.directories[path] = nil, nil
		return nil, fresh_cx()
	end)
end

mock.api.ui = {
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
mock.api.pane = { list = function() return {} end }
mock.api.timer = mock.api.timer or function(_ms: number, _fn: () -> ()) end

-- selene: allow(incorrect_standard_library_use)
-- luau-analyze: ignore BuiltinGlobalWrite
tern = mock.api

local bots = require("../lib/bots")
local panel = require("../blocks/panel")
local profiles = require("../lib/profiles")
local tf = require("../lib/textfield")

local ROOT = "/mock home/bots"
local PROFILES_FILE = ROOT .. "/profiles.json"
local PROFILES_JOURNAL = ROOT .. "/.profiles.json.journal"
local passed = 0

local function seed_store(active: string?)
	mock.reset()
	table.clear(pending)
	table.clear(events)
	table.clear(write_errors)
	table.clear(remove_errors)
	next_op_id = 0
	next_cx_id = 0

	mock.directories[ROOT] = { "铁柱" }
	mock.directories[ROOT .. "/铁柱"] = { "SOUL.md", "MEMORY.md", "bot.json" }
	mock.files[ROOT .. "/铁柱/SOUL.md"] = "# 铁柱\n实现"
	mock.files[ROOT .. "/铁柱/MEMORY.md"] = "# Memory\n"
	mock.files[ROOT .. "/铁柱/bot.json"] = mock.encode({
		name = "铁柱",
		agent = "omp",
		model = "gw/raw",
		role = "实现",
	}) .. "\n"

	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = active,
		order = { "p1", "p2" },
		profiles = {
			p1 = { name = "预设一", defaults = { agent = "omp", model = "gw1/m1" } },
			p2 = { name = "预设二", defaults = { agent = "agy", model = "gw2/m2" } },
		},
	}) .. "\n"
end

local function test(name: string, run: () -> ())
	seed_store("p1")
	local ok, why = pcall(run)
	assert(ok, name .. ": " .. tostring(why))
	passed += 1
	print("ok - " .. name)
end

test("use_profile waits for async fs.write and fs.remove before readback and completion", function()
	local sig_before = profiles.signature(ROOT)
	local done = false
	local got_res: any = nil
	local got_err: string? = nil
	local got_cx: any = nil

	bots.use_profile("p2", function(res, err, cx)
		done = true
		got_res = res
		got_err = err
		got_cx = cx
	end)

	-- Only the journal write has been scheduled; nothing has committed or been read back yet.
	assert(not done, "callback must not fire before async writes settle")
	assert(#pending == 1 and pending[1].kind == "write" and pending[1].path == PROFILES_JOURNAL)
	assert(mock.files[PROFILES_JOURNAL] == nil, "journal write must be deferred")

	-- Step 1: commit journal write -> readback verifies journal -> main write scheduled.
	assert(flush_one())
	assert(not done)
	assert(mock.files[PROFILES_JOURNAL] ~= nil)
	assert(#pending == 1 and pending[1].kind == "write" and pending[1].path == PROFILES_FILE)
	assert(string.find(mock.files[PROFILES_FILE], '"active":"p1"', 1, true) ~= nil, "main must still hold old value")

	-- Step 2: commit main write -> readback verifies main -> journal remove scheduled.
	assert(flush_one())
	assert(not done)
	assert(string.find(mock.files[PROFILES_FILE], '"active":"p2"', 1, true) ~= nil)
	assert(#pending == 1 and pending[1].kind == "remove" and pending[1].path == PROFILES_JOURNAL)
	assert(mock.files[PROFILES_JOURNAL] ~= nil, "journal must remain until remove settles")

	-- Step 3: commit journal remove -> completion fires with fresh cx.
	assert(flush_one())
	assert(done, "callback must fire after journal remove settles")
	assert(got_err == nil, "unexpected error: " .. tostring(got_err))
	assert(got_res and got_res.active and got_res.active.id == "p2")
	assert(got_cx and got_cx.cx_id == 3, "callback must receive the latest fresh cx")
	assert(mock.files[PROFILES_JOURNAL] == nil)
	assert(profiles.signature(ROOT) ~= sig_before)
end)

test("recovery order waits for each step: recovery -> journal -> main -> remove journal", function()
	local recovery_raw = mock.files[PROFILES_FILE]
	mock.files[PROFILES_FILE] = nil
	mock.files[PROFILES_JOURNAL] = recovery_raw
	table.clear(events)

	local done = false
	local got_err: string? = nil
	bots.use_profile("p2", function(_res, err)
		done = true
		got_err = err
	end)

	assert(not done)
	assert(#pending == 1 and pending[1].kind == "write" and pending[1].path == PROFILES_FILE)
	flush_all()
	assert(done and got_err == nil)
	assert(mock.files[PROFILES_JOURNAL] == nil)
	assert(string.find(mock.files[PROFILES_FILE], '"active":"p2"', 1, true) ~= nil)

	-- Verify exact write -> commit -> readback sequence for recovery, journal, main, then remove.
	local expected = {
		"write:start:" .. PROFILES_FILE,
		"write:commit:" .. PROFILES_FILE,
		"read:" .. PROFILES_FILE,
		"write:start:" .. PROFILES_JOURNAL,
		"write:commit:" .. PROFILES_JOURNAL,
		"read:" .. PROFILES_JOURNAL,
		"write:start:" .. PROFILES_FILE,
		"write:commit:" .. PROFILES_FILE,
		"read:" .. PROFILES_FILE,
		"remove:start:" .. PROFILES_JOURNAL,
		"remove:commit:" .. PROFILES_JOURNAL,
	}
	local idx = 1
	for _, ev in events do
		if ev == expected[idx] then
			idx += 1
		end
	end
	assert(idx == #expected + 1, "sequence mismatch; got: " .. table.concat(events, " -> "))
end)

test("save_profile and delete_profile settle after async writes and journal removal", function()
	local saved_id: string? = nil
	local save_err: string? = nil
	bots.save_profile("p3", "预设三", "备注", true, function(id, active_p, _soft, err)
		assert(err == nil and active_p and active_p.id == "p3")
		saved_id = id
		save_err = err
	end)
	assert(saved_id == nil and #pending == 1)
	flush_all()
	assert(saved_id == "p3" and save_err == nil)
	assert(mock.files[PROFILES_JOURNAL] == nil)

	local deleted = false
	local del_err: string? = nil
	bots.delete_profile("p3", function(st, err)
		deleted = true
		del_err = err
		assert(st and st.active == nil and st.profiles.p3 == nil)
	end)
	assert(not deleted and #pending == 1)
	flush_all()
	assert(deleted and del_err == nil)
	assert(mock.files[PROFILES_JOURNAL] == nil)
end)

test("write_json_async routes model keys through async profile write", function()
	local ok_res: boolean? = nil
	local err_res: string? = nil
	bots.write_json_async("铁柱", { model = "gw2/custom" }, function(ok, err)
		ok_res = ok
		err_res = err
	end)
	assert(ok_res == nil and #pending == 1)
	flush_all()
	assert(ok_res == true and err_res == nil)
	assert(mock.files[PROFILES_JOURNAL] == nil)
	assert(bots.read_json("铁柱").model == "gw2/custom")
	assert(bots.read_raw_json("铁柱").model == "gw/raw")
end)

test("journal write error aborts before touching main; main mismatch preserves journal", function()
	local before = mock.files[PROFILES_FILE]
	write_errors[PROFILES_JOURNAL] = "disk full"
	local got_err: string? = nil
	bots.use_profile("p2", function(_res, err) got_err = err end)
	flush_all()
	assert(got_err ~= nil and string.find(got_err, "disk full", 1, true) ~= nil)
	assert(mock.files[PROFILES_FILE] == before)

	-- Main write truncates -> readback verification fails after settlement -> journal kept, no remove.
	write_errors[PROFILES_JOURNAL] = nil
	mock.write_failures[PROFILES_FILE] = 8
	got_err = nil
	table.clear(events)
	bots.use_profile("p2", function(_res, err) got_err = err end)
	flush_all()
	assert(got_err ~= nil and string.find(got_err, "预设写入校验失败：" .. PROFILES_FILE, 1, true) ~= nil)
	assert(mock.files[PROFILES_JOURNAL] ~= nil)
	for _, ev in events do
		assert(not string.find(ev, "^remove:start:"), "must not remove journal when main verification failed")
	end
end)

test("remove error after verified main write still completes cleanly", function()
	remove_errors[PROFILES_JOURNAL] = "busy"
	local done = false
	local got_err: string? = nil
	local got_res: any = nil
	local got_cx: any = nil
	bots.use_profile("p2", function(res, err, cx)
		done = true
		got_res = res
		got_err = err
		got_cx = cx
	end)
	flush_all()
	assert(done and got_err == nil)
	assert(got_res and got_res.active and got_res.active.id == "p2")
	assert(got_cx and got_cx.cx_id == 3)
end)

test("omitting callback with pending async fs.write raises instead of succeeding early", function()
	local ok, err = pcall(bots.use_profile, "p2")
	assert(not ok)
	assert(string.find(tostring(err), "异步文件系统需要传入回调", 1, true) ~= nil)
end)

test("overlapping overwrite p1 and delete p2 serialize through FIFO queue without losing p1 update", function()
	seed_store(nil)
	mock.files[ROOT .. "/铁柱/bot.json"] = mock.encode({
		name = "铁柱",
		agent = "omp",
		model = "gw-new/v2",
		role = "实现",
	}) .. "\n"

	local order: { string } = {}
	local save_err: string? = nil
	local del_err: string? = nil

	bots.save_profile("p1", "预设一-新", "updated", true, function(saved_id, _active, _soft, err)
		table.insert(order, "save:" .. tostring(saved_id))
		save_err = err
	end)
	-- While overwrite p1 is still waiting on its journal write, request deleting p2.
	assert(#pending == 1 and pending[1].kind == "write" and pending[1].path == PROFILES_JOURNAL)

	bots.delete_profile("p2", function(_st, err)
		table.insert(order, "delete:p2")
		del_err = err
	end)
	local pending_after_enqueue = #pending

	flush_all()

	assert(save_err == nil, "save failed: " .. tostring(save_err))
	assert(del_err == nil, "delete failed: " .. tostring(del_err))
	assert(order[1] == "save:p1" and order[2] == "delete:p2", "expected FIFO callback order")
	assert(mock.files[PROFILES_JOURNAL] == nil)

	local disk = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk.active == "p1", "expected p1 active, got " .. tostring(disk.active))
	assert(
		disk.profiles.p1 ~= nil and disk.profiles.p1.name == "预设一-新",
		"p1 overwrite must not be reverted by delete p2"
	)
	assert(
		disk.profiles.p1.overrides and disk.profiles.p1.overrides["铁柱"].model == "gw-new/v2",
		"p1 override must retain new model value"
	)
	assert(disk.profiles.p2 == nil, "p2 must be deleted")
	assert(
		pending_after_enqueue == 1,
		"second profile write must wait in queue until first finishes, got " .. tostring(pending_after_enqueue)
	)
end)

test("overlapping switch and save_profile / write_json_async read fresh store when turn arrives", function()
	local events_cb: { string } = {}
	local save_err: string? = nil
	local patch_err: string? = nil

	bots.use_profile("p2", function(_res, err)
		assert(err == nil)
		table.insert(events_cb, "use:p2")
	end)
	assert(#pending == 1)

	-- While active is still p1 on disk, queue save_profile and write_json_async.
	bots.save_profile("p3", "预设三", nil, false, function(saved_id, _active, _soft, err)
		save_err = err
		table.insert(events_cb, "save:" .. tostring(saved_id))
	end)
	bots.write_json_async("铁柱", { model = "gw2/patched" }, function(ok, err)
		assert(ok)
		patch_err = err
		table.insert(events_cb, "patch:铁柱")
	end)
	assert(#pending == 1, "queued save/patch must not start I/O while switch is in flight")

	flush_all()

	assert(save_err == nil, "save failed: " .. tostring(save_err))
	assert(patch_err == nil, "patch failed: " .. tostring(patch_err))
	assert(table.concat(events_cb, ",") == "use:p2,save:p3,patch:铁柱")

	local disk = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk.active == "p2")
	assert(
		disk.profiles.p3 and disk.profiles.p3.overrides["铁柱"].model == "gw2/m2",
		"save_profile must resolve snapshot against newly active p2, not stale p1"
	)
	assert(
		disk.profiles.p1.defaults.model == "gw1/m1" and disk.profiles.p1.overrides == nil,
		"p1 must remain untouched by write_json_async queued behind use_profile(p2)"
	)
	assert(
		disk.profiles.p2.overrides and disk.profiles.p2.overrides["铁柱"].model == "gw2/patched",
		"write_json_async must patch newly active p2"
	)
end)

test("queued task still runs after previous task fails or throws synchronously", function()
	-- Case 1: async journal write error on first task.
	write_errors[PROFILES_JOURNAL] = "disk full"
	local cb_order: { string } = {}
	local first_err: string? = nil
	local second_err: string? = nil

	bots.use_profile("p2", function(_res, err)
		first_err = err
		write_errors[PROFILES_JOURNAL] = nil
		table.insert(cb_order, "first")
	end)
	bots.delete_profile("p2", function(_st, err)
		second_err = err
		table.insert(cb_order, "second")
	end)
	flush_all()

	assert(first_err ~= nil and string.find(first_err, "disk full", 1, true) ~= nil)
	assert(second_err == nil, "second task must succeed after first fails: " .. tostring(second_err))
	assert(cb_order[1] == "first" and cb_order[2] == "second")
	local disk1 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk1.profiles.p2 == nil, "second task must have deleted p2")

	-- Case 2: synchronous throw inside first task's fs.read must still release the queue.
	seed_store("p1")
	local saved_read = mock.api.fs.read
	local throw_once = true
	mock.api.fs.read = function(path: string, max_bytes: number?): string
		if throw_once and path == PROFILES_FILE then
			throw_once = false
			error("sync read boom", 0)
		end
		return saved_read(path, max_bytes)
	end

	local sync_err: string? = nil
	local after_err: string? = nil
	local done2 = false
	bots.use_profile("p2", function(_res, err) sync_err = err end)
	bots.delete_profile("p2", function(_st, err)
		done2 = true
		after_err = err
	end)
	local ok_flush, flush_why = pcall(flush_all)
	mock.api.fs.read = saved_read
	assert(ok_flush, "flush failed: " .. tostring(flush_why))
	assert(sync_err ~= nil, "first task must report error when read fails")
	assert(done2 and after_err == nil, "second task must still run after sync error")
	local disk2 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk2.profiles.p2 == nil)

	-- Case 3: direct synchronous throw inside profiles.enqueue still releases the queue.
	seed_store("p1")
	local ran_after_throw = false
	local ok_enq, enq_err = pcall(function()
		profiles.enqueue(function() error("direct queue boom", 0) end)
	end)
	assert(not ok_enq and string.find(tostring(enq_err), "direct queue boom", 1, true) ~= nil)
	assert(not profiles.is_writing(), "queue must be released after direct sync throw")
	bots.delete_profile("p2", function(_st, err)
		assert(err == nil)
		ran_after_throw = true
	end)
	flush_all()
	assert(ran_after_throw)
	assert(mock.api.json.decode(mock.files[PROFILES_FILE]).profiles.p2 == nil)
end)

local function find_node(node: any, pred: (any) -> boolean): any?
	if type(node) ~= "table" then return nil end
	if pred(node) then return node end
	if type(node.children) == "table" then
		for _, child in node.children do
			local hit = find_node(child, pred)
			if hit then return hit end
		end
	end
	return nil
end

local function has_label(node: any, text: string): boolean
	return find_node(node, function(n) return n.props and n.props.text == text end) ~= nil
end

test("panel guards preset write actions while busy, disables buttons, and resets on failure or throw", function()
	local cx: any = {
		pane = 1,
		cols = 60,
		rows = 40,
		frame = function() end,
		render = function() end,
		toast = function() end,
	}
	local s: any = {
		alive = true,
		cx = cx,
		page = "team",
		window = "mock",
		live = {},
		bots = bots.list(),
		profiles = bots.profile_list(),
		active_profile = bots.active_profile(),
		avatar_cache = {},
		blobs = {},
		multi = {},
		feishu = { members = {}, selected = {}, filter = tf.new("") },
		query = tf.new(""),
		dialog = {
			kind = "profile-save",
			name = tf.new("预设三"),
			note = tf.new(""),
			rows = bots.resolve_profile_matrix(nil),
			err = nil,
		},
	}

	-- Double submit profile-save-go -> only one write starts; button is disabled while busy.
	panel.event(s, { ev = "action", act = "profile-save-go", window = "mock" }, cx)
	assert(s.profile_saving == true and s.dialog.saving == true)
	assert(#pending == 1)
	local busy_view = panel.view(s, cx)
	local save_btn = find_node(
		busy_view.layer,
		function(n) return n.tag == "button" and has_label(n, "保存并启用") end
	)
	assert(save_btn ~= nil and save_btn.props.actions == nil, "save button must be disabled while saving")
	panel.event(s, { ev = "action", act = "profile-save-go", window = "mock" }, cx)
	panel.event(s, { ev = "action", act = "profile-use", value = "p2", window = "mock" }, cx)
	assert(#pending == 1, "duplicate save and switch must be blocked while panel is busy")

	-- Async failure resets both flags.
	write_errors[PROFILES_JOURNAL] = "disk full"
	flush_all()
	assert(s.profile_saving == false and s.dialog.saving == false)
	assert(s.dialog.err ~= nil and string.find(s.dialog.err, "disk full", 1, true) ~= nil)
	write_errors[PROFILES_JOURNAL] = nil

	-- Synchronous throw from bots.use_profile resets busy flag too.
	local orig_use = bots.use_profile
	bots.use_profile = function() error("sync switch boom", 0) end
	panel.event(s, { ev = "action", act = "profile-use", value = "p2", window = "mock" }, cx)
	bots.use_profile = orig_use
	assert(s.profile_saving == false, "profile_saving must reset after synchronous throw")

	-- Manage overwrite/delete buttons disable while busy.
	s.dialog = {
		kind = "profile-manage",
		selected = "p1",
		rows = bots.resolve_profile_matrix("p1"),
		err = nil,
	}
	s.profile_saving = true
	local mgmt_view = panel.view(s, cx)
	local ow_btn = find_node(
		mgmt_view.layer,
		function(n) return n.tag == "button" and has_label(n, "用当前覆盖更新") end
	)
	local del_btn = find_node(mgmt_view.layer, function(n) return n.tag == "button" and has_label(n, "删除") end)
	assert(ow_btn ~= nil and ow_btn.props.actions == nil, "overwrite button must be disabled while busy")
	assert(del_btn ~= nil and del_btn.props.actions == nil, "delete button must be disabled while busy")
end)

local function make_panel(pane: number): (any, any, { { kind: string, title: string, body: string? } })
	local toasts: { { kind: string, title: string, body: string? } } = {}
	local cx: any = {
		pane = pane,
		cols = 60,
		rows = 40,
		frame = function() end,
		render = function() end,
		toast = function(_self: any, kind: string, title: string, body: string?)
			table.insert(toasts, { kind = kind, title = title, body = body })
		end,
	}
	local s: any = {
		alive = true,
		cx = cx,
		page = "team",
		window = "mock",
		live = {},
		bots = bots.list(),
		profiles = bots.profile_list(),
		active_profile = bots.active_profile(),
		avatar_cache = {},
		blobs = {},
		multi = {},
		feishu = { members = {}, selected = {}, filter = tf.new("") },
		query = tf.new(""),
	}
	return s, cx, toasts
end

test(
	"settings save queued under p1 behind switch to p2 reports conflict without modifying p1, p2, or bot.json",
	function()
		local orig_load_models = bots.load_models
		bots.load_models = function() end
		local ok_run, run_err = pcall(function()
			local sa, cx_a = make_panel(1)
			local sb, cx_b, toasts_b = make_panel(2)
			local bot_file = ROOT .. "/铁柱/bot.json"
			local bot_journal = ROOT .. "/铁柱/.bot.json.journal"

			-- Panel B opens settings while p1 is active.
			panel.event(sb, { ev = "action", act = "settings", value = "铁柱", window = "mock" }, cx_b)
			assert(sb.dialog and sb.dialog.kind == "settings" and sb.dialog.original_profile_id == "p1")
			sb.dialog.model = tf.new("gw1/stale-from-p1")

			-- Panel A starts switching to p2; disk still holds p1 because journal write is deferred.
			panel.event(sa, { ev = "action", act = "profile-use", value = "p2", window = "mock" }, cx_a)
			assert(sa.profile_saving == true and not sb.profile_saving)
			assert(#pending == 1 and pending[1].path == PROFILES_JOURNAL)
			assert(string.find(mock.files[PROFILES_FILE], '"active":"p1"', 1, true) ~= nil)

			-- Panel B submits settings: pre-enqueue check sees p1 and queues the write behind Panel A's switch.
			panel.event(sb, { ev = "action", act = "dlg-save-settings", window = "mock" }, cx_b)
			assert(sb.profile_saving == true and sb.dialog.saving == true)
			assert(#pending == 1, "settings save must wait behind in-flight profile switch")

			flush_all()

			assert(sb.profile_saving == false and sb.dialog and sb.dialog.saving == false)
			assert(sb.dialog.kind == "settings", "conflicted settings dialog must stay open")
			local saw_error = false
			for _, t in toasts_b do
				assert(t.title ~= "已保存配置", "stale settings save must not report success")
				if t.kind == "error" and string.find(t.body or "", "预设或设置已被修改", 1, true) ~= nil then
					saw_error = true
				end
			end
			assert(saw_error, "expected conflict error toast on panel B")

			local disk = mock.api.json.decode(mock.files[PROFILES_FILE])
			assert(disk.active == "p2", "switch to p2 must remain committed")
			assert(
				disk.profiles.p1.defaults.model == "gw1/m1" and disk.profiles.p1.overrides == nil,
				"p1 must not be modified by stale settings save"
			)
			assert(
				disk.profiles.p2.defaults.model == "gw2/m2" and disk.profiles.p2.overrides == nil,
				"p2 must not be modified by stale settings save"
			)
			local raw_bot = mock.api.json.decode(mock.files[bot_file])
			assert(raw_bot.model == "gw/raw" and raw_bot.watchFailures == nil, "bot.json must not be modified")
			assert(mock.files[PROFILES_JOURNAL] == nil and mock.files[bot_journal] == nil, "no journal left behind")
		end)
		bots.load_models = orig_load_models
		assert(ok_run, tostring(run_err))
	end
)

test("write_json_async guard preserves three-state profile id semantics inside queue slot", function()
	local bot_file = ROOT .. "/铁柱/bot.json"
	local bot_journal = ROOT .. "/铁柱/.bot.json.journal"

	-- Case 1: expected_profile_id == nil (read failure when dialog opened) is rejected even when active is none.
	seed_store(nil)
	local orig_none = bots.read_json("铁柱")
	local ok1: boolean? = nil
	local err1: string? = nil
	bots.write_json_async("铁柱", { model = "gw/blocked" }, function(ok, err)
		ok1 = ok
		err1 = err
	end, {
		expected_profile_id = nil,
		original_json = orig_none,
	})
	flush_all()
	assert(
		ok1 == false and err1 ~= nil and string.find(err1, "无法确认当前预设", 1, true) ~= nil,
		"nil expected_profile_id must be rejected with clear error, got " .. tostring(err1)
	)
	assert(mock.api.json.decode(mock.files[bot_file]).model == "gw/raw")
	assert(mock.files[PROFILES_JOURNAL] == nil and mock.files[bot_journal] == nil)

	-- Case 2: panel opening settings while profiles.json read fails records nil (not false).
	local orig_load_models = bots.load_models
	bots.load_models = function() end
	local saved_profiles = mock.files[PROFILES_FILE]
	mock.files[PROFILES_FILE] = "{broken json"
	local sb, cx_b = make_panel(2)
	local ok_open, open_err = pcall(
		function() panel.event(sb, { ev = "action", act = "settings", value = "铁柱", window = "mock" }, cx_b) end
	)
	mock.files[PROFILES_FILE] = saved_profiles
	bots.load_models = orig_load_models
	assert(ok_open, tostring(open_err))
	assert(
		sb.dialog and sb.dialog.original_profile_id == nil,
		"open_settings_dialog must record nil when profiles.json read fails, got "
			.. tostring(sb.dialog and sb.dialog.original_profile_id)
	)

	-- Case 3: explicit none (false) queued behind use_profile(p1) rejects once p1 activates.
	seed_store(nil)
	local orig_false = bots.read_json("铁柱")
	bots.use_profile("p1", function(_res, err) assert(err == nil) end)
	local ok3: boolean? = nil
	local err3: string? = nil
	bots.write_json_async("铁柱", { model = "gw/from-none" }, function(ok, err)
		ok3 = ok
		err3 = err
	end, {
		expected_profile_id = false,
		original_json = orig_false,
	})
	flush_all()
	assert(ok3 == false and err3 ~= nil and string.find(err3, "预设或设置已被修改", 1, true) ~= nil)
	local disk3 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk3.active == "p1" and disk3.profiles.p1.overrides == nil)
	assert(mock.api.json.decode(mock.files[bot_file]).model == "gw/raw")

	-- Case 4: concrete id ("p1") queued behind use_profile(nil) rejects once active becomes none (false).
	seed_store("p1")
	local orig_p1 = bots.read_json("铁柱")
	bots.use_profile(nil, function(_res, err) assert(err == nil) end)
	local ok4: boolean? = nil
	local err4: string? = nil
	bots.write_json_async("铁柱", { model = "gw1/from-p1" }, function(ok, err)
		ok4 = ok
		err4 = err
	end, {
		expected_profile_id = "p1",
		original_json = orig_p1,
	})
	flush_all()
	assert(ok4 == false and err4 ~= nil and string.find(err4, "预设或设置已被修改", 1, true) ~= nil)
	local disk4 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk4.active == nil and disk4.profiles.p1.overrides == nil)
	assert(mock.api.json.decode(mock.files[bot_file]).model == "gw/raw")
end)

test("write_json_async guard rejects stale field values and permission fields inside queue slot", function()
	local bot_file = ROOT .. "/铁柱/bot.json"
	local bot_journal = ROOT .. "/铁柱/.bot.json.journal"

	-- Case 1: same profile p1 stays active, but another queued task changed model first.
	seed_store("p1")
	local orig_p1 = bots.read_json("铁柱")
	bots.write_json_async("铁柱", { model = "gw1/newer" }, function(ok, err) assert(ok and err == nil) end)
	local ok1: boolean? = nil
	local err1: string? = nil
	bots.write_json_async("铁柱", { model = "gw1/stale", watchFailures = true }, function(ok, err)
		ok1 = ok
		err1 = err
	end, {
		expected_profile_id = "p1",
		original_json = orig_p1,
	})
	flush_all()
	assert(ok1 == false and err1 ~= nil and string.find(err1, "预设或设置已被修改", 1, true) ~= nil)
	local disk1 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk1.profiles.p1.overrides["铁柱"].model == "gw1/newer")
	local raw1 = mock.api.json.decode(mock.files[bot_file])
	assert(raw1.watchFailures == nil, "bot.json must not be written when guard rejects")
	assert(mock.files[PROFILES_JOURNAL] == nil and mock.files[bot_journal] == nil)

	-- Case 2: permission field changed while queued (even when not in patch).
	seed_store("p1")
	local orig_perm = bots.read_json("铁柱")
	bots.use_profile("p1", function(_res, err)
		assert(err == nil)
		mock.files[bot_file] = mock.encode({
			name = "铁柱",
			agent = "omp",
			model = "gw/raw",
			role = "实现",
			readOnly = true,
		}) .. "\n"
	end)
	local ok2: boolean? = nil
	local err2: string? = nil
	bots.write_json_async("铁柱", { model = "gw1/after-perm" }, function(ok, err)
		ok2 = ok
		err2 = err
	end, {
		expected_profile_id = "p1",
		original_json = orig_perm,
		permission_fields = { "agent", "readOnly", "mcps", "addDirs", "dispatchAllow", "skills" },
	})
	flush_all()
	assert(ok2 == false and err2 ~= nil and string.find(err2, "权限配置已被修改", 1, true) ~= nil)
	local disk2 = mock.api.json.decode(mock.files[PROFILES_FILE])
	assert(disk2.profiles.p1.overrides == nil)
	assert(mock.api.json.decode(mock.files[bot_file]).readOnly == true)
	assert(mock.files[PROFILES_JOURNAL] == nil and mock.files[bot_journal] == nil)
end)

print("profiles_async_write_test: " .. tostring(passed) .. " passed")
