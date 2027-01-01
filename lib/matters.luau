--!strict
-- Read-only, in-memory matter loader and evaluator mirroring lib/matter_store.py.
-- Reads ~/bots/.jobs/matters/*.json without modifying job-*.json or matter files.
-- Corrupt matter files are surfaced as status="undetermined" without affecting other matters or jobs.

local M = {}

M.SCHEMA_VERSION = 1
M.MAX_MATTER_BYTES = 256 * 1024
M.MAX_MATTERS = 500
M.MAX_MATTER_TASKS = 128
M.MAX_CRITERIA = 64
M.MAX_DEPS = 64
M.MAX_LIST_ITEMS = 32

M.STATUS_LABELS = {
	open = "进行中",
	in_progress = "执行中",
	pending = "待复核/实测",
	blocked = "阻塞",
	unverified = "待核实",
	passed = "通过",
	undetermined = "未判定",
} :: { [string]: string }

M.CRITERION_LABELS = {
	pending = "待处理",
	pending_verification = "待实测",
	passed = "通过",
	blocked = "阻塞",
	unverified = "待核实",
	not_required = "无需验收",
	undetermined = "未判定",
} :: { [string]: string }

M.ROUND_LABELS = {
	open = "进行中",
	in_progress = "执行中",
	pending = "待复核/实测",
	blocked = "阻塞",
	failed = "失败",
	unverified = "待核实",
	passed = "通过",
	undetermined = "未判定",
} :: { [string]: string }

local PHASE_ORDER: { [string]: number } = {
	implement = 1,
	review = 2,
	verify = 3,
	chat = 4,
}

local TERMINAL: { [string]: boolean } = {
	failed = true,
	timeout = true,
	lost = true,
	succeeded = true,
}

local ACTIVE: { [string]: boolean } = {
	queued = true,
	working = true,
	waiting_input = true,
}

local DEP_KINDS: { [string]: boolean } = { matter = true, external = true }
local DEP_STATUSES: { [string]: boolean } = { open = true, resolved = true }
local CRITERION_KINDS: { [string]: boolean } = { implement = true, review = true, verify = true, manual = true }
local CRITERION_STATUSES: { [string]: boolean } = {
	pending = true,
	passed = true,
	blocked = true,
	unverified = true,
	undetermined = true,
}
local BOT_ROLES: { [string]: boolean } = { implement = true, review = true, verify = true, coordinate = true }

local function matters_root(): string return (tern.getenv("HOME") or "") .. "/bots/.jobs/matters" end

local function trim(s: string): string return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", "")) end

local function nonempty(v: any): boolean
	return type(v) == "string" and trim(v) ~= "" and not string.find(v, "\0", 1, true)
end

local function is_int(v: any, min_val: number?): boolean
	if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge or math.floor(v) ~= v then return false end
	return if min_val ~= nil then v >= min_val else true
end

local function is_finite_pos(v: any): boolean
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge and v > 0
end

local function has_ctrl(s: string, allow_newlines: boolean): boolean
	for i = 1, #s do
		local b = string.byte(s, i)
		if b == 127 or (b < 32 and not (allow_newlines and (b == 10 or b == 9))) then return true end
	end
	return false
end

local function valid_matter_id(v: any): boolean
	return type(v) == "string"
		and #v >= 1
		and #v <= 96
		and v ~= "."
		and v ~= ".."
		and string.match(v, "^[A-Za-z0-9_%-]+$") ~= nil
end

local function valid_job_id(v: any): boolean
	return type(v) == "string" and #v >= 1 and #v <= 128 and string.match(v, "^[A-Za-z0-9_%-]+$") ~= nil
end

local function has_dotdot(path: string): boolean
	local norm = string.gsub(path, "\\", "/")
	for part in string.gmatch(norm, "[^/]+") do
		if part == ".." then return true end
	end
	return false
end

function M.norm_project(path: any): (string?, string?)
	if not nonempty(path) then return nil, "project 须为绝对路径" end
	local s = trim(path)
	if has_ctrl(s, false) then return nil, "project 含非法控制字符" end
	if string.sub(s, 1, 1) ~= "/" then return nil, "project 须为绝对路径" end
	if has_dotdot(s) then return nil, "project 不能包含 .. 路径段" end
	while #s > 1 and string.sub(s, -1) == "/" do
		s = string.sub(s, 1, -2)
	end
	return s, nil
end

function M.task_key(job_id: string, index: number): string return job_id .. ":" .. tostring(math.floor(index)) end

function M.status_label(status: string?): string
	return if status then (M.STATUS_LABELS[status] or "未知") else "未知"
end

function M.criterion_label(status: string?): string
	return if status then (M.CRITERION_LABELS[status] or "未知") else "未知"
end

function M.round_label(status: string?): string return if status then (M.ROUND_LABELS[status] or "未知") else "未知" end

local function as_int_ts(value: any): number
	local n = tonumber(value)
	if not n or n ~= n or n <= 0 then return 0 end
	n = math.floor(n)
	if n > 100000000000 then n = math.floor(n / 1000) end
	return n
end

local function is_clean_ref(val: any): boolean
	if not nonempty(val) then return false end
	local s = trim(val)
	if has_ctrl(s, false) then return false end
	if
		string.sub(s, 1, 1) == "["
		or string.find(s, "[已脱敏", 1, true)
		or string.find(s, "[已拦截", 1, true)
		or string.find(s, "[无效", 1, true)
	then
		return false
	end
	if has_dotdot(s) then return false end
	return true
end

-- Mirrors lib/matter_store.py diff_attribution(): only claims "本次 Diff" when exclusive version+ref are confirmed.
function M.diff_attribution(
	task: any
): { scope: string, label: string, ref: string?, version: string?, reason: string? }
	if type(task) ~= "table" or not nonempty(task.cwd) then
		return {
			scope = "project_current",
			label = "项目当前 Diff",
			ref = nil,
			version = nil,
			reason = "缺少项目路径",
		}
	end
	local ver = if nonempty(task.version) then trim(task.version) else nil
	local diff_ref = if nonempty(task.diff_ref) then task.diff_ref else task.commit
	if task.diff_scope == "exclusive" and ver and is_clean_ref(diff_ref) then
		return {
			scope = "exclusive",
			label = "本次 Diff",
			ref = string.sub(trim(diff_ref), 1, 240),
			version = ver,
			reason = nil,
		}
	end
	return {
		scope = "project_current",
		label = "项目当前 Diff",
		ref = nil,
		version = ver,
		reason = "未绑定任务独占变更版本",
	}
end

local function is_array_table(t: any): boolean
	if type(t) ~= "table" then return false end
	local n = 0
	for k in t do
		if not is_int(k, 1) then return false end
		n += 1
	end
	return n == #t
end

local function clean_text(v: any, label: string, limit: number, allow_newlines: boolean): (string?, string?)
	if not nonempty(v) then return nil, label .. " 须为非空字符串" end
	local s = trim(v)
	if has_ctrl(s, allow_newlines) then return nil, label .. " 含非法控制字符" end
	if utf8.len(s) == nil or (utf8.len(s) :: number) > limit then return nil, label .. " 超出长度上限" end
	return s, nil
end

local function validate_task_ref(ref: any, label: string): (any?, string?)
	if type(ref) ~= "table" then return nil, label .. " 须为对象" end
	if not valid_job_id(ref.job_id) then return nil, label .. ".job_id 无效" end
	if not is_int(ref.index, 1) then return nil, label .. ".index 须为正整数" end
	local out: any = { job_id = ref.job_id, index = math.floor(ref.index) }
	if ref.version ~= nil then
		local ver, verr = clean_text(ref.version, label .. ".version", 128, false)
		if verr then return nil, verr end
		out.version = ver
	end
	return out, nil
end

local function check_criterion_auth(criterion: any, existing_kind: string?, enforce_write: boolean?): (boolean, string?)
	if enforce_write and (criterion.kind == "manual" or existing_kind == "manual") and criterion.task_ref ~= nil then
		return false, "人工验收条目（kind=manual）不能绑定 task_ref，须由人工签字"
	end
	if criterion.manual_status == nil then return true, nil end
	local src = criterion.source
	if type(src) ~= "table" or not nonempty(src.by) or not nonempty(src.role) then
		return false, "人工标注缺少来源（by/role）"
	end
	local role_low = string.lower(trim(src.role))
	local is_bot_role = src.kind == "bot" or BOT_ROLES[role_low] == true
	if (criterion.kind == "manual" or existing_kind == "manual") and is_bot_role then
		return false, "未授权角色不能代签业务验收（" .. trim(src.by) .. "/" .. trim(src.role) .. "）"
	end
	return true, nil
end

M.check_criterion_auth = check_criterion_auth

function M.validate_matter(raw: any, expected_id: string?): (any?, string?)
	if type(raw) ~= "table" then return nil, "事项记录须为 JSON 对象" end
	if not is_int(raw.version) or raw.version ~= M.SCHEMA_VERSION then
		return nil, "不支持的事项 schema version：" .. tostring(raw.version)
	end
	if not valid_matter_id(raw.id) then return nil, "事项 id 无效" end
	if expected_id ~= nil and raw.id ~= expected_id then
		return nil, "事项 id（" .. raw.id .. "）与文件名（" .. expected_id .. "）不一致"
	end
	local title, terr = clean_text(raw.title, "title", 160, false)
	if terr or not title then return nil, terr end
	local project, perr = M.norm_project(raw.project)
	if perr or not project then return nil, perr end
	local owner: string? = nil
	if raw.owner ~= nil then
		local o, oerr = clean_text(raw.owner, "owner", 128, false)
		if oerr then return nil, oerr end
		owner = o
	end

	local goals: { string } = {}
	if raw.goals ~= nil then
		if not is_array_table(raw.goals) or #raw.goals > M.MAX_LIST_ITEMS then
			return nil, "goals 须为数组（最多 32 项）"
		end
		for i, g in raw.goals do
			local cg, gerr = clean_text(g, "goals[" .. tostring(i) .. "]", 320, true)
			if gerr or not cg then return nil, gerr end
			table.insert(goals, cg)
		end
	end

	local non_goals: { string } = {}
	if raw.non_goals ~= nil then
		if not is_array_table(raw.non_goals) or #raw.non_goals > M.MAX_LIST_ITEMS then
			return nil, "non_goals 须为数组（最多 32 项）"
		end
		for i, g in raw.non_goals do
			local cg, gerr = clean_text(g, "non_goals[" .. tostring(i) .. "]", 320, true)
			if gerr or not cg then return nil, gerr end
			table.insert(non_goals, cg)
		end
	end

	local deps: { any } = {}
	if raw.dependencies ~= nil then
		if not is_array_table(raw.dependencies) or #raw.dependencies > M.MAX_DEPS then
			return nil, "dependencies 须为数组"
		end
		local seen_d: { [string]: boolean } = {}
		for i, d in raw.dependencies do
			if type(d) ~= "table" then return nil, "dependencies[" .. tostring(i) .. "] 须为对象" end
			local did = d.id
			if type(did) ~= "string" or #did < 1 or #did > 96 or not string.match(did, "^[A-Za-z0-9_.:%-]+$") then
				return nil, "dependencies[" .. tostring(i) .. "].id 无效"
			end
			if seen_d[did] then return nil, "dependencies 重复：" .. did end
			seen_d[did] = true
			local kind = if d.kind ~= nil then d.kind else "matter"
			if type(kind) ~= "string" or not DEP_KINDS[kind] then
				return nil, "dependencies[" .. tostring(i) .. "].kind 无效"
			end
			local status = if d.status ~= nil then d.status else "open"
			if type(status) ~= "string" or not DEP_STATUSES[status] then
				return nil, "dependencies[" .. tostring(i) .. "].status 无效"
			end
			local entry: any = { id = did, kind = kind, status = status }
			if d.label ~= nil then
				local lbl, lerr = clean_text(d.label, "dependencies[" .. tostring(i) .. "].label", 160, false)
				if lerr then return nil, lerr end
				entry.label = lbl
			end
			table.insert(deps, entry)
		end
	end

	local criteria: { any } = {}
	if raw.criteria ~= nil then
		if not is_array_table(raw.criteria) or #raw.criteria > M.MAX_CRITERIA then
			return nil, "criteria 须为数组"
		end
		local seen_c: { [string]: boolean } = {}
		for i, c in raw.criteria do
			if type(c) ~= "table" then return nil, "criteria[" .. tostring(i) .. "] 须为对象" end
			local cid = c.id
			if type(cid) ~= "string" or #cid < 1 or #cid > 64 or not string.match(cid, "^[A-Za-z0-9_.%-]+$") then
				return nil, "criteria[" .. tostring(i) .. "].id 无效"
			end
			if seen_c[cid] then return nil, "criteria 重复：" .. cid end
			seen_c[cid] = true
			local ctext, cterr = clean_text(c.text, "criteria[" .. tostring(i) .. "].text", 320, false)
			if cterr or not ctext then return nil, cterr end
			local ckind = if c.kind ~= nil then c.kind else "review"
			if type(ckind) ~= "string" or not CRITERION_KINDS[ckind] then
				return nil, "criteria[" .. tostring(i) .. "].kind 无效"
			end
			local entry: any = { id = cid, text = ctext, kind = ckind }
			if c.version ~= nil then
				local cv, cverr = clean_text(c.version, "criteria[" .. tostring(i) .. "].version", 128, false)
				if cverr then return nil, cverr end
				entry.version = cv
			end
			if c.task_ref ~= nil then
				local tref, trerr = validate_task_ref(c.task_ref, "criteria[" .. tostring(i) .. "].task_ref")
				if trerr then return nil, trerr end
				entry.task_ref = tref
			end
			if c.manual_status ~= nil then
				if type(c.manual_status) ~= "string" or not CRITERION_STATUSES[c.manual_status] then
					return nil, "criteria[" .. tostring(i) .. "].manual_status 无效"
				end
				entry.manual_status = c.manual_status
			end
			if c.source ~= nil then
				if type(c.source) ~= "table" then return nil, "criteria[" .. tostring(i) .. "].source 须为对象" end
				local skind = c.source.kind
				if skind ~= "derived" and skind ~= "manual" and skind ~= "bot" then
					return nil, "criteria[" .. tostring(i) .. "].source.kind 无效"
				end
				local by, byerr = clean_text(c.source.by, "criteria[" .. tostring(i) .. "].source.by", 128, false)
				if byerr or not by then return nil, byerr end
				local role, rerr = clean_text(c.source.role, "criteria[" .. tostring(i) .. "].source.role", 64, false)
				if rerr or not role then return nil, rerr end
				local src: any = { kind = skind, by = by, role = role }
				if c.source.note ~= nil then
					local sn, snerr =
						clean_text(c.source.note, "criteria[" .. tostring(i) .. "].source.note", 320, true)
					if snerr then return nil, snerr end
					src.note = sn
				end
				if c.source.at ~= nil then
					if not is_finite_pos(c.source.at) then
						return nil, "criteria[" .. tostring(i) .. "].source.at 无效"
					end
					src.at = math.floor(c.source.at)
				end
				entry.source = src
			end
			table.insert(criteria, entry)
		end
	end

	local tasks: { any } = {}
	if raw.tasks ~= nil then
		if not is_array_table(raw.tasks) or #raw.tasks > M.MAX_MATTER_TASKS then return nil, "tasks 须为数组" end
		local seen_t: { [string]: boolean } = {}
		for i, t in raw.tasks do
			local ct, trerr = validate_task_ref(t, "tasks[" .. tostring(i) .. "]")
			if trerr or not ct then return nil, trerr end
			local tk = M.task_key(ct.job_id, ct.index)
			if seen_t[tk] then return nil, "tasks 重复引用：" .. tk end
			seen_t[tk] = true
			table.insert(tasks, ct)
		end
	end

	local archived = if raw.archived == nil then false else raw.archived
	if type(archived) ~= "boolean" then return nil, "archived 须为布尔值" end
	local archived_at: number? = nil
	if raw.archived_at ~= nil then
		if not is_finite_pos(raw.archived_at) then return nil, "archived_at 无效" end
		archived_at = math.floor(raw.archived_at)
	end
	if not is_finite_pos(raw.created_at) then return nil, "created_at 无效" end
	if not is_finite_pos(raw.updated_at) then return nil, "updated_at 无效" end

	return {
		version = M.SCHEMA_VERSION,
		id = raw.id,
		title = title,
		project = project,
		owner = owner,
		goals = goals,
		non_goals = non_goals,
		dependencies = deps,
		criteria = criteria,
		tasks = tasks,
		archived = archived,
		archived_at = archived_at,
		created_at = math.floor(raw.created_at),
		updated_at = math.floor(raw.updated_at),
	},
		nil
end

local function corrupt_entry(mid: string, source: string, err_msg: string): any
	return {
		version = nil,
		id = mid,
		title = mid,
		project = nil,
		owner = nil,
		goals = {},
		non_goals = {},
		dependencies = {},
		dependencies_eval = {},
		criteria = {},
		criteria_eval = {},
		tasks = {},
		rounds = {},
		current_round = 0,
		current_version = nil,
		blockers = {
			{
				kind = "corrupt",
				id = mid,
				severity = "high",
				summary = err_msg,
				source = source,
			},
		},
		next_owner = nil,
		archived = false,
		corrupt = true,
		has_conflict = false,
		conflict_tasks = {},
		missing_tasks = {},
		project_mismatch_tasks = {},
		error = err_msg,
		source = source,
		status = "undetermined",
		status_label = M.status_label("undetermined"),
		created_at = 0,
		updated_at = 0,
	}
end

local function retry_ref_of(row: any): { job_id: string, index: number }?
	local rref = row.retry_of_ref
	if type(rref) == "table" and valid_job_id(rref.job_id) and is_int(rref.index, 1) then
		return { job_id = rref.job_id, index = math.floor(rref.index) }
	end
	if type(row.retry_of) == "table" and valid_job_id(row.retry_of.job_id) and is_int(row.retry_of.index, 1) then
		return { job_id = row.retry_of.job_id, index = math.floor(row.retry_of.index) }
	end
	return nil
end

local function extract_safe_evidence(row: any): { any }
	local out: { any } = {}
	local rcpt = row.delivery_receipt
	local raw_ev = if type(rcpt) == "table" and type(rcpt.evidence) == "table"
		then rcpt.evidence
		elseif type(row.delivery) == "table" and type(row.delivery.evidence) == "table" then row.delivery.evidence
		else nil
	if not raw_ev then return out end
	for _, item in raw_ev do
		if type(item) == "table" then
			local label = if nonempty(item.label) then item.label else nil
			local ref = if nonempty(item.ref) then item.ref else nil
			local path = if nonempty(item.path) then item.path else nil
			if label or ref or path then
				table.insert(out, {
					label = string.sub((label or ref or path) :: string, 1, 160),
					ref = if ref then string.sub(ref, 1, 240) else nil,
					path = if path then string.sub(path, 1, 320) else nil,
					path_safe = item.path_safe,
				})
			end
		end
	end
	return out
end

local function open_blockers_of(row: any): { any }
	if row.delivery_error then return {} end
	local raw_blockers = if type(row.delivery_receipt) == "table"
			and type(row.delivery_receipt.blockers) == "table"
		then row.delivery_receipt.blockers
		elseif type(row.delivery) == "table" and type(row.delivery.blockers) == "table" then row.delivery.blockers
		else nil
	if not raw_blockers then return {} end
	local out: { any } = {}
	for _, b in raw_blockers do
		if type(b) == "table" and nonempty(b.summary) and b.status ~= "resolved" then
			table.insert(out, {
				id = if nonempty(b.id) then b.id else "b",
				severity = if nonempty(b.severity) then b.severity else "medium",
				summary = b.summary,
				file = if nonempty(b.file) then b.file else nil,
			})
		end
	end
	return out
end

local function criterion_status_from_delivery(d_status: string, stale: boolean): string
	if d_status == "review_blocked" then return "blocked" end
	if d_status == "passed" then return if stale then "pending" else "passed" end
	if d_status == "pending_verification" then return "pending_verification" end
	if d_status == "pending_review" or d_status == "pending_confirm" then return "pending" end
	if d_status == "unverified" then return "unverified" end
	if d_status == "not_required" then return "not_required" end
	return "undetermined"
end

local function compute_conflicts(valid_matters: { any }): ({ [string]: string }, { [string]: { string } })
	local sorted = table.clone(valid_matters)
	table.sort(sorted, function(a: any, b: any) return a.id < b.id end)
	local owners: { [string]: { string } } = {}
	for _, m in sorted do
		for _, t in m.tasks do
			local k = M.task_key(t.job_id, t.index)
			local list = owners[k]
			if not list then
				list = {}
				owners[k] = list
			end
			table.insert(list, m.id)
		end
	end
	local conflicts: { [string]: { string } } = {}
	local task_to_matter: { [string]: string } = {}
	for k, ids in owners do
		if #ids > 1 then
			conflicts[k] = ids
		else
			task_to_matter[k] = ids[1]
		end
	end
	return task_to_matter, conflicts
end

local function follow_retry_chain(key: string, replaced_by_retry: { [string]: string }): string
	local cur = key
	local seen: { [string]: boolean } = { [cur] = true }
	while replaced_by_retry[cur] do
		local nxt = replaced_by_retry[cur]
		if seen[nxt] then break end
		seen[nxt] = true
		cur = nxt
	end
	return cur
end

local function evaluate_rounds(
	matter: any,
	by_key: { [string]: any }
): ({ any }, { [string]: any }, { [string]: string }, { any }, { any })
	local proj = matter.project
	local resolved_by_key: { [string]: any } = {}
	local ref_ver_by_key: { [string]: string } = {}
	local missing_tasks: { any } = {}
	local mismatch_tasks: { any } = {}

	for _, ref in matter.tasks do
		local k = M.task_key(ref.job_id, ref.index)
		local row = by_key[k]
		if not row then
			table.insert(missing_tasks, {
				key = k,
				job_id = ref.job_id,
				index = ref.index,
				version = ref.version,
			})
		else
			local row_proj = if nonempty(row.cwd) then M.norm_project(row.cwd) else nil
			if row_proj ~= proj then
				table.insert(mismatch_tasks, {
					key = k,
					job_id = ref.job_id,
					index = ref.index,
					cwd = row.cwd,
					expected_project = proj,
				})
			else
				resolved_by_key[k] = row
				if nonempty(ref.version) then ref_ver_by_key[k] = ref.version end
			end
		end
	end

	-- Step 1: retry replaces ONLY explicitly failed step inside the same matter.
	local replaced_by_retry: { [string]: string } = {}
	local replaces_retry: { [string]: string } = {}
	local invalid_retry: { [string]: string } = {}
	local retry_candidates: { [string]: { ts: number, job_id: string, index: number, key: string } } = {}

	for k, row in resolved_by_key do
		local rref = retry_ref_of(row)
		if rref then
			local pk = M.task_key(rref.job_id, rref.index)
			local parent = resolved_by_key[pk]
			if parent then
				if parent.state ~= "failed" then
					invalid_retry[k] = "原任务 "
						.. pk
						.. " 状态为 "
						.. tostring(parent.state)
						.. "，重试只能替代明确失败（failed）的步骤"
				else
					local ts = as_int_ts(row.updated_at or row.started_at)
					local cand = { ts = ts, job_id = row.job_id, index = math.floor(row.index), key = k }
					local prev = retry_candidates[pk]
					local better = false
					if not prev then
						better = true
					elseif cand.ts ~= prev.ts then
						better = cand.ts > prev.ts
					elseif cand.job_id ~= prev.job_id then
						better = cand.job_id > prev.job_id
					else
						better = cand.index > prev.index
					end
					if better then retry_candidates[pk] = cand end
				end
			end
		end
	end

	for pk, cand in retry_candidates do
		replaced_by_retry[pk] = cand.key
		replaces_retry[cand.key] = pk
	end

	-- Step 2: cycle-safe round assignment from P0 rework_of / review_of / verify_of / valid retry_of.
	local round_num: { [string]: number } = {}
	local count = 0
	for k in resolved_by_key do
		round_num[k] = 1
		count += 1
	end
	for _ = 1, count + 1 do
		local changed = false
		for k, row in resolved_by_key do
			local cur = round_num[k]
			local nxt = cur
			local pk = replaces_retry[k]
			if pk and round_num[pk] and round_num[pk] > nxt then nxt = round_num[pk] end
			if type(row.rework_of) == "table" and row.task_type == "implement" then
				local sk = M.task_key(row.rework_of.job_id, row.rework_of.index)
				if round_num[sk] and round_num[sk] + 1 > nxt then nxt = round_num[sk] + 1 end
			end
			if type(row.review_of) == "table" then
				local ik = M.task_key(row.review_of.job_id, row.review_of.index)
				if round_num[ik] and round_num[ik] > nxt then nxt = round_num[ik] end
			end
			if type(row.verify_of) == "table" then
				local vk = M.task_key(row.verify_of.job_id, row.verify_of.index)
				if round_num[vk] and round_num[vk] > nxt then nxt = round_num[vk] end
			end
			if nxt ~= cur then
				round_num[k] = nxt
				changed = true
			end
		end
		if not changed then break end
	end

	local steps_by_key: { [string]: any } = {}
	local grouped: { [number]: { any } } = {}
	for k, row in resolved_by_key do
		local rnum = round_num[k]
		local d_status = if nonempty(row.delivery_status) then row.delivery_status else "undetermined"
		local is_replaced = replaced_by_retry[k] ~= nil
		local is_superseded = row.superseded == true
		local rcpt = if type(row.delivery_receipt) == "table"
			then row.delivery_receipt
			elseif type(row.delivery) == "table" then row.delivery
			else nil
		local ver = if nonempty(row.version) then row.version else ref_ver_by_key[k]
		local next_owner = if rcpt and nonempty(rcpt.next_owner) then rcpt.next_owner else nil
		local step = {
			key = k,
			job_id = row.job_id,
			index = math.floor(row.index),
			round = rnum,
			bot = if nonempty(row.bot) then row.bot else "未知",
			task_type = row.task_type,
			state = if nonempty(row.state) then row.state else "unknown",
			delivery_status = d_status,
			delivery_label = if nonempty(row.delivery_label) then row.delivery_label else d_status,
			delivery_error = row.delivery_error,
			version = ver,
			superseded = is_superseded,
			superseded_by = row.superseded_by,
			is_replaced_retry = is_replaced,
			replaced_by_retry = replaced_by_retry[k],
			replaces_retry = replaces_retry[k],
			invalid_retry = invalid_retry[k],
			active = (not is_replaced) and not is_superseded,
			review_of = row.review_of,
			rework_of = row.rework_of,
			verify_of = row.verify_of,
			retry_of = retry_ref_of(row),
			output_file = row.output_file,
			artifact_exists = row.artifact_exists == true,
			evidence = extract_safe_evidence(row),
			open_blockers = open_blockers_of(row),
			next_owner = next_owner,
			diff = M.diff_attribution(row),
			sort_at = as_int_ts(row.updated_at or row.started_at),
		}
		steps_by_key[k] = step
		local list = grouped[rnum]
		if not list then
			list = {}
			grouped[rnum] = list
		end
		table.insert(list, step)
	end

	local round_nums: { number } = {}
	for rnum in grouped do
		table.insert(round_nums, rnum)
	end
	table.sort(round_nums)

	local rounds: { any } = {}
	for _, rnum in round_nums do
		local steps = grouped[rnum]
		table.sort(steps, function(a: any, b: any)
			local ap = if a.task_type then (PHASE_ORDER[a.task_type] or 5) else 5
			local bp = if b.task_type then (PHASE_ORDER[b.task_type] or 5) else 5
			if ap ~= bp then return ap < bp end
			if a.sort_at ~= b.sort_at then return a.sort_at < b.sort_at end
			if a.job_id ~= b.job_id then return a.job_id < b.job_id end
			return a.index < b.index
		end)
		local ver_set: { [string]: boolean } = {}
		local versions: { string } = {}
		local rwk_set: { [number]: boolean } = {}
		local rework_from: { number } = {}
		local has_blocked, has_failed, has_undetermined, has_unverified, has_pending, has_in_progress =
			false, false, false, false, false, false
		local nc_count, nc_passed = 0, 0
		for _, s in steps do
			if nonempty(s.version) and not ver_set[s.version] then
				ver_set[s.version] = true
				table.insert(versions, s.version)
			end
			if type(s.rework_of) == "table" then
				local sk = M.task_key(s.rework_of.job_id, s.rework_of.index)
				local src_round = round_num[sk]
				if src_round and src_round < rnum and not rwk_set[src_round] then
					rwk_set[src_round] = true
					table.insert(rework_from, src_round)
				end
			end
			if s.active and s.task_type ~= "chat" then
				nc_count += 1
				if s.delivery_status == "review_blocked" then has_blocked = true end
				if s.state == "failed" or s.state == "timeout" or s.state == "lost" then has_failed = true end
				if s.delivery_error or (s.delivery_status == "undetermined" and TERMINAL[s.state]) then
					has_undetermined = true
				end
				if s.delivery_status == "unverified" then has_unverified = true end
				if
					s.delivery_status == "pending_verification"
					or s.delivery_status == "pending_review"
					or s.delivery_status == "pending_confirm"
				then
					has_pending = true
				end
				if ACTIVE[s.state] then has_in_progress = true end
				if s.delivery_status == "passed" then
					nc_passed += 1
				end
			end
		end
		table.sort(versions)
		table.sort(rework_from)
		local r_status = if has_blocked
			then "blocked"
			elseif has_failed then "failed"
			elseif has_undetermined then "undetermined"
			elseif has_unverified then "unverified"
			elseif has_pending then "pending"
			elseif has_in_progress then "in_progress"
			elseif nc_count > 0 and nc_passed == nc_count then "passed"
			else "open"
		table.insert(rounds, {
			round = rnum,
			versions = versions,
			rework_from = rework_from,
			status = r_status,
			status_label = M.round_label(r_status),
			steps = steps,
		})
	end

	return rounds, steps_by_key, replaced_by_retry, missing_tasks, mismatch_tasks
end

local function evaluate_criteria(
	matter: any,
	steps_by_key: { [string]: any },
	replaced_by_retry: { [string]: string }
): { any }
	local out: { any } = {}
	for _, c in matter.criteria do
		local tref = if c.kind == "manual" then nil else c.task_ref
		if tref ~= nil then
			local k = M.task_key(tref.job_id, tref.index)
			local k_eff = follow_retry_chain(k, replaced_by_retry)
			local step = steps_by_key[k_eff]
			if not step then
				table.insert(out, {
					id = c.id,
					text = c.text,
					kind = c.kind,
					status = "undetermined",
					status_label = M.criterion_label("undetermined"),
					source_kind = "derived",
					source_label = "关联任务缺失或跨项目（"
						.. tref.job_id
						.. "#"
						.. tostring(tref.index)
						.. "）",
					bound_version = c.version or tref.version,
					artifact_path = nil,
					artifact_exists = false,
					evidence = {},
					stale = false,
					unauthorized = false,
				})
			else
				local expected_ver = c.version or tref.version
				local ver_mismatch = expected_ver ~= nil and step.version ~= nil and step.version ~= expected_ver
				local stale = step.superseded == true or ver_mismatch
				local st = criterion_status_from_delivery(step.delivery_status, stale)
				local slabel = "P0 推导（" .. step.job_id .. "#" .. tostring(step.index)
				if step.version then
					slabel ..= " · " .. step.version
				end
				if k_eff ~= k then
					slabel ..= " · 经重试替代"
				end
				if step.superseded then
					slabel ..= " · 已被新版替代"
				elseif ver_mismatch then
					slabel ..= " · 版本不一致"
				end
				slabel ..= "）"
				table.insert(out, {
					id = c.id,
					text = c.text,
					kind = c.kind,
					status = st,
					status_label = M.criterion_label(st),
					source_kind = "derived",
					source_label = slabel,
					task_key = step.key,
					bound_version = step.version or expected_ver,
					artifact_path = step.output_file,
					artifact_exists = step.artifact_exists == true,
					evidence = step.evidence or {},
					stale = stale,
					unauthorized = false,
				})
			end
		elseif c.manual_status ~= nil then
			local ok, auth_err = check_criterion_auth(c)
			local src = if type(c.source) == "table" then c.source else {}
			if not ok then
				table.insert(out, {
					id = c.id,
					text = c.text,
					kind = c.kind,
					status = "undetermined",
					status_label = M.criterion_label("undetermined"),
					source_kind = "manual",
					source_label = auth_err,
					source = src,
					bound_version = c.version,
					artifact_path = nil,
					artifact_exists = false,
					evidence = {},
					stale = false,
					unauthorized = true,
				})
			else
				local slabel = "人工标注：" .. tostring(src.by) .. "（" .. tostring(src.role) .. "）"
				if c.kind == "manual" and c.manual_status == "passed" then
					slabel ..= " · 未经宿主密码学证明"
				end
				table.insert(out, {
					id = c.id,
					text = c.text,
					kind = c.kind,
					status = c.manual_status,
					status_label = M.criterion_label(c.manual_status),
					source_kind = "manual",
					source_label = slabel,
					source = src,
					bound_version = c.version,
					artifact_path = nil,
					artifact_exists = false,
					evidence = {},
					stale = false,
					unauthorized = false,
				})
			end
		else
			table.insert(out, {
				id = c.id,
				text = c.text,
				kind = c.kind,
				status = "pending",
				status_label = M.criterion_label("pending"),
				source_kind = "none",
				source_label = "待关联任务或人工标注",
				bound_version = c.version,
				artifact_path = nil,
				artifact_exists = false,
				evidence = {},
				stale = false,
				unauthorized = false,
			})
		end
	end
	return out
end

local function base_status(has_conflict: boolean, active_steps: { any }, criteria_eval: { any }): string
	if has_conflict then return "undetermined" end
	local nc_count, nc_passed = 0, 0
	local has_blocked, has_failed, has_undetermined, has_unverified, has_pending, has_in_progress =
		false, false, false, false, false, false
	for _, s in active_steps do
		if s.task_type ~= "chat" then
			nc_count += 1
			if s.delivery_status == "review_blocked" then has_blocked = true end
			if s.state == "failed" then has_failed = true end
			if s.delivery_error or (s.delivery_status == "undetermined" and TERMINAL[s.state]) then
				has_undetermined = true
			end
			if s.delivery_status == "unverified" then has_unverified = true end
			if
				s.delivery_status == "pending_verification"
				or s.delivery_status == "pending_review"
				or s.delivery_status == "pending_confirm"
			then
				has_pending = true
			end
			if ACTIVE[s.state] then has_in_progress = true end
			if s.delivery_status == "passed" then
				nc_passed += 1
			end
		end
	end
	local crit_blocked, crit_undetermined, crit_unverified, crit_pending, crit_all_ok = false, false, false, false, true
	for _, c in criteria_eval do
		if c.status == "blocked" then crit_blocked = true end
		if c.status == "undetermined" then crit_undetermined = true end
		if c.status == "unverified" then crit_unverified = true end
		if c.status == "pending" or c.status == "pending_verification" then crit_pending = true end
		if c.status ~= "passed" and c.status ~= "not_required" then crit_all_ok = false end
	end
	if has_blocked or crit_blocked then return "blocked" end
	if has_failed then return "blocked" end
	if has_undetermined or crit_undetermined then return "undetermined" end
	if has_unverified or crit_unverified then return "unverified" end
	if has_pending or crit_pending then return "pending" end
	if has_in_progress then return "in_progress" end
	if nc_count > 0 and nc_passed == nc_count and crit_all_ok then return "passed" end
	return "open"
end

-- Canonical evaluator matching lib/matter_store.py evaluate_matters().
function M.evaluate(valid_matters: { any }, corrupt_entries: { any }, by_key: { [string]: any }): any
	local task_to_matter, conflicts = compute_conflicts(valid_matters)
	local evals: { [string]: any } = {}
	local dep_graph: { [string]: { string } } = {}
	local active_by_id: { [string]: { any } } = {}

	for _, m in valid_matters do
		local mid = m.id
		local rounds, steps_by_key, replaced_by_retry, missing_tasks, mismatch_tasks = evaluate_rounds(m, by_key)
		local criteria_eval = evaluate_criteria(m, steps_by_key, replaced_by_retry)
		local conflict_tasks: { any } = {}
		for _, t in m.tasks do
			local k = M.task_key(t.job_id, t.index)
			if conflicts[k] then table.insert(conflict_tasks, { key = k, matters = conflicts[k] }) end
		end
		local has_conflict = #conflict_tasks > 0
		local active_steps: { any } = {}
		for _, r in rounds do
			for _, s in r.steps do
				if s.active then table.insert(active_steps, s) end
			end
		end
		local b_status = base_status(has_conflict, active_steps, criteria_eval)
		local current_round = if #rounds > 0 then rounds[#rounds].round else 0
		local current_version: string? = nil
		if #rounds > 0 then
			local lvers = rounds[#rounds].versions
			if #lvers == 1 then
				current_version = lvers[1]
			elseif #lvers > 1 then
				current_version = lvers[#lvers]
			end
		end
		local mdeps: { string } = {}
		for _, d in m.dependencies do
			if d.kind == "matter" then table.insert(mdeps, d.id) end
		end
		dep_graph[mid] = mdeps
		active_by_id[mid] = active_steps
		local ev: any = table.clone(m)
		ev.corrupt = false
		ev.error = nil
		ev.has_conflict = has_conflict
		ev.conflict_tasks = conflict_tasks
		ev.missing_tasks = missing_tasks
		ev.project_mismatch_tasks = mismatch_tasks
		ev.rounds = rounds
		ev.current_round = current_round
		ev.current_version = current_version
		ev.criteria_eval = criteria_eval
		ev.base_status = b_status
		ev.dependencies_eval = {}
		ev.blockers = {}
		ev.next_owner = m.owner
		ev.status = b_status
		ev.status_label = M.status_label(b_status)
		evals[mid] = ev
	end

	local function can_reach(start: string, goal: string): boolean
		local stack: { string } = { start }
		local visited: { [string]: boolean } = {}
		while #stack > 0 do
			local node = table.remove(stack) :: string
			if node == goal then return true end
			if not visited[node] then
				visited[node] = true
				local nexts = dep_graph[node]
				if nexts then
					for _, nxt in nexts do
						table.insert(stack, nxt)
					end
				end
			end
		end
		return false
	end

	for mid, ev in evals do
		local deps_eval: { any } = {}
		local blockers: { any } = {}
		for _, cinfo in ev.conflict_tasks do
			table.insert(blockers, {
				kind = "conflict",
				id = cinfo.key,
				severity = "high",
				summary = "任务归属冲突：" .. cinfo.key .. " 同时属于 " .. table.concat(cinfo.matters, ", "),
				source = "matter_store",
			})
		end
		for _, mm in ev.project_mismatch_tasks do
			table.insert(blockers, {
				kind = "project_mismatch",
				id = mm.key,
				severity = "high",
				summary = "跨项目关联警告："
					.. mm.key
					.. " 目录为 "
					.. tostring(mm.cwd)
					.. "，与事项项目 "
					.. mm.expected_project
					.. " 不一致",
				source = "matter_store",
			})
		end
		for _, mt in ev.missing_tasks do
			table.insert(blockers, {
				kind = "missing_task",
				id = mt.key,
				severity = "medium",
				summary = "关联任务记录缺失：" .. mt.key,
				source = "matter_store",
				version = mt.version,
			})
		end
		local has_blocking_dep = false
		for _, dep in ev.dependencies do
			local dep_row: any = table.clone(dep)
			if dep.kind == "matter" then
				local target = evals[dep.id]
				if dep_graph[dep.id] and can_reach(dep.id, mid) then
					dep_row.resolved_status = "blocked_cycle"
					dep_row.blocking = true
					dep_row.note = "存在循环事项依赖"
				elseif not target then
					dep_row.resolved_status = "missing"
					dep_row.blocking = true
					dep_row.note = "依赖事项不存在或已损坏"
				elseif target.has_conflict then
					dep_row.resolved_status = "undetermined"
					dep_row.blocking = true
					dep_row.note = "依赖事项 " .. dep.id .. " 存在冲突/未判定"
					dep_row.target_project = target.project
				elseif target.base_status == "passed" then
					dep_row.resolved_status = "resolved"
					dep_row.blocking = false
					dep_row.note = "依赖事项已通过（" .. target.title .. "）"
					dep_row.target_project = target.project
				else
					dep_row.resolved_status = "open"
					dep_row.blocking = true
					dep_row.note = "依赖事项状态："
						.. M.status_label(target.base_status)
						.. "（"
						.. target.title
						.. "）"
					dep_row.target_project = target.project
				end
			else
				dep_row.resolved_status = dep.status
				dep_row.blocking = dep.status ~= "resolved"
				dep_row.note = dep.label or dep.id
			end
			table.insert(deps_eval, dep_row)
			if dep_row.blocking then
				has_blocking_dep = true
				table.insert(blockers, {
					kind = "dependency",
					id = dep.id,
					severity = "medium",
					summary = "依赖未完成：" .. dep_row.note,
					source = dep.kind,
				})
			end
		end

		local active_steps = active_by_id[mid] or {}
		for _, s in active_steps do
			if s.task_type ~= "chat" then
				for _, b in (s.open_blockers or {}) do
					if b.severity == "high" or b.severity == "medium" then
						table.insert(blockers, {
							kind = "review_blocker",
							id = b.id,
							severity = b.severity,
							summary = b.summary,
							source = s.key,
							version = s.version,
						})
					end
				end
				if s.state == "failed" then
					table.insert(blockers, {
						kind = "task_failed",
						id = s.key,
						severity = "high",
						summary = "步骤执行失败（尚无重试替代）：" .. s.bot .. " " .. s.key,
						source = s.key,
						version = s.version,
					})
				end
			end
		end

		local final_status = ev.base_status
		if has_blocking_dep and final_status ~= "undetermined" then final_status = "blocked" end

		local next_owner = ev.owner
		local ordered = table.clone(active_steps)
		table.sort(ordered, function(a: any, b: any)
			if a.round ~= b.round then return a.round > b.round end
			if a.sort_at ~= b.sort_at then return a.sort_at > b.sort_at end
			if a.job_id ~= b.job_id then return a.job_id > b.job_id end
			return a.index > b.index
		end)
		for _, s in ordered do
			if
				s.next_owner
				and (
					s.delivery_status == "review_blocked"
					or s.delivery_status == "pending_verification"
					or s.delivery_status == "pending_review"
					or s.delivery_status == "pending_confirm"
					or s.delivery_status == "unverified"
					or s.state == "failed"
				)
			then
				next_owner = s.next_owner
				break
			end
		end

		ev.dependencies_eval = deps_eval
		ev.blockers = blockers
		ev.next_owner = next_owner
		ev.status = final_status
		ev.status_label = M.status_label(final_status)
	end

	local results: { any } = {}
	for _, ev in evals do
		table.insert(results, ev)
	end
	for _, ce in corrupt_entries do
		table.insert(results, ce)
	end
	table.sort(results, function(a: any, b: any)
		local ac = if a.corrupt then 1 else 0
		local bc = if b.corrupt then 1 else 0
		if ac ~= bc then return ac < bc end
		local at = as_int_ts(a.updated_at)
		local bt = as_int_ts(b.updated_at)
		if at ~= bt then return at > bt end
		return a.id < b.id
	end)

	local by_id: { [string]: any } = {}
	for _, m in results do
		by_id[m.id] = m
	end

	return {
		items = results,
		by_id = by_id,
		task_to_matter = task_to_matter,
		conflicts = conflicts,
		corrupt_count = #corrupt_entries,
	}
end

local function raw_signature(raw: string): string?
	local len = #raw
	if len > M.MAX_MATTER_BYTES then return nil end
	local h1 = 2166136261
	local h2 = 5381
	for i = 1, len do
		local b = string.byte(raw, i)
		h1 = bit32.bxor(h1, b)
		h1 = (bit32.lshift(h1, 24) + h1 * 403) % 4294967296
		h2 = (h2 * 33 + b) % 4294967296
	end
	return string.format("%d:%08x:%08x", len, h1, h2)
end

local function load_one(filename: string, known: any, now: number, force_reread: boolean?): (any?, any?, boolean)
	local mid = string.match(filename, "^(.+)%.json$") or filename
	if not valid_matter_id(mid) then
		return nil, corrupt_entry(mid, filename, "事项文件名无效：" .. filename), false
	end
	local path = matters_root() .. "/" .. filename
	local changed = false
	local ok, entry: any = pcall(function()
		local fs: any = tern.fs
		local stat: any = fs.stat
		local info = if type(stat) == "function" then (stat :: any)(path) else nil
		local mtime = if info then as_int_ts(info.mtime) else 0
		local size = if info then (tonumber(info.size) or 0) else 0
		if not force_reread and known and info and known.checked_at and known.mtime == mtime and known.size == size then
			return known
		end
		local raw = tern.fs.read(path, M.MAX_MATTER_BYTES + 1)
		if #raw > M.MAX_MATTER_BYTES then error("事项文件超过 256 KiB 上限", 0) end
		local sig = raw_signature(raw)
		if not force_reread and known and sig ~= nil and known.raw_sig == sig then
			known.mtime = mtime
			known.size = size
			known.checked_at = now
			return known
		end
		local decoded = tern.json.decode(raw)
		local valid, verr = M.validate_matter(decoded, mid)
		if not valid then error(verr or "事项记录校验失败", 0) end
		changed = true
		return { record = valid, mtime = mtime, size = size, checked_at = now, raw_sig = sig }
	end)
	if not ok then
		local msg = string.gsub(tostring(entry), "\nstack traceback:.*$", "")
		return nil, corrupt_entry(mid, filename, "事项损坏：" .. msg), false
	end
	return entry, nil, changed
end

function M.refresh(ms: any, by_key: { [string]: any }, force_eval: boolean?): boolean
	ms.cache = ms.cache or {}
	local root = matters_root()
	local dir_ok, listed: any = pcall(tern.fs.list, root)
	if not dir_ok then
		-- No matters directory is completely normal (legacy records without matters).
		if not force_eval and ms.loaded and ms.dir_exists == false and ms.error == nil and (ms.total or 0) == 0 then
			ms.last_by_key = by_key
			return false
		end
		ms.cache = {}
		local empty_eval = M.evaluate({}, {}, by_key)
		ms.items = empty_eval.items
		ms.by_id = empty_eval.by_id
		ms.task_to_matter = empty_eval.task_to_matter
		ms.conflicts = empty_eval.conflicts
		ms.corrupt_count = 0
		ms.error = nil
		ms.total = 0
		ms.loaded = true
		ms.dir_exists = false
		ms.last_corrupt_sig = ""
		ms.last_truncated = false
		ms.last_by_key = by_key
		return true
	end

	local had_no_dir = not ms.loaded or ms.dir_exists ~= true
	local files: { string } = {}
	for _, name in listed do
		if type(name) == "string" and string.sub(name, -5) == ".json" and string.sub(name, 1, 1) ~= "." then
			table.insert(files, name)
		end
	end
	table.sort(files)
	local truncated = false
	if #files > M.MAX_MATTERS then
		local capped: { string } = {}
		for i = 1, M.MAX_MATTERS do
			table.insert(capped, files[i])
		end
		files = capped
		truncated = true
	end

	local now = if type((tern :: any).now) == "function" then (tern :: any).now() else os.time() * 1000
	local seen: { [string]: boolean } = {}
	local valid_records: { any } = {}
	local corrupt_entries: { any } = {}
	local corrupt_parts: { string } = {}
	local any_entry_changed = false
	for _, name in files do
		seen[name] = true
		local entry, c_err, entry_changed = load_one(name, ms.cache[name], now, force_eval)
		if entry then
			ms.cache[name] = entry
			table.insert(valid_records, entry.record)
			if entry_changed then any_entry_changed = true end
		elseif c_err then
			if ms.cache[name] ~= nil then any_entry_changed = true end
			ms.cache[name] = nil
			table.insert(corrupt_entries, c_err)
			table.insert(corrupt_parts, name .. "\0" .. tostring(c_err.error or ""))
		end
	end
	local removed = false
	for name in ms.cache do
		if not seen[name] then
			ms.cache[name] = nil
			removed = true
		end
	end

	local corrupt_sig = table.concat(corrupt_parts, "\n")
	local need_eval = force_eval == true
		or had_no_dir
		or any_entry_changed
		or removed
		or corrupt_sig ~= (ms.last_corrupt_sig or "")
		or truncated ~= (ms.last_truncated == true)
		or ms.last_by_key ~= by_key
	if not need_eval then return false end

	local eval = M.evaluate(valid_records, corrupt_entries, by_key)
	ms.items = eval.items
	ms.by_id = eval.by_id
	ms.task_to_matter = eval.task_to_matter
	ms.conflicts = eval.conflicts
	ms.corrupt_count = eval.corrupt_count
	ms.total = #eval.items
	if truncated then
		ms.error = "事项数量超过上限（"
			.. tostring(M.MAX_MATTERS)
			.. "），仅显示前 "
			.. tostring(M.MAX_MATTERS)
			.. " 项。"
	elseif eval.corrupt_count > 0 then
		ms.error = "发现 "
			.. tostring(eval.corrupt_count)
			.. " 个损坏事项（已标为未判定，不影响其他事项与原 Job 列表）。"
	else
		ms.error = nil
	end
	ms.loaded = true
	ms.dir_exists = true
	ms.last_corrupt_sig = corrupt_sig
	ms.last_truncated = truncated
	ms.last_by_key = by_key
	if ms.selected and not ms.by_id[ms.selected] then ms.selected = nil end
	return true
end

-- Disambiguates same-basename projects by showing parent/full path when needed.
function M.project_display(project: string?, items: { any }?): string
	if not nonempty(project) then return "项目未知" end
	local p = project :: string
	local tail = string.match(p, "([^/]+)/?$") or p
	if type(items) ~= "table" then return tail end
	local same_tail: { [string]: boolean } = {}
	local count = 0
	for _, m in items do
		if type(m) == "table" and nonempty(m.project) then
			local mp = m.project :: string
			local mt = string.match(mp, "([^/]+)/?$") or mp
			if mt == tail and not same_tail[mp] then
				same_tail[mp] = true
				count += 1
			end
		end
	end
	if count > 1 then return tail .. " (" .. p .. ")" end
	return tail
end

function M.visible(ms: any, project_filter: string?): { any }
	local out: { any } = {}
	local show_arch = ms.show_archived == true
	for _, m in (ms.items or {}) do
		if not show_arch and m.archived == true then continue end
		if project_filter and project_filter ~= "all" and not m.corrupt and m.project ~= project_filter then
			continue
		end
		table.insert(out, m)
	end
	return out
end

function M.init(): any
	return {
		items = {},
		by_id = {},
		cache = {},
		task_to_matter = {},
		conflicts = {},
		corrupt_count = 0,
		total = 0,
		show_archived = false,
		selected = nil,
		picker_for = nil,
		creating_for = nil,
		create_title = nil,
		error = nil,
		notice = nil,
	}
end

return M
