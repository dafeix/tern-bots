--!nonstrict
-- Regression tests for profile switch propagation across panel instances, CLI, and dialogs.
-- Uses isolated mock FS/KV/timers; touches no real Tern windows or user config files.
local mock: any = require("./mock_tern")

local now_ms = 1_000_000
local timers: { { due: number, fn: () -> (), handle: any } } = {}
local panes: { { pane: number, title: string } } = {}

local function make_ui()
	local function node(kind: string, props: any, children: { any }?): any
		return { kind = kind, props = props or {}, children = children or {} }
	end
	return {
		el = node,
		node = node,
		button = function(text: string, props: any?): any
			local p = if type(props) == "table" then table.clone(props) else {}
			p.text = text
			return node("button", p, {})
		end,
		col = function(children: { any }, props: any?): any return node("col", props, children) end,
		row = function(children: { any }, props: any?): any return node("row", props, children) end,
	}
end

mock.api.now = function() return now_ms end
mock.api.ui = make_ui()
mock.api.runtime = { os = "macos" }
mock.api.kv.set = function(k: string, v: any)
	mock.kv[k] = v
	return true
end
mock.api.timer = function(ms: number, fn: () -> ())
	local handle = { cancelled = false }
	local entry = { due = now_ms + ms, fn = fn, handle = handle }
	function handle:cancel() self.cancelled = true end
	table.insert(timers, entry)
	return handle
end
mock.api.pane = {
	list = function() return panes end,
}
mock.api.process = {
	run = function(_argv, _opts, cb)
		if cb then cb({ status = 1, stdout = "", stderr = "mock" }) end
		return { next = function(_, _) end }
	end,
	spawn = function()
		return { write = function() end, kill = function() end }
	end,
}
mock.api.fs.stat = function(path: string)
	local raw = mock.files[path]
	if not raw then return nil end
	return { mtime = now_ms, size = #raw }
end

-- selene: allow(incorrect_standard_library_use)
-- luau-analyze: ignore BuiltinGlobalWrite
tern = mock.api

local bots = require("../lib/bots")
local profiles = require("../lib/profiles")
local panel = require("../blocks/panel")

local ROOT = "/mock home/bots"
local PROFILES_FILE = ROOT .. "/profiles.json"
local PROFILES_JOURNAL = ROOT .. "/.profiles.json.journal"
local passed = 0

local function add_bot(name: string, cfg: any)
	local dir = ROOT .. "/" .. name
	mock.directories[ROOT] = mock.directories[ROOT] or {}
	table.insert(mock.directories[ROOT], name)
	mock.directories[dir] = { "SOUL.md", "MEMORY.md", "bot.json" }
	mock.directories[dir .. "/memory"] = {}
	mock.directories[dir .. "/skills"] = {}
	mock.files[dir .. "/SOUL.md"] = "# " .. name .. "\n测试角色"
	mock.files[dir .. "/MEMORY.md"] = "# Memory\n"
	cfg.name = name
	mock.files[dir .. "/bot.json"] = mock.encode(cfg) .. "\n"
end

local function write_profiles(active: string?, include_p2: boolean?)
	local defs: { [string]: any } = {
		p1 = {
			name = "预设一",
			overrides = {
				["铁柱"] = { agent = "omp", model = "gw1/primary-1", fallbackModel = "gw1/backup-1" },
				["翠花"] = { agent = "omp", model = "gw1/rev-1", fallbackModel = "gw1/rev-fb-1" },
			},
		},
	}
	local order = { "p1" }
	if include_p2 ~= false then
		defs.p2 = {
			name = "预设二",
			overrides = {
				["铁柱"] = {
					agent = "agy",
					model = "gw2/primary-2",
					fallbackAgent = "omp",
					fallbackModel = "gw2/backup-2",
				},
				["翠花"] = { agent = "agy", model = "gw2/rev-2" },
			},
		}
		table.insert(order, "p2")
	end
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = active,
		order = order,
		profiles = defs,
	}) .. "\n"
end

local function make_cx(pane_id: number)
	local cx = {
		pane = pane_id,
		cols = 40,
		renders = 0,
		toasts = {},
		opened = {},
	}
	function cx:render()
		self.renders += 1
	end
	function cx:toast(kind, title, detail) table.insert(self.toasts, { kind = kind, title = title, detail = detail }) end
	function cx:open(url, opts) table.insert(self.opened, { url = url, opts = opts }) end
	function cx:frame(_) end
	return cx
end

local function advance_ms(delta: number)
	local target = now_ms + delta
	while true do
		local next_idx, next_due = nil, nil
		for i, t in timers do
			if not t.handle.cancelled and t.due <= target then
				if next_due == nil or t.due < next_due then
					next_idx, next_due = i, t.due
				end
			end
		end
		if not next_idx then break end
		local entry = table.remove(timers, next_idx)
		now_ms = entry.due
		entry.fn()
	end
	now_ms = target
end

local function bot_models(s: any, name: string): (string?, string?, string?)
	for _, m in s.bots do
		if m.name == name then return m.agent, m.model, m.fallback_model end
	end
	return nil, nil, nil
end

local function collect_texts(node: any, out: { string })
	if type(node) ~= "table" then return end
	if type(node.props) == "table" and type(node.props.text) == "string" then table.insert(out, node.props.text) end
	if type(node.children) == "table" then
		for _, c in node.children do
			collect_texts(c, out)
		end
	end
end

local function has_text(node: any, needle: string): boolean
	local out = {}
	collect_texts(node, out)
	for _, t in out do
		if string.find(t, needle, 1, true) then return true end
	end
	return false
end

local function has_menu_label(node: any, needle: string): boolean
	if type(node) ~= "table" then return false end
	if
		type(node.props) == "table"
		and type(node.props.actions) == "table"
		and type(node.props.actions.menu) == "table"
	then
		for _, item in node.props.actions.menu do
			if type(item.label) == "string" and string.find(item.label, needle, 1, true) then return true end
		end
	end
	if type(node.children) == "table" then
		for _, c in node.children do
			if has_menu_label(c, needle) then return true end
		end
	end
	return false
end

local function test(name: string, run: () -> ())
	mock.reset()
	table.clear(timers)
	table.clear(panes)
	now_ms = 1_000_000
	mock.directories[ROOT] = {}
	mock.directories[ROOT .. "/.jobs"] = {}
	add_bot("铁柱", {
		agent = "omp",
		model = "raw/impl-raw",
		fallbackModel = "raw/impl-fb-raw",
		role = "实现",
	})
	add_bot("翠花", {
		agent = "omp",
		model = "raw/rev-raw",
		fallbackModel = "raw/rev-fb-raw",
		readOnly = true,
		role = "审查",
	})
	write_profiles("p1", true)
	table.insert(panes, { pane = 101, title = "panel-a" })
	table.insert(panes, { pane = 102, title = "panel-b" })
	mock.kv["window_state:w1"] = {
		session = 1,
		panels = { ["101"] = 1 },
		live = {},
		intercom = {},
		nav = {},
		feishu = {},
	}
	mock.kv["window_state:w2"] = {
		session = 2,
		panels = { ["102"] = 2 },
		live = {},
		intercom = {},
		nav = {},
		feishu = {},
	}
	local ok, err = pcall(run)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

test("UI profile switch propagates to sibling panel within one tick and on window-state-changed", function()
	local cx_a = make_cx(101)
	local cx_b = make_cx(102)
	local sa = panel.init(cx_a, { "w1", "team", "铁柱" }, nil)
	local sb = panel.init(cx_b, { "w2", "team", "铁柱" }, nil)
	sb.expanded = "铁柱"
	sb.new_pick = { ["铁柱"] = true }

	local a0, m0, fb0 = bot_models(sa, "铁柱")
	assert(a0 == "omp" and m0 == "gw1/primary-1" and fb0 == "gw1/backup-1")

	-- Panel A switches profile to p2.
	panel.event(sa, { ev = "action", act = "profile-use", value = "p2", window = "w1" }, cx_a)
	local a1, m1, fb1 = bot_models(sa, "铁柱")
	assert(a1 == "agy" and m1 == "gw2/primary-2" and fb1 == "gw2/backup-2")
	assert(sa.active_profile and sa.active_profile.id == "p2")

	-- Data layer immediately reflects p2.
	local tz_meta = bots.get_meta("铁柱")
	assert(tz_meta.agent == "agy" and tz_meta.model == "gw2/primary-2" and tz_meta.fallback_model == "gw2/backup-2")
	local ch_meta = bots.get_meta("翠花")
	assert(ch_meta.agent == "agy" and ch_meta.model == "gw2/rev-2" and ch_meta.fallback_model == nil)

	-- Panel B refreshes immediately on window-state-changed without waiting 60s.
	local b_renders_before = cx_b.renders
	panel.event(sb, { ev = "action", act = "window-state-changed", value = "w2" }, cx_b)
	local b1, bm1, bfb1 = bot_models(sb, "铁柱")
	assert(b1 == "agy" and bm1 == "gw2/primary-2" and bfb1 == "gw2/backup-2")
	assert(sb.active_profile and sb.active_profile.id == "p2")
	assert(cx_b.renders == b_renders_before + 1)

	local view_b = panel.view(sb, cx_b)
	assert(has_text(view_b.main, "预设二"))
	assert(has_text(view_b.main, "新会话 · primary-2"))
	assert(has_text(view_b.main, "主 · AGY · primary-2"))
	assert(has_text(view_b.main, "备 · OMP · backup-2"))
	assert(not has_text(view_b.main, "primary-1"))
	assert(not has_text(view_b.main, "backup-1"))

	-- Switch back via CLI (no panel event); Panel B picks it up on the next 2.5s tick.
	bots.use_profile("p1")
	advance_ms(2500)
	local b2, bm2, bfb2 = bot_models(sb, "铁柱")
	assert(b2 == "omp" and bm2 == "gw1/primary-1" and bfb2 == "gw1/backup-1")
	local a2, am2, afb2 = bot_models(sa, "铁柱")
	assert(a2 == "omp" and am2 == "gw1/primary-1" and afb2 == "gw1/backup-1")

	-- Deactivate profile via CLI; both panels revert to raw bot.json within 2.5s.
	bots.use_profile(nil)
	advance_ms(2500)
	local _, rm_a, rfb_a = bot_models(sa, "铁柱")
	local _, rm_b, rfb_b = bot_models(sb, "铁柱")
	assert(rm_a == "raw/impl-raw" and rfb_a == "raw/impl-fb-raw")
	assert(rm_b == "raw/impl-raw" and rfb_b == "raw/impl-fb-raw")
	assert(sa.active_profile == nil and sb.active_profile == nil)
end)

test("dialogs stay in sync on external profile changes without clobbering settings drafts", function()
	local cx_a = make_cx(101)
	local cx_b = make_cx(102)
	local sa = panel.init(cx_a, { "w1", "team", "铁柱" }, nil)
	local sb = panel.init(cx_b, { "w2", "team", "铁柱" }, nil)

	-- profile-manage dialog open on Panel A when p2 is deleted externally.
	sa.dialog = { kind = "profile-manage", selected = "p2", rows = bots.resolve_profile_matrix("p2") }
	-- settings dialog open on Panel B with user edits in progress.
	sb.dialog = {
		kind = "settings",
		bot = "铁柱",
		original_profile_id = "p1",
		model = { text = "user/draft-model", cursor = 16 },
	}

	write_profiles("p1", false) -- delete p2 while keeping p1 active
	advance_ms(2500)

	assert(sa.dialog.selected == "p1", "expected deleted profile selection to fall back to p1")
	assert(#sa.dialog.rows == 2)
	for _, r in sa.dialog.rows do
		if r.bot == "铁柱" then assert(r.model == "gw1/primary-1" and r.fallback_model == "gw1/backup-1") end
	end

	-- Switch active profile to none while settings dialog stays open.
	bots.use_profile(nil)
	advance_ms(2500)
	assert(sb.active_profile == nil)
	assert(sb.dialog.original_profile_id == "p1", "settings conflict token must stay unchanged")
	assert(sb.dialog.model.text == "user/draft-model", "settings draft must not be overwritten")
	local _, m_b = bot_models(sb, "铁柱")
	assert(m_b == "raw/impl-raw")

	-- health-check dialog on dispatch tab refreshes diagnostics without clearing user prompt.
	sa.dialog = {
		kind = "health-check",
		tab = "dispatch",
		selected_profile = "p1",
		impl_bot = "铁柱",
		review_bot = "翠花",
		prompt = { text = "保持这段草稿", cursor = 6 },
		version = { text = "v1", cursor = 2 },
		require_hard_readonly = true,
	}
	write_profiles("p2", true)
	advance_ms(2500)
	assert(sa.health_diag and sa.health_diag.active_id == "p2")
	assert(sa.dialog.prompt.text == "保持这段草稿")
	assert(sa.dialog.effective_profile_id == "p2")
end)

test("session card fallback menu reflects cleared fallback and preserves launched_model", function()
	local cx = make_cx(101)
	local s = panel.init(cx, { "w1", "team", "翠花" }, nil)
	local live_entry = {
		pane = 201,
		bot = "翠花",
		owned = true,
		pinned = false,
		sid = "s-old",
		state = "idle",
		launched_model = "gw1/rev-1",
	}
	s.expanded = "翠花"
	s.live = { ["翠花"] = { live_entry } }

	-- Under p1, 翠花 has fallback gw1/rev-fb-1 -> menu offers switch-backup.
	local v1 = panel.view(s, cx)
	assert(has_menu_label(v1.main, "切到备用模型继续"))

	-- Switch to p2 (same-second, same-length rewrite; 翠花 omits fallback -> cleared by overlay rule).
	local sig_before = bots.profiles_signature()
	bots.use_profile("p2")
	local sig_after = bots.profiles_signature()
	assert(sig_before ~= sig_after, "same-second same-length rewrite must change signature")

	advance_ms(2500)
	local a, m, fb = bot_models(s, "翠花")
	assert(a == "agy" and m == "gw2/rev-2" and fb == nil)
	assert(live_entry.launched_model == "gw1/rev-1", "running session launched_model must stay untouched")
	local v2 = panel.view(s, cx)
	assert(not has_menu_label(v2.main, "切到备用模型继续"))

	-- Switch back to p1 -> menu restores switch-backup.
	bots.use_profile("p1")
	advance_ms(2500)
	local v3 = panel.view(s, cx)
	assert(has_menu_label(v3.main, "切到备用模型继续"))
end)

test("idle ticks skip full bot.json reload and render when profiles.json is unchanged", function()
	local cx = make_cx(101)
	local s = panel.init(cx, { "w1", "team", "铁柱" }, nil)
	local initial_bots_due = s.bots_due
	table.clear(mock.read_counts)
	local renders_before = cx.renders

	-- 5 ticks (12.5s, before the pre-existing 15s health_due timer):
	-- signature is checked cheaply, zero bot.json reads, zero renders, bots_due unchanged.
	advance_ms(12500)
	assert((mock.read_counts[ROOT .. "/铁柱/bot.json"] or 0) == 0, "must not reload bot.json when unchanged")
	assert((mock.read_counts[ROOT .. "/翠花/bot.json"] or 0) == 0, "must not reload bot.json when unchanged")
	assert(cx.renders == renders_before, "must not trigger render when unchanged")
	assert(s.bots_due == initial_bots_due, "unchanged tick must not call reload_bots")
	assert((mock.read_counts[PROFILES_FILE] or 0) == 5, "expected one cheap profiles.json read per tick")

	-- Existing 60s periodic reload still runs as a fallback.
	advance_ms(47500)
	assert(s.bots_due > initial_bots_due, "60s fallback reload must still run")
	assert((mock.read_counts[ROOT .. "/铁柱/bot.json"] or 0) >= 1, "60s fallback reload must still run")
end)

test("profiles.signature distinguishes missing, unreadable, and journal changes", function()
	assert(profiles.signature(ROOT) ~= "missing|missing")
	local base_sig = profiles.signature(ROOT)

	mock.read_errors[PROFILES_FILE] = true
	local err_sig = profiles.signature(ROOT)
	assert(err_sig ~= base_sig and string.find(err_sig, "^err|") ~= nil)
	mock.read_errors[PROFILES_FILE] = nil

	mock.files[PROFILES_JOURNAL] = '{"version":1}'
	local j_sig = profiles.signature(ROOT)
	assert(j_sig ~= base_sig)
	mock.files[PROFILES_JOURNAL] = nil

	mock.files[PROFILES_FILE] = nil
	assert(profiles.signature(ROOT) == "missing|missing")

	-- Missing profiles.json performs zero file reads during idle ticks.
	local cx = make_cx(101)
	local _s = panel.init(cx, { "w1", "team", "铁柱" }, nil)
	table.clear(mock.read_counts)
	advance_ms(10000)
	assert((mock.read_counts[PROFILES_FILE] or 0) == 0)
	assert((mock.read_counts[ROOT .. "/铁柱/bot.json"] or 0) == 0)
end)

print("profile_refresh_test: " .. tostring(passed) .. " passed")
