--!strict
-- Read-only diagnostics. Project values into display-safe rows before caching them.
local bots = require("./bots")
local tern_types = require("./tern_types")
local tern: tern_types.Api = tern

local runtime = {}
local UNKNOWN = "未知"
local agents: { [string]: string } = { omp = "OMP", pi = "Pi", claude = "Claude", codex = "Codex", agy = "AGY" }
local providers: { [string]: string } = {
	anthropic = "Anthropic",
	openai = "OpenAI",
	["google-gemini"] = "Google Gemini",
	google = "Google",
	["github-copilot"] = "GitHub Copilot",
	openrouter = "OpenRouter",
	["openai-codex"] = "OpenAI Codex",
	["azure-openai"] = "Azure OpenAI",
	["amazon-bedrock"] = "Amazon Bedrock",
	ollama = "Ollama",
}
providers.envision_prd = "Envision PRD"
providers.envision = "Envision"
providers.kiro = "Kiro"
providers["aiclient2api-codex"] = "AIClient2API Codex"
providers["aiclient2api-kiro"] = "AIClient2API Kiro"
local aliases: { [string]: boolean } = { auto = true, default = true, sonnet = true, opus = true, haiku = true }
local sources: { [string]: string } = {
	private = "Bot 私有",
	workspace = "工作区",
	bots = "团队共享",
	agents = "用户共享",
	["omp-plugin"] = "OMP 插件",
	claude = "Claude 共享",
	custom = "显式引用",
}
local source_order = { "private", "workspace", "bots", "agents", "omp-plugin", "claude", "custom" }

export type Row = { label: string, value: string }

local function model(selector: string?): string
	if not selector or selector == "" then return "未指定；由 Agent 选择" end
	local prefix, id = string.match(selector, "^([a-z][a-z0-9_%-]*)/([^/]+)$")
	local provider = if prefix then providers[prefix] else nil
	local alias = id or selector
	local shown = if aliases[alias]
			or alias:match("^gpt%-%d+%.%d+%-%a+$")
			or alias:match("^claude%-%a+%-%d[%d%-]*%a*$")
			or alias:match("^gemini%-[%w%-]+$")
		then alias
		else "自定义（已脱敏）"
	return shown .. (if provider then " · Provider 前缀 " .. provider else " · Provider 未确认")
end

function runtime.observed(entries: { any }?, cwd: string?): string
	local found, labels = {}, {}
	for _, entry in entries or {} do
		if entry.cwd ~= cwd or entry.state == "exited" or type(entry.model) ~= "string" or entry.model == "" then
			continue
		end
		local name = entry.model
		local label = if name:match("^[%w_%-]+/gpt%-%d[%w%.%-]*$")
				or name:match("^claude%-%a+%-%d[%d%-]*$")
				or name:match("^gpt%-%d[%w%.%-]*$")
			then name
			else model(name)
		if not found[label] then
			found[label] = true
			table.insert(labels, label)
		end
	end
	return if #labels > 0 then table.concat(labels, "、") else UNKNOWN
end

local function capability(value: boolean?): string
	return if value == true then "支持" elseif value == false then "不支持" else "能力未知"
end

local function capability_detail(value: boolean?, configured: string): string
	return capability(value) .. "；" .. configured
end

local function config_rows(meta: bots.BotMeta, configured_read_only: boolean): { Row }
	local caps = bots.capabilities(meta.agent)
	local tools = if meta.agent == "omp"
		then bots.OMP_READ_ONLY_TOOLS
		elseif meta.agent == "pi" then "read,grep,find,ls"
		else nil
	local tool_detail = if caps.read_only == true
			and meta.read_only
			and tools
		then "；内置工具白名单：" .. tools
		else ""
	local mcps = meta.mcps
	local mode_label = bots.SKILL_MODE_LABELS[meta.skill_config.mode]
	return {
		{ label = "Agent / 模型别名", value = (agents[meta.agent] or UNKNOWN) .. " · " .. model(meta.model) },
		{
			label = "只读",
			value = capability_detail(
				caps.read_only,
				if configured_read_only then "已配置开启" else "未配置开启"
			) .. tool_detail .. "；不是系统沙箱",
		},
		{
			label = "MCP",
			value = capability_detail(
				caps.mcps,
				if not mcps
					then "继承配置"
					elseif #mcps == 0 then "已配置空列表"
					else ("已配置 %d 项"):format(#mcps)
			),
		},
		{
			label = "额外目录",
			value = capability_detail(caps.add_dirs, ("已配置 %d 项"):format(#meta.add_dirs)),
		},
		{
			label = "技能",
			value = capability_detail(
				caps.skills,
				(if type(mode_label) == "string" then mode_label else UNKNOWN)
					.. "；工作区选项"
					.. (if meta.skill_config.include_workspace then "开启" else "关闭")
			),
		},
	}
end

local function dispatch(allow: any): string
	if allow == nil then return "无显式名单；按默认规则（配置不可读时不能确认）" end
	if allow == "*" then return "任意目标（仍受自身、祖先和层数限制）" end
	if type(allow) ~= "table" then return "配置无效" end
	if #allow == 0 then return "无允许目标" end
	local count = 0
	local seen: { [string]: boolean } = {}
	for _, target in allow do
		if type(target) == "string" and target ~= "" and not seen[target] then
			seen[target] = true
			count += 1
		end
	end
	return ("名单：%d 个不同的配置目标；未验证目标或当前调用链"):format(count)
end

local function skill_preview(name: string, cwd: string?, json: { [string]: any }, cfg: bots.SkillConfig): string
	if cfg.mode == "inherit" then
		local private = bots.list_skill_entries(bots.dir(name) .. "/skills")
		return ("Bot 私有 %d 项；继承的技能来源、遮蔽和缺失由 Agent 决定，未知"):format(#private)
	end

	local shared = bots.discover_shared_skills()
	local resolved = bots.resolve_skills(name, cwd, json, shared, bots.load_skill_packs())
	local by_path: { [string]: string } = {}
	local candidates: { [string]: number } = {}
	local function add(skill: string, path: string, source: string)
		if by_path[path] == nil then candidates[skill] = (candidates[skill] or 0) + 1 end
		by_path[path] = if sources[source] then source else "custom"
	end
	for _, entry in shared do
		add(entry.name, entry.path, entry.source)
	end
	if cfg.include_workspace and cwd and cwd ~= "" and cwd ~= bots.dir(name) then
		for _, entry in bots.list_skill_entries(cwd .. "/.agents/skills") do
			add(entry.name, entry.path, "workspace")
		end
	end
	for _, entry in bots.list_skill_entries(bots.dir(name) .. "/skills") do
		add(entry.name, entry.path, "private")
	end
	local counts: { [string]: number } = {}
	local shadowed = 0
	for i, path in resolved.paths do
		local source = by_path[path] or "custom"
		counts[source] = (counts[source] or 0) + 1
		if by_path[path] then
			shadowed += math.max(0, (candidates[resolved.names[i]] or 0) - 1)
		end
	end
	local parts = {}
	for _, source in source_order do
		if counts[source] then table.insert(parts, ("%s %d"):format(sources[source], counts[source])) end
	end
	return (if #parts > 0 then table.concat(parts, "、") else "无已解析条目")
		.. ("；可见同名候选被覆盖 %d 项（共享层内部未知）；缺失 %d 项"):format(
			shadowed,
			#resolved.missing
		)
		.. (if cfg.include_workspace and not cwd then "；工作区未知，未纳入" else "")
end

function runtime.snapshot(meta: bots.BotMeta, cwd: string?): ({ Row }, string?)
	local ok, json, problem = pcall(bots.read_json, meta.name)
	local readable = ok and not problem and type(json) == "table"
	local rows = config_rows(meta, readable and json.readOnly == true)
	local bank = if readable then json.hindsightBank else nil
	local supported = meta.agent == "omp" or meta.agent == "pi" or meta.agent == "agy"
	local standard = readable and supported and (bank == nil or bank == "")
	local expected = if standard then "feige-" .. meta.name else nil
	table.insert(rows, {
		label = "Hindsight 启动配置",
		value = if not supported
			then "当前 Agent 没有团队 Hindsight 启动覆盖"
			elseif type(bank) == "string" and bank ~= "" then "已指定自定义库（标识已脱敏）"
			elseif expected then "启动指定库 " .. expected .. "（不代表会话已连接）"
			else UNKNOWN,
	})
	table.insert(rows, { label = "dispatchAllow", value = if readable then dispatch(json.dispatchAllow) else UNKNOWN })
	local preview = UNKNOWN
	if readable then
		local resolved, result = pcall(
			function() return skill_preview(meta.name, cwd, json, bots.read_skill_config(json)) end
		)
		if resolved then preview = result end
	end
	table.insert(rows, { label = "技能解析预览（当前焦点目录；不是运行证据）", value = preview })
	return rows, expected
end

function runtime.load(entries: any): string
	if type(entries) ~= "table" then return "当前会话未提供分块状态" end
	local working, waiting, idle, exited, unknown = 0, 0, 0, 0, 0
	for _, entry in entries do
		local state = if type(entry) == "table" then entry.state else nil
		if state == "working" then
			working += 1
		elseif state == "waiting_input" then
			waiting += 1
		elseif state == "idle" then
			idle += 1
		elseif state == "exited" then
			exited += 1
		else
			unknown += 1
		end
	end
	return ("运行 %d · 待确认 %d · 空闲 %d · 已退出 %d · 未知 %d"):format(
		working,
		waiting,
		idle,
		exited,
		unknown
	)
end

-- Only an explicit localhost health endpoint supplied by the caller is eligible.
-- No curlrc, proxy, redirects, endpoint discovery, response body, or credential sources.
function runtime.health_port(url: unknown): number?
	local port = if type(url) == "string" then string.match(url, "^http://localhost:([0-9]+)/health$") else nil
	local n = if port and #port <= 5 then tonumber(port) else nil
	return if n and n >= 1 and n <= 65535 then n else nil
end

function runtime.health(url: unknown, done: (string, boolean?) -> ())
	local port = runtime.health_port(url)
	if not port then
		done("未检查：未指定允许的 localhost 健康地址")
		return
	end
	local address = tostring(port)
	local argv = {
		"/usr/bin/curl",
		"--disable",
		"--noproxy",
		"*",
		"--proto",
		"=http",
		"--resolve",
		"localhost:" .. address .. ":127.0.0.1",
		"--silent",
		"--max-time",
		"2",
		"--output",
		"/dev/null",
		"--write-out",
		"%{http_code}",
		"--url",
		"http://localhost:" .. address .. "/health",
	}
	local started = pcall(function()
		tern.process.run(argv, { timeout_ms = 2500 }):next(function(res)
			local reachable = res ~= nil and res.status == 0 and string.match(res.stdout, "^2[0-9][0-9]$") ~= nil
			done(
				if reachable
					then "localhost 健康端点返回 2xx（不证明 Bot 已连接）"
					else "localhost 健康端点未通过（不证明 Bot 不可用），积压未知",
				reachable
			)
		end)
	end)
	if not started then done("localhost 健康检查无法启动") end
end

-- No bank discovery or credentials. Only project verified counts from the selected default bank.
function runtime.stats(port: number, bank: string, done: (string) -> ())
	local path = string.gsub(bank, "[^%w_.%-]", function(c) return string.format("%%%02X", string.byte(c)) end)
	local address = tostring(port)
	local args = {
		"/usr/bin/curl",
		"--disable",
		"--noproxy",
		"*",
		"--proto",
		"=http",
		"--resolve",
		"localhost:" .. address .. ":127.0.0.1",
		"--silent",
		"--max-time",
		"2",
		"--max-filesize",
		"65536",
		"--write-out",
		"\\n%{http_code}",
		"--url",
		"http://localhost:" .. address .. "/v1/default/banks/" .. path .. "/stats",
	}
	local function count(n: any): string
		return if type(n) == "number" and n >= 0 and n % 1 == 0 then tostring(n) else UNKNOWN
	end
	local ok = pcall(function()
		tern.process.run(args, { timeout_ms = 2500 }):next(function(res)
			local body = if res and res.status == 0 then res.stdout:match("^(.-)\n200$") else nil
			if not body then
				done("本地库统计不可读，积压未知")
				return
			end
			local valid, data = pcall(tern.json.decode, body)
			if not valid or type(data) ~= "table" or data.bank_id ~= bank then
				done("库身份无法核实，积压未知")
				return
			end
			done(
				bank
					.. " 可读；待处理 "
					.. count(data.pending_operations)
					.. " · 待整合 "
					.. count(data.pending_consolidation)
					.. " · 失败 "
					.. count(data.failed_operations)
			)
		end)
	end)
	if not ok then done("库统计无法启动，积压未知") end
end

return runtime
