--!strict
-- Selection is advisory. Window actions repeat the same predicates on fresh host data.
local policy = {}

function policy.reusable(entries: { any }, bot: string, cwd: string, reserved: { [number]: any }): any?
	for _, e in entries do
		if
			e.bot == bot
			and e.cwd == cwd
			and e.state == "idle"
			and e.reusable
			and not e.parked
			and not e.pinned
			and not reserved[e.pane]
		then
			return e
		end
	end
	return nil
end

function policy.batch(action: string, e: any, cwd: string?, keep: string?): boolean
	if not cwd or cwd == "" or cwd ~= e.cwd or e.pinned or not e.owned then return false end
	if action == "stop-all" then return e.state == "working" or e.state == "waiting_input" end
	if action == "clear-exited" then return e.state == "exited" end
	if e.state ~= "idle" or e.busy then return false end
	if action == "clean-jobs" then return e.parked and e.saved == true end
	return action == "close-others" and keep ~= nil and e.bot ~= keep and not e.dispatch
end

function policy.matches(expected: any, live: any): boolean
	return expected.pane == live.pane
		and expected.bot == live.bot
		and expected.cwd == live.cwd
		and expected.sid == live.sid
		and expected.identity ~= nil
		and expected.identity == live.identity
end

function policy.can_close(entry: any, live: any, now: number, focused: number?, kept: boolean): boolean
	return entry.finished == true
		and entry.saved == true
		and not kept
		and (not entry.deadline or now < entry.deadline)
		and live ~= nil
		and live.owned == true
		and live.parked == true
		and live.state == "idle"
		and not live.pinned
		and focused ~= live.pane
		and policy.matches(entry, live)
end

function policy.model(value: any): boolean
	return value == nil
		or (type(value) == "string" and #value <= 180 and string.match(value, "^[%w][%w_./:@+%-]*$") ~= nil)
end

function policy.can_reuse_pane(live: any, meta: any, req: any): (boolean, string?)
	if not live or not meta then return false, "找不到可复用的目标分块或归属记录" end
	if not live.owned then return false, "目标分块归属当前窗口/会话不明确，已拒绝复用" end
	if meta.dispatch ~= true then return false, "仅允许复用 dispatch 派单分块，已保护非派单会话" end
	if live.bot ~= req.bot or meta.bot ~= req.bot then
		return false,
			"目标分块属于 " .. tostring(live.bot) .. "，与任务目标 " .. tostring(req.bot) .. " 不一致"
	end
	if live.cwd ~= req.cwd then
		return false, "目标分块工作目录（" .. tostring(live.cwd) .. "）与任务目录不一致"
	end
	if live.delivery_error then return false, "目标分块存在未恢复的投递错误，请新开分块" end
	if live.state ~= "idle" then
		return false, "目标分块当前状态为 " .. tostring(live.state) .. "，仅空闲分块可复用"
	end
	if live.busy or req.reserved then
		return false, "目标分块正被其他任务或对讲占用，请稍后再试"
	end
	if req.agent == "pi" then
		return false, "Pi 派单分块暂不支持热复用，请省略 pane 新开或改用 botctl.sh ask"
	end
	if type(meta.policy) ~= "table" or meta.policy.agent ~= req.agent then
		return false, "目标分块 Agent 与当前 Bot 配置不一致，请省略 pane 新开"
	end
	if (meta.policy.readOnly == true) ~= (req.readOnly == true) then
		return false, "目标分块只读权限已变更，请省略 pane 新开"
	end
	if req.model ~= nil and req.model ~= "" then
		local active_model = live.launched_model or meta.launched_model or live.model or meta.policy.model
		if active_model ~= req.model then
			return false,
				"目标分块模型（"
					.. tostring(active_model)
					.. "）与本次指定模型不一致，请省略 pane 新开"
		end
	end
	return true, nil
end

function policy.can_gc_idle(
	live: any,
	meta: any,
	now_sec: number,
	idle_sec: number,
	focused: number?,
	bot_filter: string?
): boolean
	if not live or not meta then return false end
	if meta.dispatch ~= true or live.owned ~= true then return false end
	if live.parked ~= true or live.pinned == true or focused == live.pane then return false end
	if live.state ~= "idle" or live.busy == true then return false end
	if bot_filter and bot_filter ~= "" and live.bot ~= bot_filter then return false end
	if idle_sec <= 0 then return true end
	return type(live.state_ts) == "number" and (now_sec - live.state_ts) >= idle_sec
end

function policy.can_explicit_close(live: any, meta: any, focused: number?, force: boolean?): (boolean, string?)
	if not live or not meta then return false, "找不到该分块或归属记录" end
	if meta.dispatch ~= true or live.owned ~= true then
		return false, "仅允许关闭当前会话的 dispatch 派单分块，已保护非派单会话"
	end
	if live.pinned == true then return false, "分块已固定，请先取消固定后再关闭" end
	if focused == live.pane then return false, "分块当前正在聚焦使用，已拒绝关闭" end
	if force == true then return true, nil end
	if live.busy == true then return false, "分块正被其他任务占用（强制关闭请加 --force）" end
	if live.state ~= "idle" and live.state ~= "exited" then
		return false, "分块当前状态为 " .. tostring(live.state) .. "（强制关闭请加 --force）"
	end
	return true, nil
end

return policy
