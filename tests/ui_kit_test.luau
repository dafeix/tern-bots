--!strict
local ui_kit = require("../lib/ui_kit")

local passed = 0
local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	assert(ok, name .. ": " .. tostring(err))
	passed += 1
	print("ok - " .. name)
end

local function make_ui(): any
	return {
		el = function(tag: string, props: any?, children: { any }?): any
			return { tag = tag, props = props or {}, children = children or {} }
		end,
		node = function(kind: string, props: any?, children: { any }?): any
			return { kind = kind, props = props or {}, children = children or {} }
		end,
	}
end

test("middle_split splits on last valid separator within 4..17 chars", function()
	local h, t = ui_kit.middle_split("anthropic/claude-opus-4-6")
	assert(#t >= 4 and #t <= 17, "tail length out of range: " .. tostring(#t))
	assert(h .. t == "anthropic/claude-opus-4-6")
	assert(t == "-4-6", "expected -4-6, got " .. t)

	local h2, t2 = ui_kit.middle_split("/Users/rex/dev/tern-bots")
	assert(h2 .. t2 == "/Users/rex/dev/tern-bots")
	assert(t2 == "-bots", "expected -bots, got " .. t2)

	local h3, t3 = ui_kit.middle_split("model_name_v2.json")
	assert(h3 == "model_name_v2" and t3 == ".json", "got " .. h3 .. " | " .. t3)

	local h4, t4 = ui_kit.middle_split("short")
	assert(h4 == "short" and t4 == "")

	local h5, t5 = ui_kit.middle_split("prefix/abcdefghijklmnopqrstuvwxyz")
	assert(h5 == "prefix/abcdefghijklmnopqrstuvwxyz" and t5 == "")
end)

test("middle_split handles UTF-8 prefixes, shortest boundary and emoji", function()
	local s = "项目路径/测试_结果"
	local h, t = ui_kit.middle_split(s, 3, 6)
	assert(h .. t == s)
	assert(t == "_结果", "got " .. t)

	local h2, t2 = ui_kit.middle_split("猫-abc")
	assert(h2 == "猫" and t2 == "-abc", "expected 猫 | -abc, got " .. h2 .. " | " .. t2)

	local h3, t3 = ui_kit.middle_split("🚀-v2.0")
	assert(h3 .. t3 == "🚀-v2.0" and t3 == "-v2.0", "got " .. h3 .. " | " .. t3)

	local h4, t4 = ui_kit.middle_split("😀_abc")
	assert(h4 == "😀" and t4 == "_abc", "got " .. h4 .. " | " .. t4)
end)

test("middle_split skips too-short trailing separator to find an earlier valid one", function()
	local h, t = ui_kit.middle_split("prefix-name-v1.x")
	assert(h .. t == "prefix-name-v1.x")
	assert(t == "-v1.x", "expected -v1.x, got " .. t)
end)

test("pick_priority_state enforces strict precedence", function()
	assert(ui_kit.pick_priority_state({}) == nil)
	assert(ui_kit.pick_priority_state({ "idle", "working" }) == "working")
	assert(ui_kit.pick_priority_state({ "idle", "working", "unread_done" }) == "unread_done")
	assert(ui_kit.pick_priority_state({ "unread_done", "unread_failed", "working" }) == "unread_failed")
	assert(ui_kit.pick_priority_state({ "unread_failed", "exited" }) == "exited")
	assert(ui_kit.pick_priority_state({ "exited", "waiting_input" }) == "waiting_input")
	assert(ui_kit.pick_priority_state({ "unknown" }) == nil)
end)

test("entry_state maps unread flags and active states", function()
	assert(ui_kit.entry_state({ state = "waiting_input", unread = "failed" }) == "waiting_input")
	assert(ui_kit.entry_state({ state = "exited", unread = "done" }) == "exited")
	assert(ui_kit.entry_state({ state = "idle", unread = "failed" }) == "unread_failed")
	assert(ui_kit.entry_state({ state = "idle", unread = "done" }) == "unread_done")
	assert(ui_kit.entry_state({ state = "working" }) == "working")
	assert(ui_kit.entry_state({ state = "idle" }) == "idle")
	assert(ui_kit.is_active_state("working") == true)
	assert(ui_kit.is_active_state("waiting_input") == true)
	assert(ui_kit.is_active_state("idle") == false)
	assert(ui_kit.is_active_state("unread_done") == false)
end)

test("paginate_history caps collapsed and expanded pages at 150", function()
	assert(ui_kit.HISTORY_PAGE == 150)
	local items: { number } = {}
	for i = 1, 320 do
		table.insert(items, i)
	end

	local collapsed = ui_kit.paginate_history(items, false, 4, 1)
	assert(collapsed.shown == 4 and collapsed.total == 320)
	assert(collapsed.remaining == 316 and collapsed.has_more == true)
	assert(collapsed.items[1] == 1 and collapsed.items[4] == 4)

	local p1 = ui_kit.paginate_history(items, true, 4, 1)
	assert(p1.shown == 150 and p1.pages == 3 and p1.page == 1)
	assert(p1.has_prev == false and p1.has_more == true and p1.capped == true)
	assert(p1.items[1] == 1 and p1.items[150] == 150)

	local p3 = ui_kit.paginate_history(items, true, 4, 3)
	assert(p3.shown == 20 and p3.page == 3)
	assert(p3.has_prev == true and p3.has_more == false)
	assert(p3.items[1] == 301 and p3.items[20] == 320)
end)

test("banner, empty_state and middle_text produce expected node structures", function()
	local ui = make_ui()
	local b = ui_kit.banner(ui, "error", {
		key = "err1",
		text = "读取失败",
		actions = { ui.el("button", { text = "重试" }) },
	})
	assert(b.props.class == "tb-banner error")
	assert(b.props.key == "err1")
	assert(#b.children == 3)
	assert(b.children[1].kind == "icon" and b.children[1].props.name == "warn")
	assert(b.children[2].props.text == "读取失败")
	assert(b.children[3].props.class == "tb-banner-actions")

	local bi = ui_kit.banner(ui, "info", { text = "提示" })
	assert(bi.props.class == "tb-banner info")
	assert(bi.children[1].props.name == "info")
	assert(#bi.children == 2)

	local e = ui_kit.empty_state(ui, {
		icon = "search",
		title = "没有匹配项",
		description = "换个关键词",
		actions = { ui.el("button", { text = "清除筛选" }) },
	})
	assert(e.props.class == "tb-empty")
	assert(e.children[2].props.text == "没有匹配项")
	assert(e.children[4].props.class == "tb-empty-actions")

	local m = ui_kit.middle_text(ui, "openai/gpt-4o-mini")
	assert(m.props.class == "tb-mid-text")
	assert(m.props.title == "openai/gpt-4o-mini")
	assert(m.children[1].props.text == "openai/gpt-4o" and m.children[2].props.text == "-mini")

	local ms = ui_kit.middle_text(ui, "simple")
	assert(ms.props.text == "simple" and ms.props.title == "simple")
end)

print("ui_kit tests: " .. tostring(passed) .. " passed")
