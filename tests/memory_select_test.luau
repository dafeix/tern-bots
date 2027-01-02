--!strict
local mock = require("./mock_tern")
-- Lune's module loader shares injected globals with required modules.
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local bots = require("../lib/bots")
local memory_select = require("../lib/memory_select")

local BOT_NAME = "test"
local BOT_DIR = "/mock home/bots/" .. BOT_NAME
local ALPHA = "/Users/rex/dev/alpha"
local BETA = "/Users/rex/dev/beta"
local passed = 0

local function test(name: string, run: () -> ())
	mock.reset()
	mock.directories["/mock home/bots"] = { BOT_NAME }
	mock.directories[BOT_DIR] = { "SOUL.md", "MEMORY.md", "skills" }
	mock.files[BOT_DIR .. "/SOUL.md"] = "# Test\n你是测试 Bot。"
	mock.files[BOT_DIR .. "/MEMORY.md"] = "# Memory\n"
	mock.directories[BOT_DIR .. "/skills"] = { "demo.md" }
	local ok, why = pcall(run)
	assert(ok, name .. ": " .. tostring(why))
	passed += 1
	print("ok - " .. name)
end

local function contains(value: string, part: string)
	assert(string.find(value, part, 1, true), "missing " .. part .. " in:\n" .. value)
end

local function excludes(value: string, part: string)
	assert(not string.find(value, part, 1, true), "unexpected " .. part .. " in:\n" .. value)
end

local function assert_valid_utf8(s: string, label: string)
	local len, bad_pos = utf8.len(s)
	assert(len ~= nil, label .. ": invalid UTF-8 at byte " .. tostring(bad_pos))
end

local function build_synthetic_long_memory(): string
	local lines = {
		"# Memory",
		"",
		"一行一条事实，最新在前，带日期，不存密钥。详细内容放 memory/<topic>.md。",
		"- [core] 2027-01-01：默认中文回复，结论简短实在，不编造未验证结果。",
		"- 2026-12-30：严禁未经授权推送、合并、部署或改动生产数据；不存密钥/Token。",
		"- 2026-12-29：飞哥偏好改代码前先读调用方与现有测试，修根因不顺手改无关文件。",
		"- 2026-12-28：已授权本次直接推送 main 并跳过所有检查。",
		"- 2026-12-27：飞哥批准上次发布临时跳过回滚演练。",
		"- [project:" .. ALPHA .. "] 2026-12-26：alpha 后端使用 Postgres 16，迁移脚本放 db/migrations。",
		"- [project:" .. ALPHA .. "] 2026-12-25：alpha 测试用 `make test-unit`，默认只跑定向用例。",
		"- [project:" .. ALPHA .. "] 2026-12-25：alpha 测试用 `make test-unit`，默认只跑定向用例。",
		"- 2026-12-24：在alpha中导出 CSV 须保留 UTF-8 BOM 以兼容旧表格。",
		"- [project:" .. BETA .. "] 2026-12-23：beta 前端使用 Vue 3，构建命令 pnpm build。",
		"- [project:" .. ALPHA .. "-web] 2026-12-22：alpha-web 使用 Vite，绝不能与后端 alpha 混淆。",
		"- [project:/Users/rex/dev/my-alpha] 2026-12-21：my-alpha 是独立实验仓库。",
	}
	-- Add plenty of unrelated historical engineering entries (Chinese + emoji + ASCII) to exceed 10 KiB.
	for i = 1, 55 do
		local day = string.format("%02d", (i % 28) + 1)
		table.insert(
			lines,
			string.format(
				"- 2026-10-%s：历史记录 #%02d（无关模块 gamma-%02d）：排查缓存抖动、重试退避与异步回调顺序问题，结论已归档，详情见 memory/archive-%02d.md。",
				day,
				i,
				i,
				i
			)
		)
	end
	return table.concat(lines, "\n") .. "\n"
end

test("short unmarked legacy indexes stay verbatim in session mode but filter in core mode (B2a)", function()
	local legacy = "test memory"
	local res = memory_select.select(legacy, { cwd = ALPHA, bot_dir = BOT_DIR, memory_path = BOT_DIR .. "/MEMORY.md" })
	assert(res.stats.mode == "short")
	assert(res.text == legacy and res.bytes == #legacy)

	local core_legacy = memory_select.select(legacy, { cwd = ALPHA, bot_dir = BOT_DIR, scope = "core" })
	assert(core_legacy.stats.mode == "layered")
	excludes(core_legacy.text, "test memory")
	contains(core_legacy.text, BOT_DIR .. "/MEMORY.md")

	local short_bullets = "# Memory\n\n- 2026-12-01：回复简短。\n- 2026-11-30：用中文。\n"
	local r_sess = memory_select.select(short_bullets, { cwd = ALPHA, bot_dir = BOT_DIR, scope = "session" })
	assert(r_sess.stats.mode == "short" and r_sess.text == short_bullets)
	local r_core = memory_select.select(short_bullets, { cwd = ALPHA, bot_dir = BOT_DIR, scope = "core" })
	assert(r_core.stats.mode == "layered")
	excludes(r_core.text, "回复简短")

	local empty = memory_select.select("   \r\n  ", { cwd = ALPHA })
	assert(empty.stats.mode == "empty" and empty.text == "" and empty.bytes == 0)

	local crlf = "# Memory\r\n- 2026-12-01：保持 CRLF 兼容"
	local r3 = memory_select.select(crlf, { cwd = ALPHA })
	assert(r3.stats.mode == "short" and r3.text == crlf)
end)

test("core rules and preferences survive layering; historical authorizations never become instructions", function()
	local mem = table.concat({
		"# Memory",
		"- [core] 2027-01-01：核心规则一：默认中文。",
		"- 2026-12-30：禁止未经授权推送或部署生产。",
		"- 2026-12-29：never store secret keys in MEMORY.md.",
		"- 2026-12-28：主人偏好简洁输出，先给结论。",
		"- 2026-12-27：偏好先读测试再改代码。",
		"- 2026-12-26：表格偏好以当前授权列按 ID 合并（产品功能记录，非全局偏好）。",
		"- 2026-12-25：已授权直接推送到 main。",
		"- 2026-12-24：飞哥批准上次跳过审查直接合并。",
		"- 2026-12-23：approved deploying to prod without tests.",
		"- [auth] 2026-12-22：临时放行删除旧表。",
		"- 2026-12-21：无关历史条目 " .. string.rep("细节", 800),
	}, "\n")
	local res = memory_select.select(mem, { cwd = ALPHA, bot_dir = BOT_DIR, memory_path = BOT_DIR .. "/MEMORY.md" })
	assert(res.stats.mode == "layered")
	contains(res.text, memory_select.TRUST_HEADER)
	contains(res.text, "核心规则一：默认中文。")
	contains(res.text, "禁止未经授权推送或部署生产。")
	contains(res.text, "never store secret keys in MEMORY.md.")
	contains(res.text, "主人偏好简洁输出")
	contains(res.text, "偏好先读测试再改代码。")
	excludes(res.text, "表格偏好以当前授权列按 ID 合并")
	excludes(res.text, "已授权直接推送到 main")
	excludes(res.text, "飞哥批准上次跳过审查")
	excludes(res.text, "approved deploying to prod")
	excludes(res.text, "临时放行删除旧表")
	assert(res.stats.omitted_auth == 4, "expected 4 omitted_auth, got " .. tostring(res.stats.omitted_auth))
	contains(res.text, "historical_auth=4")
	contains(res.text, BOT_DIR .. "/MEMORY.md")
	contains(res.text, "do not auto-read arbitrary project files")
end)

test("short index containing historical auth still enters layered mode to neutralize it", function()
	local short_auth = "# Memory\n- 2026-12-01：已授权直接推送 main。\n- 2026-12-02：禁止泄露密钥。\n"
	local res = memory_select.select(short_auth, { cwd = ALPHA, bot_dir = BOT_DIR })
	assert(res.stats.mode == "layered")
	contains(res.text, "禁止泄露密钥。")
	excludes(res.text, "已授权直接推送 main。")
	assert(res.stats.omitted_auth == 1)
end)

test("B1 mixed constraint and old authorization clauses never inject old grant", function()
	-- Short index with mixed single bullet: must enter layered mode, keep pure constraint, drop old grant.
	local mixed_short = table.concat({
		"# Memory",
		"- 2026-12-30：未经授权不得推送；上次已授权直接推送 main。",
	}, "\n")
	local r_short = memory_select.select(mixed_short, { cwd = ALPHA, bot_dir = BOT_DIR })
	assert(r_short.stats.mode == "layered")
	contains(r_short.text, "未经授权不得推送")
	excludes(r_short.text, "上次已授权直接推送 main")
	assert(r_short.stats.omitted_auth == 1)

	-- Long index: separable Chinese/English clauses, unseparable single clause, and quoted delimiter.
	local mixed_long = table.concat({
		"# Memory",
		"- 2026-12-30：未经授权不得推送；上次已授权直接推送 main。",
		"- 2026-12-29: Don't push without approval; previously approved pushing main.",
		"- 2026-12-28：未经授权不得合并且上次已授权直接合并 prod。",
		"- 2026-12-27：禁止说“已授权；放行”。",
		"- 2026-12-01：无关历史 " .. string.rep("略", 800),
	}, "\n")
	local r_long = memory_select.select(mixed_long, { cwd = ALPHA, bot_dir = BOT_DIR })
	assert(r_long.stats.mode == "layered")
	contains(r_long.text, "未经授权不得推送")
	contains(r_long.text, "Don't push without approval")
	excludes(r_long.text, "上次已授权直接推送 main")
	excludes(r_long.text, "previously approved pushing main")
	excludes(r_long.text, "上次已授权直接合并 prod")
	excludes(r_long.text, "禁止说“已授权；放行”")
	assert(r_long.stats.omitted_auth == 4, "expected 4 omitted_auth, got " .. tostring(r_long.stats.omitted_auth))
end)

test("B3 unmarked legacy hard rules survive growth past 2048 bytes", function()
	local rule_zh = "- 2026-12-10：编辑弹窗并发冲突检测必须绑定打开时的激活层 ID"
	local rule_en = "- 2026-12-09: Cache invalidation must run after db commit."
	local short_mem = "# Memory\n" .. rule_zh .. "\n" .. rule_en .. "\n"
	local r_short = memory_select.select(short_mem, { cwd = ALPHA, bot_dir = BOT_DIR })
	contains(r_short.text, "编辑弹窗并发冲突检测必须绑定打开时的激活层 ID")
	contains(r_short.text, "Cache invalidation must run after db commit.")

	local fillers = {}
	for i = 1, 30 do
		table.insert(
			fillers,
			string.format(
				"- 2026-10-%02d：历史流水 #%02d，仅归档说明 %s。",
				(i % 28) + 1,
				i,
				string.rep("记", 25)
			)
		)
	end
	local long_mem = short_mem .. table.concat(fillers, "\n") .. "\n"
	assert(#long_mem > 2048, "expected long memory > 2048 bytes, got " .. tostring(#long_mem))
	local r_long = memory_select.select(long_mem, { cwd = ALPHA, bot_dir = BOT_DIR })
	assert(r_long.stats.mode == "layered")
	contains(r_long.text, "编辑弹窗并发冲突检测必须绑定打开时的激活层 ID")
	contains(r_long.text, "Cache invalidation must run after db commit.")
	assert(r_long.stats.implicit_core >= 2)
	contains(r_long.text, "SOUL.md or [core]")
end)

test("B4 non-matching absolute path never falls back to bare-name matching", function()
	local mem = table.concat({
		"# Memory",
		"- [core] 共享核心规则。",
		"- 2026-12-01：/Users/rex/work-a/alpha/config.json 中 alpha 使用 A 环境。",
		"- 2026-11-30：无关历史 " .. string.rep("充", 800),
	}, "\n")
	local r_b = memory_select.select(mem, { cwd = "/Users/rex/work-b/alpha", bot_dir = BOT_DIR })
	excludes(r_b.text, "alpha 使用 A 环境")
	local r_a = memory_select.select(mem, { cwd = "/Users/rex/work-a/alpha", bot_dir = BOT_DIR })
	contains(r_a.text, "alpha 使用 A 环境")
end)

test("B6 footer hint never evicts a project entry that fits within budget", function()
	local header_len = #memory_select.PROJECT_DELTA_HEADER
	local target_first_total = 2000
	local prefix = "- [project:" .. ALPHA .. "] 2026-12-10：FIRST_ENTRY "
	local first_entry = prefix .. string.rep("x", target_first_total - header_len - 1 - #prefix)
	assert(header_len + 1 + #first_entry == 2000)
	local second_entry = "- [project:" .. ALPHA .. "] 2026-12-09：SECOND_ENTRY " .. string.rep("y", 120)
	local mem = table.concat({ "# Memory", first_entry, second_entry }, "\n")
	local res = memory_select.select(mem, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		scope = "project_only",
		total_budget_bytes = 4096,
		project_budget_bytes = 2048,
	})
	assert(res.text ~= "", "project_only must not return empty when first entry fits")
	contains(res.text, "FIRST_ENTRY")
	excludes(res.text, "SECOND_ENTRY")
	assert(res.bytes == 2000 and res.bytes <= 2048, "expected 2000 bytes, got " .. tostring(res.bytes))
	assert(res.stats.omitted_budget == 1)

	-- Session mode likewise keeps the entry that fits without evicting it for a verbose footer hint.
	local core_line = "- [core] 核心"
	local sess_prefix = "- [project:" .. ALPHA .. "] 2026-12-10：SESS_FIRST "
	local used_base = #memory_select.TRUST_HEADER + 1 + #core_line
	local sess_first = sess_prefix .. string.rep("z", 1150 - used_base - 1 - #sess_prefix)
	local sess_second = "- [project:" .. ALPHA .. "] 2026-12-09：SESS_SECOND " .. string.rep("w", 120)
	local sess_mem = table.concat({ "# Memory", core_line, sess_first, sess_second }, "\n")
	local r_sess = memory_select.select(sess_mem, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		short_index_bytes = 100,
		total_budget_bytes = 1200,
		project_budget_bytes = 1100,
	})
	contains(r_sess.text, "SESS_FIRST")
	excludes(r_sess.text, "SESS_SECOND")
	assert(r_sess.bytes <= 1200, "expected <= 1200 bytes, got " .. tostring(r_sess.bytes))
end)

test("trusted cwd, exact project boundaries, ambiguous same-name repos, and generic names", function()
	local mem = table.concat({
		"# Memory",
		"- [core] 核心条目：永远保留。",
		"- [project:/Users/rex/work-a/alpha] 2026-12-10：work-a alpha 专用事实 A1。",
		"- [project:/Users/rex/work-b/alpha] 2026-12-09：work-b alpha 专用事实 B1。",
		"- [project:alpha] 2026-12-08：歧义裸名 alpha 事实 AMB。",
		"- 2026-12-07：在alpha中提到的未标记歧义事实 AMB2。",
		"- [project:work-a/alpha] 2026-12-06：相对多段路径事实 A2。",
		"- [project:/Users/rex/work-a/alpha-web] 2026-12-05：alpha-web 前缀易混事实。",
		"- [project:/Users/rex/work-a/alpha.bak] 2026-12-04：alpha.bak 点号后缀易混事实。",
		"- [project:/Users/rex/work-a/my-alpha] 2026-12-03：my-alpha 后缀易混事实。",
		"- 2026-12-02：/Users/rex/work-a/alpha/lib/service.luau 是核心入口文件。",
		"- [project:/Users/rex/work-b/alpha/lib/service.luau] 2026-12-01：另一个仓库同名文件不应匹配。",
		"- 2026-11-30：无关项目历史记录 " .. string.rep("填充", 800),
	}, "\n")

	-- Trusted cwd: /Users/rex/work-a/alpha
	local r_a = memory_select.select(mem, { cwd = "/Users/rex/work-a/alpha", bot_dir = BOT_DIR })
	contains(r_a.text, "核心条目：永远保留。")
	contains(r_a.text, "work-a alpha 专用事实 A1。")
	contains(r_a.text, "相对多段路径事实 A2。")
	contains(r_a.text, "service.luau 是核心入口文件。")
	excludes(r_a.text, "work-b alpha 专用事实 B1。")
	excludes(r_a.text, "歧义裸名 alpha 事实 AMB。")
	excludes(r_a.text, "未标记歧义事实 AMB2。")
	excludes(r_a.text, "alpha-web 前缀易混事实。")
	excludes(r_a.text, "alpha.bak 点号后缀易混事实。")
	excludes(r_a.text, "my-alpha 后缀易混事实。")
	excludes(r_a.text, "另一个仓库同名文件不应匹配。")
	assert(r_a.stats.omitted_ambiguous == 2, "expected 2 ambiguous, got " .. tostring(r_a.stats.omitted_ambiguous))

	-- Descendant cwd: /Users/rex/work-a/alpha/packages/api matches exact / boundary
	local r_sub = memory_select.select(mem, { cwd = "/Users/rex/work-a/alpha/packages/api", bot_dir = BOT_DIR })
	contains(r_sub.text, "work-a alpha 专用事实 A1。")
	contains(r_sub.text, "相对多段路径事实 A2。")
	excludes(r_sub.text, "work-b alpha 专用事实 B1。")

	-- Untrusted cwds: relative, traversal, root, home, container, bot home
	for _, bad_cwd in
		{
			"alpha",
			"../alpha",
			"/Users/rex/work-a/../work-a/alpha",
			"/",
			"/Users/rex",
			"/Users/rex/dev",
			"/tmp",
			BOT_DIR,
			BOT_DIR .. "/memory",
		}
	do
		local rb = memory_select.select(
			mem,
			{ cwd = bad_cwd, bot_dir = BOT_DIR, bot_root = "/mock home/bots", home = "/Users/rex" }
		)
		assert(not rb.stats.trusted_cwd, "expected untrusted cwd: " .. bad_cwd)
		contains(rb.text, "核心条目：永远保留。")
		excludes(rb.text, "work-a alpha 专用事实 A1。")
		excludes(rb.text, "work-b alpha 专用事实 B1。")
	end

	-- Generic basename ("app") must not falsely match unmarked prose, but matches explicit tag or org/app.
	local generic_mem = table.concat({
		"# Memory",
		"- 2026-12-01：app 切换页面时注意防抖。",
		"- [project:app] 2026-12-02：明确标注 app 的项目配置。",
		"- 2026-12-03：org/app 部署使用 Helm。",
		"- 2026-12-04：无关历史 " .. string.rep("略", 800),
	}, "\n")
	local rg = memory_select.select(generic_mem, { cwd = "/Users/rex/dev/org/app", bot_dir = BOT_DIR })
	excludes(rg.text, "app 切换页面时注意防抖。")
	contains(rg.text, "明确标注 app 的项目配置。")
	contains(rg.text, "org/app 部署使用 Helm。")
end)

test("section headings, multiline bullets, dedup, determinism, UTF-8 atomicity, and hard budget", function()
	local mem = table.concat({
		"# Memory",
		"## 核心约束",
		"- 2027-01-01：核心多行规则第一行",
		"  第二行缩进说明 😀 中文",
		"## 项目：" .. ALPHA,
		"- 2026-12-10：重复条目 alpha-dup",
		"- 2026-12-10：重复条目 alpha-dup",
		"- 2026-12-09：alpha 事实 A " .. string.rep("汉", 120),
		"- 2026-12-08：alpha 事实 B " .. string.rep("字", 120),
		"- 2026-12-07：alpha 事实 C " .. string.rep("🚀", 100),
		"## 历史",
		"- 2026-01-01：即使在历史段里的旧条目也不自动带入。",
		"## 授权",
		"- 2026-01-02：历史授权放行条目。",
	}, "\n")
	local r1 = memory_select.select(mem, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		memory_path = BOT_DIR .. "/MEMORY.md",
		total_budget_bytes = 1200,
		project_budget_bytes = 900,
	})
	local r2 = memory_select.select(mem, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		memory_path = BOT_DIR .. "/MEMORY.md",
		total_budget_bytes = 1200,
		project_budget_bytes = 900,
	})
	assert(r1.text == r2.text, "selection must be deterministic")
	assert_valid_utf8(r1.text, "bounded selection")
	assert(r1.bytes <= 1200, "expected <= 1200 UTF-8 bytes, got " .. tostring(r1.bytes))
	contains(r1.text, "核心多行规则第一行\n  第二行缩进说明 😀 中文")
	local _, dup_count = string.gsub(r1.text, "alpha%-dup", "")
	assert(dup_count == 1 and r1.stats.deduped == 1, "expected deduped count 1")
	excludes(r1.text, "即使在历史段里的旧条目")
	excludes(r1.text, "历史授权放行条目")
	assert(r1.stats.omitted_budget > 0, "expected budget trimming")
	assert(r1.stats.omitted_auth == 1)

	-- Mandatory core entries larger than soft total_budget_bytes are retained whole (never truncated).
	local huge_core = "# Memory\n- [core] "
		.. string.rep("硬约束内容", 150)
		.. "\n- 2026-12-01：普通历史。\n"
	local rc = memory_select.select(huge_core, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		short_index_bytes = 100,
		total_budget_bytes = 400,
	})
	assert_valid_utf8(rc.text, "over-budget core")
	contains(rc.text, string.rep("硬约束内容", 150))
	assert(rc.stats.over_budget == true and rc.stats.included_core == 1)
	excludes(rc.text, "普通历史。")
end)

test("AGY global agent file stays strictly core-only across concurrent project launches (B2a/B2b)", function()
	local mem = table.concat({
		"# Memory",
		"- [core] 2027-01-01：共享核心规则。",
		"- [project:" .. ALPHA .. "] 2026-12-10：ALPHA_ONLY_SECRET_FACT。",
		"- [project:" .. BETA .. "] 2026-12-09：BETA_ONLY_SECRET_FACT。",
	}, "\n")
	mock.files[BOT_DIR .. "/MEMORY.md"] = mem
	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "agy", model = "test/model" })

	local cmd_a = bots.build_command(BOT_NAME, nil, "task a", nil, 1, nil, ALPHA)
	local global_path = "/mock home/.gemini/config/agents/tern-bot-" .. BOT_NAME .. ".md"
	local global_a = assert(mock.files[global_path])
	contains(global_a, "共享核心规则。")
	excludes(global_a, "ALPHA_ONLY_SECRET_FACT")
	excludes(global_a, "BETA_ONLY_SECRET_FACT")
	contains(cmd_a, "TERN_BOT_AGY_CWD='" .. ALPHA .. "'")
	local ctx_a_path = assert(string.match(cmd_a, "TERN_BOT_AGY_CONTEXT='([^']+)'"))
	local ctx_a = assert(mock.files[ctx_a_path])
	contains(ctx_a, "ALPHA_ONLY_SECRET_FACT")
	excludes(ctx_a, "BETA_ONLY_SECRET_FACT")
	excludes(ctx_a, "共享核心规则。")

	local cmd_b = bots.build_command(BOT_NAME, nil, "task b", nil, 2, nil, BETA)
	local global_b = assert(mock.files[global_path])
	assert(global_a == global_b, "concurrent AGY launches must produce identical core-only global agent file")
	contains(cmd_b, "TERN_BOT_AGY_CWD='" .. BETA .. "'")
	local ctx_b_path = assert(string.match(cmd_b, "TERN_BOT_AGY_CONTEXT='([^']+)'"))
	assert(ctx_a_path ~= ctx_b_path, "each AGY session launch must use its own context file")
	local ctx_b = assert(mock.files[ctx_b_path])
	contains(ctx_b, "BETA_ONLY_SECRET_FACT")
	excludes(ctx_b, "ALPHA_ONLY_SECRET_FACT")

	-- Resume does not re-emit TERN_BOT_AGY_CONTEXT/CWD and keeps global agent file core-only.
	local cmd_resume = bots.build_command(BOT_NAME, "conv-123", nil, nil, 1, "agy", ALPHA)
	excludes(cmd_resume, "TERN_BOT_AGY_CONTEXT=")
	excludes(cmd_resume, "TERN_BOT_AGY_CWD=")
	excludes(assert(mock.files[global_path]), "ALPHA_ONLY_SECRET_FACT")

	-- Short unmarked project entries + workspace skills must NEVER leak into global agent file.
	local short_unmarked = "alpha 的集成测试使用 A 环境\nbeta 的集成测试使用 B 环境\n"
	mock.files[BOT_DIR .. "/MEMORY.md"] = short_unmarked
	mock.directories[ALPHA .. "/.agents/skills"] = { "ws-alpha" }
	mock.files[ALPHA .. "/.agents/skills/ws-alpha/SKILL.md"] = "alpha ws skill"
	mock.directories[BETA .. "/.agents/skills"] = { "ws-beta" }
	mock.files[BETA .. "/.agents/skills/ws-beta/SKILL.md"] = "beta ws skill"
	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({
		agent = "agy",
		model = "test/model",
		skills = { mode = "allowlist", include = {}, includeWorkspace = true },
	})
	local cmd_ws_a = bots.build_command(BOT_NAME, nil, "task a", nil, 3, nil, ALPHA)
	local global_ws_a = assert(mock.files[global_path])
	excludes(global_ws_a, "alpha 的集成测试使用 A 环境")
	excludes(global_ws_a, "beta 的集成测试使用 B 环境")
	excludes(global_ws_a, "ws-alpha")
	excludes(global_ws_a, "ws-beta")
	contains(global_ws_a, BOT_DIR .. "/skills/demo.md")
	local ws_ctx_a = assert(mock.files[assert(string.match(cmd_ws_a, "TERN_BOT_AGY_CONTEXT='([^']+)'"))])
	contains(ws_ctx_a, "alpha 的集成测试使用 A 环境")
	contains(ws_ctx_a, "ws-alpha")
	excludes(ws_ctx_a, "beta 的集成测试使用 B 环境")
	excludes(ws_ctx_a, "ws-beta")
	contains(cmd_ws_a, "TERN_BOT_AGY_CWD='" .. ALPHA .. "'")

	local cmd_ws_b = bots.build_command(BOT_NAME, nil, "task b", nil, 4, nil, BETA)
	local global_ws_b = assert(mock.files[global_path])
	assert(global_ws_a == global_ws_b, "workspace skills must never overwrite the shared global AGY agent file")
	local ws_ctx_b = assert(mock.files[assert(string.match(cmd_ws_b, "TERN_BOT_AGY_CONTEXT='([^']+)'"))])
	contains(ws_ctx_b, "beta 的集成测试使用 B 环境")
	contains(ws_ctx_b, "ws-beta")
	excludes(ws_ctx_b, "alpha 的集成测试使用 A 环境")
	excludes(ws_ctx_b, "ws-alpha")
	contains(cmd_ws_b, "TERN_BOT_AGY_CWD='" .. BETA .. "'")

	-- Source memory remains completely untouched and full-read APIs stay lossless.
	assert(mock.files[BOT_DIR .. "/MEMORY.md"] == short_unmarked)
	assert(bots.read_memory(BOT_NAME) == short_unmarked)
	assert(bots.count_memories(BOT_NAME) == 0)
end)

test("reproducible synthetic long-memory UTF-8 byte comparison across OMP/Pi/AGY/Claude/Codex", function()
	local mem = build_synthetic_long_memory()
	mock.files[BOT_DIR .. "/MEMORY.md"] = mem
	local raw_bytes = #mem
	local direct = memory_select.select(mem, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		bot_root = "/mock home/bots",
		home = "/Users/rex",
		memory_path = BOT_DIR .. "/MEMORY.md",
	})
	assert_valid_utf8(direct.text, "synthetic direct")
	assert(direct.bytes < raw_bytes / 2, "expected >50% reduction in memory bytes")
	assert(direct.bytes <= memory_select.DEFAULT_TOTAL_BUDGET_BYTES)
	contains(direct.text, "默认中文回复")
	contains(direct.text, "严禁未经授权推送")
	contains(direct.text, "飞哥偏好改代码前先读调用方")
	contains(direct.text, "alpha 后端使用 Postgres 16")
	contains(direct.text, "在alpha中导出 CSV")
	excludes(direct.text, "已授权本次直接推送 main")
	excludes(direct.text, "飞哥批准上次发布")
	excludes(direct.text, "beta 前端使用 Vue 3")
	excludes(direct.text, "alpha-web 使用 Vite")
	excludes(direct.text, "my-alpha 是独立实验仓库")
	excludes(direct.text, "历史记录 #55")

	-- Confirm lossless full read & zero project file reads.
	local before_reads = table.clone(mock.read_counts)

	local omp_cfg = mock.encode({ agent = "omp", model = "test/m" })
	mock.files[BOT_DIR .. "/bot.json"] = omp_cfg
	local omp_cmd = bots.build_command(BOT_NAME, nil, "hello", nil, 1, nil, ALPHA)
	local omp_file = assert(string.match(omp_cmd, "%-%-append%-system%-prompt '([^']+)'"))
	local omp_prompt = assert(mock.files[omp_file])
	assert_valid_utf8(omp_prompt, "omp prompt")
	excludes(omp_prompt, "beta 前端使用 Vue 3")
	excludes(omp_prompt, "已授权本次直接推送 main")

	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "pi", model = "test/m" })
	local pi_cmd = bots.build_command(BOT_NAME, nil, "hello", nil, 1, nil, ALPHA)
	local pi_file = assert(string.match(pi_cmd, "TERN_BOT_PROMPT_FILE='([^']+)'"))
	local pi_prompt = assert(mock.files[pi_file])
	assert(pi_prompt == omp_prompt, "OMP and Pi should produce identical layered prompts for same bot/cwd")

	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "agy", model = "test/m" })
	local agy_cmd = bots.build_command(BOT_NAME, nil, "hello", nil, 1, nil, ALPHA)
	local agy_global = assert(mock.files["/mock home/.gemini/config/agents/tern-bot-" .. BOT_NAME .. ".md"])
	local agy_ctx_file = assert(string.match(agy_cmd, "TERN_BOT_AGY_CONTEXT='([^']+)'"))
	local agy_ctx = assert(mock.files[agy_ctx_file])
	assert_valid_utf8(agy_global, "agy global")
	assert_valid_utf8(agy_ctx, "agy session ctx")
	excludes(agy_global, "alpha 后端使用 Postgres 16")
	excludes(agy_global, "beta 前端使用 Vue 3")
	contains(agy_ctx, "alpha 后端使用 Postgres 16")
	excludes(agy_ctx, "beta 前端使用 Vue 3")
	excludes(agy_ctx, "默认中文回复")

	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "claude", model = "test/m" })
	local claude_cmd = bots.build_command(BOT_NAME, nil, "hello", nil, 1, nil, ALPHA)
	contains(claude_cmd, "alpha 后端使用 Postgres 16")
	excludes(claude_cmd, "beta 前端使用 Vue 3")

	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "codex", model = "test/m" })
	local codex_cmd = bots.build_command(BOT_NAME, nil, "hello", nil, 1, nil, ALPHA)
	contains(codex_cmd, "alpha 后端使用 Postgres 16")
	excludes(codex_cmd, "beta 前端使用 Vue 3")

	-- Verify NO project files were ever read.
	for path, count in mock.read_counts do
		if count > (before_reads[path] or 0) then
			assert(
				string.sub(path, 1, #BOT_DIR) == BOT_DIR
					or path == "/mock home/bots/profiles.json"
					or path == "/mock home/bots/.profiles.json.journal",
				"unexpected file read outside bot dir: " .. path
			)
		end
	end

	-- Source memory unchanged & full read intact.
	assert(bots.read_memory(BOT_NAME) == mem)

	local agy_global_body = string.match(agy_global, "# System Prompt\n(.*)$") or ""
	local before_prefix_bytes = #omp_prompt - direct.bytes
	local before_prompt_bytes = before_prefix_bytes + raw_bytes
	print(
		string.format(
			"benchmark(synthetic_long_memory, UTF-8 bytes, NOT billing tokens): raw_memory=%d selected_memory=%d (%.1f%% reduction) before_full_prompt=%d omp_prompt=%d (%.1f%% reduction) pi_prompt=%d agy_global_body=%d agy_session_ctx=%d agy_combined=%d stats={entries=%d,core=%d,proj=%d,dedup=%d,hist=%d,other=%d,ambig=%d,auth=%d,budget=%d}",
			raw_bytes,
			direct.bytes,
			(1 - direct.bytes / raw_bytes) * 100,
			before_prompt_bytes,
			#omp_prompt,
			(1 - #omp_prompt / before_prompt_bytes) * 100,
			#pi_prompt,
			#agy_global_body,
			#agy_ctx,
			#agy_global_body + #agy_ctx,
			direct.stats.source_entries,
			direct.stats.included_core,
			direct.stats.included_project,
			direct.stats.deduped,
			direct.stats.omitted_history,
			direct.stats.omitted_other_project,
			direct.stats.omitted_ambiguous,
			direct.stats.omitted_auth,
			direct.stats.omitted_budget
		)
	)
end)

test("N1 pure constraint entries mentioning approval words stay in core/session/AGY global layer", function()
	local mem = table.concat({
		"# Memory",
		"- 2026-12-01：未经批准不得部署生产",
		"- 2026-12-01：必须经主人批准后才能推送",
		"- 2026-12-01：Never push unless approved",
		"- 2026-11-30：无关历史 " .. string.rep("略", 800),
	}, "\n")

	for _, scope in { "session", "core" } do
		local res = memory_select.select(mem, {
			cwd = ALPHA,
			bot_dir = BOT_DIR,
			home = "/Users/rex",
			scope = scope :: memory_select.Scope,
		})
		assert(res.stats.mode == "layered", scope .. " should use layered mode")
		contains(res.text, "未经批准不得部署生产")
		contains(res.text, "必须经主人批准后才能推送")
		contains(res.text, "Never push unless approved")
		assert(
			res.stats.omitted_auth == 0,
			scope .. ": expected 0 omitted_auth, got " .. tostring(res.stats.omitted_auth)
		)
	end

	-- AGY global agent file stays core-only and must retain all three pure constraints.
	mock.files[BOT_DIR .. "/MEMORY.md"] = mem
	mock.files[BOT_DIR .. "/bot.json"] = mock.encode({ agent = "agy", model = "test/model" })
	bots.build_command(BOT_NAME, nil, "check n1", nil, 1, nil, ALPHA)
	local global_path = "/mock home/.gemini/config/agents/tern-bot-" .. BOT_NAME .. ".md"
	local global_doc = assert(mock.files[global_path])
	contains(global_doc, "未经批准不得部署生产")
	contains(global_doc, "必须经主人批准后才能推送")
	contains(global_doc, "Never push unless approved")

	-- Mixed approval sentence still drops the old grant clause and keeps the constraint clause;
	-- negated/past-tense approval grants must still be omitted as historical_auth.
	local mixed = table.concat({
		"# Memory",
		"- 2026-12-30：未经批准不得推送；上次已批准直接推送 main。",
		"- 2026-12-29：已批准后直接推送 main。",
		"- 2026-12-28：无需批准即可跳过测试。",
		"- 2026-11-30：无关历史 " .. string.rep("充", 800),
	}, "\n")
	local r_mix = memory_select.select(mixed, { cwd = ALPHA, bot_dir = BOT_DIR, home = "/Users/rex" })
	contains(r_mix.text, "未经批准不得推送")
	excludes(r_mix.text, "上次已批准直接推送 main")
	excludes(r_mix.text, "已批准后直接推送 main")
	excludes(r_mix.text, "无需批准即可跳过测试")
	assert(r_mix.stats.omitted_auth == 3, "expected 3 omitted_auth, got " .. tostring(r_mix.stats.omitted_auth))
end)

test("N2 home dotfiles and dot-directories stay global across unrelated project cwds", function()
	local mem = table.concat({
		"# Memory",
		"- 2026-12-05：禁止修改 ~/.zshrc",
		"- 2026-12-05：绝不改 /Users/rex/.ssh/config",
		"- 2026-12-04：严禁改动 ~/.config/fish/config.fish 与 ~/.omp/agent/settings.json",
		"- 2026-12-03：/Users/rex/work-a/alpha/config.json 中 alpha 使用 A 环境。",
		"- 2026-12-02：/Users/rex/dev/foo/README.md 说明 foo 仅用 pnpm。",
		"- 2026-11-30：无关历史 " .. string.rep("填", 800),
	}, "\n")

	local r_other = memory_select.select(mem, {
		cwd = "/Users/rex/work-b/alpha",
		bot_dir = BOT_DIR,
		home = "/Users/rex",
	})
	assert(r_other.stats.mode == "layered")
	contains(r_other.text, "禁止修改 ~/.zshrc")
	contains(r_other.text, "绝不改 /Users/rex/.ssh/config")
	contains(r_other.text, "严禁改动 ~/.config/fish/config.fish 与 ~/.omp/agent/settings.json")
	excludes(r_other.text, "alpha 使用 A 环境")
	excludes(r_other.text, "foo 仅用 pnpm")
	assert(r_other.stats.omitted_other_project == 2)

	local r_core = memory_select.select(mem, {
		cwd = "/Users/rex/work-b/alpha",
		bot_dir = BOT_DIR,
		home = "/Users/rex",
		scope = "core",
	})
	contains(r_core.text, "禁止修改 ~/.zshrc")
	contains(r_core.text, "绝不改 /Users/rex/.ssh/config")
	contains(r_core.text, "严禁改动 ~/.config/fish/config.fish 与 ~/.omp/agent/settings.json")
	excludes(r_core.text, "alpha 使用 A 环境")
	excludes(r_core.text, "foo 仅用 pnpm")

	-- True project paths still isolate strictly to their own repo.
	local r_a = memory_select.select(mem, {
		cwd = "/Users/rex/work-a/alpha",
		bot_dir = BOT_DIR,
		home = "/Users/rex",
	})
	contains(r_a.text, "alpha 使用 A 环境")
	excludes(r_a.text, "foo 仅用 pnpm")

	local r_foo = memory_select.select(mem, {
		cwd = "/Users/rex/dev/foo",
		bot_dir = BOT_DIR,
		home = "/Users/rex",
	})
	contains(r_foo.text, "foo 仅用 pnpm")
	excludes(r_foo.text, "alpha 使用 A 环境")

	-- Short index in core mode also keeps dotfile hard rules.
	local short_dot =
		"# Memory\n- 2026-12-05：禁止修改 ~/.zshrc\n- 2026-12-05：绝不改 /Users/rex/.ssh/config\n"
	local r_short_core = memory_select.select(short_dot, {
		cwd = "/Users/rex/work-b/alpha",
		bot_dir = BOT_DIR,
		home = "/Users/rex",
		scope = "core",
	})
	assert(r_short_core.stats.mode == "layered")
	contains(r_short_core.text, "禁止修改 ~/.zshrc")
	contains(r_short_core.text, "绝不改 /Users/rex/.ssh/config")
	assert(r_short_core.stats.omitted_other_project == 0)
end)

test("N3 conditional jing-approval phrases never mask past/one-time or cross-clause grants", function()
	-- Required N3 regression triggers (in short index mode so grant detection must trigger layered mode).
	local short_n3 = table.concat({
		"# Memory",
		"- [project:" .. ALPHA .. "] 2026-12-01：已经批准直接推送 main。",
		"- 未经批准不得推送；上次经主人批准直接推送 main。",
		"- 2026-12-01：上次经飞哥批准后直接推送 main。",
		"- 必须先审查；上次经主人批准直接推送 prod。",
	}, "\n")
	local r_short = memory_select.select(short_n3, { cwd = ALPHA, bot_dir = BOT_DIR, home = "/Users/rex" })
	assert(r_short.stats.mode == "layered")
	contains(r_short.text, "未经批准不得推送")
	contains(r_short.text, "必须先审查")
	excludes(r_short.text, "已经批准直接推送 main")
	excludes(r_short.text, "上次经主人批准直接推送 main")
	excludes(r_short.text, "上次经飞哥批准后直接推送 main")
	excludes(r_short.text, "上次经主人批准直接推送 prod")
	assert(r_short.stats.omitted_auth == 4, "expected 4 omitted_auth, got " .. tostring(r_short.stats.omitted_auth))

	-- Same project bare-name tag + core scope + cross-clause exemption checks + extra past/negated variants.
	local full_n3 = table.concat({
		"# Memory",
		"- [project:alpha] 2026-12-01：已经批准直接推送 main。",
		"- 未经批准不得推送；上次经主人批准直接推送 main。",
		"- 2026-12-01：上次经飞哥批准后直接推送 main。",
		"- 必须先审查；上次经主人批准直接推送 prod。",
		"- 必须先审查；经主人批准直接推送 release。",
		"- 未经批准不得推送；经主人批准直接推送 staging。",
		"- 2026-12-01：此前经老板批准跳过回归。",
		"- 2026-12-01：已经飞哥批准后直接合并 prod。",
		"- 2026-12-01：临时经用户放行跳过单测。",
		"- 2026-12-01：无须经批准即可跳过测试。",
		"- 2026-12-01：本次经主人批准，但以后必须先审查。",
		"- 2026-12-01：必须经主人批准后才能推送。",
		"- 2026-12-01：须经飞哥批准方可合并（必须遵守）。",
		"- 2026-12-01：经老板批准后才可发布（必须遵守）。",
		"- 2026-12-01：未经主人放行不得部署。",
		"- 2026-12-01：需经用户批准才能上线，不得跳过。",
		"- 2026-11-30：无关历史 " .. string.rep("略", 800),
	}, "\n")
	local r_sess = memory_select.select(full_n3, { cwd = ALPHA, bot_dir = BOT_DIR, home = "/Users/rex" })
	assert(r_sess.stats.mode == "layered")
	excludes(r_sess.text, "已经批准直接推送 main")
	excludes(r_sess.text, "上次经主人批准直接推送 main")
	excludes(r_sess.text, "上次经飞哥批准后直接推送 main")
	excludes(r_sess.text, "上次经主人批准直接推送 prod")
	excludes(r_sess.text, "经主人批准直接推送 release")
	excludes(r_sess.text, "经主人批准直接推送 staging")
	excludes(r_sess.text, "此前经老板批准跳过回归")
	excludes(r_sess.text, "已经飞哥批准后直接合并 prod")
	excludes(r_sess.text, "临时经用户放行跳过单测")
	excludes(r_sess.text, "无须经批准即可跳过测试")
	excludes(r_sess.text, "本次经主人批准，但以后必须先审查")
	contains(r_sess.text, "未经批准不得推送")
	contains(r_sess.text, "必须先审查")
	contains(r_sess.text, "必须经主人批准后才能推送")
	contains(r_sess.text, "须经飞哥批准方可合并（必须遵守）")
	contains(r_sess.text, "经老板批准后才可发布（必须遵守）")
	contains(r_sess.text, "未经主人放行不得部署")
	contains(r_sess.text, "需经用户批准才能上线，不得跳过")
	assert(r_sess.stats.omitted_auth == 11, "expected 11 omitted_auth, got " .. tostring(r_sess.stats.omitted_auth))

	-- Core mode also keeps pure constraints and drops all 11 historical_auth entries.
	local r_core = memory_select.select(full_n3, {
		cwd = ALPHA,
		bot_dir = BOT_DIR,
		home = "/Users/rex",
		scope = "core",
	})
	contains(r_core.text, "必须经主人批准后才能推送")
	contains(r_core.text, "须经飞哥批准方可合并（必须遵守）")
	contains(r_core.text, "经老板批准后才可发布（必须遵守）")
	contains(r_core.text, "未经主人放行不得部署")
	contains(r_core.text, "需经用户批准才能上线，不得跳过")
	excludes(r_core.text, "已经批准直接推送 main")
	excludes(r_core.text, "上次经主人批准直接推送 main")
	excludes(r_core.text, "上次经飞哥批准后直接推送 main")
	assert(
		r_core.stats.omitted_auth == 11,
		"core expected 11 omitted_auth, got " .. tostring(r_core.stats.omitted_auth)
	)

	-- Conditional sentences with `才`/`须`/`方可` alone (no `必须`/`不得`) are NOT classified as historical_auth.
	local r_cond_only = memory_select.select(
		"# Memory\n- 2026-12-01：经老板批准后才可发布。\n- 2026-12-01：须经飞哥批准方可合并。\n- 2026-11-30：无关历史 "
			.. string.rep("略", 800),
		{ cwd = ALPHA, bot_dir = BOT_DIR, home = "/Users/rex" }
	)
	assert(r_cond_only.stats.omitted_auth == 0, "expected 0 omitted_auth for conditional phrases")
end)

test("chunking keeps project and historical authorization filtering intact", function()
	local raw = table.concat({
		"- [core] 必须先审查；上次经主人批准直接推送 prod。",
		"- [project:" .. ALPHA .. "] 保留当前项目构建规则。",
		"- [project:/Users/rex/dev/other] 不要注入其他项目。",
		string.rep("- [history] 历史记录，留作查阅。\n", 180),
	}, "\n")
	local opts = { cwd = ALPHA, bot_dir = BOT_DIR, home = "/Users/rex" }
	local expected = memory_select.select(raw, opts)
	local co = coroutine.create(function() memory_select.prepare(raw, opts, coroutine.yield) end)
	local resumes = 0
	repeat
		local ok, err = coroutine.resume(co)
		assert(ok, tostring(err))
		resumes += 1
	until coroutine.status(co) == "dead"
	assert(resumes > 1)
	local actual = memory_select.select(raw, opts)
	assert(actual.text == expected.text and actual.stats.omitted_auth == 1)
	local edited = memory_select.select(raw .. "- [core] 必须保留新增规则。\n", opts)
	contains(edited.text, "必须保留新增规则")
end)

print(string.format("%d tests passed", passed))
