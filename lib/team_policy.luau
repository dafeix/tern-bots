--!strict
-- Selection is advisory. Window actions repeat the same predicates on fresh host data.
local policy = {}

export type ModelIdentity = {
	raw: string?,
	gateway: string?,
	base: string?,
	canonical: string?,
	known: boolean,
	aliased: boolean,
	reason: string?,
}

export type ReadonlyStatus = {
	read_only_intent: boolean,
	read_only_enforcement: string, -- "tool_restricted" | "soft_only" | "none"
	enforcement_note: string,
	require_hard_readonly: boolean,
	effective_tools: { string }?,
	effective_mcp_policy: string,
	prompt_mode: string, -- "direct_reply" | "artifact"
	allowed: boolean,
	code: string?,
	reason: string?,
	next_step: string?,
}

export type PreflightResult = {
	allowed: boolean,
	status: string, -- "ok" | "blocked" | "unverified" | "not_applicable"
	code: string?,
	reasons: { string },
	conditions: { string },
	next_steps: { string },
	is_independent_review: boolean,
	impl_ref: string?,
	impl_version: string?,
	impl_model: ModelIdentity?,
	review_model: ModelIdentity?,
	fallback_conflict: boolean,
	gateway_relation: string,
	read_only_intent: boolean,
	read_only_enforcement: string,
	enforcement_note: string,
	require_hard_readonly: boolean,
	prompt_mode: string,
	profile_id: string?,
}

export type ReviewVerifyResult = {
	verified: boolean,
	status: string, -- "ok" | "blocked" | "unverified"
	code: string?,
	reasons: { string },
	impl_models: { string },
	review_models: { string },
}

local UNKNOWN_MODEL_TOKENS: { [string]: boolean } = {
	default = true,
	auto = true,
	unknown = true,
	none = true,
}

local WRITE_CAPABLE_TOOLS: { [string]: boolean } = {
	write = true,
	edit = true,
	bash = true,
	sh = true,
	shell = true,
	exec = true,
	lsp = true,
	ast_edit = true,
	debug = true,
	patch = true,
	delete = true,
	move = true,
	rename = true,
	run_command = true,
	write_file = true,
	edit_file = true,
	eval = true,
	retain = true,
	memory_edit = true,
	learn = true,
	manage_skill = true,
	github = true,
	gitlab = true,
}

policy.WRITE_CAPABLE_TOOLS = WRITE_CAPABLE_TOOLS

local function trim(s: string): string return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", "")) end

local function has_native_readonly(agent: string): boolean return agent == "omp" or agent == "pi" end

local function normalize_tool_list(tools: any): { string }?
	if type(tools) == "string" then
		local out: { string } = {}
		for part in string.gmatch(tools, "[^,%s]+") do
			table.insert(out, string.lower(part))
		end
		return out
	elseif type(tools) == "table" then
		local out: { string } = {}
		for _, item in tools do
			if type(item) == "string" and trim(item) ~= "" then table.insert(out, string.lower(trim(item))) end
		end
		return out
	end
	return nil
end

function policy.tools_have_write(tools: any): (boolean, string?)
	local list = normalize_tool_list(tools)
	if not list or #list == 0 then return true, "未确认生效的工具清单" end
	for _, tool_name in list do
		if WRITE_CAPABLE_TOOLS[tool_name] then
			return true, "工具集包含写入/执行能力工具：" .. tool_name
		end
	end
	return false, nil
end

function policy.chain_signature(chain: any): string
	if type(chain) ~= "table" or #chain == 0 then return "" end
	local out: { string } = {}
	for _, item in chain do
		if type(item) == "string" and item ~= "" then table.insert(out, item) end
	end
	return table.concat(out, "->")
end

-- Detects explicit write-file / artifact demands in a prompt sent to a read-only Bot.
function policy.check_readonly_prompt(prompt: any, read_only_intent: boolean?): (boolean, string?)
	if read_only_intent ~= true or type(prompt) ~= "string" then return true, nil end
	local lowered = string.lower(prompt)
	local patterns = {
		"写文件",
		"写入文件",
		"写入产物",
		"完整交付写入",
		"落盘",
		"保存到",
		"输出到文件",
		"创建文件",
		"修改文件",
		"删除文件",
		"write_file",
		"edit_file",
		"output_file",
		"git commit",
		"git push",
	}
	for _, pat in patterns do
		if string.find(lowered, pat, 1, true) then
			return false, "只读派单禁止包含写文件/修改指令（命中：" .. pat .. "）"
		end
	end
	return true, nil
end

-- Normalizes a model selector without treating distinct provider prefixes as distinct models.
-- Only exact normalized leaf names or entries in an explicit alias_map are resolved.
function policy.model_identity(model: any, alias_map: { [string]: string }?): ModelIdentity
	if type(model) ~= "string" then
		return {
			raw = nil,
			gateway = nil,
			base = nil,
			canonical = nil,
			known = false,
			aliased = false,
			reason = "未指定模型",
		}
	end
	local raw = trim(model)
	if raw == "" then
		return {
			raw = nil,
			gateway = nil,
			base = nil,
			canonical = nil,
			known = false,
			aliased = false,
			reason = "模型为空",
		}
	end
	local lowered = string.lower(raw)
	local gateway = string.match(lowered, "^([^/]+)/")
	local leaf = string.match(lowered, "([^/]+)$") or lowered
	if UNKNOWN_MODEL_TOKENS[lowered] or UNKNOWN_MODEL_TOKENS[leaf] then
		return {
			raw = raw,
			gateway = gateway,
			base = leaf,
			canonical = nil,
			known = false,
			aliased = false,
			reason = "模型标识为占位符或未知：" .. raw,
		}
	end
	local aliased = false
	local canonical = leaf
	if type(alias_map) == "table" then
		local mapped = alias_map[raw] or alias_map[lowered] or alias_map[leaf]
		if type(mapped) == "string" and trim(mapped) ~= "" then
			local mlow = string.lower(trim(mapped))
			canonical = string.match(mlow, "([^/]+)$") or mlow
			aliased = true
			if UNKNOWN_MODEL_TOKENS[canonical] then
				return {
					raw = raw,
					gateway = gateway,
					base = leaf,
					canonical = nil,
					known = false,
					aliased = true,
					reason = "别名映射指向未知模型：" .. raw,
				}
			end
		end
	end
	return {
		raw = raw,
		gateway = gateway,
		base = leaf,
		canonical = canonical,
		known = true,
		aliased = aliased,
		reason = nil,
	}
end

-- Classifies upstream gateway relationship between two models without probing paid APIs.
-- Distinct prefixes without an authoritative gateway_map are reported as "unknown".
function policy.gateway_relation(primary_model: any, secondary_model: any, gateway_map: { [string]: string }?): string
	local p = policy.model_identity(primary_model)
	local s = policy.model_identity(secondary_model)
	if not p.raw or not s.raw then return "missing" end
	local pg = p.gateway
	local sg = s.gateway
	if type(gateway_map) == "table" then
		local po = if pg then gateway_map[pg] else gateway_map[p.raw]
		local so = if sg then gateway_map[sg] else gateway_map[s.raw]
		if type(po) == "string" and po ~= "" and type(so) == "string" and so ~= "" then
			return if string.lower(po) == string.lower(so) then "same_origin" else "distinct"
		end
	end
	if pg and sg and pg == sg then return "same_origin" end
	return "unknown"
end

-- Evaluates read-only intent vs actual effective toolset & MCP restriction vs task requirement.
-- Never grants tool_restricted purely by agent name: write-capable tools (e.g. lsp) or unverified/inherited MCP degrade to soft_only.
-- Tool restriction is explicitly documented as NOT a system sandbox.
function policy.readonly_status(
	agent: string?,
	read_only_intent: boolean?,
	require_hard_readonly: boolean?,
	effective_tools: any?,
	effective_mcp_policy: string?
): ReadonlyStatus
	local eff_agent = if type(agent) == "string" and agent ~= "" then agent else "omp"
	local intent = read_only_intent == true
	local need_hard = require_hard_readonly == true
	local tools = normalize_tool_list(effective_tools)
	local mcp_pol = if type(effective_mcp_policy) == "string" and effective_mcp_policy ~= ""
		then effective_mcp_policy
		else "inherit"
	local enforcement = "none"
	local degrade_reason: string? = nil
	if intent then
		if not has_native_readonly(eff_agent) then
			enforcement = "soft_only"
			degrade_reason = "Agent（" .. eff_agent .. "）不支持原生工具只读限制"
		else
			local has_write, w_why = policy.tools_have_write(tools)
			if has_write then
				enforcement = "soft_only"
				degrade_reason = w_why or "生效工具集未排除写入能力"
			elseif mcp_pol ~= "disabled" then
				enforcement = "soft_only"
				degrade_reason = if mcp_pol == "allowlist"
					then "MCP 白名单未核验只读性，降级为软只读"
					else "仍可能继承默认 MCP（未显式禁用），降级为软只读"
			else
				enforcement = "tool_restricted"
			end
		end
	end
	local note = if enforcement == "tool_restricted"
		then "工具限制（非系统沙箱；已排除写入工具并禁用 MCP）"
		elseif enforcement == "soft_only" then "仅软只读（"
			.. tostring(degrade_reason or "提示词约束")
			.. "，非强制工具限制或系统沙箱）"
		else "可写"
	local prompt_mode = if intent then "direct_reply" else "artifact"
	if need_hard and enforcement ~= "tool_restricted" then
		local reason = if not intent
			then "任务要求强制工具只读限制，但目标 Bot 未开启只读意图"
			else "任务要求强制工具只读限制，但未满足：" .. tostring(
				degrade_reason or "实际仅为软只读"
			)
		return {
			read_only_intent = intent,
			read_only_enforcement = enforcement,
			enforcement_note = note,
			require_hard_readonly = need_hard,
			effective_tools = tools,
			effective_mcp_policy = mcp_pol,
			prompt_mode = prompt_mode,
			allowed = false,
			code = "READONLY_ENFORCEMENT_REQUIRED",
			reason = reason,
			next_step = "请选择 OMP/Pi 开启只读、排除写入工具且禁用 MCP（mcps: []）的路线，或调整本次任务要求",
		}
	end
	return {
		read_only_intent = intent,
		read_only_enforcement = enforcement,
		enforcement_note = note,
		require_hard_readonly = need_hard,
		effective_tools = tools,
		effective_mcp_policy = mcp_pol,
		prompt_mode = prompt_mode,
		allowed = true,
		code = nil,
		reason = nil,
		next_step = nil,
	}
end

local function is_explicit_review(req: any): boolean
	if type(req) ~= "table" then return false end
	return req.task_type == "review" or req.independent_review == true or req.review_of ~= nil
end

local function append_unique(list: { string }, text: string)
	if not table.find(list, text) then table.insert(list, text) end
end

-- Unified preflight check shared by CLI dispatch, UI dispatch, retry, hot-reuse, switch_model, and health preview.
-- Ordinary chat/Q&A requests (no explicit review flag/ref) are never blocked by independent-review rules.
function policy.check_dispatch_preflight(req: any): PreflightResult
	local ro = policy.readonly_status(
		req.agent,
		req.read_only_intent == true,
		req.require_hard_readonly == true,
		req.effective_tools,
		req.effective_mcp_policy
	)
	local review_mode = is_explicit_review(req)
	local reasons: { string } = {}
	local conditions: { string } = {}
	local next_steps: { string } = {}
	local status = if review_mode then "ok" else "not_applicable"
	local code: string? = nil
	local allowed = true

	if ro.read_only_intent then
		local p_ok, p_err = policy.check_readonly_prompt(req.prompt, true)
		if not p_ok then
			allowed = false
			status = "blocked"
			code = "READONLY_PROMPT_CONFLICT"
			append_unique(reasons, p_err or "只读派单禁止包含写文件指令")
			append_unique(next_steps, "移除写文件/修改指令，改为要求直接回复")
		end
		if ro.read_only_enforcement == "soft_only" then
			append_unique(
				conditions,
				"岗位为软只读：禁止下发写文件指令（非工具限制或系统沙箱）"
			)
		else
			append_unique(
				conditions,
				"岗位为工具只读（非系统沙箱，已排除写入工具并禁用 MCP）：禁止写文件"
			)
		end
	end
	if not ro.allowed then
		allowed = false
		status = "blocked"
		if code == nil then code = ro.code end
		if ro.reason then append_unique(reasons, ro.reason) end
		if ro.next_step then append_unique(next_steps, ro.next_step) end
	end

	local impl_ref: string? = nil
	local impl_version: string? = nil
	local impl_model: ModelIdentity? = nil
	local review_model = policy.model_identity(req.model, req.alias_map)
	local fb_conflict = false
	local gw_rel = policy.gateway_relation(req.model, req.fallback_model, req.gateway_map)

	if review_mode then
		if type(req.review_of) == "table" and type(req.review_of.job_id) == "string" and req.review_of.job_id ~= "" then
			local idx = req.review_of.index
			if type(idx) == "number" and idx >= 1 and math.floor(idx) == idx then
				impl_ref = req.review_of.job_id .. ":" .. tostring(idx)
			end
			if type(req.review_of.version) == "string" and trim(req.review_of.version) ~= "" then
				impl_version = trim(req.review_of.version)
			end
		end
		local req_version = if type(req.version) == "string" and trim(req.version) ~= "" then trim(req.version) else nil
		if impl_version == nil then impl_version = req_version end

		if not impl_ref and req.skip_ref_check ~= true then
			allowed = false
			status = "blocked"
			if code == nil then code = "REVIEW_REF_MISSING" end
			append_unique(reasons, "独立送审必须显式关联实现任务（review_of.job_id / index）")
			append_unique(next_steps, "补齐 review_of 关联字段，或改为普通对话任务")
		end
		if impl_ref and not impl_version and req.skip_ref_check ~= true then
			allowed = false
			status = "blocked"
			if code == nil then code = "REVIEW_VERSION_MISSING" end
			append_unique(reasons, "独立送审必须绑定变更版本（review_of.version 或 version）")
			append_unique(next_steps, "提供当前变更版本/提交号后重新检查")
		end
		if impl_ref and req.skip_ref_check ~= true then
			if req.impl_exists == false then
				allowed = false
				status = "blocked"
				if code == nil then code = "REVIEW_REF_INVALID" end
				append_unique(reasons, "关联的实现任务不存在：" .. tostring(impl_ref))
				append_unique(next_steps, "确认 review_of.job_id 和 index 指向真实存在的实现任务")
			elseif req.impl_exists == true then
				if req.impl_task_type ~= nil and req.impl_task_type ~= "implement" then
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_REF_NOT_IMPL" end
					append_unique(
						reasons,
						"review_of 目标不是实现任务（当前类型：" .. tostring(req.impl_task_type) .. "）"
					)
					append_unique(next_steps, "将 review_of 指向已完成的实现任务")
				end
				if req.impl_done == false or (req.impl_state ~= nil and req.impl_state ~= "succeeded") then
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_IMPL_NOT_DONE" end
					append_unique(
						reasons,
						"关联的实现任务尚未成功返回（状态：" .. tostring(req.impl_state) .. "）"
					)
					append_unique(next_steps, "等待实现任务执行已返回后再发起独立送审")
				end
				if
					type(req.impl_cwd) == "string"
					and req.impl_cwd ~= ""
					and type(req.cwd) == "string"
					and req.cwd ~= ""
					and req.impl_cwd ~= req.cwd
				then
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_CWD_MISMATCH" end
					append_unique(
						reasons,
						"送审项目目录（"
							.. req.cwd
							.. "）与实现任务目录（"
							.. req.impl_cwd
							.. "）不一致"
					)
					append_unique(next_steps, "保持审查任务 cwd 与实现任务一致")
				end
				local iv = if type(req.impl_version) == "string" and trim(req.impl_version) ~= ""
					then trim(req.impl_version)
					else nil
				if not iv then
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_VERSION_MISSING" end
					append_unique(reasons, "关联的实现任务缺少 version 字段，无法锁定同一版本")
					append_unique(next_steps, "先确保实现任务带有明确的 version 标识")
				elseif
					(impl_version and iv ~= impl_version)
					or (req_version and iv ~= req_version)
					or (req_version and impl_version and req_version ~= impl_version)
				then
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_VERSION_MISMATCH" end
					append_unique(
						reasons,
						"送审版本（"
							.. tostring(req_version or impl_version)
							.. "）与实现任务版本（"
							.. tostring(iv)
							.. "）不一致"
					)
					append_unique(next_steps, "对齐 review_of.version、任务 version 与实现任务 version")
				end
			end
		end
		if
			type(req.impl_bot) == "string"
			and req.impl_bot ~= ""
			and type(req.bot) == "string"
			and req.bot == req.impl_bot
		then
			allowed = false
			status = "blocked"
			if code == nil then code = "REVIEW_SAME_BOT" end
			append_unique(reasons, "独立审查不能由实现者自己承担（" .. req.bot .. "）")
			append_unique(next_steps, "请选择其他独立审查 Bot 或合格的一次性路线")
		end

		impl_model = policy.model_identity(req.impl_model, req.alias_map)
		if req.impl_model_source == "actual" then
			append_unique(conditions, "实现侧按实际模型核对：" .. tostring(req.impl_model))
		elseif req.impl_model_source == "configured" then
			append_unique(
				conditions,
				"实现侧暂无实际模型，预检暂按配置模型核对：" .. tostring(req.impl_model)
			)
		end

		if not impl_model.known then
			allowed = false
			if status ~= "blocked" then status = "unverified" end
			if code == nil then code = "REVIEW_MODEL_UNKNOWN" end
			append_unique(reasons, "实现侧模型未知或不可核实：" .. (impl_model.reason or "缺失"))
			append_unique(next_steps, "补齐实现侧明确模型后再发起独立送审")
		end
		if not review_model.known then
			allowed = false
			if status ~= "blocked" then status = "unverified" end
			if code == nil then code = "REVIEW_MODEL_UNKNOWN" end
			append_unique(reasons, "审查侧模型未知或不可核实：" .. (review_model.reason or "缺失"))
			append_unique(next_steps, "为审查侧显式选择已知模型或合格的一次性路线")
		end

		if impl_model.known and review_model.known then
			if impl_model.canonical == review_model.canonical then
				allowed = false
				status = "blocked"
				if code == nil then code = "REVIEW_MODEL_CONFLICT" end
				append_unique(
					reasons,
					"实现与审查同模型冲突（"
						.. tostring(impl_model.raw)
						.. " vs "
						.. tostring(review_model.raw)
						.. "）；不同供应商前缀不等于不同模型"
				)
				append_unique(
					next_steps,
					"显式选择异模型审查的一次性候选路线并重新检查（不修改全局默认）"
				)
			else
				append_unique(
					conditions,
					"异模型通过："
						.. tostring(impl_model.canonical)
						.. " → "
						.. tostring(review_model.canonical)
				)
			end
		end

		-- Check configured auto-fallback collision against implementer model(s).
		if impl_model.known then
			local impl_canon_set: { [string]: string } = { [impl_model.canonical :: string] = tostring(impl_model.raw) }
			if type(req.impl_model_chain) == "table" then
				for _, m in req.impl_model_chain do
					local id = policy.model_identity(m, req.alias_map)
					if id.known and id.canonical then
						impl_canon_set[id.canonical] = tostring(id.raw)
					elseif review_model.known and id.raw then
						append_unique(conditions, "实现侧历史链含未知模型：" .. tostring(id.raw))
					end
				end
			end
			if
				review_model.known
				and impl_canon_set[review_model.canonical :: string]
				and review_model.canonical ~= impl_model.canonical
			then
				allowed = false
				status = "blocked"
				if code == nil then code = "REVIEW_MODEL_CONFLICT" end
				append_unique(
					reasons,
					"审查模型与实现侧回退链中的模型冲突：" .. tostring(review_model.raw)
				)
				append_unique(next_steps, "选择未与实现回退链重叠的审查模型")
			end
			local auto_models: { string } = {}
			if type(req.auto_chain) == "table" and #req.auto_chain > 0 then
				for _, m in req.auto_chain do
					if type(m) == "string" and m ~= "" then table.insert(auto_models, m) end
				end
			elseif type(req.fallback_model) == "string" and req.fallback_model ~= "" then
				local same_agent = req.fallback_agent == nil or req.fallback_agent == req.agent
				if req.fallback_auto ~= false and same_agent then table.insert(auto_models, req.fallback_model) end
			end
			for _, am in auto_models do
				local fb = policy.model_identity(am, req.alias_map)
				if fb.known and fb.canonical and impl_canon_set[fb.canonical] then
					fb_conflict = true
					allowed = false
					status = "blocked"
					if code == nil then code = "REVIEW_FALLBACK_CONFLICT" end
					append_unique(
						reasons,
						"审查自动备用模型与实现撞模（"
							.. tostring(fb.raw)
							.. "），运行中回退会破坏独立性"
					)
					append_unique(
						next_steps,
						"选择无回退撞模的一次性路线，或关闭自动回退后重新检查"
					)
				end
			end
			if #auto_models == 0 and type(req.fallback_model) == "string" and req.fallback_model ~= "" then
				local fb = policy.model_identity(req.fallback_model, req.alias_map)
				if fb.known and fb.canonical and impl_canon_set[fb.canonical] then
					fb_conflict = true
					append_unique(
						conditions,
						"备用模型与实现同模（当前非自动切换，手动切换时会被复核拦截）"
					)
				end
			end
		end
		append_unique(
			conditions,
			"结束后仍须核对双方实际模型与回退链，不足以确认时标为待核实"
		)
	end

	return {
		allowed = allowed,
		status = status,
		code = code,
		reasons = reasons,
		conditions = conditions,
		next_steps = next_steps,
		is_independent_review = review_mode,
		impl_ref = impl_ref,
		impl_version = impl_version,
		impl_model = impl_model,
		review_model = review_model,
		fallback_conflict = fb_conflict,
		gateway_relation = gw_rel,
		read_only_intent = ro.read_only_intent,
		read_only_enforcement = ro.read_only_enforcement,
		enforcement_note = ro.enforcement_note,
		require_hard_readonly = ro.require_hard_readonly,
		prompt_mode = ro.prompt_mode,
		profile_id = req.profile_id,
	}
end

local function collect_used_models(task: any): ({ string }, boolean, string?)
	local models: { string } = {}
	if type(task) ~= "table" then return models, false, "任务记录缺失" end
	local init_clean = if type(task.host_init_model) == "string" and trim(task.host_init_model) ~= ""
		then trim(task.host_init_model)
		else nil
	-- Preserve ordered transitions including mid-run A -> B -> A switches!
	if type(task.model_chain) == "table" then
		for _, m in task.model_chain do
			if type(m) == "string" and trim(m) ~= "" then
				local val = trim(m)
				if models[#models] ~= val then table.insert(models, val) end
			end
		end
	end
	if type(task.actual_model) == "string" and trim(task.actual_model) ~= "" then
		local val = trim(task.actual_model)
		if models[#models] ~= val then table.insert(models, val) end
	end
	-- Include ALL confirmed non-init host observations so runner_chain never shadows a host-observed collision.
	if type(task.host_observed_models) == "table" then
		for _, m in task.host_observed_models do
			if type(m) == "string" and trim(m) ~= "" then
				local val = trim(m)
				if (not init_clean or val ~= init_clean) and not table.find(models, val) then
					table.insert(models, val)
				end
			end
		end
	end
	if #models == 0 then return models, false, "缺少实际模型记录" end
	if type(task.model_evidence_gap) == "string" and trim(task.model_evidence_gap) ~= "" then
		return models, false, trim(task.model_evidence_gap)
	end
	local source = task.model_evidence_source
	if source == "host_snapshot" then
		return models,
			false,
			"宿主仅提供单点 AgentBlock.model 快照（不反映 current_model_update，可能是显示名而非完整模型 ID），无法证明全程未切备"
	end
	if source == "runner_partial" then
		return models, false, "runner 仅返回部分助手消息模型记录，无法证明全程未切备"
	end
	if source == "pi_branch_observation" then
		return models,
			false,
			"Pi 会话分支/助手消息仅作观测（未接入可信运行时完整模型事件链），不能通过模型验收"
	end
	if source == "none" then return models, false, "缺少完整的模型执行证据来源" end
	if source ~= "runner_chain" then
		return models, false, "模型证据来源非可信完整运行时事件链（仅接受 runner_chain）"
	end
	if task.fallback_used == true and #models < 2 then
		return models, false, "发生模型回退但切换历史不完整"
	end
	if task.manual_model_switch == true and source ~= "runner_chain" then
		return models,
			false,
			"任务期间发生手动切换模型且宿主未提供完整有序切换链，无法确认未撞模"
	end
	if task.recovered_mid_run == true and source ~= "runner_chain" then
		return models,
			false,
			"任务期间发生重载恢复且宿主未提供完整有序切换链，无法确认重载期间未切模"
	end
	-- When automatic fallback was enabled, an ending model alone cannot prove no mid-run collision occurred.
	if task.auto_fallback_enabled == true and task.model_evidence_complete ~= true then
		return models,
			false,
			"启用了自动回退但宿主未提供完整有序切换链，无法确认中途未撞模"
	end
	if task.model_evidence_complete ~= true then
		return models, false, "模型执行证据不完整或未标记完整"
	end
	return models, true, nil
end

-- Post-run independent review verification using actual models and fallback chains.
-- Never returns ok when actual model, alias mapping, or fallback chain evidence is missing.
function policy.verify_review_result(
	review_task: any,
	impl_task: any,
	alias_map: { [string]: string }?
): ReviewVerifyResult
	local reasons: { string } = {}
	local impl_models, impl_ok, impl_err = collect_used_models(impl_task)
	local rev_models, rev_ok, rev_err = collect_used_models(review_task)
	if not impl_ok then table.insert(reasons, "实现侧：" .. tostring(impl_err)) end
	if not rev_ok then table.insert(reasons, "审查侧：" .. tostring(rev_err)) end
	local impl_ids: { ModelIdentity } = {}
	for _, m in impl_models do
		table.insert(impl_ids, policy.model_identity(m, alias_map))
	end
	local rev_ids: { ModelIdentity } = {}
	for _, m in rev_models do
		table.insert(rev_ids, policy.model_identity(m, alias_map))
	end
	-- A confirmed collision among already-observed models always blocks, even when full chain evidence is incomplete.
	for _, iid in impl_ids do
		for _, rid in rev_ids do
			if iid.known and rid.known and iid.canonical == rid.canonical then
				table.insert(
					reasons,
					1,
					"运行结果撞模（"
						.. tostring(iid.raw)
						.. " vs "
						.. tostring(rid.raw)
						.. "）；不同供应商前缀不等于不同模型"
				)
				return {
					verified = false,
					status = "blocked",
					code = "REVIEW_RUNTIME_MODEL_CONFLICT",
					reasons = reasons,
					impl_models = impl_models,
					review_models = rev_models,
				}
			end
		end
	end
	if not impl_ok or not rev_ok then
		return {
			verified = false,
			status = "unverified",
			code = "REVIEW_EVIDENCE_MISSING",
			reasons = reasons,
			impl_models = impl_models,
			review_models = rev_models,
		}
	end
	for _, id in impl_ids do
		if not id.known then
			table.insert(reasons, "实现侧模型不可核实：" .. tostring(id.reason or id.raw))
		end
	end
	for _, id in rev_ids do
		if not id.known then
			table.insert(reasons, "审查侧模型不可核实：" .. tostring(id.reason or id.raw))
		end
	end
	if #reasons > 0 then
		return {
			verified = false,
			status = "unverified",
			code = "REVIEW_MODEL_UNKNOWN",
			reasons = reasons,
			impl_models = impl_models,
			review_models = rev_models,
		}
	end
	return {
		verified = true,
		status = "ok",
		code = nil,
		reasons = {},
		impl_models = impl_models,
		review_models = rev_models,
	}
end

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

policy.THINKING_CHOICES = { "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto" }
local THINKING_SET: { [string]: boolean } = {}
for _, v in policy.THINKING_CHOICES do
	THINKING_SET[v] = true
end

function policy.model(value: any): boolean
	return value == nil
		or (type(value) == "string" and #value <= 180 and string.match(value, "^[%w][%w_./:@+%-]*$") ~= nil)
end

function policy.thinking(value: any): boolean
	return value == nil or (type(value) == "string" and THINKING_SET[value] == true)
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
	if req.require_hard_readonly == true then
		local ro = policy.readonly_status(
			meta.policy.agent,
			meta.policy.readOnly == true,
			true,
			meta.effective_tools,
			meta.effective_mcp_policy
		)
		if not ro.allowed then return false, ro.reason or "目标分块不满足工具只读限制" end
	end
	if req.auto_fallback_enabled ~= nil and meta.auto_fallback_enabled ~= nil then
		if meta.auto_fallback_enabled ~= req.auto_fallback_enabled then
			return false, "目标分块自动回退开关已变更，请省略 pane 新开"
		end
	end
	if req.auto_chain ~= nil and meta.auto_chain ~= nil then
		if policy.chain_signature(meta.auto_chain) ~= policy.chain_signature(req.auto_chain) then
			return false, "目标分块已启动的自动备用链与本次路线不一致，请省略 pane 新开"
		end
	end
	if req.effective_mcp_policy ~= nil and meta.effective_mcp_policy ~= nil then
		if meta.effective_mcp_policy ~= req.effective_mcp_policy then
			return false, "目标分块 MCP 策略与本次路线不一致，请省略 pane 新开"
		end
	end
	if req.profile_id ~= nil and meta.profile_id ~= req.profile_id then
		return false,
			"目标分块沿用旧预设路线（"
				.. tostring(meta.profile_id or "无预设")
				.. "），与本次预设（"
				.. tostring(req.profile_id)
				.. "）不一致，请省略 pane 新开"
	end
	local active_model = live.launched_model or meta.launched_model or live.model or meta.policy.model
	if req.model ~= nil and req.model ~= "" then
		if active_model ~= req.model then
			return false,
				"目标分块模型（"
					.. tostring(active_model)
					.. "）与本次指定模型不一致，请省略 pane 新开"
		end
	elseif req.expected_model ~= nil and req.expected_model ~= "" and active_model ~= req.expected_model then
		return false,
			"目标分块沿用旧路由模型（"
				.. tostring(active_model)
				.. "），与当前生效模型（"
				.. tostring(req.expected_model)
				.. "）不一致，请省略 pane 新开"
	end
	if req.agent == "omp" then
		local active_thinking = live.launched_thinking or meta.launched_thinking
		local cur_thinking = if type(active_thinking) == "string" and active_thinking ~= ""
			then active_thinking
			else nil
		local req_thinking = if type(req.thinking) == "string" and req.thinking ~= ""
			then req.thinking
			elseif type(req.expected_thinking) == "string" and req.expected_thinking ~= "" then req.expected_thinking
			else nil
		if cur_thinking ~= req_thinking then
			return false,
				"目标分块 thinking（"
					.. tostring(cur_thinking or "默认")
					.. "）与本次生效 thinking（"
					.. tostring(req_thinking or "默认")
					.. "）不一致，请省略 pane 新开"
		end
	end
	return true, nil
end

export type ReuseCandidate = {
	live: any,
	meta: any,
	reserved: boolean?,
	policy_match: boolean?,
	policy_reason: string?,
}

export type ReuseHint = {
	pane: number,
	bot: string?,
	cwd: string?,
	state: string?,
	state_ts: number?,
	profile_id: string?,
	model: string?,
	task_type: string?,
	job_id: string?,
}

export type ReuseSelection = {
	eligible: boolean,
	pane: number?,
	candidate: ReuseCandidate?,
	source: string?, -- "linked_task" | "matching_pool" | "review_isolated" | nil
	reason: string?,
	hints: { ReuseHint },
}

export type PromptOptions = {
	reused: boolean?,
	reopened: boolean?,
	read_only_intent: boolean?,
	output_file: string?,
	job_id: string?,
	index: number?,
	task_type: string?,
	version: string?,
	review_of: any?,
	verify_of: any?,
	open_blockers_note: string?,
	sync: boolean?,
}

export type ReopenRef = {
	job_id: string,
	index: number,
	sid: string,
}

export type ReopenCandidate = {
	job_id: string,
	index: number,
	task: any,
	source: string?, -- "explicit_resume" | "linked_task"
	done: boolean?,
	state: string?,
	sid_in_use: boolean?,
	sid_in_use_reason: string?,
	session_exists: boolean?,
	session_check_reason: string?,
	policy_match: boolean?,
	policy_reason: string?,
}

local TERMINAL_TASK_STATES: { [string]: boolean } = {
	succeeded = true,
	failed = true,
	timeout = true,
	lost = true,
}

function policy.is_terminal_task_state(state: any): boolean
	return type(state) == "string" and TERMINAL_TASK_STATES[state] == true
end

export type ReopenSelection = {
	eligible: boolean,
	reopen: boolean,
	candidate: ReopenCandidate?,
	sid: string?,
	reopened_from: ReopenRef?,
	source: string?, -- "explicit_resume" | "linked_task" | "review_isolated" | nil
	reason: string?,
}

policy.REOPENABLE_AGENTS = {
	omp = true,
	pi = true,
	claude = true,
	codex = true,
} :: { [string]: boolean }

function policy.is_valid_session_id(sid: any): boolean
	if type(sid) ~= "string" then return false end
	if #sid == 0 or #sid > 128 then return false end
	if string.find(sid, "[%s%c/\\]") ~= nil then return false end
	if string.find(sid, "..", 1, true) ~= nil then return false end
	return string.match(sid, "^[%w][%w_.-]*$") ~= nil
end

function policy.is_valid_task_ref(ref: any): (boolean, string?)
	if type(ref) ~= "table" then return false, "须为包含 job_id 与 index 的对象" end
	local jid = ref.job_id
	local idx = ref.index
	if type(jid) ~= "string" or jid == "" or #jid > 128 or string.match(jid, "^[%w_-]+$") == nil then
		return false, "job_id 须为非空合法字符串"
	end
	if type(idx) ~= "number" or idx < 1 or math.floor(idx) ~= idx then return false, "index 须为正整数" end
	return true, nil
end

function policy.task_ref_key(job_id: string, index: number): string return job_id .. "#" .. tostring(index) end

function policy.normalize_cwd(cwd: any): string?
	if type(cwd) ~= "string" or cwd == "" then return nil end
	if string.find(cwd, "[%c]") ~= nil then return nil end
	local is_abs = string.sub(cwd, 1, 1) == "/"
	local parts: { string } = {}
	for seg in string.gmatch(cwd, "[^/]+") do
		if seg == "." then
			continue
		elseif seg == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				table.remove(parts)
			elseif not is_abs then
				table.insert(parts, "..")
			end
		else
			table.insert(parts, seg)
		end
	end
	local joined = table.concat(parts, "/")
	if is_abs then return "/" .. joined end
	return if joined ~= "" then joined else "."
end

function policy.is_reopenable_agent(agent: any): (boolean, string?)
	if type(agent) ~= "string" or agent == "" then return false, "缺少有效 Agent 类型" end
	if agent == "agy" then
		return false, "Agent（agy）暂未稳定采集可信 conversation_id，已安全回退新开"
	end
	if policy.REOPENABLE_AGENTS[agent] == true then return true, nil end
	return false, "Agent（" .. agent .. "）不支持按 sid 原地续聊"
end

function policy.is_review_isolation(task: any): boolean
	if type(task) ~= "table" then return false end
	if task.task_type == "review" then return true end
	if task.task_type == "verify" or task.verify_of ~= nil then return false end
	return task.review_of ~= nil or task.independent_review == true
end

local function check_candidate_reusable(c: ReuseCandidate, req: any): (boolean, string?)
	local cand_req = table.clone(req)
	cand_req.reserved = req.reserved == true or c.reserved == true
	local ok, why = policy.can_reuse_pane(c.live, c.meta, cand_req)
	if not ok then return false, why end
	-- Auto-reuse strictly requires matching profile_id in both directions (including nil vs non-nil).
	local req_pid = if type(req.profile_id) == "string" and req.profile_id ~= "" then req.profile_id else nil
	local meta_pid = if type(c.meta.profile_id) == "string" and c.meta.profile_id ~= "" then c.meta.profile_id else nil
	if req_pid ~= meta_pid then
		return false,
			"目标分块沿用旧预设路线（"
				.. tostring(meta_pid or "无预设")
				.. "），与本次预设（"
				.. tostring(req_pid or "无预设")
				.. "）不一致，请省略 pane 新开"
	end
	if c.policy_match == false then
		return false,
			c.policy_reason
				or "目标分块配置策略已变更（MCP/技能/目录/默认模型不同），请省略 pane 新开"
	end
	return true, nil
end

local function make_reuse_hint(c: ReuseCandidate): ReuseHint
	local live = c.live
	local meta = c.meta
	local model = live.launched_model
		or meta.launched_model
		or live.model
		or (if type(meta.policy) == "table" then meta.policy.model else nil)
	return {
		pane = live.pane,
		bot = live.bot,
		cwd = live.cwd,
		state = live.state,
		state_ts = if type(live.state_ts) == "number" then live.state_ts else nil,
		profile_id = if type(meta.profile_id) == "string" then meta.profile_id else nil,
		model = if type(model) == "string" then model else nil,
		task_type = if type(meta.task_type) == "string" then meta.task_type else nil,
		job_id = if type(meta.job_id) == "string" then meta.job_id else nil,
	}
end

local function is_pool_candidate_allowed(
	task: any,
	meta: any,
	linked_job_ids: { [string]: boolean }?
): (boolean, string?)
	if type(task) ~= "table" or type(meta) ~= "table" then return false, "任务或分块元数据缺失" end
	local req_type = if type(task.task_type) == "string" and task.task_type ~= "" then task.task_type else nil
	local meta_type = if type(meta.task_type) == "string" and meta.task_type ~= "" then meta.task_type else nil
	local meta_jid = if type(meta.job_id) == "string" and meta.job_id ~= "" then meta.job_id else nil
	local is_verify = req_type == "verify" or task.verify_of ~= nil
	local is_rework = not is_verify and task.rework_of ~= nil

	-- Never fall back a verify task to any implementer pane.
	if is_verify and meta_type == "implement" then return false, "实测验收禁止兜底复用实现任务分块" end
	-- Never fall back a rework task to a non-matching task type (e.g. review/verify/chat).
	if is_rework and meta_type ~= nil and meta_type ~= (req_type or "implement") then
		return false, "返修任务仅允许复用同类型分块（当前分块类型：" .. meta_type .. "）"
	end
	local in_lineage = meta_jid ~= nil and linked_job_ids ~= nil and linked_job_ids[meta_jid] == true
	if in_lineage then return true, nil end
	if is_verify then
		local eff_req_type = req_type or "verify"
		if meta_type == eff_req_type then return true, nil end
		return false,
			"兜底池分块不属于关联链且非 " .. eff_req_type .. " 类型（" .. tostring(
				meta_type or "未知"
			) .. "）"
	end
	if is_rework then
		local eff_req_type = req_type or "implement"
		if meta_type == eff_req_type then return true, nil end
		return false,
			"兜底池分块不属于关联链且非同类型 " .. eff_req_type .. "（" .. tostring(
				meta_type or "未知"
			) .. "）"
	end
	return true, nil
end

-- Selects a safe hot-reuse pane for rework_of / verify_of when pane is omitted.
-- Never auto-reuses for independent review_of first rounds (only returns read-only hints).
-- Never weakens policy.can_reuse_pane; falls back cleanly with an explicit reason.
function policy.select_reuse_candidate(
	task: any,
	req: any,
	candidates: { ReuseCandidate },
	preferred_panes: { number }?,
	batch_reserved: { [number]: boolean }?,
	excluded_panes: { [number]: boolean }?,
	linked_job_ids: { [string]: boolean }?,
	preferred_job_by_pane: { [number]: string }?
): ReuseSelection
	local by_pane: { [number]: ReuseCandidate } = {}
	local valid_cands: { ReuseCandidate } = {}
	for _, c in candidates do
		if type(c) == "table" and type(c.live) == "table" and type(c.live.pane) == "number" then
			local p = c.live.pane
			by_pane[p] = c
			if
				not (batch_reserved and batch_reserved[p])
				and not (excluded_panes and excluded_panes[p])
				and c.meta ~= nil
			then
				local ok = check_candidate_reusable(c, req)
				if ok then table.insert(valid_cands, c) end
			end
		end
	end
	table.sort(valid_cands, function(a, b)
		local ats = if type(a.live.state_ts) == "number" then a.live.state_ts else 0
		local bts = if type(b.live.state_ts) == "number" then b.live.state_ts else 0
		if ats ~= bts then return ats > bts end
		return (a.live.pane :: number) < (b.live.pane :: number)
	end)
	local hints: { ReuseHint } = {}
	for _, c in valid_cands do
		table.insert(hints, make_reuse_hint(c))
	end

	if type(task) == "table" and task.pane ~= nil then
		return {
			eligible = false,
			pane = nil,
			candidate = nil,
			source = nil,
			reason = nil,
			hints = hints,
		}
	end
	if policy.is_review_isolation(task) then
		return {
			eligible = false,
			pane = nil,
			candidate = nil,
			source = "review_isolated",
			reason = "独立审查首轮不自动复用（保持干净独立上下文）",
			hints = hints,
		}
	end
	if type(task) ~= "table" or (task.rework_of == nil and task.verify_of == nil) then
		return {
			eligible = false,
			pane = nil,
			candidate = nil,
			source = nil,
			reason = nil,
			hints = hints,
		}
	end

	-- Phase 1: prefer panes associated with linked original tasks in priority order.
	local first_pref_reason: string? = nil
	local seen_pref: { [number]: boolean } = {}
	local rejected_pref: { [number]: boolean } = {}
	if type(preferred_panes) == "table" then
		for _, p in preferred_panes do
			if type(p) ~= "number" or seen_pref[p] then continue end
			seen_pref[p] = true
			if excluded_panes and excluded_panes[p] then
				rejected_pref[p] = true
				first_pref_reason = first_pref_reason
					or ("原关联分块 #" .. tostring(p) .. " 属于隔离对象，已跳过复用")
			elseif batch_reserved and batch_reserved[p] then
				rejected_pref[p] = true
				first_pref_reason = first_pref_reason
					or ("原关联分块 #" .. tostring(p) .. " 已被同批其他任务占用")
			else
				local c = by_pane[p]
				if not c then
					rejected_pref[p] = true
					first_pref_reason = first_pref_reason
						or ("原关联分块 #" .. tostring(p) .. " 已关闭或失联")
				else
					local expected_jid = if type(preferred_job_by_pane) == "table"
						then preferred_job_by_pane[p]
						else nil
					local actual_jid = if type(c.meta) == "table" and type(c.meta.job_id) == "string"
						then c.meta.job_id
						else nil
					if
						expected_jid
						and expected_jid ~= ""
						and actual_jid
						and actual_jid ~= ""
						and actual_jid ~= expected_jid
					then
						rejected_pref[p] = true
						first_pref_reason = first_pref_reason
							or (
								"原关联分块 #"
								.. tostring(p)
								.. " 所属任务（"
								.. actual_jid
								.. "）与期望关联任务（"
								.. expected_jid
								.. "）不符，已拒绝复用"
							)
					else
						local ok, why = check_candidate_reusable(c, req)
						if ok then
							return {
								eligible = true,
								pane = p,
								candidate = c,
								source = "linked_task",
								reason = nil,
								hints = hints,
							}
						end
						rejected_pref[p] = true
						first_pref_reason = first_pref_reason
							or ("原关联分块 #" .. tostring(p) .. " 不可复用：" .. tostring(why))
					end
				end
			end
		end
	end

	-- Phase 2: fall back only to matching (bot, cwd, profile, policy) panes that are in the task lineage
	-- OR share the same task_type (never falling back verify to implement or rework to review/unrelated).
	local pool_cands: { ReuseCandidate } = {}
	local first_pool_reject: string? = nil
	for _, c in valid_cands do
		local p = c.live.pane
		if rejected_pref[p] then continue end
		local pool_ok, pool_why = is_pool_candidate_allowed(task, c.meta, linked_job_ids)
		if pool_ok then
			table.insert(pool_cands, c)
		else
			first_pool_reject = first_pool_reject
				or ("同策略分块 #" .. tostring(p) .. " 不可复用：" .. tostring(pool_why))
		end
	end
	if #pool_cands > 0 then
		table.sort(pool_cands, function(a, b)
			local aj = if type(a.meta) == "table" and type(a.meta.job_id) == "string" then a.meta.job_id else nil
			local bj = if type(b.meta) == "table" and type(b.meta.job_id) == "string" then b.meta.job_id else nil
			local al = aj ~= nil and linked_job_ids ~= nil and linked_job_ids[aj] == true
			local bl = bj ~= nil and linked_job_ids ~= nil and linked_job_ids[bj] == true
			if al ~= bl then return al end
			local ats = if type(a.live.state_ts) == "number" then a.live.state_ts else 0
			local bts = if type(b.live.state_ts) == "number" then b.live.state_ts else 0
			if ats ~= bts then return ats > bts end
			return (a.live.pane :: number) < (b.live.pane :: number)
		end)
		local picked = pool_cands[1]
		return {
			eligible = true,
			pane = picked.live.pane,
			candidate = picked,
			source = "matching_pool",
			reason = nil,
			hints = hints,
		}
	end

	-- Phase 3: safe fallback to fresh pane with explicit reason.
	if first_pref_reason then
		return {
			eligible = true,
			pane = nil,
			candidate = nil,
			source = nil,
			reason = first_pref_reason,
			hints = hints,
		}
	end
	if first_pool_reject then
		return {
			eligible = true,
			pane = nil,
			candidate = nil,
			source = nil,
			reason = first_pool_reject,
			hints = hints,
		}
	end
	for _, c in candidates do
		local c_live: any = if type(c) == "table" then c.live else nil
		local c_meta: any = if type(c) == "table" then c.meta else nil
		if
			type(c_live) == "table"
			and type(c_meta) == "table"
			and c_meta.dispatch == true
			and c_live.bot == req.bot
			and c_live.cwd == req.cwd
		then
			local p = c_live.pane
			if batch_reserved and batch_reserved[p] then
				return {
					eligible = true,
					pane = nil,
					candidate = nil,
					source = nil,
					reason = "同策略分块 #" .. tostring(p) .. " 已被同批其他任务占用",
					hints = hints,
				}
			end
			if excluded_panes and excluded_panes[p] then continue end
			local ok, why = check_candidate_reusable(c, req)
			if not ok then
				return {
					eligible = true,
					pane = nil,
					candidate = nil,
					source = nil,
					reason = "同策略分块 #" .. tostring(p) .. " 不可复用：" .. tostring(why),
					hints = hints,
				}
			end
		end
	end
	return {
		eligible = true,
		pane = nil,
		candidate = nil,
		source = nil,
		reason = "未找到匹配 (bot, cwd, profile, policy) 的可复用空闲分块",
		hints = hints,
	}
end

-- Checks whether a closed historical task can be safely reopened in-place by its saved sid.
-- Strictly guards sid validity, bot/cwd/agent/security/routing/thinking/model parity,
-- role/lineage anti-privilege-escalation, and underlying session file existence.
function policy.can_reopen_session(cand: ReopenCandidate, req: any): (boolean, string?)
	if type(cand) ~= "table" or type(cand.task) ~= "table" then
		return false, "找不到可续聊的历史任务记录"
	end
	local ok_ref, ref_err = policy.is_valid_task_ref({ job_id = cand.job_id, index = cand.index })
	if not ok_ref then return false, "目标历史任务引用无效：" .. tostring(ref_err) end
	if type(req) ~= "table" then return false, "缺少续聊校验参数" end

	local target = cand.task
	local ref_key = policy.task_ref_key(cand.job_id, cand.index)

	local sid = target.sid
	if sid == nil or (type(sid) == "string" and trim(sid) == "") then
		return false, "目标历史任务（" .. ref_key .. "）未保存可用 sid，无法原地续聊"
	end
	if not policy.is_valid_session_id(sid) then
		return false, "目标历史任务（" .. ref_key .. "）sid 非法，已拒绝续聊"
	end

	-- Guard against concurrent double-write to the same session JSONL file (applies to both
	-- explicit resume_of and automatic rework_of/verify_of fallback without exception).
	local eff_done = if cand.done ~= nil then cand.done else target.done
	local eff_state = if cand.state ~= nil then cand.state else target.state
	if eff_done ~= true or not policy.is_terminal_task_state(eff_state) then
		return false,
			"源任务（"
				.. ref_key
				.. "）未到终态（state="
				.. tostring(eff_state or "未知")
				.. ", done="
				.. tostring(eff_done)
				.. "），禁止并发续聊"
	end
	if cand.sid_in_use == true then
		return false,
			cand.sid_in_use_reason
				or (
					"同一会话（sid="
					.. tostring(sid)
					.. "）仍被活跃分块或未结束任务占用，禁止并发续聊"
				)
	end
	if type(req.active_sids) == "table" and req.active_sids[sid] == true then
		return false,
			"同一会话（sid="
				.. tostring(sid)
				.. "）仍被活跃分块或未结束任务占用，禁止并发续聊"
	end

	if target.bot ~= req.bot then
		return false,
			"目标历史任务属于 "
				.. tostring(target.bot)
				.. "，与本次目标 "
				.. tostring(req.bot)
				.. " 不一致"
	end

	local target_cwd = policy.normalize_cwd(target.cwd)
	local req_cwd = policy.normalize_cwd(req.cwd)
	if not target_cwd or not req_cwd or target_cwd ~= req_cwd then
		return false, "目标历史任务工作目录（" .. tostring(target.cwd) .. "）与本次目录不一致"
	end

	if target.agent ~= req.agent then
		return false,
			"目标历史任务 Agent（"
				.. tostring(target.agent)
				.. "）与当前配置（"
				.. tostring(req.agent)
				.. "）不一致"
	end
	local agent_ok, agent_why = policy.is_reopenable_agent(req.agent)
	if not agent_ok then return false, agent_why end
	if target.sid_untrusted == true then return false, "目标历史任务 sid 未经可信采集，已拒绝续聊" end

	-- Lineage and role anti-privilege-escalation checks.
	local excluded_refs = if type(req.excluded_refs) == "table" then req.excluded_refs else nil
	if excluded_refs and excluded_refs[ref_key] == true then
		return false, "目标历史任务（" .. ref_key .. "）属于隔离对象，严禁续聊"
	end
	local req_type = if type(req.task_type) == "string" and req.task_type ~= "" then req.task_type else nil
	local target_type = if type(target.task_type) == "string" and target.task_type ~= "" then target.task_type else nil
	local is_verify = req_type == "verify" or req.verify_of ~= nil
	local is_review = not is_verify and (req_type == "review" or req.review_of ~= nil or req.independent_review == true)
	local is_rework = not is_verify and not is_review and req.rework_of ~= nil
	if
		(is_verify or is_review)
		and type(req.review_of) == "table"
		and req.review_of.job_id == cand.job_id
		and (tonumber(req.review_of.index) or 1) == cand.index
	then
		return false, "审查/验收严禁续聊 review_of 关联的实现任务（" .. ref_key .. "）"
	end
	if is_verify then
		if target_type == "implement" then
			return false, "实测验收严禁续聊实现者的历史任务（" .. ref_key .. "）"
		end
		if target_type ~= nil and target_type ~= "verify" then
			return false,
				"实测验收仅允许续聊同角色（verify）历史任务（当前：" .. target_type .. "）"
		end
	elseif is_review then
		if target_type == "implement" then
			return false, "独立审查严禁续聊实现者的历史任务（" .. ref_key .. "）"
		end
		if target_type ~= nil and target_type ~= "review" then
			return false,
				"独立审查仅允许续聊同角色（review）历史任务（当前：" .. target_type .. "）"
		end
	elseif is_rework then
		local expected_type = req_type or "implement"
		if target_type ~= nil and target_type ~= expected_type then
			return false,
				"返修任务仅允许续聊同角色（"
					.. expected_type
					.. "）历史任务（当前："
					.. target_type
					.. "）"
		end
	end

	-- Security & routing parity checks (aligned with can_reuse_pane).
	local target_ro = target.read_only_intent == true or target.read_only == true
	local req_ro = req.read_only_intent == true or req.readOnly == true
	if target_ro ~= req_ro then return false, "目标历史任务只读权限与本次任务不一致" end
	local target_enf = if type(target.read_only_enforcement) == "string" and target.read_only_enforcement ~= ""
		then target.read_only_enforcement
		else nil
	local req_enf = if type(req.read_only_enforcement) == "string" and req.read_only_enforcement ~= ""
		then req.read_only_enforcement
		else nil
	if (target_enf ~= nil or req_enf ~= nil) and target_enf ~= req_enf then
		return false,
			"目标历史任务只读强制级别（"
				.. tostring(target_enf or "未知")
				.. "）与本次（"
				.. tostring(req_enf or "未知")
				.. "）不一致"
	end
	if req.require_hard_readonly == true then
		local ro =
			policy.readonly_status(target.agent, target_ro, true, target.effective_tools, target.effective_mcp_policy)
		if not ro.allowed then return false, ro.reason or "目标历史任务不满足工具只读限制" end
	end
	if req.auto_fallback_enabled ~= nil and target.auto_fallback_enabled ~= nil then
		if target.auto_fallback_enabled ~= req.auto_fallback_enabled then
			return false, "目标历史任务自动回退开关已变更"
		end
	end
	if req.auto_chain ~= nil and target.auto_chain ~= nil then
		if policy.chain_signature(target.auto_chain) ~= policy.chain_signature(req.auto_chain) then
			return false, "目标历史任务自动备用链与本次路线不一致"
		end
	end
	if req.effective_mcp_policy ~= nil and target.effective_mcp_policy ~= nil then
		if target.effective_mcp_policy ~= req.effective_mcp_policy then
			return false, "目标历史任务 MCP 策略与本次路线不一致"
		end
	end
	local req_pid = if type(req.profile_id) == "string" and req.profile_id ~= "" then req.profile_id else nil
	local target_pid = if type(target.profile_id) == "string" and target.profile_id ~= ""
		then target.profile_id
		else nil
	if req_pid ~= target_pid then
		return false,
			"目标历史任务沿用旧预设路线（"
				.. tostring(target_pid or "无预设")
				.. "），与本次预设（"
				.. tostring(req_pid or "无预设")
				.. "）不一致"
	end

	local active_model = if type(target.actual_model) == "string" and target.actual_model ~= ""
		then target.actual_model
		elseif type(target.model) == "string" and target.model ~= "" then target.model
		else nil
	if req.model ~= nil and req.model ~= "" then
		if active_model ~= req.model then
			return false, "目标历史任务模型（" .. tostring(active_model) .. "）与本次指定模型不一致"
		end
	elseif req.expected_model ~= nil and req.expected_model ~= "" and active_model ~= req.expected_model then
		return false,
			"目标历史任务沿用旧路由模型（"
				.. tostring(active_model)
				.. "），与当前生效模型（"
				.. tostring(req.expected_model)
				.. "）不一致"
	end

	local cur_thinking = if type(target.thinking) == "string" and target.thinking ~= "" then target.thinking else nil
	local req_thinking = if type(req.thinking) == "string" and req.thinking ~= ""
		then req.thinking
		elseif type(req.expected_thinking) == "string" and req.expected_thinking ~= "" then req.expected_thinking
		else nil
	if (req.agent == "omp" or cur_thinking ~= nil or req_thinking ~= nil) and cur_thinking ~= req_thinking then
		return false,
			"目标历史任务 thinking（"
				.. tostring(cur_thinking or "默认")
				.. "）与本次生效 thinking（"
				.. tostring(req_thinking or "默认")
				.. "）不一致"
	end

	if cand.policy_match == false then return false, cand.policy_reason or "目标历史任务配置策略已变更" end

	-- Underlying session existence guard (mandatory for omp/pi).
	if req.agent == "omp" or req.agent == "pi" then
		if cand.session_exists ~= true then
			return false,
				cand.session_check_reason
					or (
						"未在会话目录找到 sid="
						.. tostring(sid)
						.. " 的历史会话文件，已安全回退新开"
					)
		end
	elseif cand.session_exists == false then
		return false, cand.session_check_reason or "目标历史会话不存在，无法原地续聊"
	end

	return true, nil
end

-- Selects a safe closed-session reopen candidate either explicitly via resume_of
-- or automatically as a 2nd-level fallback for rework_of / verify_of.
-- Independent review_of first rounds NEVER auto-reopen.
function policy.select_reopen_candidate(
	task: any,
	req: any,
	candidates: { ReopenCandidate },
	excluded_refs: { [string]: boolean }?
): ReopenSelection
	if type(task) == "table" and task.pane ~= nil then
		if task.resume_of ~= nil then
			return {
				eligible = false,
				reopen = false,
				candidate = nil,
				sid = nil,
				reopened_from = nil,
				source = nil,
				reason = "不能同时指定 pane 与 resume_of",
			}
		end
		return {
			eligible = false,
			reopen = false,
			candidate = nil,
			sid = nil,
			reopened_from = nil,
			source = nil,
			reason = nil,
		}
	end

	local cand_req = if type(req) == "table" then table.clone(req) else {}
	if type(task) == "table" then
		if cand_req.task_type == nil then cand_req.task_type = task.task_type end
		if cand_req.review_of == nil then cand_req.review_of = task.review_of end
		if cand_req.verify_of == nil then cand_req.verify_of = task.verify_of end
		if cand_req.rework_of == nil then cand_req.rework_of = task.rework_of end
		if cand_req.independent_review == nil then cand_req.independent_review = task.independent_review end
	end
	if excluded_refs ~= nil then cand_req.excluded_refs = excluded_refs end

	-- Explicit resume_of (allowed even for 2nd/3rd-round review when all policy & lineage checks pass).
	if type(task) == "table" and task.resume_of ~= nil then
		local ok_ref, ref_err = policy.is_valid_task_ref(task.resume_of)
		if not ok_ref then
			return {
				eligible = false,
				reopen = false,
				candidate = nil,
				sid = nil,
				reopened_from = nil,
				source = "explicit_resume",
				reason = "resume_of 无效：" .. tostring(ref_err),
			}
		end
		local want_jid: string = task.resume_of.job_id
		local want_idx: number = task.resume_of.index
		local target_cand: ReopenCandidate? = nil
		for _, c in candidates do
			if type(c) == "table" and c.job_id == want_jid and c.index == want_idx then
				target_cand = c
				break
			end
		end
		if not target_cand then
			return {
				eligible = false,
				reopen = false,
				candidate = nil,
				sid = nil,
				reopened_from = nil,
				source = "explicit_resume",
				reason = "找不到 resume_of 指定的历史任务：" .. policy.task_ref_key(want_jid, want_idx),
			}
		end
		local ok, why = policy.can_reopen_session(target_cand, cand_req)
		if not ok then
			return {
				eligible = false,
				reopen = false,
				candidate = nil,
				sid = nil,
				reopened_from = nil,
				source = "explicit_resume",
				reason = why,
			}
		end
		local sid: string = target_cand.task.sid
		return {
			eligible = true,
			reopen = true,
			candidate = target_cand,
			sid = sid,
			reopened_from = { job_id = target_cand.job_id, index = target_cand.index, sid = sid },
			source = "explicit_resume",
			reason = nil,
		}
	end

	-- Iron rule: independent review first round NEVER auto-reopens.
	if policy.is_review_isolation(task) then
		return {
			eligible = false,
			reopen = false,
			candidate = nil,
			sid = nil,
			reopened_from = nil,
			source = "review_isolated",
			reason = "独立审查首轮不自动续聊（保持干净独立上下文）",
		}
	end

	if type(task) ~= "table" or (task.rework_of == nil and task.verify_of == nil) then
		return {
			eligible = false,
			reopen = false,
			candidate = nil,
			sid = nil,
			reopened_from = nil,
			source = nil,
			reason = nil,
		}
	end

	local first_reason: string? = nil
	for _, c in candidates do
		if type(c) ~= "table" then continue end
		local ok, why = policy.can_reopen_session(c, cand_req)
		if ok then
			local sid: string = c.task.sid
			return {
				eligible = true,
				reopen = true,
				candidate = c,
				sid = sid,
				reopened_from = { job_id = c.job_id, index = c.index, sid = sid },
				source = c.source or "linked_task",
				reason = nil,
			}
		end
		first_reason = first_reason or why
	end

	return {
		eligible = true,
		reopen = false,
		candidate = nil,
		sid = nil,
		reopened_from = nil,
		source = nil,
		reason = first_reason or "未找到满足策略与会话存在性的历史任务可原地续聊",
	}
end

-- Formats the dispatch prompt wrapper cleanly for cold-start, hot-reused, and reopened sessions.
-- When reused=true (and not reopened), compacts repetitive boilerplate while strictly preserving all safety
-- boundaries. When reopened=true, emits the EXACT same prompt wording as cold-start.
function policy.format_dispatch_prompt(base_prompt: string, opts: PromptOptions): string
	local reused = opts.reused == true and opts.reopened ~= true
	local out = base_prompt
	local readonly_contract =
		"\n\n【只读派单契约】禁止创建、修改、删除任何文件或执行写入操作；直接回复完整结论，无需写文件。"
	if opts.sync == true then
		if opts.read_only_intent == true then
			out ..= readonly_contract
		end
		return out
	end

	if opts.read_only_intent == true then
		out ..= readonly_contract
	else
		local target = tostring(opts.output_file or "")
		out ..= if reused
			then "\n\n【异步派单·复用】完整交付写入 `" .. target .. "`，回复摘要与路径。"
			else "\n\n【异步派单】完整交付写入 `" .. target .. "`，最后回复摘要和文件路径。"
	end

	if opts.task_type == "review" or opts.task_type == "verify" then
		local id = tostring(opts.job_id or "")
		local idx_s = tostring(opts.index or 1)
		local check_type = if opts.task_type == "verify" then "runtime_test" else "static_review"
		local review_of: any = opts.review_of
		local ref_note = if type(review_of) == "table" and review_of.job_id
			then "\n- 关联实现："
				.. tostring(review_of.job_id)
				.. " #"
				.. tostring(review_of.index or 1)
				.. (if review_of.version then " · 版本 " .. tostring(review_of.version) else "")
			else ""
		local verify_of: any = opts.verify_of
		if opts.task_type == "verify" and type(verify_of) == "table" and verify_of.job_id then
			ref_note ..= "\n- 关联独立复审：" .. tostring(verify_of.job_id) .. " #" .. tostring(
				verify_of.index or 1
			) .. (if verify_of.version then " · 版本 " .. tostring(verify_of.version) else "") .. (if verify_of.attempt
				then " · attempt " .. tostring(verify_of.attempt)
				else "")
		end
		local open_blockers_note = if type(opts.open_blockers_note) == "string" then opts.open_blockers_note else ""
		local ver_line = if type(opts.version) == "string" and opts.version ~= "" then opts.version else "<version>"
		local json_schema = '{"schema":"tern-delivery/v1","job_id":"'
			.. id
			.. '","index":'
			.. idx_s
			.. ',"version":"'
			.. ver_line
			.. '","status":"review_blocked|passed|pending_verification|pending_confirm|unverified|undetermined","check_type":"'
			.. check_type
			.. (if opts.task_type == "verify"
				then '","runtime_test_done":true,"runtime_test_result":"passed|failed|inconclusive'
				else '"')
			.. ',"blockers":[{"id":"b1","severity":"high|medium|low","status":"open|resolved","summary":"...","file":"..."}],"evidence":[{"label":"...","ref":"'
			.. id
			.. "#"
			.. idx_s
			.. '"}],"next_owner":"..."}'
		if reused then
			out ..= "\n\n【交付回执契约·复用】终态回复末尾须附单个 ```tern-delivery 代码块（末行单独 ``` 闭合，不含密钥）：" .. ref_note .. open_blockers_note .. "\n" .. json_schema
		else
			out ..= "\n\n【交付回执契约】终态回复末尾须附单个 ```tern-delivery 代码块（末行单独 ``` 闭合，不含密钥/凭据）：" .. ref_note .. open_blockers_note .. "\n- 格式：" .. json_schema
		end
	end
	return out
end

policy.IDLE_GC_SEC = 900

export type PaneStateRecord = { state: string, ts: number }

function policy.record_pane_state(
	cache: { [number]: PaneStateRecord },
	pane: number,
	state: string,
	now_sec: number,
	force: boolean?
): PaneStateRecord
	local prev = cache[pane]
	if force == true or not prev or prev.state ~= state then
		local rec: PaneStateRecord = { state = state, ts = now_sec }
		cache[pane] = rec
		return rec
	end
	return prev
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
