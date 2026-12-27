--!strict
local bots = require("../lib/bots")
local policy = require("../lib/team_policy")
local root = bots.ROOT .. "/.jobs/"
local jobs = {}
local tracks: { [number]: any } = {}
local seen: { [string]: boolean } = {}
local ctx: any

function jobs.init(deps: any) ctx = deps end

local function read(path: string, limit: number): any
	local ok, data = pcall(function() return tern.json.decode(tern.fs.read(path, limit)) end)
	return if ok and type(data) == "table" then data else nil
end

function jobs.lookup(id: string, index: number): (any, any)
	if type(id) ~= "string" or not id:match("^[%w_-]+$") or type(index) ~= "number" then return nil, nil end
	local job = read(root .. id .. ".json", 16777216)
	if not job or job.job_id ~= id or type(job.tasks) ~= "table" then return nil, nil end
	return job, job.tasks[index]
end

local function store(op: string, payload: any, cb: (any, any, string?) -> ())
	local ok = pcall(function()
		tern.process
			.run(
				{ "python3", "-I", tern.plugin.dir .. "/lib/job_store.py", op },
				{ stdin = tern.json.encode(payload), timeout_ms = 12000 }
			)
			:next(function(res, _, cx)
				local decoded, value = pcall(tern.json.decode, if res then res.stdout else "")
				if not decoded or type(value) ~= "table" or res.status ~= 0 or value.error then
					cb(
						cx,
						nil,
						if decoded and type(value) == "table"
							then value.error or "任务存储拒绝写入"
							else "任务存储无有效回执"
					)
				else
					cb(cx, value, nil)
				end
			end)
	end)
	if not ok then cb(nil, nil, "无法启动任务存储进程") end
end

-- Keep launch and transitions in order even when a turn ends before launch is durable.
local function flush(tr: any)
	if tr.sending or not tr.pending then return end
	local patch = tr.pending
	tr.sending = true
	local op = if tr.launch then "launch" else "update"
	store(op, { job_id = tr.id, token = tr.token, index = tr.index, patch = patch }, function(cx, job, err)
		tr.sending = false
		if not job then
			tr.failures = (tr.failures or 0) + 1
			if tr.pane then ctx.saved(tr.pane, false) end
			if tr.failures == 1 and cx then
				cx:toast("error", "任务写入失败，保留分块", tr.id .. " · " .. tostring(err))
			end
			tern.timer(math.min(60000, 1000 * 2 ^ math.min(tr.failures - 1, 6)), function() flush(tr) end)
			if tr.ack then
				tr.ack(nil)
				tr.ack = nil
			end
			return
		end
		tr.launch = false
		local item = job.tasks[tr.index]
		if tr.ack then
			tr.ack(item)
			tr.ack = nil
		end
		if item.done then
			tr.pending, tr.next = nil, nil
			if tr.pane and tracks[tr.pane] == tr then
				tracks[tr.pane] = nil
				ctx.saved(tr.pane, item.state == "succeeded" and not tr.failures and item.pane == tr.pane)
			end
			if job.done and cx and not seen[job.job_id] then
				seen[job.job_id] = true
				local good = 0
				for _, t in job.tasks do
					if t.state == "succeeded" then
						good += 1
					end
				end
				cx:toast(
					if good == #job.tasks then "success" else "info",
					"派单完成 · " .. good .. "/" .. #job.tasks .. " 成功",
					job.job_id .. " · 在任务页查看"
				)
			end
		else
			tr.pending, tr.next = tr.next, nil
			flush(tr)
		end
	end)
end

local function transition(tr: any, patch: any)
	if tr.terminal then return end
	tr.terminal = patch.done == true
	tr.state = patch.state
	patch.pane = tr.pane
	if tr.pending then
		tr.next = patch
	else
		tr.pending = patch
	end
	flush(tr)
end

local function fail(tr: any, state: string, reason: string)
	transition(tr, { state = state, done = true, error = reason, can_retry = state == "failed" })
end

local function nonempty(text: any): string? return if type(text) == "string" and text:find("%S") then text else nil end

local function finish(cx: any, tr: any, agent: any)
	local reply = nil
	if tr.reply_file then
		local pi = read(tr.reply_file, 1048576)
		if pi and nonempty(pi.error) then
			fail(tr, "failed", pi.error)
			return
		end
		if pi then reply = nonempty(pi.reply) end
	elseif agent and (not tr.recovered or tr.finished) then
		reply = nonempty(agent.last_message)
		local ok, msgs = pcall(function() return cx.agents:transcript(tr.pane, { last = 1 }) end)
		if ok and msgs and msgs[1] and msgs[1].role == "assistant" then reply = nonempty(msgs[1].text) or reply end
	end
	local ok, data = pcall(tern.fs.read, tr.output_file, 2097152)
	local artifact = ok and nonempty(data) ~= nil
	if not reply and not artifact then
		if tr.finished and os.time() - tr.finished >= 12 then
			fail(tr, "lost", "结束后没有可核验的回复或产物，保留分块")
		end
		return
	end
	transition(tr, {
		state = "succeeded",
		done = true,
		reply = reply,
		artifact_exists = artifact,
		actual_model = agent and agent.model,
	})
end

function jobs.event(cx: any, pane: number, event: string): boolean
	local tr = tracks[pane]
	if not tr then return false end
	if tr.terminal then return true end
	if tr.deadline and os.time() >= tr.deadline then
		fail(tr, "timeout", "任务超时；未中断，不自动重派")
	elseif event == "done" then
		tr.finished = os.time()
		local current = nil
		for _, a in cx.agents:list() do
			if a.pane == pane then
				current = a
				break
			end
		end
		finish(cx, tr, current)
	elseif event == "failed" then
		fail(tr, "failed", "Agent 报告本轮失败")
	elseif event == "closed" or event == "exited" then
		fail(tr, "lost", "分块已关闭或退出，执行结果无法确认")
	elseif event == "working" or event == "waiting_input" then
		if tr.finished then
			fail(tr, "lost", "分块已开始其他交互，无法核实原结果")
		elseif event ~= tr.state then
			transition(tr, { state = event, done = false })
		end
	end
	return true
end

function jobs.has_active(pane: number): boolean
	local tr = tracks[pane]
	return tr ~= nil and not tr.terminal
end

function jobs.reconcile(cx: any)
	if not next(tracks) then return end
	local byPane = {}
	for _, a in cx.agents:list() do
		byPane[a.pane] = a
	end
	for pane, tr in tracks do
		if tr.terminal then continue end
		local a = byPane[pane]
		if tr.deadline and os.time() >= tr.deadline then
			fail(tr, "timeout", "等待超时，执行结果未知")
		elseif not a or not ctx.matches(tr) then
			tr.missing = tr.missing or os.time()
			if os.time() - tr.missing >= 15 then fail(tr, "lost", "分块或归属已失联，未重派") end
		else
			tr.missing = nil
			if a.delivery_error then
				fail(tr, "failed", "Agent 未收到请求")
			elseif a.state == "idle" then
				tr.idle = tr.idle or os.time()
				-- On reload, only a task-specific artifact or Pi receipt proves completion.
				-- The latest chat message may belong to a manual follow-up.
				if tr.finished or tr.recovered then finish(cx, tr, a) end
				if not tr.terminal and os.time() - tr.idle >= 45 then
					fail(tr, "lost", "未收到本轮完成事件，不能确认结果")
				end
			else
				tr.idle = nil
				jobs.event(cx, pane, a.state)
			end
		end
	end
end

function jobs.recover(cx: any)
	local window = cx:window_key()
	store("recover", { window = window }, function(now, rec, err)
		if not now or now:window_key() ~= window then return end
		if not rec then
			now:toast("error", "任务恢复失败", tostring(err))
			return
		end
		for _, job in rec.jobs do
			if job.window ~= window or not job.token then continue end
			for i, t in job.tasks do
				if t.done or (t.pane and tracks[t.pane]) then continue end
				local tr = {
					id = job.job_id,
					index = i,
					token = job.token,
					deadline = job.deadline,
					pane = t.pane,
					bot = t.bot,
					identity = t.identity,
					output_file = t.output_file,
					reply_file = t.reply_file,
					state = t.state,
					recovered = true,
				}
				if t.pane then
					tracks[t.pane] = tr
				else
					tr.launch = true
					fail(tr, "lost", "重载时未确认启动，不自动重派")
				end
			end
		end
		jobs.reconcile(now)
	end)
end

function jobs.launch(
	cx: any,
	request: any,
	dispatcher: string?,
	token: string,
	alive: () -> boolean,
	respond: (any) -> boolean
)
	local id = request.job_id
	if type(id) ~= "string" or not id:match("^[%w_-]+$") then error("无效任务 ID") end
	local now = os.time()
	local job: any = {
		job_id = id,
		token = token,
		created_at = now,
		updated_at = now,
		dispatcher = dispatcher or "本机用户",
		window = cx:window_key(),
		session = ctx.session(cx),
		tasks = {},
		done = false,
		retry_of = request.retry_of,
		deadline = if request.timeout then now + request.timeout else nil,
	}
	job.depth, job.ancestors = request.depth, request.ancestors
	-- Tern JSON arrays have protected metatables. Copy values, not the array wrapper.
	local ancestors, depth = nil, nil
	if dispatcher and dispatcher ~= "本机用户" then
		local prior = job.ancestors or {}
		ancestors = table.move(prior, 1, #prior, 1, {})
		table.insert(ancestors, dispatcher)
		depth = (job.depth or 0) + 1
	end
	for i, task in request.tasks do
		if not policy.model(task.model) or not policy.model(task.fallback_model) then error("模型名称无效") end
		local config, err = bots.read_json(task.bot)
		if err then error(err) end
		local agent = config.agent or "omp"
		local file = root .. id .. "-" .. i .. "-" .. task.bot .. ".md"
		job.tasks[i] = {
			bot = task.bot,
			cwd = task.cwd or bots.dir(task.bot),
			model = task.model or config.model,
			explicit_model = task.model,
			reuse_pane = task.pane,
			agent = agent,
			keep_pane = task.keep_pane == true,
			read_only = config.readOnly == true and bots.capabilities(agent).read_only,
			identity = bots.new_session_id(),
			fallback_model = task.fallback_model
				or (if bots.fallback_agent(config) == agent then bots.fallback_model(config) else nil),
			state = "queued",
			done = false,
			output_file = file,
			reply_file = if agent == "pi" then root .. id .. "-pi-" .. i .. ".json" else nil,
			retry_of = request.retry_of,
		}
	end
	store("create", job, function(active, record, err)
		if not record then
			respond({ error = err or "无法创建任务" }, active)
			return
		end
		local remaining = #job.tasks
		local results = {}
		local failed = false
		local function ack(i, item)
			results[i] = item or job.tasks[i]
			if not item then failed = true end
			remaining -= 1
			if remaining == 0 then
				local written = respond({
					job_id = id,
					async = true,
					results = results,
					error = if failed then "部分启动写入失败，请检查原任务" else nil,
				}, active)
				if not written or failed then
					for _, r in results do
						if r.pane then ctx.saved(r.pane, false) end
					end
				end
			end
		end
		for i, t in job.tasks do
			local tr: any = {
				id = id,
				token = token,
				index = i,
				launch = true,
				deadline = job.deadline,
				ancestors = ancestors,
				depth = depth,
				bot = t.bot,
				identity = t.identity,
				output_file = t.output_file,
				reply_file = t.reply_file,
				ack = function(item) ack(i, item) end,
			}
			local ok, why = pcall(function()
				if
					not active
					or not alive()
					or active:window_key() ~= job.window
					or ctx.session(active) ~= job.session
					or not ctx.anchor(active, request.anchor)
				then
					error("派单窗口或会话已变化")
				end
				local cfg, problem = bots.read_json(t.bot)
				if
					problem
					or (cfg.agent or "omp") ~= t.agent
					or (cfg.readOnly == true and bots.capabilities(t.agent).read_only) ~= t.read_only
				then
					error("配置异常或 Agent 权限已变更")
				end
				local prompt = request.tasks[i].prompt
					.. (
						if t.read_only
							then "\n\n【只读派单】直接回复完整结论，无需写文件。"
							else "\n\n【异步派单】完整交付写入 `"
								.. t.output_file
								.. "`，最后回复摘要和文件路径。"
					)
				local sid = ctx.start(active, t, prompt, request.anchor, tr)
				t.pane = tr.pane
				tracks[tr.pane] = tr
				transition(tr, { state = "working", done = false, sid = sid, started_at = os.time() })
			end)
			if not ok then
				if tr.attempted then
					t.pane = tr.pane
					fail(tr, "lost", "可能已启动，请核对原分块，勿重派：" .. tostring(why))
				else
					transition(
						tr,
						{ state = "failed", done = true, error = tostring(why), not_started = true, can_retry = true }
					)
				end
			end
		end
		if active then ctx.sync(active) end
	end)
end

return jobs
