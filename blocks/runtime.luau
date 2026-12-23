--!strict
local ui = tern.ui
local diagnostic = require("../lib/runtime")
local runtime = { REFRESH_ACTION = "runtime-refresh" }

type Scope = {
	meta: any,
	window: any,
	session: any,
	cwd: string?,
	port: number?,
	pending: boolean,
	rows: { diagnostic.Row }?,
	health: string?,
}

local function current(s: any, scope: Scope): boolean
	return scope.window == s.window
		and scope.session == s.tern_session_id
		and scope.cwd == s.focused_cwd
		and scope.port == diagnostic.health_port(s.runtime_hindsight_health_url)
end

local function cached(s: any, meta: any): Scope?
	local scope: Scope? = s.runtime_diagnostic
	return if scope and scope.meta == meta and current(s, scope) then scope else nil
end

function runtime.refresh(s: any, meta: any)
	local previous = cached(s, meta)
	if s.alive == false or (previous and previous.pending) then return end
	local scope: Scope = {
		meta = meta,
		window = s.window,
		session = s.tern_session_id,
		cwd = s.focused_cwd,
		port = diagnostic.health_port(s.runtime_hindsight_health_url),
		pending = true,
	}
	s.runtime_diagnostic = scope
	local function active(): boolean
		if s.alive == false or s.runtime_diagnostic ~= scope or not scope.pending then return false end
		if current(s, scope) then return true end
		s.runtime_diagnostic = nil
		return false
	end
	local function finish(rows: { diagnostic.Row }?, health: string?)
		if not active() then return end
		scope.rows, scope.health, scope.pending = rows, health, false
		s.cx:render()
	end
	local scheduled = pcall(tern.timer, 1, function()
		if not active() then return end
		local ok, rows, bank = pcall(diagnostic.snapshot, meta, scope.cwd)
		diagnostic.health(s.runtime_hindsight_health_url, function(health, reachable)
			if not active() then return end
			if ok and bank and scope.port and reachable then
				diagnostic.stats(scope.port, bank, function(stats) finish(rows, health .. "；" .. stats) end)
			else
				finish(if ok then rows else nil, health)
			end
		end)
	end)
	if not scheduled then finish(nil, nil) end
end

local function row(label: string, value: string): any
	return ui.el("div", { key = label, class = "tb-label", text = label .. "：" .. value })
end

-- The sidebar owns mounting and routing REFRESH_ACTION to refresh for the currently displayed meta.
function runtime.render(s: any, meta: any, btn: any): any
	local scope = cached(s, meta)
	local pending = scope ~= nil and scope.pending
	local entries = if type(s.live) == "table" then s.live[meta.name] else nil
	local children: { any } = {
		ui.el("div", { key = "title", class = "tb-label", text = "运行环境诊断（只读）" }),
		btn(if pending then "读取中…" else "刷新诊断", runtime.REFRESH_ACTION, {
			key = "refresh",
			size = "sm",
			variant = "ghost",
			disabled = pending,
		}),
		row("已观测 · 当前会话的 Bot 分块状态（不是 Provider 负载）", diagnostic.load(entries)),
		row("宿主报告 · 当前项目模型", diagnostic.observed(entries, s.focused_cwd)),
		row("未知 · 模型别名的实际后端、认证、限流及 Provider 并发", "未发起外部探测"),
		row("未知 · 实际技能、只读/MCP/目录限制", "未提供生效证据"),
		row("未知 · 当前 Bot 实际连接的库", "本机服务统计不能证明会话已接入"),
		row("本机服务证据 · Hindsight", if scope and scope.health then scope.health else "未检查"),
	}
	if scope and scope.rows then
		for _, item in scope.rows do
			table.insert(children, row("配置 · " .. item.label, item.value))
		end
	else
		table.insert(
			children,
			row("配置预览", if pending then "读取中" elseif scope then "无法读取" else "尚未刷新")
		)
	end
	return ui.el("div", { key = "runtime-diagnostic" }, children)
end

return runtime
