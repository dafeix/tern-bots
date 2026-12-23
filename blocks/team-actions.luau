--!strict
local bots = require("../lib/bots")
local policy = require("../lib/team_policy")
local jobs = require("./team-jobs")
local actions = {}
local ctx: any

function actions.init(deps: any) ctx = deps end

local function batch(cx: any, p: any)
	if not p.cwd or p.cwd ~= ctx.cwd(cx) or not p.items or p.session ~= ctx.session(cx) then
		error("当前项目或会话已变化，请重新确认")
	end
	local sent = 0
	for _, expected in p.items do
		local e = ctx.live(cx, expected.pane)
		if
			not e
			or not policy.matches(expected, e)
			or not policy.batch(p.action, e, p.cwd, p.keep)
			or cx.session:focused() == e.pane
		then
			continue
		end
		local ok = pcall(function()
			if p.action == "stop-all" then
				cx.agents:interrupt(e.pane)
			else
				cx.layout:close(e.pane)
			end
		end)
		if ok then
			sent += 1
		end
	end
	cx:toast(
		"info",
		"已提交 " .. sent .. " 项，跳过或失败 " .. (#p.items - sent) .. " 项",
		"实际结果以分块状态为准"
	)
end

local function pane_action(cx: any, p: any)
	local e = ctx.live(cx, p.pane)
	if not e or not policy.matches(p.item, e) then error("分块已变化，操作取消") end
	if p.action == "pin" then
		local item = table.clone(ctx.owner(e.pane))
		item.pinned = p.pin == true
		if not ctx.save(e.pane, item) then error("无法保存固定状态") end
		ctx.disarm(e.pane)
	elseif p.action == "park" and not e.parked then
		ctx.mark(e.pane, ctx.session(cx))
		local ok, why = cx.layout:park(e.pane)
		if not ok then error(why or "无法停靠") end
	elseif p.action == "restore" and e.parked then
		if not ctx.focus(cx, e.pane) then error("无法恢复") end
	end
end

local function task_action(cx: any, p: any)
	local job, t = jobs.lookup(p.job_id, p.index)
	if not t then error("任务记录不可用") end
	if job.window ~= cx:window_key() or job.session ~= ctx.session(cx) then
		error("请回到原窗口和会话操作")
	end
	local e = if t.pane then ctx.live(cx, t.pane) else nil
	if
		e
		and (
			not e.owned
			or e.bot ~= t.bot
			or e.cwd ~= t.cwd
			or e.identity ~= t.identity
			or ctx.owner(e.pane).job_id ~= job.job_id
		)
	then
		error("分块已更换，拒绝操作")
	end
	if p.action == "jump" or p.action == "interrupt" then
		if not e or t.done then error("任务已结束或分块不可用") end
		if p.action == "jump" then
			if not ctx.focus(cx, e.pane) then error("无法恢复分块") end
		elseif e.state == "working" or e.state == "waiting_input" then
			cx.agents:interrupt(e.pane)
		else
			error("分块已空闲")
		end
	elseif p.action == "resume" then
		if e then
			if not ctx.focus(cx, e.pane) then error("无法恢复分块") end
			return
		end
		if not t.done or not t.sid or (t.agent ~= "omp" and t.agent ~= "pi") then
			error("此任务没有可恢复的本地历史")
		end
		for _, entry in ctx.entries(cx) do
			if entry.sid == t.sid and entry.bot == t.bot then
				if not ctx.focus(cx, entry.pane) then error("历史会话已打开") end
				return
			end
		end
		local sessions = bots.list_sessions(t.bot, math.huge, job.session)
		for _, sess in sessions do
			if sess.agent == t.agent and sess.id == t.sid then
				ctx.start(cx, t.bot, "", t.cwd, t.sid, nil, nil, t.agent)
				return
			end
		end
		error("历史文件已不可用")
	elseif p.action == "retry" then
		if
			t.state ~= "failed"
			or not t.done
			or t.can_retry ~= true
			or (not t.pane and t.not_started ~= true)
			or (e and e.state ~= "idle" and e.state ~= "exited")
		then
			error("仅可重试明确失败且已结束的任务")
		end
		if type(p.prompt) ~= "string" or not p.prompt:find("%S") or #p.prompt > 131072 then
			error("请提供本次任务内容（最多 128 KiB）")
		end
		if not bots.is_bot(t.bot) or not pcall(tern.fs.list, t.cwd) then error("Bot 或工作区已不可用") end
		if job.dispatcher ~= "本机用户" then
			if not bots.is_bot(job.dispatcher) then error("无法核实派单人") end
			local config, err = bots.read_json(job.dispatcher)
			if err then error(err) end
			local allowed, why = bots.check_dispatch(job.dispatcher, t.bot, job.ancestors, job.depth, config)
			if not allowed then error(why) end
		end
		local token = bots.new_session_id()
		local id = "job-" .. token
		local chosen = if p.use_fallback then assert(t.fallback_model, "没有备用模型") else t.model
		jobs.launch(
			cx,
			{
				job_id = id,
				retry_of = { job_id = job.job_id, index = p.index },
				ancestors = job.ancestors,
				depth = job.depth,
				tasks = { { bot = t.bot, prompt = p.prompt, cwd = t.cwd, keep_pane = true, model = chosen } },
			},
			job.dispatcher,
			token,
			function() return true end,
			function(res, now)
				if now then
					now:toast(
						if res.error then "error" else "info",
						if res.error then "重试失败" else "已新建重试任务",
						res.error or id
					)
				end
				return true
			end
		)
	end
end

function actions.run(cx: any, p: any)
	local ok, err = pcall(function()
		if p.op == "team_batch" then
			batch(cx, p)
		elseif p.op == "team_pane" then
			pane_action(cx, p)
		else
			task_action(cx, p)
		end
	end)
	if not ok then cx:toast("error", "团队操作未完成", tostring(err)) end
	ctx.sync(cx)
end
return actions
