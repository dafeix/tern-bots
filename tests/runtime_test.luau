--!strict
local mock = require("./mock_tern")
local timers: { () -> () } = {}
local calls: { any } = {}
local reject_start = false
local api: any = table.clone(mock.api)
api.timer = function(_, callback) table.insert(timers, callback) end
api.process = {
	run = function(argv, opts)
		if reject_start then error("PRIVATE_PROCESS_ERROR") end
		local call = { argv = argv, opts = opts }
		table.insert(calls, call)
		return { next = function(_, callback) call.complete = callback end }
	end,
}
api.ui = { el = function(tag, props, children) return { tag = tag, props = props, children = children } end }
-- selene: allow(incorrect_standard_library_use)
tern = api
local bots = require("../lib/bots")
local diagnostic = require("../lib/runtime")
local runtime = require("../blocks/runtime")
local base = "/mock home/bots/fixture"
local cwd = "/PRIVATE_FOLDER"
local render_count = 0
local function setup()
	mock.reset()
	table.clear(timers)
	table.clear(calls)
	render_count = 0
	reject_start = false
	return {
		alive = true,
		window = "window",
		tern_session_id = 1,
		focused_cwd = cwd,
		cx = {
			render = function()
				render_count += 1
			end,
		},
		live = {},
	}
end

local function write_config(config: any) mock.files[base .. "/bot.json"] = mock.encode(config) end

local function has(text: string, wanted: string) assert(string.find(text, wanted, 1, true), "missing: " .. wanted) end

local function hides(text: string, forbidden: string)
	assert(not string.find(text, forbidden, 1, true), "diagnostic disclosed: " .. forbidden)
end

local function view(s: any, meta: bots.BotMeta): string
	local tree = runtime.render(
		s,
		meta,
		function(label, action, options) return { label = label, action = if not options.disabled then action else nil } end
	)
	return mock.encode(tree)
end

local s: any = setup()
write_config({
	agent = "omp",
	model = "anthropic/PRIVATE_MODEL",
	readOnly = true,
	addDirs = { "/PRIVATE_DIR" },
	mcps = { "PRIVATE_MCP" },
	hindsightBank = "PRIVATE_BANK",
	dispatchAllow = { "PRIVATE_TARGET", "PRIVATE_TARGET" },
	skills = { mode = "allowlist", include = { "overlap", "shared", "@PRIVATE_PACK", "/PRIVATE_SKILL" } },
})
mock.directories[base .. "/skills"] = { "overlap.md" }
mock.directories[cwd .. "/.agents/skills"] = { "overlap.md", "work.md" }
mock.directories["/mock home/bots/.skills"] = { "overlap.md", "shared.md" }
s.live.fixture = {
	{ state = "working", cwd = cwd, last_message = "PRIVATE_MESSAGE", sid = "PRIVATE_SID", model = "sonnet" },
	{ state = "waiting_input" },
	{ state = "idle" },
	{ state = "exited" },
	{ state = "PRIVATE_STATE" },
}
local meta = bots.get_meta("fixture")
local initial = view(s, meta)
has(initial, "尚未刷新")
has(initial, "运行 1 · 待确认 1 · 空闲 1 · 已退出 1 · 未知 1")
has(initial, "实际后端、认证、限流及 Provider 并发")
has(initial, "sonnet")
assert(#timers == 0 and #calls == 0)
runtime.refresh(s, meta)
runtime.refresh(s, meta)
assert(#timers == 1 and render_count == 0)
has(view(s, meta), "读取中")
timers[1]()
assert(render_count == 1 and #calls == 0)
local text = view(s, meta)
has(text, "自定义（已脱敏） · Provider 前缀 Anthropic")
has(text, "内置工具白名单：read,grep,glob,lsp,web_search,todo,ask,recall,reflect")
has(text, "不是系统沙箱")
has(text, "Bot 私有 1、工作区 1、团队共享 1")
has(text, "可见同名候选被覆盖 2 项")
has(text, "缺失 2 项")
has(text, "1 个不同的配置目标")
has(text, "已指定自定义库（标识已脱敏）")
for _, forbidden in { "PRIVATE_", "overlap", "shared.md", "work.md" } do
	hides(text, forbidden)
end
s.live.fixture = { { state = "idle" } }
has(view(s, meta), "运行 0 · 待确认 0 · 空闲 1")
print("ok - render is passive, configuration is projected, and observed load stays live")

s = setup()
write_config({ agent = "pi", mcps = {}, dispatchAllow = {} })
meta = bots.get_meta("fixture")
text = mock.encode(diagnostic.snapshot(meta, nil))
has(text, "已配置空列表")
has(text, "启动指定库 feige-fixture")
has(text, "无允许目标")
has(text, "继承的技能来源、遮蔽和缺失由 Agent 决定，未知")
write_config({ agent = "claude", model = "sonnet", readOnly = true, dispatchAllow = "*" })
text = mock.encode(diagnostic.snapshot(bots.get_meta("fixture"), nil))
has(text, "sonnet")
has(text, "不支持；已配置开启")
has(text, "任意目标（仍受自身、祖先和层数限制）")
hides(text, "内置工具白名单")
print("ok - explicit deny-all differs from inheritance and unsupported read-only is not advertised as effective")

s = setup()
for _, url in
	{
		false,
		"https://localhost:123/health",
		"http://127.0.0.1:123/health",
		"http://localhost:0/health",
		"http://localhost:65536/health",
		"http://localhost:123/health?PRIVATE_QUERY",
		"http://localhost:123/health#frag",
		"http://localhost:123@remote:123/health",
		"http://LOCALHOST:123/health",
		"http://localhost:123/health/",
		"http://localhost:123/health\n",
		"http://remote:123/health",
	}
do
	diagnostic.health(url, function(status)
		has(status, "未检查")
		hides(status, "PRIVATE_")
	end)
end
assert(#calls == 0)
local endpoint = "http://localhost:123/health"
local function result(status: number?, stdout: string, wanted: string)
	local observed: string? = nil
	diagnostic.health(endpoint, function(value) observed = value end)
	local call = calls[#calls]
	assert(observed == nil and call.opts.timeout_ms == 2500)
	assert(
		table.concat(call.argv, " ")
			== "/usr/bin/curl --disable --noproxy * --proto =http --resolve localhost:123:127.0.0.1 --silent --max-time 2 --output /dev/null --write-out %{http_code} --url "
				.. endpoint
	)
	call.complete(
		if status then { status = status, stdout = stdout, stderr = "PRIVATE_ERROR" } else nil,
		"PRIVATE_TIMEOUT"
	)
	has(assert(observed), wanted)
	hides(assert(observed), "PRIVATE_")
end
result(0, "204", "返回 2xx（不证明 Bot 已连接）")
result(0, "302", "未通过")
result(0, "401", "未通过")
result(0, "200PRIVATE_OUTPUT", "未通过")
result(28, "200", "未通过")
result(nil, "", "未通过")
reject_start = true
diagnostic.health(endpoint, function(value)
	has(value, "无法启动")
	hides(value, "PRIVATE_")
end)
print("ok - localhost-only, credential-free request and bounded status projection")

s = setup()
s.runtime_hindsight_health_url = endpoint
write_config({ agent = "agy", hindsightBank = "PRIVATE_BANK" })
meta = bots.get_meta("fixture")
has(mock.encode(diagnostic.snapshot(meta, nil)), "已指定自定义库（标识已脱敏）")
runtime.refresh(s, meta)
timers[1]()
s.tern_session_id = 2
runtime.refresh(s, meta)
timers[2]()
calls[1].complete({ status = 0, stdout = "200" })
assert(render_count == 0)
calls[2].complete({ status = 0, stdout = "204" })
assert(render_count == 1)
has(view(s, meta), "返回 2xx")
has(view(s, bots.get_meta("fixture")), "尚未刷新")
runtime.refresh(s, meta)
s.focused_cwd = "/other"
timers[3]()
assert(#calls == 2)
s.focused_cwd = cwd
has(view(s, meta), "尚未刷新")
runtime.refresh(s, meta)
timers[4]()
s.alive = false
calls[3].complete({ status = 0, stdout = "200" })
assert(render_count == 1)
print("ok - superseded, out-of-context, and disposed callbacks cannot update the sidebar")

s = setup()
write_config({ agent = "omp", model = "envision_prd/gpt-6.3-astra" })
s.runtime_hindsight_health_url = endpoint
meta = bots.get_meta("fixture")
runtime.refresh(s, meta)
timers[1]()
calls[1].complete({ status = 0, stdout = "200" })
assert(calls[2].argv[#calls[2].argv] == "http://localhost:123/v1/default/banks/feige-fixture/stats")
calls[2].complete({
	status = 0,
	stdout = mock.encode({
		bank_id = "feige-fixture",
		pending_operations = 2,
		pending_consolidation = 0,
		failed_operations = "PRIVATE",
		details = "PRIVATE",
	}) .. "\n200",
})
text = view(s, meta)
has(text, "待处理 2 · 待整合 0 · 失败 未知")
has(text, "Provider 前缀 Envision PRD")
hides(text, "PRIVATE")
runtime.refresh(s, meta)
timers[2]()
calls[3].complete({ status = 0, stdout = "200" })
calls[4].complete({ status = 0, stdout = mock.encode({ bank_id = "PRIVATE", pending_operations = 9 }) .. "\n200" })
has(view(s, meta), "库身份无法核实")
hides(view(s, meta), "PRIVATE")
print("ok - bank identity, queue metrics and local provider without credential disclosure")
