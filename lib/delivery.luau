--!strict
-- Pure delivery verdict, receipt validation, preset health diagnostics, and board summary.
-- Never guesses roles from bot names or delivery status from natural language prose.
-- Never writes configuration files or probes paid APIs.

local profiles = require("./profiles")
local policy = require("./team_policy")

local delivery = {}

delivery.VERDICT_LABELS = {
	review_blocked = "审查阻塞",
	pending_verification = "待实测",
	pending_confirm = "待确认",
	pending_review = "待复核",
	unverified = "待核实",
	passed = "通过",
	undetermined = "未判定",
	not_required = "无需验收",
} :: { [string]: string }

delivery.CHECK_LABELS = {
	static_review = "静态审查",
	runtime_test = "实测验收",
	manual_accept = "人工验收",
	chat = "普通问答",
	implement = "工程实现",
} :: { [string]: string }

delivery.EXEC_LABELS = {
	queued = "排队中",
	working = "运行中",
	waiting_input = "待确认",
	failed = "失败",
	timeout = "超时",
	lost = "失联",
	succeeded = "执行已返回",
	unknown = "未知",
} :: { [string]: string }

local VALID_VERDICTS: { [string]: boolean } = {
	review_blocked = true,
	pending_verification = true,
	pending_confirm = true,
	pending_review = true,
	unverified = true,
	passed = true,
	undetermined = true,
	not_required = true,
}

local VALID_SEVERITIES: { [string]: boolean } = {
	high = true,
	medium = true,
	low = true,
}

local VALID_ROLES: { [string]: string } = {
	["实现"] = "implement",
	implement = "implement",
	["审查"] = "review",
	["代码审查"] = "review",
	review = "review",
	["统筹"] = "coordinate",
	coordinate = "coordinate",
	["验收"] = "verify",
	["QA验收"] = "verify",
	["QA 验收"] = "verify",
	verify = "verify",
}

local ROLE_LABELS: { [string]: string } = {
	implement = "实现",
	review = "代码审查",
	coordinate = "统筹",
	verify = "QA 验收",
	unspecified = "未指定",
}

export type BlockerItem = {
	id: string,
	severity: string,
	summary: string,
	status: string,
	file: string?,
}

export type ParsedReceipt = {
	status: string,
	label: string,
	raw_status: string?,
	check_type: string?,
	check_label: string?,
	version: string?,
	source_kind: string?,
	source_name: string?,
	source_role: string?,
	next_owner: string?,
	blockers: { BlockerItem },
	open_blockers: number,
	open_blocking_count: number, -- medium/high open blockers
	evidence: { { label: string, path: string?, ref: string?, path_safe: boolean? } },
	requires_runtime_test: boolean,
	runtime_test_done: boolean,
	runtime_test_result: string?,
	model_check_status: string?,
	model_check_reasons: { string },
	verify_check_status: string?,
	verify_check_reasons: { string },
	recorded_at: number?,
	seq: number?,
	receipt_id: string?,
	error: string?,
}

export type ProfileHealthBot = {
	bot: string,
	role_key: string, -- "implement" | "review" | "coordinate" | "verify" | "unspecified"
	role_label: string,
	agent: string,
	model: string?,
	model_known: boolean,
	fallback_agent: string,
	fallback_model: string?,
	fallback_auto: boolean,
	no_fallback: boolean,
	gateway_relation: string, -- "same_origin" | "distinct" | "unknown" | "missing"
	read_only_intent: boolean,
	read_only_enforcement: string, -- "tool_restricted" | "soft_only" | "none"
	read_only_degraded: boolean,
	enforcement_note: string,
	stale_panes: { number },
}

export type ReviewPairDiag = {
	impl_bot: string,
	review_bot: string,
	preflight: policy.PreflightResult,
}

export type ProfileHealthItem = {
	id: string, -- profile id or "__none__"
	name: string,
	note: string,
	active: boolean,
	rows: { ProfileHealthBot },
	review_pairs: { ReviewPairDiag },
	review_available: boolean,
	soft_readonly_bots: { string },
	no_fallback_bots: { string },
	same_gateway_bots: { string },
	unknown_gateway_bots: { string },
	conflict_count: number,
	unverified_count: number,
	stale_session_count: number,
	issues: { string },
	recommended: boolean,
}

export type StaleSession = {
	pane: number,
	bot: string,
	cwd: string?,
	launched_model: string?,
	expected_model: string?,
	launched_agent: string?,
	expected_agent: string?,
	launched_profile_id: string?,
	active_profile_id: string?,
	reason: string,
}

export type HealthDiagnosis = {
	active_id: string?,
	active_name: string,
	active_review_available: boolean,
	active_status_label: string,
	recommended_profile_id: string?,
	recommended_profile_name: string?,
	profiles: { ProfileHealthItem },
	stale_sessions: { StaleSession },
	errors: { string },
}

export type CandidateRoute = {
	profile_id: string, -- profile id or "__none__"
	profile_name: string,
	impl_bot: string,
	review_bot: string,
	impl_model: string?,
	review_model: string?,
	read_only_enforcement: string,
	active: boolean,
	preflight: policy.PreflightResult,
}

export type BoardRisk = {
	kind: string,
	tone: string, -- "err" | "warn" | "info"
	label: string,
	detail: string,
	target_profile: string?,
}

export type BoardTodo = {
	key: string,
	job_id: string,
	index: number,
	bot: string,
	status: string,
	label: string,
	detail: string,
	tone: string, -- "err" | "warn" | "info"
	open_blockers: number,
	next_owner: string?,
}

export type BoardSummary = {
	shield_tone: string, -- "ok" | "warn" | "err"
	review_label: string, -- "审查可用" | "审查受限"
	pending_accept: number,
	blocker_count: number,
	open_blocker_items: number,
	stale_session_count: number,
	risks: { BoardRisk },
	todos: { BoardTodo },
}

function delivery.exec_label(state: string?): string
	return if state then (delivery.EXEC_LABELS[state] or "未知") else "未知"
end

function delivery.verdict_label(status: string?, open_blocking_count: number?): string
	local key = if status and delivery.VERDICT_LABELS[status] then status else "undetermined"
	local base = delivery.VERDICT_LABELS[key]
	if key == "review_blocked" and type(open_blocking_count) == "number" and open_blocking_count > 0 then
		return base .. " " .. tostring(open_blocking_count) .. " 项"
	end
	return base
end

-- Reads only explicit structured role fields from bot.json; never guesses from bot name or prompt.
function delivery.explicit_role(raw_cfg: { [string]: any }?): string
	if type(raw_cfg) ~= "table" then return "unspecified" end
	local raw = raw_cfg.deliveryRole or raw_cfg.role
	if type(raw) ~= "string" then return "unspecified" end
	return VALID_ROLES[raw] or "unspecified"
end

function delivery.role_label(role_key: string?): string
	return if role_key then (ROLE_LABELS[role_key] or "未指定") else "未指定"
end

local function trim(s: string): string return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", "")) end

local function clean_string(v: any): string?
	if type(v) ~= "string" then return nil end
	local t = trim(v)
	return if t ~= "" then t else nil
end

local function is_valid_blocker_id(id: any): boolean
	return type(id) == "string" and #id >= 1 and #id <= 64 and string.match(id, "^[A-Za-z0-9_.%-]+$") ~= nil
end

delivery.is_valid_blocker_id = is_valid_blocker_id

local function parse_blockers(raw: any): ({ BlockerItem }, number, number, string?)
	if raw == nil then return {}, 0, 0, nil end
	if type(raw) ~= "table" then return {}, 0, 0, "blockers 字段不是数组" end
	local out: { BlockerItem } = {}
	local open_total = 0
	local open_blocking = 0
	for i, item in raw do
		if type(item) ~= "table" then return {}, 0, 0, "blockers[" .. tostring(i) .. "] 不是对象" end
		local summary = clean_string(item.summary)
		if not summary then return {}, 0, 0, "blockers[" .. tostring(i) .. "] 缺少 summary" end
		local raw_id = item.id
		local bid: string
		if raw_id == nil then
			bid = "b" .. tostring(i)
		elseif is_valid_blocker_id(raw_id) then
			bid = raw_id
		else
			return {}, 0, 0, "blockers[" .. tostring(i) .. "].id 格式无效"
		end
		local sev = if type(item.severity) == "string" and VALID_SEVERITIES[item.severity]
			then item.severity
			else "medium"
		local st = if item.status == "resolved" then "resolved" else "open"
		if st == "open" then
			open_total += 1
			if sev == "high" or sev == "medium" then
				open_blocking += 1
			end
		end
		table.insert(out, {
			id = bid,
			severity = sev,
			summary = summary,
			status = st,
			file = clean_string(item.file),
		})
	end
	return out, open_total, open_blocking, nil
end

local function has_sensitive_marker(text: string): boolean
	if string.find(text, "-----BEGIN", 1, true) and string.find(text, "PRIVATE KEY", 1, true) then return true end
	local low = string.lower(text)
	if
		string.find(
			low,
			"bearer%s+[%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-]+"
		)
	then
		return true
	end
	if
		string.find(
			low,
			"basic%s+[%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-]+"
		)
	then
		return true
	end
	if
		string.find(
			low,
			"sk%-[%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-]+"
		)
	then
		return true
	end
	if string.find(low, "gh[pousr]_[%w]+") and #text >= 24 then return true end
	if string.find(low, "github_pat_[%w_]+") then return true end
	if string.find(low, "token%s*[:=]%s*%S+") or string.find(low, "api[_%-]?key%s*[:=]%s*%S+") then return true end
	if string.find(low, "password%s*[:=]%s*%S+") or string.find(low, "passwd%s*[:=]%s*%S+") then return true end
	if string.find(low, "secret%s*[:=]%s*%S+") or string.find(low, "authorization%s*[:=]%s*%S+") then return true end
	if string.find(low, "^javascript:") or string.find(low, "^data:") or string.find(low, "^https?://[^/%s]*@") then
		return true
	end
	if
		string.find(low, "[?&]token=")
		or string.find(low, "[?&]access_token=")
		or string.find(low, "[?&]api_?key=")
		or string.find(low, "[?&]secret=")
		or string.find(low, "[?&]password=")
		or string.find(low, "[?&]sig=")
		or string.find(low, "[?&]signature=")
	then
		return true
	end
	return false
end

local function is_sensitive_path(p: string): boolean
	local norm = string.lower((string.gsub(p, "\\", "/")))
	if
		string.find(norm, "/%.%./")
		or norm == ".."
		or string.sub(norm, 1, 3) == "../"
		or string.sub(norm, -3) == "/.."
	then
		return true
	end
	for part in string.gmatch(norm, "[^/]+") do
		if
			part == ".env"
			or string.sub(part, 1, 5) == ".env."
			or part == ".ssh"
			or part == ".aws"
			or part == ".gnupg"
			or part == ".netrc"
			or part == "credentials"
			or string.sub(part, 1, 12) == "credentials."
			or part == "id_rsa"
			or part == "id_dsa"
			or part == "id_ecdsa"
			or part == "id_ed25519"
			or string.sub(part, -4) == ".pem"
			or string.sub(part, -4) == ".key"
			or string.sub(part, -4) == ".p12"
			or string.sub(part, -4) == ".pfx"
		then
			return true
		end
	end
	return false
end

local function sanitize_evidence_ref(raw_ref: string?): string?
	local ref = clean_string(raw_ref)
	if not ref then return nil end
	if string.find(ref, "[%c]") then return nil end
	if string.find(ref, "[已脱敏", 1, true) or string.find(ref, "[已拦截", 1, true) then return ref end
	if has_sensitive_marker(ref) or is_sensitive_path(ref) then return "[已拦截敏感引用]" end
	return string.sub(ref, 1, 240)
end

local function sanitize_evidence_path(raw_path: string?): (string?, boolean)
	local p = clean_string(raw_path)
	if not p then return nil, false end
	if string.find(p, "[%c]") then return nil, false end
	if p == "[已拦截敏感路径]" then return p, false end
	if has_sensitive_marker(p) or is_sensitive_path(p) then return "[已拦截敏感路径]", false end
	return string.sub(p, 1, 320), true
end

local function parse_evidence(raw: any): { { label: string, path: string?, ref: string?, path_safe: boolean? } }
	if type(raw) ~= "table" then return {} end
	local out: { { label: string, path: string?, ref: string?, path_safe: boolean? } } = {}
	for _, item in raw do
		if type(item) == "table" then
			local safe_ref = sanitize_evidence_ref(item.ref)
			local safe_path, path_ok = sanitize_evidence_path(item.path)
			local raw_label = clean_string(item.label)
			local safe_label: string? = nil
			if raw_label then
				local cleaned = string.gsub(raw_label, "[%c]", " ")
				if has_sensitive_marker(cleaned) then
					safe_label = "[已脱敏标签]"
				else
					safe_label = string.sub(cleaned, 1, 160)
				end
			end
			local label = safe_label or safe_ref or safe_path
			if label then
				table.insert(out, {
					label = label,
					path = safe_path,
					ref = safe_ref,
					path_safe = path_ok,
				})
			end
		end
	end
	return out
end

local function is_clean_evidence_value(val: string?): boolean
	if type(val) ~= "string" then return false end
	local s = trim(val)
	if s == "" then return false end
	if
		string.sub(s, 1, 1) == "["
		or string.find(s, "[已脱敏", 1, true)
		or string.find(s, "[已拦截", 1, true)
		or string.find(s, "[无效", 1, true)
	then
		return false
	end
	return true
end

function delivery.has_verifiable_evidence(evidence: { any }?): boolean
	if type(evidence) ~= "table" then return false end
	for _, item in evidence do
		if type(item) == "table" then
			local ref_ok = is_clean_evidence_value(item.ref)
			local path_ok = item.path_safe ~= false and is_clean_evidence_value(item.path)
			if ref_ok or path_ok then return true end
		end
	end
	return false
end

local function valid_verify_refs_shape(task: any): boolean
	if type(task) ~= "table" then return false end
	local rref = task.review_of
	local vref = task.verify_of
	if type(rref) ~= "table" or not clean_string(rref.job_id) then return false end
	local ridx = tonumber(rref.index)
	if not ridx or ridx < 1 or math.floor(ridx) ~= ridx then return false end
	if type(vref) ~= "table" or not clean_string(vref.job_id) then return false end
	local vidx = tonumber(vref.index)
	local vatt = tonumber(vref.attempt)
	if not vidx or vidx < 1 or math.floor(vidx) ~= vidx then return false end
	if not vatt or vatt < 1 or math.floor(vatt) ~= vatt then return false end
	local t_ver = clean_string(task.version)
	local r_ver = clean_string(rref.version)
	local v_ver = clean_string(vref.version)
	if not (t_ver and r_ver and v_ver and t_ver == r_ver and r_ver == v_ver) then return false end
	return true
end

-- Parses and validates a task's optional structured `delivery` receipt.
-- Never guesses status from natural language reply text.
-- Corrupt receipts return status="undetermined" with an explicit error message.
function delivery.parse_receipt(task: any): ParsedReceipt
	local task_type = if type(task) == "table" then clean_string(task.task_type) else nil
	local raw = if type(task) == "table" then task.delivery else nil
	if type(task) == "table" and clean_string(task.delivery_error) then
		return {
			status = "undetermined",
			label = delivery.verdict_label("undetermined"),
			raw_status = nil,
			check_type = nil,
			check_label = nil,
			version = clean_string(task.version),
			source_kind = nil,
			source_name = nil,
			source_role = nil,
			next_owner = nil,
			blockers = {},
			open_blockers = 0,
			open_blocking_count = 0,
			evidence = {},
			requires_runtime_test = false,
			runtime_test_done = false,
			runtime_test_result = nil,
			model_check_status = nil,
			model_check_reasons = {},
			verify_check_status = nil,
			verify_check_reasons = {},
			recorded_at = nil,
			seq = nil,
			receipt_id = nil,
			error = clean_string(task.delivery_error),
		}
	end
	if raw == nil then
		local fallback_status = if task_type == "chat" then "not_required" else "undetermined"
		return {
			status = fallback_status,
			label = delivery.verdict_label(fallback_status),
			raw_status = nil,
			check_type = task_type,
			check_label = if task_type then delivery.CHECK_LABELS[task_type] else nil,
			version = if type(task) == "table" then clean_string(task.version) else nil,
			source_kind = nil,
			source_name = nil,
			source_role = nil,
			next_owner = nil,
			blockers = {},
			open_blockers = 0,
			open_blocking_count = 0,
			evidence = {},
			requires_runtime_test = false,
			runtime_test_done = false,
			runtime_test_result = nil,
			model_check_status = nil,
			model_check_reasons = {},
			verify_check_status = nil,
			verify_check_reasons = {},
			recorded_at = nil,
			seq = nil,
			receipt_id = nil,
			error = nil,
		}
	end
	if type(raw) ~= "table" then
		return {
			status = "undetermined",
			label = delivery.verdict_label("undetermined"),
			raw_status = nil,
			check_type = nil,
			check_label = nil,
			version = if type(task) == "table" then clean_string(task.version) else nil,
			source_kind = nil,
			source_name = nil,
			source_role = nil,
			next_owner = nil,
			blockers = {},
			open_blockers = 0,
			open_blocking_count = 0,
			evidence = {},
			requires_runtime_test = false,
			runtime_test_done = false,
			runtime_test_result = nil,
			model_check_status = nil,
			model_check_reasons = {},
			verify_check_status = nil,
			verify_check_reasons = {},
			recorded_at = nil,
			seq = nil,
			receipt_id = nil,
			error = "结构化交付结论损坏（非 JSON 对象）",
		}
	end
	local raw_status = clean_string(raw.status)
	if not raw_status or not VALID_VERDICTS[raw_status] then
		return {
			status = "undetermined",
			label = delivery.verdict_label("undetermined"),
			raw_status = raw_status,
			check_type = clean_string(raw.check_type),
			check_label = nil,
			version = clean_string(raw.version),
			source_kind = nil,
			source_name = nil,
			source_role = nil,
			next_owner = clean_string(raw.next_owner),
			blockers = {},
			open_blockers = 0,
			open_blocking_count = 0,
			evidence = {},
			requires_runtime_test = raw.requires_runtime_test == true,
			runtime_test_done = raw.runtime_test_done == true,
			runtime_test_result = clean_string(raw.runtime_test_result),
			model_check_status = nil,
			model_check_reasons = {},
			verify_check_status = nil,
			verify_check_reasons = {},
			recorded_at = tonumber(raw.recorded_at),
			seq = tonumber(raw.seq),
			receipt_id = clean_string(raw.receipt_id),
			error = "结构化交付结论状态无效：" .. tostring(raw_status),
		}
	end
	local blockers, open_total, open_blocking, berr = parse_blockers(raw.blockers)
	if berr then
		return {
			status = "undetermined",
			label = delivery.verdict_label("undetermined"),
			raw_status = raw_status,
			check_type = clean_string(raw.check_type),
			check_label = nil,
			version = clean_string(raw.version),
			source_kind = nil,
			source_name = nil,
			source_role = nil,
			next_owner = clean_string(raw.next_owner),
			blockers = {},
			open_blockers = 0,
			open_blocking_count = 0,
			evidence = {},
			requires_runtime_test = raw.requires_runtime_test == true,
			runtime_test_done = raw.runtime_test_done == true,
			runtime_test_result = clean_string(raw.runtime_test_result),
			model_check_status = nil,
			model_check_reasons = {},
			verify_check_status = nil,
			verify_check_reasons = {},
			recorded_at = tonumber(raw.recorded_at),
			seq = tonumber(raw.seq),
			receipt_id = clean_string(raw.receipt_id),
			error = "结构化交付结论损坏：" .. berr,
		}
	end
	local src = if type(raw.source) == "table" then raw.source else nil
	local src_kind = if src then clean_string(src.kind) else nil
	local src_name = if src then clean_string(src.name) else nil
	local src_role = if src then clean_string(src.role) else nil
	local derived_ct = if task_type == "review"
		then "static_review"
		elseif task_type == "verify" then "runtime_test"
		elseif task_type == "implement" then "implement"
		elseif task_type == "chat" then "chat"
		else nil
	local check_type = derived_ct or clean_string(raw.check_type)
	-- Solidified task-level requires_runtime_test cannot be bypassed by omitting it or spoofing check_type.
	local task_req_rt = type(task) == "table" and (task.requires_runtime_test == true or task_type == "review")
	local req_rt = task_req_rt or raw.requires_runtime_test == true
	local rt_done = task_type == "verify" and raw.runtime_test_done == true
	local rt_result = if task_type == "verify" then clean_string(raw.runtime_test_result) else nil
	local mc = if type(raw.model_check) == "table" then raw.model_check else nil
	local mc_status = if mc then clean_string(mc.status) else nil
	local mc_reasons: { string } = {}
	if mc and type(mc.reasons) == "table" then
		for _, r in mc.reasons do
			if type(r) == "string" and r ~= "" then table.insert(mc_reasons, r) end
		end
	end
	local vc = if type(raw.verify_check) == "table" then raw.verify_check else nil
	local vc_status = if vc then clean_string(vc.status) else nil
	local vc_code = if vc then clean_string(vc.code) else nil
	local vc_superseded = task_type == "verify" and vc_status == "blocked" and vc_code == "VERIFY_REVIEW_SUPERSEDED"
	local vc_reasons: { string } = {}
	if vc and type(vc.reasons) == "table" then
		for _, r in vc.reasons do
			if type(r) == "string" and r ~= "" then table.insert(vc_reasons, r) end
		end
	end
	local parsed_evidence = parse_evidence(raw.evidence)

	local effective = raw_status
	local task_ver = if type(task) == "table" then clean_string(task.version) else nil
	local rcpt_ver = clean_string(raw.version)
	local needs_model_ok = (type(task) == "table" and task.review_of ~= nil)
		or task_type == "review"
		or task_type == "verify"
	-- Program-enforced strict precedence (overrides caller receipt status):
	--   1) Observed model collision / open blocking items / failed verify result -> review_blocked
	--      (Exception: VERIFY_REVIEW_SUPERSEDED marks historical verify superseded instead of active red block.)
	--   2) Version missing or mismatch on versioned task -> pending_review
	--   3) Missing/unverified trusted evidence or verify binding -> unverified
	--   4) Verified static review or incomplete runtime test -> pending_verification
	if
		mc_status == "blocked"
		or (vc_status == "blocked" and not vc_superseded)
		or open_blocking > 0
		or rt_result == "failed"
	then
		effective = "review_blocked"
	elseif task_ver and (not rcpt_ver or rcpt_ver ~= task_ver) then
		if effective == "passed" or effective == "pending_verification" or effective == "pending_confirm" then
			effective = "pending_review"
		end
	elseif
		(effective == "passed" or effective == "pending_verification" or effective == "pending_confirm")
		and (
						-- Human business approval never fabricates independent model verification.
mc_status == "unverified"
			or (needs_model_ok and mc_status ~= "ok")
			or (
				task_type == "verify"
				and (
					vc_status == "unverified"
					or vc_superseded
					or not valid_verify_refs_shape(task)
					or (
						effective == "passed"
						and (
							vc_status ~= "ok"
							or not rt_done
							or rt_result ~= "passed"
							or not delivery.has_verifiable_evidence(parsed_evidence)
						)
					)
				)
			)
		)
	then
		effective = "unverified"
	elseif effective == "passed" then
		if
			(req_rt and not (check_type == "runtime_test" and rt_done))
			or (check_type == "runtime_test" and not rt_done)
		then
			effective = "pending_verification"
		end
	end

	local count_for_label = if open_blocking > 0 then open_blocking else open_total
	return {
		status = effective,
		label = delivery.verdict_label(effective, count_for_label),
		raw_status = raw_status,
		check_type = check_type,
		check_label = if check_type then delivery.CHECK_LABELS[check_type] else nil,
		version = rcpt_ver or task_ver,
		source_kind = src_kind,
		source_name = src_name,
		source_role = src_role,
		next_owner = clean_string(raw.next_owner),
		blockers = blockers,
		open_blockers = open_total,
		open_blocking_count = open_blocking,
		evidence = parsed_evidence,
		requires_runtime_test = req_rt,
		runtime_test_done = rt_done,
		runtime_test_result = rt_result,
		model_check_status = mc_status,
		model_check_reasons = mc_reasons,
		verify_check_status = vc_status,
		verify_check_reasons = vc_reasons,
		recorded_at = tonumber(raw.recorded_at),
		seq = tonumber(raw.seq),
		receipt_id = clean_string(raw.receipt_id),
		error = nil,
	}
end

local function is_fence_line_start(text: string, open_start: number): boolean
	if open_start <= 1 then return true end
	local prefix = string.sub(text, 1, open_start - 1)
	local line_prefix = string.match(prefix, "([^\n]*)$") or ""
	return string.match(line_prefix, "^[ \t]*$") ~= nil
end

-- Matches only a strictly closed ```tern-delivery block whose closing fence occupies its own line.
local function match_strict_closed_block(reply_text: string): string?
	local open_start, open_end = string.find(reply_text, "```tern%-delivery[ \t]*\r?\n")
	if not open_start or not open_end then return nil end
	local close_start = string.find(reply_text, "\n```[ \t]*\r?\n", open_end + 1)
	local close_eof = string.find(reply_text, "\n```[ \t]*$", open_end + 1)
	if close_eof and (not close_start or close_eof < close_start) then close_start = close_eof end
	if not close_start then return nil end
	return string.sub(reply_text, open_end + 1, close_start - 1)
end

local function strip_cr(s: string): string
	if string.sub(s, -1) == "\r" then return string.sub(s, 1, -2) end
	return s
end

local function find_last_newline(s: string): number?
	local idx = #s
	while idx >= 1 do
		if string.byte(s, idx) == 10 then return idx end
		idx -= 1
	end
	return nil
end

local function split_usage_parts(line: string): { string }
	local parts: { string } = {}
	local sep = " · "
	local start_idx = 1
	while true do
		local found = string.find(line, sep, start_idx, true)
		if not found then
			table.insert(parts, string.sub(line, start_idx))
			break
		end
		table.insert(parts, string.sub(line, start_idx, found - 1))
		start_idx = found + #sep
	end
	return parts
end

local function is_usage_duration(s: string): boolean
	return string.match(s, "^%d+%.?%d*s$") ~= nil
		or string.match(s, "^%d+m ?%d+%.?%d*s$") ~= nil
		or string.match(s, "^%d+m$") ~= nil
		or string.match(s, "^%d+h ?%d+m ?%d+%.?%d*s$") ~= nil
		or string.match(s, "^%d+h ?%d+m$") ~= nil
		or string.match(s, "^%d+h ?%d+%.?%d*s$") ~= nil
		or string.match(s, "^%d+h$") ~= nil
end

local function is_token_part(s: string): boolean return string.match(s, "^%d+%.?%d*[KMBkmb]? tok$") ~= nil end

local function is_rate_part(s: string): boolean return string.match(s, "^%d+%.?%d*[KMBkmb]? tok/s$") ~= nil end

local function is_time_part(s: string): boolean
	return string.match(s, "^%d%d?:%d%d$") ~= nil
		or string.match(s, "^%d%d?:%d%d:%d%d$") ~= nil
		or string.match(s, "^%d%d?:%d%d [AP]M$") ~= nil
		or string.match(s, "^%d%d?:%d%d:%d%d [AP]M$") ~= nil
end

local function is_usage_footer_line(line: string): boolean
	local parts = split_usage_parts(line)
	if #parts < 2 then return false end
	-- OMP: "4.3s · 8.2K tok · $0.02 this turn" / "3m6s · 81K tok · $0.22 this turn"
	if
		#parts == 3
		and is_usage_duration(parts[1])
		and is_token_part(parts[2])
		and (parts[3] == "this turn" or string.match(parts[3], "^%$%d+%.?%d* this turn$") ~= nil)
	then
		return true
	end
	-- AGY: "本轮 7m 20s · 5.2M tok · 137.2 tok/s · 09:27 AM"
	local agy_prefix = "本轮 "
	if string.sub(parts[1], 1, #agy_prefix) == agy_prefix then
		local dur = string.sub(parts[1], #agy_prefix + 1)
		if not is_usage_duration(dur) or not is_token_part(parts[2]) then return false end
		local idx = 3
		if idx <= #parts and is_rate_part(parts[idx]) then
			idx += 1
		end
		if idx <= #parts and is_time_part(parts[idx]) then
			idx += 1
		end
		return idx == #parts + 1
	end
	return false
end

-- Strips at most one trailing OMP/AGY usage footer ("\n·\n<stats line>") anchored at EOF.
local function strip_trailing_usage_footer(text: string): string
	local body = (string.gsub(text, "%s+$", ""))
	local last_nl = find_last_newline(body)
	if not last_nl then return text end
	local last_line = string.sub(body, last_nl + 1)
	if not is_usage_footer_line(last_line) then return text end
	local before_last = strip_cr(string.sub(body, 1, last_nl - 1))
	local prev_nl = find_last_newline(before_last)
	if not prev_nl then return text end
	if string.sub(before_last, prev_nl + 1) ~= "·" then return text end
	return strip_cr(string.sub(before_last, 1, prev_nl - 1))
end

-- Restricted EOF fallback for a single unclosed ```tern-delivery JSON object at the very end of the reply.
-- Never swallows trailing prose, multiple fences, or non-object/truncated payloads.
local function extract_unclosed_eof_block(reply_text: string): string?
	local open_start, open_end = string.find(reply_text, "```tern%-delivery[ \t]*\r?\n")
	if not open_start or not open_end then return nil end
	if not is_fence_line_start(reply_text, open_start) then return nil end
	local tail = string.sub(reply_text, open_end + 1)
	if string.find(tail, "\n[ \t]*```") then return nil end
	tail = strip_trailing_usage_footer(tail)
	local trimmed = string.match(tail, "^%s*(.-)%s*$")
	if not trimmed or trimmed == "" then return nil end
	if string.sub(trimmed, 1, 1) ~= "{" or string.sub(trimmed, -1) ~= "}" then return nil end
	return trimmed
end

-- Strict machine-readable receipt extractor from the current turn's fenced ```tern-delivery JSON block.
-- Prefers a strictly closed fence; falls back only to a single complete JSON object at EOF.
-- Never guesses delivery status from natural language prose.
function delivery.extract_receipt_envelope(
	reply_text: string?,
	job_id: string,
	index: number,
	version: string?,
	decode_fn: (string) -> any
): (any?, string?)
	if type(reply_text) ~= "string" or reply_text == "" then return nil, nil end
	local block = match_strict_closed_block(reply_text)
	local from_eof_fallback = false
	if not block then
		block = extract_unclosed_eof_block(reply_text)
		from_eof_fallback = block ~= nil
	end
	if not block then return nil, nil end
	local ok, data = pcall(decode_fn, block)
	if not ok or type(data) ~= "table" then
		if from_eof_fallback then return nil, nil end
		return nil, "tern-delivery 回执不是有效 JSON 对象"
	end
	if data.schema ~= "tern-delivery/v1" then return nil, "tern-delivery schema 版本无效" end
	if data.job_id ~= job_id or tonumber(data.index) ~= index then
		return nil, "tern-delivery 回执任务编号与当前任务不匹配"
	end
	local task_ver = clean_string(version)
	local rcpt_ver = clean_string(data.version)
	if task_ver and rcpt_ver ~= task_ver then return nil, "tern-delivery 回执版本与当前任务版本不一致" end
	if type(data.status) ~= "string" or not VALID_VERDICTS[data.status] then
		return nil, "tern-delivery 回执状态无效"
	end
	return data, nil
end

local function effective_agent(cfg: { [string]: any }): string
	local a = cfg.agent
	if a == "omp" or a == "pi" or a == "claude" or a == "codex" or a == "agy" then return a end
	return "omp"
end

local function effective_fallback_agent(cfg: { [string]: any }, primary_agent: string): string
	local fa = cfg.fallbackAgent
	if fa == "omp" or fa == "pi" or fa == "claude" or fa == "codex" or fa == "agy" then return fa end
	return primary_agent
end

local function effective_fallback_model(cfg: { [string]: any }): string?
	local primary = clean_string(cfg.model)
	local backup = clean_string(cfg.fallbackModel)
	if not primary or not backup or backup == primary then return nil end
	return backup
end

-- Shared stale-session predicate used by both per-profile card counts and the detailed stale-session list.
local function stale_session_reasons(
	expected_model: string?,
	expected_agent: string,
	e: any,
	active_pid: string?
): { string }
	local reasons: { string } = {}
	local l_model = clean_string(e.launched_model) or clean_string(e.model)
	local l_agent = clean_string(e.agent)
	if expected_model and l_model and l_model ~= expected_model then
		table.insert(reasons, "模型 " .. l_model .. " ≠ " .. expected_model)
	end
	if l_agent and l_agent ~= expected_agent then
		table.insert(reasons, "Agent " .. l_agent .. " ≠ " .. expected_agent)
	end
	if active_pid and e.profile_id ~= nil and e.profile_id ~= active_pid then
		table.insert(reasons, "预设 " .. tostring(e.profile_id) .. " ≠ " .. active_pid)
	end
	return reasons
end

local function effective_readonly_inputs(cfg: { [string]: any }, ro_intent: boolean, agent: string): (any?, string)
	local mcps = cfg.mcps
	local mcp_pol = "inherit"
	if type(mcps) == "table" then
		if #mcps == 0 and (agent == "pi" or (agent == "omp" and ro_intent)) then
			mcp_pol = "disabled"
		elseif agent == "omp" and #mcps > 0 then
			mcp_pol = "allowlist"
		end
	end
	local eff_tools: { string }? = nil
	if ro_intent then
		if agent == "omp" then
			eff_tools = { "read", "grep", "glob", "web_search", "todo", "ask" }
		elseif agent == "pi" then
			eff_tools = { "read", "grep", "find", "ls" }
		end
	end
	return eff_tools, mcp_pol
end

local function diagnose_one_profile(
	store: profiles.Store,
	profile_id: string?,
	display_id: string,
	name: string,
	note: string,
	active: boolean,
	raw_bots: { [string]: { [string]: any } },
	live_entries: { any }?,
	opts: any?
): ProfileHealthItem
	local bot_names: { string } = {}
	for n in raw_bots do
		table.insert(bot_names, n)
	end
	table.sort(bot_names)

	local alias_map = if opts then opts.alias_map else nil
	local gateway_map = if opts then opts.gateway_map else nil
	local rows: { ProfileHealthBot } = {}
	local impl_rows: { ProfileHealthBot } = {}
	local rev_rows: { ProfileHealthBot } = {}
	local soft_ro: { string } = {}
	local no_fb: { string } = {}
	local same_gw: { string } = {}
	local unknown_gw: { string } = {}
	local stale_total = 0

	for _, bname in bot_names do
		local raw = raw_bots[bname]
		local resolved = if profile_id then profiles.resolve(store, bname, raw, profile_id) else table.clone(raw)
		local agent = effective_agent(resolved)
		local model = clean_string(resolved.model)
		local fb_agent = effective_fallback_agent(resolved, agent)
		local fb_model = effective_fallback_model(resolved)
		local fb_auto = resolved.fallbackAuto ~= false and fb_agent == agent
		local ro_intent = raw.readOnly == true
		local eff_tools, mcp_pol = effective_readonly_inputs(resolved, ro_intent, agent)
		local ro = policy.readonly_status(agent, ro_intent, false, eff_tools, mcp_pol)
		local gw_rel = policy.gateway_relation(model, fb_model, gateway_map)
		local role_key = delivery.explicit_role(raw)
		local mid = policy.model_identity(model, alias_map)

		local stale_panes: { number } = {}
		if active and type(live_entries) == "table" then
			local active_pid = store.active or "__none__"
			for _, e in live_entries do
				if type(e) == "table" and e.bot == bname and type(e.pane) == "number" then
					if #stale_session_reasons(model, agent, e, active_pid) > 0 then
						table.insert(stale_panes, e.pane)
						stale_total += 1
					end
				end
			end
		end

		local row: ProfileHealthBot = {
			bot = bname,
			role_key = role_key,
			role_label = delivery.role_label(role_key),
			agent = agent,
			model = model,
			model_known = mid.known,
			fallback_agent = fb_agent,
			fallback_model = fb_model,
			fallback_auto = fb_auto,
			no_fallback = fb_model == nil,
			gateway_relation = gw_rel,
			read_only_intent = ro_intent,
			read_only_enforcement = ro.read_only_enforcement,
			read_only_degraded = ro.read_only_enforcement == "soft_only",
			enforcement_note = ro.enforcement_note,
			stale_panes = stale_panes,
		}
		table.insert(rows, row)
		if role_key == "implement" then
			table.insert(impl_rows, row)
		elseif role_key == "review" then
			table.insert(rev_rows, row)
		end
		if row.read_only_degraded then table.insert(soft_ro, bname) end
		if row.no_fallback then table.insert(no_fb, bname) end
		if gw_rel == "same_origin" then
			table.insert(same_gw, bname)
		elseif gw_rel == "unknown" then
			table.insert(unknown_gw, bname)
		end
	end

	local review_pairs: { ReviewPairDiag } = {}
	local conflict_count = 0
	local unverified_count = 0
	local ok_pairs = 0
	for _, ir in impl_rows do
		for _, rr in rev_rows do
			local rr_cfg = if profile_id
				then profiles.resolve(store, rr.bot, raw_bots[rr.bot], profile_id)
				else raw_bots[rr.bot]
			local rr_tools, rr_mcp = effective_readonly_inputs(rr_cfg, rr.read_only_intent, rr.agent)
			local pf = policy.check_dispatch_preflight({
				task_type = "review",
				independent_review = true,
				skip_ref_check = true,
				impl_bot = ir.bot,
				impl_model = ir.model,
				impl_model_source = "configured",
				bot = rr.bot,
				agent = rr.agent,
				model = rr.model,
				fallback_model = rr.fallback_model,
				fallback_agent = rr.fallback_agent,
				fallback_auto = rr.fallback_auto,
				read_only_intent = rr.read_only_intent,
				require_hard_readonly = rr.read_only_intent,
				effective_tools = rr_tools,
				effective_mcp_policy = rr_mcp,
				alias_map = alias_map,
				gateway_map = gateway_map,
				profile_id = display_id,
			})
			table.insert(review_pairs, {
				impl_bot = ir.bot,
				review_bot = rr.bot,
				preflight = pf,
			})
			if pf.allowed and pf.status == "ok" then
				ok_pairs += 1
			elseif pf.status == "unverified" then
				unverified_count += 1
			else
				conflict_count += 1
			end
		end
	end

	local issues: { string } = {}
	if #impl_rows == 0 or #rev_rows == 0 then
		table.insert(
			issues,
			"未配置显式实现/审查岗位（bot.json 的 role/deliveryRole），无法自动核验独立审查配对"
		)
	end
	if conflict_count > 0 then
		table.insert(issues, "存在 " .. tostring(conflict_count) .. " 组实现→审查路线冲突或只读降级")
	end
	if unverified_count > 0 then
		table.insert(issues, "存在 " .. tostring(unverified_count) .. " 组审查模型待核实")
	end
	if #soft_ro > 0 then table.insert(issues, "只读降级（仅软只读）：" .. table.concat(soft_ro, "、")) end
	if #same_gw > 0 then table.insert(issues, "主备共用网关：" .. table.concat(same_gw, "、")) end
	if #unknown_gw > 0 then table.insert(issues, "主备网关归属未知：" .. table.concat(unknown_gw, "、")) end
	if #no_fb > 0 then table.insert(issues, "未配独立备用模型：" .. table.concat(no_fb, "、")) end
	if stale_total > 0 then
		table.insert(issues, "有 " .. tostring(stale_total) .. " 个活动会话仍沿用旧路由")
	end

	local review_available = ok_pairs > 0 and conflict_count == 0
	return {
		id = display_id,
		name = name,
		note = note,
		active = active,
		rows = rows,
		review_pairs = review_pairs,
		review_available = review_available,
		soft_readonly_bots = soft_ro,
		no_fallback_bots = no_fb,
		same_gateway_bots = same_gw,
		unknown_gateway_bots = unknown_gw,
		conflict_count = conflict_count,
		unverified_count = unverified_count,
		stale_session_count = stale_total,
		issues = issues,
		recommended = false,
	}
end

-- Read-only health check preview across all saved profiles plus raw bot.json ("__none__").
-- Never writes profiles.json or bot.json and never calls paid endpoints.
function delivery.diagnose_profiles(
	store: profiles.Store,
	raw_bots: { [string]: { [string]: any } },
	live_entries: { any }?,
	opts: any?
): HealthDiagnosis
	local items: { ProfileHealthItem } = {}
	local active_item: ProfileHealthItem? = nil

	-- Raw bot.json baseline ("__none__")
	local none_active = store.active == nil
	local raw_item = diagnose_one_profile(
		store,
		nil,
		"__none__",
		"默认（bot.json）",
		"不使用预设叠加",
		none_active,
		raw_bots,
		live_entries,
		opts
	)
	if none_active then active_item = raw_item end
	table.insert(items, raw_item)

	for _, p in profiles.list(store) do
		local item = diagnose_one_profile(store, p.id, p.id, p.name, p.note, p.active, raw_bots, live_entries, opts)
		if p.active then active_item = item end
		table.insert(items, item)
	end

	-- Collect detailed stale live sessions relative to the active profile.
	local stale_sessions: { StaleSession } = {}
	if active_item and type(live_entries) == "table" then
		local by_bot: { [string]: ProfileHealthBot } = {}
		for _, r in active_item.rows do
			by_bot[r.bot] = r
		end
		for _, e in live_entries do
			if type(e) == "table" and type(e.bot) == "string" and type(e.pane) == "number" then
				local row = by_bot[e.bot]
				if row then
					local reasons = stale_session_reasons(row.model, row.agent, e, store.active or "__none__")
					if #reasons > 0 then
						local l_model = clean_string(e.launched_model) or clean_string(e.model)
						local l_agent = clean_string(e.agent)
						table.insert(stale_sessions, {
							pane = e.pane,
							bot = e.bot,
							cwd = clean_string(e.cwd),
							launched_model = l_model,
							expected_model = row.model,
							launched_agent = l_agent,
							expected_agent = row.agent,
							launched_profile_id = clean_string(e.profile_id),
							active_profile_id = store.active or "__none__",
							reason = table.concat(reasons, "；"),
						})
					end
				end
			end
		end
	end

	-- Pick cleanest recommended route (never modifies active profile).
	local best: ProfileHealthItem? = nil
	local best_score = -1
	for _, it in items do
		if it.review_available then
			local score = 100
				- (#it.soft_readonly_bots * 20)
				- (#it.same_gateway_bots * 10)
				- (#it.no_fallback_bots * 5)
				- (#it.unknown_gateway_bots * 2)
			if it.active then
				score += 1
			end
			if score > best_score then
				best_score = score
				best = it
			end
		end
	end
	if best then best.recommended = true end

	local errs: { string } = {}
	if opts and type(opts.errors) == "table" then
		for _, e in opts.errors do
			if type(e) == "string" and e ~= "" then table.insert(errs, e) end
		end
	end

	local active_avail = if active_item then active_item.review_available else false
	local status_label = if #errs > 0 then "审查受限" elseif active_avail then "审查可用" else "审查受限"

	return {
		active_id = store.active,
		active_name = if active_item then active_item.name else "默认（bot.json）",
		active_review_available = active_avail and #errs == 0,
		active_status_label = status_label,
		recommended_profile_id = if best then best.id else nil,
		recommended_profile_name = if best then best.name else nil,
		profiles = items,
		stale_sessions = stale_sessions,
		errors = errs,
	}
end

-- Lists eligible one-off candidate routes for an explicit implement -> review pair.
-- Never mutates global active profile or automatically switches accounts.
function delivery.candidate_routes(
	store: profiles.Store,
	raw_bots: { [string]: { [string]: any } },
	impl_bot: string,
	review_bot: string,
	opts: any?
): { CandidateRoute }
	local impl_raw = raw_bots[impl_bot]
	local rev_raw = raw_bots[review_bot]
	if not rev_raw then return {} end

	local alias_map = if opts then opts.alias_map else nil
	local gateway_map = if opts then opts.gateway_map else nil
	local require_hard = if opts and opts.require_hard_readonly ~= nil
		then opts.require_hard_readonly == true
		else (rev_raw.readOnly == true)
	local impl_model_override = if opts then clean_string(opts.impl_model) else nil
	local impl_model_source = if opts and opts.impl_model_source then opts.impl_model_source else "configured"

	local candidates: { { id: string?, display_id: string, name: string, active: boolean } } = {
		{ id = nil, display_id = "__none__", name = "默认（bot.json）", active = store.active == nil },
	}
	for _, p in profiles.list(store) do
		table.insert(candidates, { id = p.id, display_id = p.id, name = p.name, active = p.active })
	end

	local out: { CandidateRoute } = {}
	for _, c in candidates do
		local rev_cfg = if c.id then profiles.resolve(store, review_bot, rev_raw, c.id) else table.clone(rev_raw)
		local impl_cfg = if impl_raw
			then (if c.id then profiles.resolve(store, impl_bot, impl_raw, c.id) else table.clone(impl_raw))
			else nil
		local impl_model: string? = impl_model_override or (if impl_cfg then clean_string(impl_cfg.model) else nil)
		local rev_agent = effective_agent(rev_cfg)
		local rev_model = clean_string(rev_cfg.model)
		local fb_agent = effective_fallback_agent(rev_cfg, rev_agent)
		local fb_model = effective_fallback_model(rev_cfg)
		local rev_tools, rev_mcp = effective_readonly_inputs(rev_cfg, rev_raw.readOnly == true, rev_agent)
		local pf = policy.check_dispatch_preflight({
			task_type = "review",
			independent_review = true,
			skip_ref_check = opts == nil or opts.skip_ref_check == true,
			review_of = if opts then opts.review_of else nil,
			version = if opts then opts.version else nil,
			impl_bot = impl_bot,
			impl_model = impl_model,
			impl_model_source = impl_model_source,
			impl_model_chain = if opts then opts.impl_model_chain else nil,
			bot = review_bot,
			agent = rev_agent,
			model = rev_model,
			fallback_model = fb_model,
			fallback_agent = fb_agent,
			fallback_auto = rev_cfg.fallbackAuto ~= false and fb_agent == rev_agent,
			read_only_intent = rev_raw.readOnly == true,
			require_hard_readonly = require_hard,
			effective_tools = rev_tools,
			effective_mcp_policy = rev_mcp,
			alias_map = alias_map,
			gateway_map = gateway_map,
			profile_id = c.display_id,
		})
		if pf.allowed and pf.status == "ok" then
			table.insert(out, {
				profile_id = c.display_id,
				profile_name = c.name,
				impl_bot = impl_bot,
				review_bot = review_bot,
				impl_model = impl_model,
				review_model = rev_model,
				read_only_enforcement = pf.read_only_enforcement,
				active = c.active,
				preflight = pf,
			})
		end
	end
	return out
end

-- Builds the unfiltered, unpaginated summary bar data for panel view D.
-- Runs strictly in memory from already-cached diagnosis and task rows.
function delivery.summarize_board(diag: HealthDiagnosis?, task_rows: { any }?): BoardSummary
	local risks: { BoardRisk } = {}
	local todos: { BoardTodo } = {}
	local blocker_count = 0
	local open_blocker_items = 0
	local pending_accept = 0
	local stale_count = if diag then #diag.stale_sessions else 0

	if diag then
		if #diag.errors > 0 then
			for _, e in diag.errors do
				table.insert(risks, {
					kind = "config_error",
					tone = "err",
					label = "配置异常",
					detail = e,
					target_profile = diag.active_id,
				})
			end
		end
		local active_prof: ProfileHealthItem? = nil
		for _, p in diag.profiles do
			if p.active then
				active_prof = p
				break
			end
		end
		if active_prof then
			local ap = active_prof :: ProfileHealthItem
			for _, pair in ap.review_pairs do
				if not pair.preflight.allowed then
					table.insert(risks, {
						kind = "review_conflict",
						tone = if pair.preflight.status == "blocked" then "err" else "warn",
						label = pair.impl_bot .. " → " .. pair.review_bot,
						detail = table.concat(pair.preflight.reasons, "；"),
						target_profile = ap.id,
					})
				end
			end
			if #ap.soft_readonly_bots > 0 then
				table.insert(risks, {
					kind = "soft_readonly",
					tone = "warn",
					label = "只读降级",
					detail = table.concat(ap.soft_readonly_bots, "、") .. " 当前仅软只读",
					target_profile = ap.id,
				})
			end
			if #ap.same_gateway_bots > 0 then
				table.insert(risks, {
					kind = "same_gateway",
					tone = "warn",
					label = "主备同源网关",
					detail = table.concat(ap.same_gateway_bots, "、"),
					target_profile = ap.id,
				})
			end
			if #ap.unknown_gateway_bots > 0 then
				table.insert(risks, {
					kind = "unknown_gateway",
					tone = "info",
					label = "网关归属未知",
					detail = table.concat(ap.unknown_gateway_bots, "、"),
					target_profile = ap.id,
				})
			end
			if #ap.no_fallback_bots > 0 then
				table.insert(risks, {
					kind = "no_fallback",
					tone = "info",
					label = "无独立备用",
					detail = table.concat(ap.no_fallback_bots, "、"),
					target_profile = ap.id,
				})
			end
			if #ap.review_pairs == 0 then
				table.insert(risks, {
					kind = "roles_missing",
					tone = "warn",
					label = "未配置审查岗位",
					detail = "请显式设置 bot.json 的 role（实现/审查），不按名字猜测",
					target_profile = ap.id,
				})
			end
		end
		if stale_count > 0 then
			table.insert(risks, {
				kind = "stale_session",
				tone = "warn",
				label = "旧路由会话",
				detail = tostring(stale_count) .. " 个活动会话仍沿用旧路由",
				target_profile = diag.active_id,
			})
		end
	end

	for _, row in (task_rows or {}) do
		-- Superseded rounds stay viewable as evidence in task list/detail, not counted as active todos.
		if row.superseded == true then continue end
		local ds = row.delivery_status or (if row.delivery then row.delivery.status else nil)
		local open_b = if row.delivery_receipt then (row.delivery_receipt.open_blocking_count or 0) else 0
		if ds == "review_blocked" then
			blocker_count += 1
			open_blocker_items += if open_b > 0 then open_b else 1
			table.insert(todos, {
				key = row.key or (tostring(row.job_id) .. ":" .. tostring(row.index)),
				job_id = row.job_id,
				index = row.index,
				bot = row.bot,
				status = ds,
				label = delivery.verdict_label(ds, open_b),
				detail = if row.delivery_receipt and row.delivery_receipt.next_owner
					then "待 " .. row.delivery_receipt.next_owner .. " 处理"
					else "需要处理审查阻塞",
				tone = "err",
				open_blockers = open_b,
				next_owner = if row.delivery_receipt then row.delivery_receipt.next_owner else nil,
			})
		elseif
			ds == "pending_verification"
			or ds == "pending_confirm"
			or ds == "pending_review"
			or ds == "unverified"
		then
			pending_accept += 1
			table.insert(todos, {
				key = row.key or (tostring(row.job_id) .. ":" .. tostring(row.index)),
				job_id = row.job_id,
				index = row.index,
				bot = row.bot,
				status = ds,
				label = delivery.verdict_label(ds, 0),
				detail = if row.delivery_receipt and row.delivery_receipt.next_owner
					then "待 " .. row.delivery_receipt.next_owner
					else "等待验收或核实",
				tone = "warn",
				open_blockers = 0,
				next_owner = if row.delivery_receipt then row.delivery_receipt.next_owner else nil,
			})
		elseif row.delivery_error then
			pending_accept += 1
			table.insert(todos, {
				key = row.key or (tostring(row.job_id) .. ":" .. tostring(row.index)),
				job_id = row.job_id,
				index = row.index,
				bot = row.bot,
				status = "undetermined",
				label = "结论损坏",
				detail = tostring(row.delivery_error),
				tone = "warn",
				open_blockers = 0,
				next_owner = nil,
			})
		end
	end

	local review_ok = diag ~= nil and diag.active_review_available == true
	local shield_tone = if blocker_count > 0 or (diag ~= nil and #diag.errors > 0)
		then "err"
		elseif not review_ok or pending_accept > 0 or stale_count > 0 then "warn"
		else "ok"
	local review_label = if review_ok then "审查可用" else "审查受限"

	return {
		shield_tone = shield_tone,
		review_label = review_label,
		pending_accept = pending_accept,
		blocker_count = blocker_count,
		open_blocker_items = open_blocker_items,
		stale_session_count = stale_count,
		risks = risks,
		todos = todos,
	}
end

return delivery
