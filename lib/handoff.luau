--!strict
-- Pure session handoff packet builder, sanitizer, freshness checker, and target guard.
-- No Tern globals so lune tests and luau-analyze can exercise everything directly.
-- Never copies session prose (reply), MEMORY.md, Hindsight content, or historical authorizations.

local delivery = require("./delivery")

local M = {}

M.AUTHORIZATION_NOTICE = "历史授权不延续，按接手者自己的规则处理"
M.UNCONFIRMED_FILES_LABEL = "项目当前改动，归属未确认"
M.FIELD_ORDER = { "goal", "scope", "version", "files", "checks", "open_issues", "next_steps" }
M.FIELD_LABELS = {
	goal = "目标",
	scope = "范围",
	version = "版本",
	files = "已改文件",
	checks = "检查结果",
	open_issues = "未决问题",
	next_steps = "下一步",
} :: { [string]: string }

export type FieldKey = "goal" | "scope" | "version" | "files" | "checks" | "open_issues" | "next_steps"

export type FieldDraft = {
	key: FieldKey,
	label: string,
	enabled: boolean,
	value: string,
	hint: string?,
}

export type GitSummary = {
	branch: string?,
	files: number?,
	adds: number?,
	dels: number?,
	paths: { string }?,
	attribution: string?, -- "confirmed" | "unconfirmed"
}

export type Snapshot = {
	job_id: string,
	index: number,
	version: string?,
	receipt_version: string?,
	delivery_status: string,
	delivery_rev: number,
	open_blockers: number,
	open_blocking_count: number,
	open_blocker_ids: { [string]: boolean },
	superseded: boolean,
	superseded_by: string?,
	has_evidence: boolean,
	artifact_exists: boolean,
	delivery_error: string?,
	review_of_key: string?,
	verify_of_key: string?,
	review_of_superseded: boolean,
	verify_of_superseded: boolean,
	task_type: string?,
}

export type FreshnessResult = {
	needs_recheck: boolean,
	reasons: { string },
	fingerprint: string,
}

export type TargetCandidate = {
	pane: number,
	bot: string,
	cwd: string?,
	state: string?,
	busy: boolean?,
	parked: boolean?,
	dispatch: boolean?,
	tab: number?,
	model: string?,
	agent: string?,
}

export type CheckResult = {
	ok: boolean,
	code: string?,
	reason: string?,
}

export type Draft = {
	job_id: string,
	index: number,
	project: string?,
	project_display: string,
	task_type: string?,
	bot: string?,
	source_state: string?,
	fields: { FieldDraft },
	files_attribution: string, -- "confirmed" | "mixed" | "unconfirmed" | "none"
	snapshot: Snapshot,
	freshness: FreshnessResult,
	confirmed_recheck_fp: string?,
	created_at: number?,
}

local function trim(s: string): string return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", "")) end

local function clean_string(v: any): string?
	if type(v) ~= "string" then return nil end
	local t = trim(v)
	return if t ~= "" then t else nil
end

local function folder_tail(path: string): string
	local norm = string.gsub(path, "/+$", "")
	if norm == "" then return path end
	return string.match(norm, "([^/]+)$") or norm
end

-- Normalize full absolute path for strict same-project comparison.
-- Rejects empty paths, control chars, relative paths, and `.` / `..` segments.
function M.normalize_project_path(raw: any): string?
	if type(raw) ~= "string" then return nil end
	local s = trim(raw)
	if s == "" then return nil end
	if string.find(s, "[%c]") then return nil end
	local norm = string.gsub(s, "\\", "/")
	if string.sub(norm, 1, 1) ~= "/" then return nil end
	norm = string.gsub(norm, "/+", "/")
	local parts: { string } = {}
	for part in string.gmatch(norm, "[^/]+") do
		if part == "." or part == ".." then return nil end
		table.insert(parts, part)
	end
	if #parts == 0 then return "/" end
	return "/" .. table.concat(parts, "/")
end

local function is_sensitive_path(p: string): boolean
	local norm = string.lower((string.gsub(p, "\\", "/")))
	if
		norm == ".."
		or string.sub(norm, 1, 3) == "../"
		or string.sub(norm, -3) == "/.."
		or string.find(norm, "/%.%./")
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

local function replace_literal_ci(s: string, needle: string, repl: string): string
	local low_s = string.lower(s)
	local low_n = string.lower(needle)
	local nlen = #low_n
	if nlen == 0 then return s end
	local out: { string } = {}
	local pos = 1
	while true do
		local i, j = string.find(low_s, low_n, pos, true)
		if not i or not j then
			table.insert(out, string.sub(s, pos))
			break
		end
		table.insert(out, string.sub(s, pos, i - 1))
		table.insert(out, repl)
		pos = j + 1
	end
	return table.concat(out)
end

-- Case-insensitive replacement for pattern matching over ASCII tokens while preserving original casing elsewhere.
local function redact_pattern_ci(s: string, pattern: string, repl: string): string
	local out: { string } = {}
	local pos = 1
	while pos <= #s do
		local low = string.lower(string.sub(s, pos))
		local i, j = string.find(low, pattern)
		if not i or not j then
			table.insert(out, string.sub(s, pos))
			break
		end
		local abs_i = pos + i - 1
		local abs_j = pos + j - 1
		table.insert(out, string.sub(s, pos, abs_i - 1))
		table.insert(out, repl)
		pos = abs_j + 1
	end
	return table.concat(out)
end

local FORBIDDEN_LINE_TERMS_CI = {
	"memory.md",
	"hindsight",
	"~/bots/",
	"/bots/",
	"bot记忆",
	"私有记忆",
	"记忆库",
	"memory/",
	"已授权推送",
	"已授权发布",
	"已授权部署",
	"已获准发布",
	"已获准推送",
	"已获准部署",
	"允许推送",
	"允许发布",
	"允许部署",
	"可直接推送",
	"可直接发布",
	"跳过审查",
	"免审",
	"沿用历史授权",
	"继承授权",
	"历史授权",
	"授权继续",
	"已批准推送",
	"已批准发布",
	"权限扩大",
	"扩大权限",
	"authorized to push",
	"authorized to deploy",
	"authorized to release",
	"skip review",
}

local function contains_forbidden_term(line: string): boolean
	local low = string.lower(line)
	for _, term in FORBIDDEN_LINE_TERMS_CI do
		if string.find(low, term, 1, true) then return true end
	end
	if string.find(line, "MEMORY", 1, true) then return true end
	return false
end

local function redact_kv_credentials(s: string): string
	-- Matches secret-bearing key=value / key: value assignments (quoted or unquoted), case-insensitive.
	local result = s
	-- Authorization and Cookie headers swallow through end of line.
	for _, hk in { "authorization", "cookie" } do
		result = redact_pattern_ci(result, "[%w_%-]*" .. hk .. "[\"']?%s*[:=][^\n]*", "[已脱敏]")
	end
	local keys_pat = {
		"secret",
		"token",
		"passw",
		"pwd",
		"key",
		"credential",
		"cookie",
		"authorization",
		"session[_%-]?id",
	}
	for _, k in keys_pat do
		local key_pat = "[%w_%-]*" .. k .. "[%w_%-]*"
		-- Quoted double/single values
		result = redact_pattern_ci(result, key_pat .. '["\']?%s*[:=]%s*"[^"\n]*"', "[已脱敏]")
		result = redact_pattern_ci(result, key_pat .. "[\"']?%s*[:=]%s*'[^'\n]*'", "[已脱敏]")
		-- Bearer/Basic or unquoted value
		result = redact_pattern_ci(result, key_pat .. "[\"']?%s*[:=]%s*bearer%s+[%w%._~%+/=-]+", "[已脱敏]")
		result = redact_pattern_ci(result, key_pat .. "[\"']?%s*[:=]%s*basic%s+[%w%._~%+/=-]+", "[已脱敏]")
		result = redact_pattern_ci(result, key_pat .. "[\"']?%s*[:=]%s*[^%s,;]+", "[已脱敏]")
	end
	return result
end

local function redact_url_secrets(s: string): string
	local result = s
	result = redact_pattern_ci(result, "javascript:[^%s]+", "[已脱敏]")
	result = redact_pattern_ci(result, "data:[^%s]+", "[已脱敏]")
	result = redact_pattern_ci(result, "[a-z][a-z0-9%+%.%-]*://[^/%s]+@[^%s]*", "[已脱敏]")
	for _, qp in { "token", "access_token", "api_?key", "key", "secret", "password", "sig", "signature", "auth" } do
		result = redact_pattern_ci(result, "[?&]" .. qp .. "=[^&#%s]*", "[已脱敏]")
	end
	return result
end

local function redact_pem_blocks(s: string): string
	local out: { string } = {}
	local pos = 1
	while pos <= #s do
		local b_start = string.find(s, "-----BEGIN", pos, true)
		if not b_start then
			table.insert(out, string.sub(s, pos))
			break
		end
		local pk = string.find(s, "PRIVATE KEY", b_start, true)
		if not pk or pk - b_start > 48 then
			table.insert(out, string.sub(s, pos, b_start + 9))
			pos = b_start + 10
		else
			table.insert(out, string.sub(s, pos, b_start - 1))
			table.insert(out, "[已脱敏]")
			local e_start = string.find(s, "-----END", b_start, true)
			local e_pk = if e_start then string.find(s, "PRIVATE KEY-----", e_start, true) else nil
			if e_start and e_pk and e_pk - e_start <= 64 then
				pos = e_pk + #"PRIVATE KEY-----"
			else
				break
			end
		end
	end
	return table.concat(out)
end

local ZH_DELIMS = { "，", "。", "；", "：", "、" }

local function path_end_index(str: string, start_idx: number): number
	local len = #str
	local j = start_idx
	while j <= len do
		local ch = string.sub(str, j, j)
		if string.match(ch, "[%s,;\"'%)%]}]") then break end
		local matched_zh = false
		for _, delim in ZH_DELIMS do
			if string.sub(str, j, j + #delim - 1) == delim then
				matched_zh = true
				break
			end
		end
		if matched_zh then break end
		j += 1
	end
	return j
end

local function redact_absolute_paths(s: string, project_root: string?): string
	local norm_proj = M.normalize_project_path(project_root)
	local proj_prefix = if norm_proj and norm_proj ~= "/" then (norm_proj .. "/") else nil
	local function is_delim_before(str: string, idx: number): boolean
		if idx <= 1 then return true end
		local prev = string.sub(str, idx - 1, idx - 1)
		if prev == ":" or prev == "/" then return false end
		return string.match(prev, "[%w_%.%-]") == nil
	end
	local out: { string } = {}
	local i = 1
	local len = #s
	while i <= len do
		local ch = string.sub(s, i, i)
		if
			(
				(ch == "~" and string.sub(s, i, i + 1) == "~/")
				or string.match(string.sub(s, i, i + 2), "^[A-Za-z]:\\") ~= nil
			) and is_delim_before(s, i)
		then
			local j = path_end_index(s, i)
			local path = string.sub(s, i, j - 1)
			table.insert(out, if is_sensitive_path(path) then "[已脱敏敏感路径]" else "[已脱敏路径]")
			i = j
		elseif ch == "/" and is_delim_before(s, i) then
			local j = path_end_index(s, i)
			local candidate = string.sub(s, i, j - 1)
			if is_sensitive_path(candidate) then
				table.insert(out, "[已脱敏敏感路径]")
				i = j
			elseif proj_prefix and string.sub(candidate, 1, #proj_prefix) == proj_prefix then
				table.insert(out, string.sub(candidate, #proj_prefix + 1))
				i = j
			elseif norm_proj and norm_proj ~= "/" and candidate == norm_proj then
				table.insert(out, "[项目目录]")
				i = j
			else
				-- Require at least two path segments (e.g. /Users/x or /work/demo) so prose like /v1 isn't mangled.
				local seg_count = 0
				for _ in string.gmatch(candidate, "[^/]+") do
					seg_count += 1
				end
				local first_seg = string.match(candidate, "^/([^/]+)")
				local known_root = first_seg == "etc"
					or first_seg == "root"
					or first_seg == "tmp"
					or first_seg == "var"
					or first_seg == "home"
					or first_seg == "Users"
					or first_seg == "private"
					or first_seg == "opt"
					or first_seg == "Volumes"
				local is_abs = seg_count >= 2 or known_root
				if is_abs and not string.match(candidate, "^/%d+/%d+$") then
					table.insert(out, "[已脱敏路径]")
					i = j
				else
					table.insert(out, ch)
					i += 1
				end
			end
		else
			table.insert(out, ch)
			i += 1
		end
	end
	return table.concat(out)
end

-- Sanitize arbitrary text for inclusion in a handoff packet.
-- Removes control chars, credentials, tokens, absolute paths, MEMORY/Hindsight refs, and historical auth grants.
function M.sanitize_text(raw: string?, project_root: string?): string
	if type(raw) ~= "string" or raw == "" then return "" end
	local s = string.gsub(raw, "\r\n", "\n")
	s = string.gsub(s, "\r", "\n")
	s = string.gsub(s, "%c", function(c: string): string return if c == "\n" or c == "\t" then c else " " end)
	s = redact_pem_blocks(s)
	local kept_lines: { string } = {}
	for line in string.gmatch(s .. "\n", "([^\n]*)\n") do
		local cleaned = line
		if contains_forbidden_term(cleaned) then
			cleaned = "[已移除]"
		else
			cleaned = redact_url_secrets(cleaned)
			cleaned = redact_pattern_ci(
				cleaned,
				"bearer%s+[%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-]+",
				"[已脱敏]"
			)
			cleaned = redact_pattern_ci(
				cleaned,
				"basic%s+[%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-][%w%._~%+/=-]+",
				"[已脱敏]"
			)
			cleaned = redact_kv_credentials(cleaned)
			-- Known token prefixes
			cleaned = redact_pattern_ci(
				cleaned,
				"%f[%w]sk[%-_][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-]+",
				"[已脱敏]"
			)
			cleaned = redact_pattern_ci(
				cleaned,
				"gh[pousr]_[%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w][%w]+",
				"[已脱敏]"
			)
			cleaned = redact_pattern_ci(
				cleaned,
				"github_pat_[%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_][%w_]+",
				"[已脱敏]"
			)
			cleaned = redact_pattern_ci(
				cleaned,
				"akia[0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z]",
				"[已脱敏]"
			)
			cleaned = redact_pattern_ci(cleaned, "xox[baprs]%-[%w%-]+", "[已脱敏]")
			cleaned = redact_pattern_ci(
				cleaned,
				"tok_[%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-][%w_%-]+",
				"[已脱敏]"
			)
			-- JWTs (eyJ... . ... . ...)
			cleaned = string.gsub(cleaned, "eyJ[%w_%-]+%.[%w_%-]+%.[%w_%-]+", "[已脱敏]")
			-- Strip authorization notice if manually pasted so footer appears once cleanly.
			cleaned = replace_literal_ci(cleaned, M.AUTHORIZATION_NOTICE, "")
			cleaned = redact_absolute_paths(cleaned, project_root)
		end
		table.insert(kept_lines, cleaned)
	end
	local joined = table.concat(kept_lines, "\n")
	-- Drop trailing blank lines added by sentinel newline
	joined = string.gsub(joined, "\n+$", "")
	joined = string.gsub(joined, "^\n+", "")
	return joined
end

local function sanitize_relative_path(raw: string, project_root: string?): string
	local norm_proj = M.normalize_project_path(project_root)
	local p = trim(string.gsub(raw, "\\", "/"))
	if p == "" then return "" end
	if is_sensitive_path(p) then return "[已脱敏敏感路径]" end
	if norm_proj and norm_proj ~= "/" then
		if p == norm_proj then return "[项目目录]" end
		local prefix = norm_proj .. "/"
		if string.sub(p, 1, #prefix) == prefix then p = string.sub(p, #prefix + 1) end
	end
	if string.sub(p, 1, 1) == "/" or string.sub(p, 1, 2) == "~/" or string.match(p, "^[A-Za-z]:/") then
		return "[已脱敏路径]"
	end
	return M.sanitize_text(p, project_root)
end

local function ref_key(ref: any): string?
	if type(ref) ~= "table" or type(ref.job_id) ~= "string" then return nil end
	local idx = tonumber(ref.index) or 1
	return ref.job_id .. ":" .. tostring(idx)
end

local function extract_receipt(row: any): delivery.ParsedReceipt
	if type(row) == "table" and type(row.delivery_receipt) == "table" and row.delivery_receipt.status then
		return row.delivery_receipt :: delivery.ParsedReceipt
	end
	return delivery.parse_receipt(row)
end

local function capture_snapshot(row: any, all_rows_by_key: { [string]: any }?): Snapshot
	local rcpt = extract_receipt(row)
	local open_ids: { [string]: boolean } = {}
	for _, b in (rcpt.blockers or {}) do
		if type(b) == "table" and b.status ~= "resolved" and type(b.id) == "string" and b.id ~= "" then
			open_ids[b.id] = true
		end
	end
	local rev_key = ref_key(row.review_of)
	local ver_key = ref_key(row.verify_of)
	local rev_row = if rev_key and all_rows_by_key then all_rows_by_key[rev_key] else nil
	local ver_row = if ver_key and all_rows_by_key then all_rows_by_key[ver_key] else nil
	local status = if type(row.delivery_status) == "string" then row.delivery_status else rcpt.status
	local d_err = clean_string(row.delivery_error) or rcpt.error
	return {
		job_id = tostring(row.job_id or ""),
		index = tonumber(row.index) or 1,
		version = clean_string(row.version),
		receipt_version = clean_string(rcpt.version),
		delivery_status = status,
		delivery_rev = tonumber(row.delivery_rev) or 0,
		open_blockers = rcpt.open_blockers or 0,
		open_blocking_count = rcpt.open_blocking_count or 0,
		open_blocker_ids = open_ids,
		superseded = row.superseded == true,
		superseded_by = clean_string(row.superseded_by),
		has_evidence = delivery.has_verifiable_evidence(rcpt.evidence),
		artifact_exists = row.artifact_exists == true,
		delivery_error = d_err,
		review_of_key = rev_key,
		verify_of_key = ver_key,
		review_of_superseded = rev_row ~= nil and rev_row.superseded == true,
		verify_of_superseded = ver_row ~= nil and ver_row.superseded == true,
		task_type = clean_string(row.task_type),
	}
end

-- Compare a draft's original snapshot against the latest task record.
-- Never rewrites draft fields; only reports staleness / missing evidence reasons.
function M.recheck_freshness(
	draft: Draft,
	latest_row: any?,
	all_rows_by_key: { [string]: any }?,
	opts: { disk_only: boolean? }?
): FreshnessResult
	local disk_only = opts ~= nil and opts.disk_only == true
	local reasons: { string } = {}
	if type(latest_row) ~= "table" then
		table.insert(reasons, "任务记录已缺失或不可读，无法核对最新交付状态")
		local fp = table.concat(reasons, "|")
		return { needs_recheck = true, reasons = reasons, fingerprint = fp }
	end
	local snap = draft.snapshot
	local cur = capture_snapshot(latest_row, all_rows_by_key)
	if cur.version ~= snap.version then
		table.insert(
			reasons,
			"任务版本已变化（原："
				.. (snap.version or "未记录")
				.. " → 当前："
				.. (cur.version or "未记录")
				.. "）"
		)
	end
	if cur.receipt_version ~= snap.receipt_version then
		table.insert(
			reasons,
			"交付回执版本已变化（原："
				.. (snap.receipt_version or "未记录")
				.. " → 当前："
				.. (cur.receipt_version or "未记录")
				.. "）"
		)
	end
	if not disk_only then
		if cur.superseded then
			table.insert(
				reasons,
				"当前任务/复审已被新版替代（" .. (cur.superseded_by or "新版") .. "）"
			)
		end
		if cur.review_of_superseded then
			local rev_row = if cur.review_of_key and all_rows_by_key then all_rows_by_key[cur.review_of_key] else nil
			table.insert(
				reasons,
				"关联送审/实现任务（"
					.. tostring(cur.review_of_key or "?")
					.. "）已被新版替代（"
					.. tostring(rev_row and rev_row.superseded_by or "新版")
					.. "）"
			)
		end
		if cur.verify_of_superseded then
			local ver_row = if cur.verify_of_key and all_rows_by_key then all_rows_by_key[cur.verify_of_key] else nil
			table.insert(
				reasons,
				"关联复审（"
					.. tostring(cur.verify_of_key or "?")
					.. "）已被新版替代（"
					.. tostring(ver_row and ver_row.superseded_by or "新版")
					.. "）"
			)
		end
	end
	if cur.delivery_error then
		table.insert(reasons, "结构化交付结论已损坏：" .. M.sanitize_text(cur.delivery_error, draft.project))
	end
	local new_blocker_count = 0
	for bid in cur.open_blocker_ids do
		if not snap.open_blocker_ids[bid] then
			new_blocker_count += 1
		end
	end
	if new_blocker_count > 0 then
		table.insert(reasons, "出现 " .. tostring(new_blocker_count) .. " 项新阻塞")
	elseif cur.open_blocking_count > snap.open_blocking_count then
		table.insert(
			reasons,
			"未关闭阻塞项数量增加（"
				.. tostring(snap.open_blocking_count)
				.. " → "
				.. tostring(cur.open_blocking_count)
				.. "）"
		)
	end
	if not disk_only then
		if cur.delivery_status == "review_blocked" and snap.delivery_status ~= "review_blocked" then
			table.insert(reasons, "交付结论已变为审查阻塞")
		elseif cur.delivery_status ~= snap.delivery_status then
			table.insert(
				reasons,
				"交付结论已变化（"
					.. delivery.verdict_label(snap.delivery_status)
					.. " → "
					.. delivery.verdict_label(cur.delivery_status)
					.. "）"
			)
		end
	end
	if cur.delivery_rev ~= snap.delivery_rev then
		table.insert(
			reasons,
			"交付结论修订号已更新（rev "
				.. tostring(snap.delivery_rev)
				.. " → "
				.. tostring(cur.delivery_rev)
				.. "）"
		)
	end
	if cur.task_type ~= "chat" and (disk_only or cur.delivery_status ~= "not_required") then
		if not cur.has_evidence then
			table.insert(reasons, "缺少可核实证据引用（evidence 缺失或已脱敏/被拦截）")
		end
	end
	if snap.artifact_exists and not cur.artifact_exists then
		table.insert(reasons, "原记录的任务产物已不存在")
	end
	local sorted = table.clone(reasons)
	table.sort(sorted)
	return {
		needs_recheck = #reasons > 0,
		reasons = reasons,
		fingerprint = table.concat(sorted, "|"),
	}
end

local function build_files_section(
	row: any,
	git_summary: GitSummary?,
	confirmed_files: { string }?,
	project_root: string?
): (string, string, string?)
	local confirmed_lines: { string } = {}
	local unconfirmed_lines: { string } = {}
	local seen_conf: { [string]: boolean } = {}
	local function add_confirmed(entry: string)
		if entry ~= "" and not seen_conf[entry] then
			seen_conf[entry] = true
			table.insert(confirmed_lines, entry)
		end
	end
	if type(confirmed_files) == "table" then
		for _, p in confirmed_files do
			if type(p) == "string" and trim(p) ~= "" then
				add_confirmed("- " .. sanitize_relative_path(p, project_root))
			end
		end
	end
	if type(row.output_file) == "string" and row.output_file ~= "" and row.artifact_exists == true then
		add_confirmed("- [任务产物] " .. folder_tail(row.output_file))
	end
	if type(git_summary) == "table" then
		local is_conf = git_summary.attribution == "confirmed"
		local branch = clean_string(git_summary.branch)
		local fcount = tonumber(git_summary.files) or 0
		local adds = tonumber(git_summary.adds) or 0
		local dels = tonumber(git_summary.dels) or 0
		local paths = if type(git_summary.paths) == "table" then git_summary.paths else nil
		local has_git_changes = fcount > 0 or (paths ~= nil and #paths > 0)
		if has_git_changes then
			if is_conf then
				if paths and #paths > 0 then
					for _, p in paths do
						if type(p) == "string" and trim(p) ~= "" then
							add_confirmed("- " .. sanitize_relative_path(p, project_root))
						end
					end
				else
					add_confirmed(
						string.format(
							"- git(%s)：%d 个文件 (+%d -%d)",
							M.sanitize_text(branch or "HEAD", project_root),
							fcount,
							adds,
							dels
						)
					)
				end
			else
				table.insert(
					unconfirmed_lines,
					string.format(
						"%s（git %s：%d 个文件 +%d -%d）",
						M.UNCONFIRMED_FILES_LABEL,
						M.sanitize_text(branch or "HEAD", project_root),
						fcount,
						adds,
						dels
					)
				)
				if paths then
					for _, p in paths do
						if type(p) == "string" and trim(p) ~= "" then
							table.insert(unconfirmed_lines, "- " .. sanitize_relative_path(p, project_root))
						end
					end
				end
			end
		end
	end
	local has_c = #confirmed_lines > 0
	local has_u = #unconfirmed_lines > 0
	local chunks: { string } = {}
	if has_c then table.insert(chunks, table.concat(confirmed_lines, "\n")) end
	if has_u then table.insert(chunks, table.concat(unconfirmed_lines, "\n")) end
	if #chunks == 0 then return "无已确认归属的已改文件", "none", nil end
	local attr = if has_c and has_u then "mixed" elseif has_c then "confirmed" else "unconfirmed"
	local hint = if has_u then M.UNCONFIRMED_FILES_LABEL .. "，请勿直接视为本任务改动" else nil
	return table.concat(chunks, "\n"), attr, hint
end

local function build_next_steps(row: any, rcpt: delivery.ParsedReceipt, project_root: string?): string
	local status = if type(row.delivery_status) == "string" then row.delivery_status else rcpt.status
	local owner = if rcpt.next_owner then M.sanitize_text(rcpt.next_owner, project_root) else nil
	local owner_suffix = if owner and owner ~= "" then "（建议责任人：" .. owner .. "）" else ""
	if status == "review_blocked" then
		return "处理未关闭阻塞项后以新版本发起复审" .. owner_suffix
	elseif status == "pending_verification" then
		return "补齐同版本实测验收并写入结构化 verify 证据" .. owner_suffix
	elseif status == "pending_review" then
		return "针对当前版本重新发起独立复审" .. owner_suffix
	elseif status == "pending_confirm" then
		return "等待对应责任人确认交付结论" .. owner_suffix
	elseif status == "unverified" then
		return "补齐可核实的独立模型或实测证据后再判定" .. owner_suffix
	elseif status == "passed" then
		return "当前版本结构化检查已通过，按接手者规则处理后续步骤" .. owner_suffix
	elseif status == "not_required" then
		return "普通问答，如需继续请明确下一步目标"
	end
	return "核对当前任务状态与证据后再继续" .. owner_suffix
end

-- Build an editable handoff draft from a task record and optional git status summary.
-- Never copies `row.reply`, MEMORY.md, Hindsight, or historical authorization statements.
function M.build_draft(
	row: any,
	git_summary: GitSummary?,
	opts: {
		all_rows_by_key: { [string]: any }?,
		confirmed_files: { string }?,
		now: number?,
	}?
): Draft
	local all_rows = if opts then opts.all_rows_by_key else nil
	local confirmed_files = if opts then opts.confirmed_files else nil
	local now_ts = if opts then opts.now else nil
	local proj = M.normalize_project_path(row.cwd)
	local proj_disp = if proj then folder_tail(proj) else "项目未知"
	local rcpt = extract_receipt(row)
	local snap = capture_snapshot(row, all_rows)
	local job_id = M.sanitize_text(tostring(row.job_id or "unknown"), proj)
	local idx = tonumber(row.index) or 1
	local task_type = clean_string(row.task_type)
	local bot_name = M.sanitize_text(tostring(row.bot or "未知"), proj)

	local goal_val = string.format(
		"接手任务 %s #%d（原执行者：%s%s）",
		job_id,
		idx,
		bot_name,
		if task_type then "；类型：" .. task_type else ""
	)

	local scope_lines: { string } = { "项目：" .. proj_disp }
	if type(row.review_of) == "table" and type(row.review_of.job_id) == "string" then
		table.insert(
			scope_lines,
			"送审关联："
				.. M.sanitize_text(row.review_of.job_id, proj)
				.. " #"
				.. tostring(row.review_of.index or 1)
				.. (
					if clean_string(row.review_of.version)
						then " · v:" .. M.sanitize_text(row.review_of.version, proj)
						else ""
				)
		)
	end
	if type(row.rework_of) == "table" and type(row.rework_of.job_id) == "string" then
		table.insert(
			scope_lines,
			"返修来源："
				.. M.sanitize_text(row.rework_of.job_id, proj)
				.. " #"
				.. tostring(row.rework_of.index or 1)
				.. (
					if clean_string(row.rework_of.version)
						then " · v:" .. M.sanitize_text(row.rework_of.version, proj)
						else ""
				)
		)
	end
	if type(row.verify_of) == "table" and type(row.verify_of.job_id) == "string" then
		table.insert(
			scope_lines,
			"实测关联复审："
				.. M.sanitize_text(row.verify_of.job_id, proj)
				.. " #"
				.. tostring(row.verify_of.index or 1)
				.. (if clean_string(row.verify_of.version)
					then " · v:" .. M.sanitize_text(row.verify_of.version, proj)
					else "")
				.. (if tonumber(row.verify_of.attempt) then " · attempt " .. tostring(row.verify_of.attempt) else "")
		)
	end

	local version_val = if snap.version then M.sanitize_text(snap.version, proj) else "未记录"
	if snap.receipt_version and snap.receipt_version ~= snap.version then
		version_val ..= "（回执版本：" .. M.sanitize_text(snap.receipt_version, proj) .. "）"
	end

	local files_val, files_attr, files_hint = build_files_section(row, git_summary, confirmed_files, proj)

	local check_lines: { string } = {
		"执行状态：" .. delivery.exec_label(clean_string(row.state)),
		"交付结论：" .. delivery.verdict_label(snap.delivery_status, rcpt.open_blocking_count),
	}
	if rcpt.check_label then table.insert(check_lines, "检查类型：" .. rcpt.check_label) end
	if rcpt.model_check_status then table.insert(check_lines, "模型核对：" .. rcpt.model_check_status) end
	if rcpt.verify_check_status then table.insert(check_lines, "实测绑定：" .. rcpt.verify_check_status) end
	if rcpt.runtime_test_result then table.insert(check_lines, "实测结果：" .. rcpt.runtime_test_result) end
	if rcpt.evidence and #rcpt.evidence > 0 then
		for _, ev in rcpt.evidence do
			local parts: { string } = {}
			if clean_string(ev.label) then table.insert(parts, M.sanitize_text(ev.label, proj)) end
			if clean_string(ev.ref) then table.insert(parts, M.sanitize_text(ev.ref, proj)) end
			if clean_string(ev.path) then table.insert(parts, sanitize_relative_path(ev.path :: string, proj)) end
			if #parts > 0 then table.insert(check_lines, "证据：" .. table.concat(parts, " · ")) end
		end
	else
		table.insert(check_lines, "证据：暂无可核实引用")
	end

	local issue_lines: { string } = {}
	if snap.delivery_error then
		table.insert(issue_lines, "结构化结论损坏：" .. M.sanitize_text(snap.delivery_error, proj))
	end
	if snap.superseded then
		table.insert(issue_lines, "该轮次已被新版替代（" .. tostring(snap.superseded_by or "新版") .. "）")
	end
	for _, b in (rcpt.blockers or {}) do
		if type(b) == "table" and b.status ~= "resolved" then
			table.insert(
				issue_lines,
				string.format(
					"- [%s/%s] %s: %s",
					tostring(b.severity or "medium"),
					"未解除",
					tostring(b.id or "?"),
					M.sanitize_text(b.summary, proj)
				)
			)
		end
	end
	if clean_string(row.model_evidence_gap) then
		table.insert(issue_lines, "模型证据缺口：" .. M.sanitize_text(row.model_evidence_gap, proj))
	end
	local issues_val = if #issue_lines > 0 then table.concat(issue_lines, "\n") else "无未决阻塞记录"

	local next_val = build_next_steps(row, rcpt, proj)

	local fields: { FieldDraft } = {
		{ key = "goal", label = M.FIELD_LABELS.goal, enabled = true, value = M.sanitize_text(goal_val, proj) },
		{
			key = "scope",
			label = M.FIELD_LABELS.scope,
			enabled = true,
			value = M.sanitize_text(table.concat(scope_lines, "\n"), proj),
		},
		{ key = "version", label = M.FIELD_LABELS.version, enabled = true, value = M.sanitize_text(version_val, proj) },
		{
			key = "files",
			label = M.FIELD_LABELS.files,
			enabled = true,
			value = M.sanitize_text(files_val, proj),
			hint = files_hint,
		},
		{
			key = "checks",
			label = M.FIELD_LABELS.checks,
			enabled = true,
			value = M.sanitize_text(table.concat(check_lines, "\n"), proj),
		},
		{
			key = "open_issues",
			label = M.FIELD_LABELS.open_issues,
			enabled = true,
			value = M.sanitize_text(issues_val, proj),
		},
		{
			key = "next_steps",
			label = M.FIELD_LABELS.next_steps,
			enabled = true,
			value = M.sanitize_text(next_val, proj),
		},
	}

	local draft: Draft = {
		job_id = tostring(row.job_id or ""),
		index = idx,
		project = proj,
		project_display = proj_disp,
		task_type = task_type,
		bot = clean_string(row.bot),
		source_state = clean_string(row.state),
		fields = fields,
		files_attribution = files_attr,
		snapshot = snap,
		freshness = { needs_recheck = false, reasons = {}, fingerprint = "" },
		confirmed_recheck_fp = nil,
		created_at = now_ts,
	}
	draft.freshness = M.recheck_freshness(draft, row, all_rows)
	return draft
end

function M.find_field(draft: Draft, key: string): FieldDraft?
	for _, f in draft.fields do
		if f.key == key then return f end
	end
	return nil
end

function M.toggle_field(draft: Draft, key: string, enabled: boolean?): boolean
	local f = M.find_field(draft, key)
	if not f then return false end
	f.enabled = if enabled == nil then not f.enabled else enabled
	return true
end

function M.set_field_value(draft: Draft, key: string, value: string): boolean
	local f = M.find_field(draft, key)
	if not f then return false end
	f.value = value
	return true
end

function M.confirm_recheck(draft: Draft, fingerprint: string?)
	draft.confirmed_recheck_fp = fingerprint or draft.freshness.fingerprint
end

function M.count_enabled_fields(draft: Draft): number
	local n = 0
	for _, f in draft.fields do
		if f.enabled and trim(M.sanitize_text(f.value, draft.project)) ~= "" then
			n += 1
		end
	end
	return n
end

-- Check cross-project prohibition (strict full-path equality, no bypass) and target idle state.
function M.check_target(draft: Draft, target: TargetCandidate?): CheckResult
	if type(target) ~= "table" then return { ok = false, code = "TARGET_MISSING", reason = "未选择目标会话" } end
	local src_proj = M.normalize_project_path(draft.project)
	if not src_proj then
		return {
			ok = false,
			code = "SOURCE_PROJECT_UNKNOWN",
			reason = "交接包缺少有效的源项目完整路径，无法核验是否同项目，已拒绝发送",
		}
	end
	local dst_proj = M.normalize_project_path(target.cwd)
	if not dst_proj then
		return {
			ok = false,
			code = "TARGET_PROJECT_UNKNOWN",
			reason = "目标会话缺少有效的项目完整路径，无法核验是否同项目，已拒绝发送",
		}
	end
	if dst_proj ~= src_proj then
		return {
			ok = false,
			code = "CROSS_PROJECT",
			reason = "默认禁止跨项目交接（源项目与目标项目完整路径不一致）；不提供一键绕过",
		}
	end
	if target.parked == true or target.dispatch == true then
		return {
			ok = false,
			code = "TARGET_UNREACHABLE",
			reason = "目标分块属于后台停靠或派单会话，不能作为交接接收目标",
		}
	end
	if target.state == "waiting_input" then
		return {
			ok = false,
			code = "TARGET_BUSY",
			reason = "目标会话正在等待人工确认（waiting_input），未发送（不自动排队）",
		}
	end
	if target.busy == true then
		return {
			ok = false,
			code = "TARGET_BUSY",
			reason = "目标会话正被其他请求占用（busy），未发送（不自动排队）",
		}
	end
	if target.state ~= "idle" then
		return {
			ok = false,
			code = "TARGET_BUSY",
			reason = "目标会话当前非空闲（"
				.. tostring(target.state or "unknown")
				.. "），未发送（不自动排队）",
		}
	end
	return { ok = true, code = nil, reason = nil }
end

-- Render exact message text used for BOTH preview and sending.
function M.render_message(draft: Draft): string
	local parts: { string } = {}
	local header =
		string.format("[会话交接包 · %s #%d]", M.sanitize_text(draft.job_id, draft.project), draft.index)
	table.insert(parts, header)
	if draft.freshness and draft.freshness.needs_recheck and #draft.freshness.reasons > 0 then
		local warn_lines: { string } = { "⚠ 需要重新核对：" }
		for _, r in draft.freshness.reasons do
			table.insert(warn_lines, "- " .. M.sanitize_text(r, draft.project))
		end
		table.insert(parts, table.concat(warn_lines, "\n"))
	end
	for _, f in draft.fields do
		if f.enabled then
			local safe_val = trim(M.sanitize_text(f.value, draft.project))
			if safe_val ~= "" then table.insert(parts, "【" .. f.label .. "】\n" .. safe_val) end
		end
	end
	table.insert(parts, "【规则说明】\n" .. M.AUTHORIZATION_NOTICE)
	return table.concat(parts, "\n\n")
end

-- Build a body-free metadata record compatible with ~/bots/.intercom/log.jsonl.
function M.build_log_entry(
	draft: Draft,
	meta: {
		thread_id: string?,
		hop: number?,
		max_hops: number?,
		from_label: string?,
		from_pane: number?,
		to_bot: string?,
		to_pane: number?,
		parent_pane: number?,
		session: number?,
		tab: number?,
		recheck_confirmed: boolean?,
	}
): { [string]: any }
	local safe_job = M.sanitize_text(draft.job_id, draft.project)
	return {
		event = "handoff",
		thread = meta.thread_id,
		hop = meta.hop,
		max_hops = meta.max_hops,
		from = meta.from_label or "面板",
		from_pane = meta.from_pane,
		to = meta.to_bot,
		to_pane = meta.to_pane,
		parent = meta.parent_pane,
		session = meta.session,
		tab = meta.tab,
		job_id = safe_job,
		index = draft.index,
		version = if draft.snapshot.version then M.sanitize_text(draft.snapshot.version, draft.project) else nil,
		fields_count = M.count_enabled_fields(draft),
		recheck_confirmed = meta.recheck_confirmed == true,
		text = string.format("[交接包] %s #%d（正文未记录）", safe_job, draft.index),
	}
end

-- Gate sending: rechecks target project/idle state, freshness, confirmation, and non-empty fields.
-- Returns exact preview-matching message text and body-free log entry when allowed.
function M.prepare_send(
	draft: Draft,
	latest_row: any?,
	target: TargetCandidate?,
	opts: {
		all_rows_by_key: { [string]: any }?,
		confirmed_fp: string?,
	}?
): {
	ok: boolean,
	code: string?,
	reason: string?,
	needs_confirm: boolean?,
	freshness: FreshnessResult?,
	text: string?,
}
	local all_rows = if opts then opts.all_rows_by_key else nil
	local opt_fp = if opts then opts.confirmed_fp else nil
	local t_check = M.check_target(draft, target)
	if not t_check.ok then
		return { ok = false, code = t_check.code, reason = t_check.reason, needs_confirm = false }
	end
	local fresh = M.recheck_freshness(draft, latest_row, all_rows)
	draft.freshness = fresh
	local conf_fp = opt_fp or draft.confirmed_recheck_fp
	if fresh.needs_recheck and conf_fp ~= fresh.fingerprint then
		return {
			ok = false,
			code = "NEEDS_RECHECK_CONFIRM",
			reason = "需要重新核对：" .. table.concat(fresh.reasons, "；"),
			needs_confirm = true,
			freshness = fresh,
		}
	end
	if M.count_enabled_fields(draft) == 0 then
		return {
			ok = false,
			code = "EMPTY_HANDOFF",
			reason = "请至少保留一项非空交接内容",
			needs_confirm = false,
		}
	end
	return {
		ok = true,
		code = nil,
		reason = nil,
		needs_confirm = false,
		freshness = fresh,
		text = M.render_message(draft),
	}
end

return M
