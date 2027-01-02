--!strict
local bots = require("../lib/bots")
local policy = require("../lib/team_policy")
local delivery = require("../lib/delivery")
local root = bots.ROOT .. "/.jobs/"
local jobs = {}
local tracks: { [number]: any } = {}
local seen: { [string]: boolean } = {}
local ctx: any

function jobs.init(deps: any) ctx = deps end

local JOB_FILE_MAX_BYTES = 16777216
local BLOCKER_SCAN_BATCH_FILES = 10
local BLOCKER_SCAN_BATCH_BUDGET_SEC = 0.008
local NOTIFY_RETRY_DELAYS_MS = { 5000, 10000, 20000, 30000, 30000, 30000, 30000, 30000, 30000, 30000 }
local MAX_NOTIFY_WAIT_RETRIES = 6
local STEER_DEFAULT_TTL_SEC = 8
local STEER_POST_GRACE_SEC = 5
local steer_clock: (() -> number)? = nil

local function steer_now(): number return if steer_clock then steer_clock() else os.time() end

type NotifyState = {
	attempts: number,
	wait_retries: number,
	in_flight: boolean,
	done: boolean,
}
local notify_states: { [string]: NotifyState } = {}

local function read_raw(path: string, limit: number): string?
	local ok, data = pcall(tern.fs.read, path, limit)
	return if ok and type(data) == "string" then data else nil
end

local function read(path: string, limit: number): any
	local raw = read_raw(path, limit)
	if not raw then return nil end
	local ok, data = pcall(tern.json.decode, raw)
	return if ok and type(data) == "table" then data else nil
end

function jobs.lookup(id: string, index: number): (any, any)
	if type(id) ~= "string" or not id:match("^[%w_-]+$") or type(index) ~= "number" then return nil, nil end
	local job = read(root .. id .. ".json", JOB_FILE_MAX_BYTES)
	if not job or job.job_id ~= id or type(job.tasks) ~= "table" then return nil, nil end
	return job, job.tasks[index]
end

local function utf8_truncate(
	s: string,
	max_chars: number,
	max_bytes: number,
	cut_chars: number,
	cut_bytes: number
): string
	local i = 1
	local chars = 0
	local last_cut = 0
	local n = #s
	local truncated = false
	while i <= n do
		local b = string.byte(s, i)
		local char_len = 0
		if b <= 0x7F then
			char_len = 1
		elseif b >= 0xC2 and b <= 0xDF then
			local b2 = string.byte(s, i + 1)
			if b2 and b2 >= 0x80 and b2 <= 0xBF then char_len = 2 end
		elseif b >= 0xE0 and b <= 0xEF then
			local b2, b3 = string.byte(s, i + 1), string.byte(s, i + 2)
			if b2 and b3 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
				if not (b == 0xE0 and b2 < 0xA0) and not (b == 0xED and b2 >= 0xA0) then char_len = 3 end
			end
		elseif b >= 0xF0 and b <= 0xF4 then
			local b2, b3, b4 = string.byte(s, i + 1), string.byte(s, i + 2), string.byte(s, i + 3)
			if
				b2
				and b3
				and b4
				and b2 >= 0x80
				and b2 <= 0xBF
				and b3 >= 0x80
				and b3 <= 0xBF
				and b4 >= 0x80
				and b4 <= 0xBF
			then
				if not (b == 0xF0 and b2 < 0x90) and not (b == 0xF4 and b2 >= 0x90) then char_len = 4 end
			end
		end
		if char_len == 0 then
			truncated = true
			break
		end
		local next_end = i + char_len - 1
		local next_chars = chars + 1
		if next_chars > max_chars or next_end > max_bytes then
			truncated = true
			break
		end
		if next_chars <= cut_chars and next_end <= cut_bytes then last_cut = next_end end
		i = next_end + 1
		chars = next_chars
	end
	if not truncated then return s end
	return string.sub(s, 1, last_cut) .. "…"
end

local function sanitize_blocker_summary(text: any): string
	if type(text) ~= "string" then return "" end
	local clean = string.gsub(text, "[%c]+", " ")
	clean = string.gsub(clean, "^%s+", "")
	clean = string.gsub(clean, "%s+$", "")
	return utf8_truncate(clean, 48, 144, 47, 141)
end

type BlockerItem = { id: string, severity: string, summary: string }
type BlockerCandidate = { ts: number, job_id: string, index: number, task: any, rcpt: delivery.ParsedReceipt }
type BlockerScanState = {
	t: any,
	current_id: string?,
	impl_jid: string,
	impl_idx: number,
	rework_rev_jid: string?,
	rework_rev_idx: number?,
	listed: { string },
	cursor: number,
	candidates: { BlockerCandidate },
}

-- Layer 1 pre-filter: job IDs strictly use [%w_-], which are never JSON-escaped.
-- Fall back to decoding if an ID contains unexpected characters.
local function raw_may_mention_job_ids(raw: string, impl_jid: string, rework_rev_jid: string?): boolean
	if not impl_jid:match("^[%w_-]+$") then return true end
	if rework_rev_jid and not rework_rev_jid:match("^[%w_-]+$") then return true end
	if string.find(raw, impl_jid, 1, true) ~= nil then return true end
	if rework_rev_jid ~= nil and string.find(raw, rework_rev_jid, 1, true) ~= nil then return true end
	return false
end

local function needs_blocker_scan(t: any): boolean
	return type(t) == "table"
		and t.task_type == "review"
		and type(t.review_of) == "table"
		and type(t.review_of.job_id) == "string"
		and t.review_of.job_id ~= ""
end

local function new_blocker_scan(t: any, current_id: string?): BlockerScanState?
	if not needs_blocker_scan(t) then return nil end
	local impl_jid: string = t.review_of.job_id
	local impl_idx = tonumber(t.review_of.index) or 1

	-- Match Case 1 (previous reviews/verifies of same impl task) and Case 2 (blocked review/verify targeted by impl_task.rework_of).
	local rework_rev_jid: string? = nil
	local rework_rev_idx: number? = nil
	local _, impl_task = jobs.lookup(impl_jid, impl_idx)
	if type(impl_task) == "table" and type(impl_task.rework_of) == "table" then
		local rrj = impl_task.rework_of.job_id
		if type(rrj) == "string" and rrj ~= "" then
			rework_rev_jid = rrj
			rework_rev_idx = tonumber(impl_task.rework_of.index) or 1
		end
	end

	local ok_list, listed = pcall(tern.fs.list, root)
	if not ok_list or type(listed) ~= "table" then return nil end

	return {
		t = t,
		current_id = current_id,
		impl_jid = impl_jid,
		impl_idx = impl_idx,
		rework_rev_jid = rework_rev_jid,
		rework_rev_idx = rework_rev_idx,
		listed = listed,
		cursor = 1,
		candidates = {},
	}
end

local function scan_blocker_entry(state: BlockerScanState, name: any): boolean
	if type(name) ~= "string" or not name:match("^[%w_-]+%.json$") or name:match("%-pi%-%d+%.json$") then
		return false
	end
	local jid = string.sub(name, 1, -6)
	if state.current_id and jid == state.current_id then return false end
	local raw = read_raw(root .. name, JOB_FILE_MAX_BYTES)
	if not raw then return true end
	if not raw_may_mention_job_ids(raw, state.impl_jid, state.rework_rev_jid) then return true end
	local ok_dec, job_data = pcall(tern.json.decode, raw)
	if not ok_dec or type(job_data) ~= "table" or job_data.job_id ~= jid or type(job_data.tasks) ~= "table" then
		return true
	end
	local t = state.t
	local impl_jid = state.impl_jid
	local impl_idx = state.impl_idx
	local rework_rev_jid = state.rework_rev_jid
	local rework_rev_idx = state.rework_rev_idx
	for idx, pt in job_data.tasks do
		if type(pt) ~= "table" or (pt.task_type ~= "review" and pt.task_type ~= "verify") then continue end
		if t.cwd and pt.cwd and pt.cwd ~= t.cwd then continue end
		local match_case1 = type(pt.review_of) == "table"
			and pt.review_of.job_id == impl_jid
			and (tonumber(pt.review_of.index) or 1) == impl_idx
		local match_case2 = rework_rev_jid ~= nil and jid == rework_rev_jid and idx == rework_rev_idx
		if match_case1 or match_case2 then
			local rcpt = delivery.parse_receipt(pt)
			if not rcpt.error and #rcpt.blockers > 0 then
				local ts = tonumber(pt.updated_at)
					or tonumber(job_data.updated_at)
					or tonumber(job_data.created_at)
					or 0
				table.insert(state.candidates, { ts = ts, job_id = jid, index = idx, task = pt, rcpt = rcpt })
			end
		end
	end
	return true
end

local function finalize_blocker_scan(candidates: { BlockerCandidate }): { BlockerItem }
	table.sort(candidates, function(a, b)
		if a.ts ~= b.ts then return a.ts < b.ts end
		if a.job_id ~= b.job_id then return a.job_id < b.job_id end
		return a.index < b.index
	end)

	local by_id: { [string]: BlockerItem } = {}
	for _, cand in candidates do
		local is_trusted_resolved = cand.task.task_type == "review"
			and cand.task.state == "succeeded"
			and cand.rcpt.model_check_status == "ok"
		for _, b in cand.rcpt.blockers do
			if not delivery.is_valid_blocker_id(b.id) then continue end
			local sev = b.severity or "medium"
			if sev ~= "high" and sev ~= "medium" then continue end
			if b.status == "resolved" then
				if is_trusted_resolved then by_id[b.id] = nil end
			else
				by_id[b.id] = { id = b.id, severity = sev, summary = sanitize_blocker_summary(b.summary) }
			end
		end
	end

	local out: { BlockerItem } = {}
	for _, item in by_id do
		table.insert(out, item)
	end
	table.sort(out, function(a, b) return a.id < b.id end)
	return out
end

local function format_open_blockers_list(open: { BlockerItem }): string
	local lines: { string } = {}
	for _, b in open do
		if not delivery.is_valid_blocker_id(b.id) then continue end
		local title = if b.summary ~= "" then "：" .. b.summary else ""
		table.insert(lines, "  - " .. b.id .. "（" .. b.severity .. "）" .. title)
	end
	if #lines == 0 then return "" end
	table.insert(
		lines,
		1,
		"\n- 既有开放阻塞（替代旧复审须在 blockers 中逐个列出以下 ID 并标记 status 为 resolved 或 open，遗漏任一 ID 将无法替代旧阻塞）："
	)
	return table.concat(lines, "\n")
end

local function collect_open_blockers_for_review(t: any, current_id: string?): { BlockerItem }
	local state = new_blocker_scan(t, current_id)
	if not state then return {} end
	for i = 1, #state.listed do
		scan_blocker_entry(state, state.listed[i])
	end
	return finalize_blocker_scan(state.candidates)
end

local function format_open_blockers_note(t: any, current_id: string?): string
	return format_open_blockers_list(collect_open_blockers_for_review(t, current_id))
end

local function append_unique_pane(list: { number }, seen_map: { [number]: boolean }, pane: any)
	if type(pane) == "number" and pane > 0 and math.floor(pane) == pane and not seen_map[pane] then
		seen_map[pane] = true
		table.insert(list, pane)
	end
end

-- Resolves linked original task panes for rework_of / verify_of while isolating review_of/verify from implementer panes.
local function resolve_linked_panes(
	t: any
): ({ number }, { [number]: boolean }, { [string]: boolean }, { [number]: string })
	local preferred: { number } = {}
	local seen_pref: { [number]: boolean } = {}
	local excluded: { [number]: boolean } = {}
	local linked_jobs: { [string]: boolean } = {}
	local preferred_job_by_pane: { [number]: string } = {}
	if type(t) ~= "table" then return preferred, excluded, linked_jobs, preferred_job_by_pane end

	local is_review = policy.is_review_isolation(t)
	if type(t.rework_of) == "table" and type(t.rework_of.job_id) == "string" then
		local rwk_jid = t.rework_of.job_id
		local _, src_task = jobs.lookup(rwk_jid, tonumber(t.rework_of.index) or 1)
		if type(src_task) == "table" then
			if src_task.bot == t.bot then
				if type(src_task.pane) == "number" then
					append_unique_pane(preferred, seen_pref, src_task.pane)
					if preferred_job_by_pane[src_task.pane] == nil then
						preferred_job_by_pane[src_task.pane] = rwk_jid
					end
				end
				linked_jobs[rwk_jid] = true
			elseif type(src_task.pane) == "number" then
				excluded[src_task.pane] = true
			end
			if type(src_task.review_of) == "table" and type(src_task.review_of.job_id) == "string" then
				local impl_jid = src_task.review_of.job_id
				local _, impl_task = jobs.lookup(impl_jid, tonumber(src_task.review_of.index) or 1)
				if type(impl_task) == "table" then
					if impl_task.bot == t.bot then
						if type(impl_task.pane) == "number" then
							append_unique_pane(preferred, seen_pref, impl_task.pane)
							if preferred_job_by_pane[impl_task.pane] == nil then
								preferred_job_by_pane[impl_task.pane] = impl_jid
							end
						end
						linked_jobs[impl_jid] = true
					elseif type(impl_task.pane) == "number" then
						excluded[impl_task.pane] = true
					end
				end
			end
		end
	end
	if type(t.verify_of) == "table" and type(t.verify_of.job_id) == "string" then
		local ver_jid = t.verify_of.job_id
		local _, rev_task = jobs.lookup(ver_jid, tonumber(t.verify_of.index) or 1)
		if type(rev_task) == "table" then
			if rev_task.bot == t.bot then
				if type(rev_task.pane) == "number" then
					append_unique_pane(preferred, seen_pref, rev_task.pane)
					if preferred_job_by_pane[rev_task.pane] == nil then
						preferred_job_by_pane[rev_task.pane] = ver_jid
					end
				end
				linked_jobs[ver_jid] = true
			elseif type(rev_task.pane) == "number" then
				excluded[rev_task.pane] = true
			end
			-- Always exclude the implementer pane referenced by rev_task.review_of (even if same bot or t.review_of omitted).
			if type(rev_task.review_of) == "table" and type(rev_task.review_of.job_id) == "string" then
				local _, impl_task = jobs.lookup(rev_task.review_of.job_id, tonumber(rev_task.review_of.index) or 1)
				if type(impl_task) == "table" and type(impl_task.pane) == "number" then
					excluded[impl_task.pane] = true
				end
			end
		end
	end
	if type(t.review_of) == "table" and type(t.review_of.job_id) == "string" then
		local _, impl_task = jobs.lookup(t.review_of.job_id, tonumber(t.review_of.index) or 1)
		if type(impl_task) == "table" and type(impl_task.pane) == "number" then
			if is_review or t.task_type == "verify" or t.verify_of ~= nil then excluded[impl_task.pane] = true end
		end
	end
	return preferred, excluded, linked_jobs, preferred_job_by_pane
end

local function check_reopen_session_exists(bot_name: string, sid: any, agent: any, tsid: number?): (boolean?, string?)
	if not policy.is_valid_session_id(sid) then return false, "原任务未保存合法 sid" end
	if agent ~= "omp" and agent ~= "pi" then return nil, nil end
	if ctx and type(ctx.session_exists) == "function" then return ctx.session_exists(bot_name, sid, agent, tsid) end
	return bots.session_exists(bot_name, sid, agent, tsid)
end

local function collect_active_sids(
	target_sids: { [string]: boolean },
	current_id: string?,
	current_index: number?
): ({ [string]: boolean }, { [string]: string })
	local active: { [string]: boolean } = {}
	local reasons: { [string]: string } = {}
	-- 1. In-memory active task tracks (covers panes launched before disk flush completes).
	for pane, tr in tracks do
		if type(tr) ~= "table" or tr.terminal then continue end
		if current_id and tr.id == current_id and current_index ~= nil and tr.index == current_index then continue end
		local t_sid = if type(tr.sid) == "string" and tr.sid ~= ""
			then tr.sid
			elseif type(tr.reopen_sid) == "string" and tr.reopen_sid ~= "" then tr.reopen_sid
			else nil
		if t_sid then
			active[t_sid] = true
			if not reasons[t_sid] then
				reasons[t_sid] = "同一会话（sid="
					.. t_sid
					.. "）仍被活跃任务 "
					.. tostring(tr.id or "?")
					.. "#"
					.. tostring(tr.index or "?")
					.. "（pane #"
					.. tostring(pane)
					.. "）占用"
			end
		end
	end
	-- 2. Cross-batch non-terminal tasks persisted under .jobs/.
	local pending_sids: { string } = {}
	for sid, wanted in target_sids do
		if wanted == true and not active[sid] then table.insert(pending_sids, sid) end
	end
	if #pending_sids > 0 then
		local ok_list, listed = pcall(tern.fs.list, root)
		if ok_list and type(listed) == "table" then
			for _, name in listed do
				if type(name) ~= "string" or not name:match("^[%w_-]+%.json$") or name:match("%-pi%-%d+%.json$") then
					continue
				end
				local jid = string.sub(name, 1, -6)
				local raw = read_raw(root .. name, JOB_FILE_MAX_BYTES)
				if not raw then continue end
				local matched = false
				for _, sid in pending_sids do
					if not active[sid] and string.find(raw, sid, 1, true) ~= nil then
						matched = true
						break
					end
				end
				if not matched then continue end
				local ok_dec, job_data = pcall(tern.json.decode, raw)
				if
					not ok_dec
					or type(job_data) ~= "table"
					or job_data.job_id ~= jid
					or type(job_data.tasks) ~= "table"
				then
					continue
				end
				for idx, pt in job_data.tasks do
					if type(pt) ~= "table" then continue end
					if current_id and jid == current_id and current_index ~= nil and idx == current_index then
						continue
					end
					if pt.done == true and policy.is_terminal_task_state(pt.state) then continue end
					local refs: { string } = {}
					if type(pt.sid) == "string" and pt.sid ~= "" then table.insert(refs, pt.sid) end
					if
						type(pt.reopened_from) == "table"
						and type(pt.reopened_from.sid) == "string"
						and pt.reopened_from.sid ~= ""
					then
						table.insert(refs, pt.reopened_from.sid)
					end
					for _, s in refs do
						if target_sids[s] == true and not active[s] then
							active[s] = true
							reasons[s] = "同一会话（sid="
								.. s
								.. "）仍被未结束任务 "
								.. jid
								.. "#"
								.. tostring(idx)
								.. "（state="
								.. tostring(pt.state or "未知")
								.. "）占用"
						end
					end
				end
			end
		end
	end
	return active, reasons
end

local function make_reopen_cand(
	jid: string,
	idx: number,
	task_rec: any,
	source: string,
	target_agent: string?,
	tsid: number?
): policy.ReopenCandidate
	local eff_agent = if type(target_agent) == "string" and target_agent ~= "" then target_agent else task_rec.agent
	local s_exists: boolean? = nil
	local s_reason: string? = nil
	if type(task_rec.bot) == "string" and task_rec.bot ~= "" and eff_agent == task_rec.agent then
		s_exists, s_reason = check_reopen_session_exists(task_rec.bot, task_rec.sid, eff_agent, tsid)
	end
	return {
		job_id = jid,
		index = idx,
		task = task_rec,
		source = source,
		done = task_rec.done == true,
		state = if type(task_rec.state) == "string" then task_rec.state else nil,
		session_exists = s_exists,
		session_check_reason = s_reason,
	}
end

-- Collects implementer refs along review_of / rework_of / verify_of chains to prevent
-- review or verify tasks from ever reopening an implementer session.
local function collect_excluded_impl_refs(t: any, excluded: { [string]: boolean })
	local visited: { [string]: boolean } = {}
	local function walk_impl_ref(ref: any, depth: number)
		if depth > 12 or type(ref) ~= "table" then return end
		local ok_ref = policy.is_valid_task_ref(ref)
		if not ok_ref then return end
		local jid: string = ref.job_id
		local idx: number = ref.index
		local key = policy.task_ref_key(jid, idx)
		excluded[key] = true
		if visited[key] then return end
		visited[key] = true
		local _, impl_task = jobs.lookup(jid, idx)
		if type(impl_task) ~= "table" then return end
		if type(impl_task.rework_of) == "table" then
			local ok_rwk = policy.is_valid_task_ref(impl_task.rework_of)
			if ok_rwk then
				local r_jid: string = impl_task.rework_of.job_id
				local r_idx: number = impl_task.rework_of.index
				local _, prev_rev = jobs.lookup(r_jid, r_idx)
				if type(prev_rev) == "table" then
					if prev_rev.task_type == "implement" then
						walk_impl_ref(impl_task.rework_of, depth + 1)
					elseif type(prev_rev.review_of) == "table" then
						walk_impl_ref(prev_rev.review_of, depth + 1)
					end
				end
			end
		end
	end
	if type(t.review_of) == "table" then walk_impl_ref(t.review_of, 1) end
	if type(t.verify_of) == "table" and policy.is_valid_task_ref(t.verify_of) then
		local _, rev_task = jobs.lookup(t.verify_of.job_id, t.verify_of.index)
		if type(rev_task) == "table" then
			if rev_task.task_type == "implement" then
				walk_impl_ref(t.verify_of, 1)
			elseif type(rev_task.review_of) == "table" then
				walk_impl_ref(rev_task.review_of, 1)
			end
		end
	end
end

-- Resolves closed-session reopen candidates and excluded implementer refs for a task.
-- * Explicit resume_of looks up only that exact (job_id, index).
-- * Auto rework_of walks explicit rework_of -> review_of implementer lineage (never unrelated features).
-- * Auto verify_of checks direct verify_of and performs a bounded scan for matching same-bot verify tasks.
-- * Independent review_of first rounds (without explicit resume_of) return no candidates.
local function annotate_active_sids(candidates: { policy.ReopenCandidate }, current_id: string?, current_index: number?)
	local target_sids: { [string]: boolean } = {}
	for _, c in candidates do
		if type(c.task) == "table" and type(c.task.sid) == "string" and c.task.sid ~= "" then
			target_sids[c.task.sid] = true
		end
	end
	local active_sids, active_reasons = collect_active_sids(target_sids, current_id, current_index)
	for _, c in candidates do
		local sid = if type(c.task) == "table" then c.task.sid else nil
		if type(sid) == "string" and active_sids[sid] == true then
			c.sid_in_use = true
			c.sid_in_use_reason = active_reasons[sid]
		end
	end
end

local function resolve_reopen_candidates(
	t: any,
	tsid: number?,
	current_id: string?,
	current_index: number?
): ({ policy.ReopenCandidate }, { [string]: boolean })
	local candidates: { policy.ReopenCandidate } = {}
	local excluded: { [string]: boolean } = {}
	if type(t) ~= "table" then return candidates, excluded end

	local is_verify = t.task_type == "verify" or t.verify_of ~= nil
	local is_review = policy.is_review_isolation(t)
	if is_verify or is_review then collect_excluded_impl_refs(t, excluded) end

	-- Explicit resume_of: only check the exact referenced task.
	if t.resume_of ~= nil then
		if policy.is_valid_task_ref(t.resume_of) then
			local jid: string = t.resume_of.job_id
			local idx: number = t.resume_of.index
			local _, target_task = jobs.lookup(jid, idx)
			if type(target_task) == "table" then
				table.insert(candidates, make_reopen_cand(jid, idx, target_task, "explicit_resume", t.agent, tsid))
			end
		end
		annotate_active_sids(candidates, current_id, current_index)
		return candidates, excluded
	end

	-- Iron rule: independent review first rounds NEVER auto-reopen.
	if is_review then return candidates, excluded end

	local seen_ref: { [string]: boolean } = {}
	local function add_cand(jid: string, idx: number, rec: any, source: string)
		if current_id and jid == current_id then return end
		local key = policy.task_ref_key(jid, idx)
		if seen_ref[key] then return end
		seen_ref[key] = true
		table.insert(candidates, make_reopen_cand(jid, idx, rec, source, t.agent, tsid))
	end

	if type(t.rework_of) == "table" and policy.is_valid_task_ref(t.rework_of) then
		local visited: { [string]: boolean } = {}
		local function walk_rework(ref: any, depth: number)
			if depth > 8 or not policy.is_valid_task_ref(ref) then return end
			local jid: string = ref.job_id
			local idx: number = ref.index
			local key = policy.task_ref_key(jid, idx)
			if visited[key] then return end
			visited[key] = true
			local _, src_task = jobs.lookup(jid, idx)
			if type(src_task) ~= "table" then return end
			if
				src_task.bot == t.bot
				and (src_task.task_type == nil or src_task.task_type == (t.task_type or "implement"))
			then
				add_cand(jid, idx, src_task, "linked_task")
			end
			if type(src_task.review_of) == "table" and policy.is_valid_task_ref(src_task.review_of) then
				local i_jid: string = src_task.review_of.job_id
				local i_idx: number = src_task.review_of.index
				local _, impl_task = jobs.lookup(i_jid, i_idx)
				if type(impl_task) == "table" then
					if impl_task.bot == t.bot then add_cand(i_jid, i_idx, impl_task, "linked_task") end
					if type(impl_task.rework_of) == "table" then walk_rework(impl_task.rework_of, depth + 1) end
				end
			elseif type(src_task.rework_of) == "table" then
				walk_rework(src_task.rework_of, depth + 1)
			end
		end
		walk_rework(t.rework_of, 1)
	end

	if type(t.verify_of) == "table" and policy.is_valid_task_ref(t.verify_of) then
		local v_jid: string = t.verify_of.job_id
		local v_idx: number = t.verify_of.index
		local _, rev_task = jobs.lookup(v_jid, v_idx)
		if type(rev_task) == "table" and rev_task.bot == t.bot and rev_task.task_type == "verify" then
			add_cand(v_jid, v_idx, rev_task, "linked_task")
		end
		-- Bounded scan for prior same-bot, same-cwd verify tasks (lineage first, then newest).
		local norm_cwd = policy.normalize_cwd(t.cwd)
		local want_impl_jid = if type(t.review_of) == "table" and type(t.review_of.job_id) == "string"
			then t.review_of.job_id
			elseif
				type(rev_task) == "table"
				and type(rev_task.review_of) == "table"
				and type(rev_task.review_of.job_id) == "string"
			then rev_task.review_of.job_id
			else nil
		local ok_list, listed = pcall(tern.fs.list, root)
		if ok_list and type(listed) == "table" and type(t.bot) == "string" and t.bot ~= "" then
			local scan_deadline = os.clock() + BLOCKER_SCAN_BATCH_BUDGET_SEC
			local found: { { jid: string, idx: number, task: any, lineage: boolean, ts: number } } = {}
			local scanned = 0
			for _, name in listed do
				if scanned >= 64 or os.clock() >= scan_deadline then break end
				if type(name) ~= "string" or not name:match("^[%w_-]+%.json$") or name:match("%-pi%-%d+%.json$") then
					continue
				end
				local jid = string.sub(name, 1, -6)
				if current_id and jid == current_id then continue end
				scanned += 1
				local raw = read_raw(root .. name, JOB_FILE_MAX_BYTES)
				if not raw then continue end
				if string.find(raw, '"verify"', 1, true) == nil or string.find(raw, t.bot, 1, true) == nil then
					continue
				end
				local ok_dec, job_data = pcall(tern.json.decode, raw)
				if
					not ok_dec
					or type(job_data) ~= "table"
					or job_data.job_id ~= jid
					or type(job_data.tasks) ~= "table"
				then
					continue
				end
				for idx, pt in job_data.tasks do
					if type(pt) ~= "table" or pt.task_type ~= "verify" or pt.bot ~= t.bot then continue end
					if norm_cwd and policy.normalize_cwd(pt.cwd) ~= norm_cwd then continue end
					-- Skip non-terminal verify tasks so auto verify_of never reopens an in-flight session.
					if pt.done ~= true or not policy.is_terminal_task_state(pt.state) then continue end
					local key = policy.task_ref_key(jid, idx)
					if seen_ref[key] or excluded[key] then continue end
					local is_lineage = (
						want_impl_jid ~= nil
						and type(pt.review_of) == "table"
						and pt.review_of.job_id == want_impl_jid
					) or (type(pt.verify_of) == "table" and pt.verify_of.job_id == v_jid)
					local ts = tonumber(pt.updated_at)
						or tonumber(job_data.updated_at)
						or tonumber(job_data.created_at)
						or 0
					table.insert(found, { jid = jid, idx = idx, task = pt, lineage = is_lineage, ts = ts })
				end
			end
			table.sort(found, function(a, b)
				if a.lineage ~= b.lineage then return a.lineage end
				if a.ts ~= b.ts then return a.ts > b.ts end
				if a.jid ~= b.jid then return a.jid > b.jid end
				return a.idx < b.idx
			end)
			for _, item in found do
				add_cand(item.jid, item.idx, item.task, "linked_task")
			end
		end
	end

	annotate_active_sids(candidates, current_id, current_index)
	return candidates, excluded
end

jobs._sanitize_blocker_summary = sanitize_blocker_summary
jobs._collect_open_blockers_for_review = collect_open_blockers_for_review
jobs._format_open_blockers_note = format_open_blockers_note
jobs._resolve_linked_panes = resolve_linked_panes
jobs._resolve_reopen_candidates = resolve_reopen_candidates

local function store(op: string, payload: any, cb: (any, any, string?) -> ())
	local ok, run_err = pcall(function()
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
	if not ok then cb(nil, nil, "无法启动任务存储进程：" .. tostring(run_err)) end
end

local function emit_job_done_toast(cx: any, job: any)
	if not job or not job.done or not cx or seen[job.job_id] then return end
	seen[job.job_id] = true
	local good = 0
	local abnormal = 0
	local pending_verdict = 0
	local blocker_tasks = 0
	local open_blocker_items = 0
	local chat_only = true
	for _, t in job.tasks do
		if t.state == "succeeded" then
			good += 1
		else
			abnormal += 1
		end
		if t.task_type ~= "chat" then chat_only = false end
		local parsed = delivery.parse_receipt(t)
		local ds = t.delivery_status or parsed.status
		if ds == "review_blocked" then
			blocker_tasks += 1
			open_blocker_items += if parsed.open_blocking_count > 0 then parsed.open_blocking_count else 1
		elseif ds ~= "passed" and ds ~= "not_required" then
			pending_verdict += 1
		end
	end
	local title = if abnormal > 0
		then "派单结束 · 已返回 " .. good .. "/" .. #job.tasks .. " · 异常 " .. abnormal
		elseif blocker_tasks > 0 then "执行已返回 · 阻塞 "
			.. blocker_tasks
			.. " 任务（"
			.. open_blocker_items
			.. " 项）"
		elseif chat_only then "执行已返回 · " .. good .. "/" .. #job.tasks .. "（无需验收）"
		elseif pending_verdict > 0 then "执行已返回 · "
			.. good
			.. "/"
			.. #job.tasks
			.. "（待验收/未判定）"
		else "执行已返回 · " .. good .. "/" .. #job.tasks
	cx:toast("info", title, job.job_id .. " · 在任务页查看执行与交付结论")
end

local function has_pending_receipt(job_id: string): boolean
	for _, tr in tracks do
		if tr.id == job_id and tr.awaiting_receipt == true and tr.receipt_saved ~= true then return true end
	end
	return false
end

local function classify_parent_target(
	snap: any,
	expected_bot: string?,
	expected_sid: string?
): { status: string, reason: string?, parked: boolean? }
	if type(snap) ~= "table" or snap.alive ~= true then
		return { status = "gone", reason = "父分块已关闭或不是存活会话" }
	end
	if snap.state == "exited" or snap.state == "closed" then
		return { status = "gone", reason = "父分块会话已退出" }
	end
	if snap.owned ~= true then return { status = "mismatch", reason = "父分块非受管 owned 会话" } end
	if type(expected_bot) == "string" and expected_bot ~= "" and snap.bot ~= expected_bot then
		return { status = "mismatch", reason = "父分块 Bot 归属不匹配（可能已复用）" }
	end
	if type(expected_sid) == "string" and expected_sid ~= "" and snap.sid ~= expected_sid then
		return { status = "mismatch", reason = "父分块会话 SID 不匹配（可能已复用）" }
	end
	if snap.state == "waiting_input" or snap.state == "working" or snap.busy == true then
		return {
			status = "busy",
			reason = "父分块忙碌或等待输入（" .. tostring(snap.state or "busy") .. "）",
		}
	end
	return { status = "ready", parked = snap.parked == true }
end

local function get_notify_state(job_id: string): NotifyState
	local st = notify_states[job_id]
	if not st then
		st = { attempts = 0, wait_retries = 0, in_flight = false, done = false }
		notify_states[job_id] = st
	end
	return st
end

local function log_notify_event(
	event: string,
	job_id: string,
	parent_pane: number?,
	parent_bot: string?,
	text: string?,
	err: string?
)
	if not ctx or type(ctx.log_notify) ~= "function" then return end
	pcall(ctx.log_notify, {
		event = event,
		job_id = job_id,
		from = "system",
		to = parent_bot or "parent",
		to_pane = parent_pane,
		parent = parent_pane,
		text = text or "",
		error = err,
	})
end

local function release_notify_async(
	job_id: string,
	token: string,
	claim_id: string?,
	action: string,
	reason: string?,
	on_done: (() -> ())?
)
	local payload: any = {
		job_id = job_id,
		token = token,
		action = action,
	}
	if type(claim_id) == "string" and claim_id ~= "" then payload.claim_id = claim_id end
	if type(reason) == "string" and reason ~= "" then payload.reason = reason end
	store("release_notify", payload, function()
		if on_done then on_done() end
	end)
end

local attempt_notify: (any, string, string, number, string?, string?) -> ()

local function schedule_notify_retry(
	delay_ms: number,
	job_id: string,
	token: string,
	parent_pane: number,
	parent_bot: string?,
	parent_sid: string?
)
	local scheduled = pcall(tern.timer, delay_ms, function(next_cx: any)
		local st = notify_states[job_id]
		if not st or st.done then return end
		if not next_cx then
			st.done = true
			log_notify_event("notify_drop", job_id, parent_pane, parent_bot, nil, "timer_nil_cx")
			release_notify_async(job_id, token, nil, "abandoned", "timer_nil_cx", nil)
			return
		end
		attempt_notify(next_cx, job_id, token, parent_pane, parent_bot, parent_sid)
	end)
	if not scheduled then
		local st = get_notify_state(job_id)
		st.done = true
		log_notify_event("notify_drop", job_id, parent_pane, parent_bot, nil, "无法调度通知重试定时器")
		release_notify_async(job_id, token, nil, "abandoned", "timer_schedule_failed", nil)
	end
end

local function abandon_notify(
	st: NotifyState,
	job_id: string,
	token: string,
	claim_id: string?,
	parent_pane: number,
	parent_bot: string?,
	reason: string
)
	st.done = true
	log_notify_event("notify_drop", job_id, parent_pane, parent_bot, nil, reason)
	release_notify_async(job_id, token, claim_id, "abandoned", reason, nil)
end

attempt_notify = function(
	cx: any,
	job_id: string,
	token: string,
	parent_pane: number,
	parent_bot: string?,
	parent_sid: string?
)
	if not cx or not ctx or type(ctx.parent_snapshot) ~= "function" or type(ctx.send_parent_notify) ~= "function" then
		return
	end
	local st = get_notify_state(job_id)
	if st.done or st.in_flight then return end
	if has_pending_receipt(job_id) then return end

	local ok_snap, snap = pcall(ctx.parent_snapshot, cx, parent_pane)
	if not ok_snap then
		st.attempts += 1
		local reason = "parent_snapshot_error:" .. tostring(snap)
		log_notify_event("notify_drop", job_id, parent_pane, parent_bot, nil, reason)
		if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
			abandon_notify(st, job_id, token, nil, parent_pane, parent_bot, reason)
		else
			schedule_notify_retry(
				NOTIFY_RETRY_DELAYS_MS[st.attempts],
				job_id,
				token,
				parent_pane,
				parent_bot,
				parent_sid
			)
		end
		return
	end
	local check = classify_parent_target(snap, parent_bot, parent_sid)
	if check.status == "gone" or check.status == "mismatch" then
		abandon_notify(st, job_id, token, nil, parent_pane, parent_bot, check.reason or check.status)
		return
	end
	if check.status == "busy" then
		st.attempts += 1
		if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
			abandon_notify(st, job_id, token, nil, parent_pane, parent_bot, "max_retries_busy")
		else
			schedule_notify_retry(
				NOTIFY_RETRY_DELAYS_MS[st.attempts],
				job_id,
				token,
				parent_pane,
				parent_bot,
				parent_sid
			)
		end
		return
	end

	st.in_flight = true
	store("claim_notify", { job_id = job_id, token = token }, function(ncx, res, err)
		st.in_flight = false
		if st.done then return end
		if not res then
			st.attempts += 1
			if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
				abandon_notify(
					st,
					job_id,
					token,
					nil,
					parent_pane,
					parent_bot,
					"claim_failed:" .. tostring(err or "unknown")
				)
			else
				schedule_notify_retry(
					NOTIFY_RETRY_DELAYS_MS[st.attempts],
					job_id,
					token,
					parent_pane,
					parent_bot,
					parent_sid
				)
			end
			return
		end
		if res.claimed ~= true then
			if res.reason == "wait_active" then
				st.wait_retries += 1
				if st.wait_retries > MAX_NOTIFY_WAIT_RETRIES then
					st.done = true
				else
					local wait_ms = math.max(1000, tonumber(res.retry_after_ms) or 5000)
					schedule_notify_retry(wait_ms, job_id, token, parent_pane, parent_bot, parent_sid)
				end
			else
				st.done = true
			end
			return
		end

		local claim_id = res.claim_id
		local target_pane = tonumber(res.parent_pane) or parent_pane
		local target_bot = if type(res.parent_bot) == "string" then res.parent_bot else parent_bot
		local target_sid = if type(res.parent_sid) == "string" then res.parent_sid else parent_sid
		if not ncx then
			st.attempts += 1
			if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
				abandon_notify(st, job_id, token, claim_id, target_pane, target_bot, "no_fresh_cx")
			else
				local delay_ms = NOTIFY_RETRY_DELAYS_MS[st.attempts]
				release_notify_async(
					job_id,
					token,
					claim_id,
					"release",
					"no_fresh_cx",
					function() schedule_notify_retry(delay_ms, job_id, token, target_pane, target_bot, target_sid) end
				)
			end
			return
		end

		-- Wrap post-claim snapshot/list/delivery calls in pcall so any thrown error
		-- always releases the claim (paired with the store's claim TTL as backstop).
		local ok_deliver, deliver_result = pcall(function()
			-- Re-validate parent pane on the fresh callback cx right before sending.
			local post_snap = ctx.parent_snapshot(ncx, target_pane)
			local post_check = classify_parent_target(post_snap, target_bot, target_sid)
			if post_check.status ~= "ready" then
				return { kind = post_check.status, reason = post_check.reason or post_check.status }
			end
			local message = if type(res.message) == "string" then res.message else ""
			local ok_send, send_err = ctx.send_parent_notify(ncx, target_pane, message)
			if ok_send then return { kind = "delivered" } end
			return { kind = "send_failed", reason = tostring(send_err or "send_failed") }
		end)
		if not ok_deliver then
			st.attempts += 1
			local reason = "deliver_exception:" .. tostring(deliver_result)
			log_notify_event("notify_drop", job_id, target_pane, target_bot, nil, reason)
			if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
				abandon_notify(st, job_id, token, claim_id, target_pane, target_bot, reason)
			else
				local delay_ms = NOTIFY_RETRY_DELAYS_MS[st.attempts]
				release_notify_async(
					job_id,
					token,
					claim_id,
					"release",
					reason,
					function() schedule_notify_retry(delay_ms, job_id, token, target_pane, target_bot, target_sid) end
				)
			end
			return
		end
		if deliver_result.kind == "delivered" then
			st.done = true
			log_notify_event("notify", job_id, target_pane, target_bot, "派单终态汇总已推送", nil)
			release_notify_async(job_id, token, claim_id, "delivered", nil, nil)
		elseif deliver_result.kind == "gone" or deliver_result.kind == "mismatch" then
			abandon_notify(st, job_id, token, claim_id, target_pane, target_bot, deliver_result.reason)
		else
			st.attempts += 1
			local reason = deliver_result.reason
			if st.attempts > #NOTIFY_RETRY_DELAYS_MS then
				abandon_notify(
					st,
					job_id,
					token,
					claim_id,
					target_pane,
					target_bot,
					if deliver_result.kind == "busy" then "max_retries_busy" else reason
				)
			else
				local delay_ms = NOTIFY_RETRY_DELAYS_MS[st.attempts]
				release_notify_async(
					job_id,
					token,
					claim_id,
					"release",
					reason,
					function() schedule_notify_retry(delay_ms, job_id, token, target_pane, target_bot, target_sid) end
				)
			end
		end
	end)
end

local function maybe_notify_parent(cx: any, job: any, token: string?)
	if type(job) ~= "table" or job.done ~= true or job.notify_parent ~= true then return end
	if job.parent_notified == true then
		local claim_expired = job.parent_notify_reason == "claimed"
			and type(job.parent_notify_claim_until) == "number"
			and job.parent_notify_claim_until <= os.time()
		if not claim_expired then return end
	end
	local jid = job.job_id
	if type(jid) ~= "string" or jid == "" or has_pending_receipt(jid) then return end
	local parent_pane = job.parent_pane
	if type(parent_pane) ~= "number" or math.floor(parent_pane) ~= parent_pane or parent_pane <= 0 then return end
	local tok = if type(token) == "string" and token ~= "" then token else job.token
	if type(tok) ~= "string" or tok == "" then return end
	local parent_bot = if type(job.parent_bot) == "string" and job.parent_bot ~= "" then job.parent_bot else nil
	local parent_sid = if type(job.parent_sid) == "string" and job.parent_sid ~= "" then job.parent_sid else nil
	attempt_notify(cx, jid, tok, parent_pane, parent_bot, parent_sid)
end

jobs._classify_parent_target = classify_parent_target
jobs._has_pending_receipt = has_pending_receipt
jobs._maybe_notify_parent = maybe_notify_parent
jobs._reset_notify_states = function()
	table.clear(notify_states)
	table.clear(seen)
end
jobs._set_track_for_test = function(pane: number, tr: any) tracks[pane] = tr end
jobs._clear_tracks_for_test = function() table.clear(tracks) end
jobs._set_steer_clock_for_test = function(fn: (() -> number)?) steer_clock = fn end

-- Schedules receipt persistence independently from terminal task state updates so transient
-- receipt failures retry cleanly even after tr.pending is cleared.
local function flush_receipt(tr: any)
	if tr.sending_receipt or not tr.pending_receipt then return end
	local rcpt_req = tr.pending_receipt
	tr.pending_receipt = nil
	tr.sending_receipt = true
	store("delivery", rcpt_req, function(rcx, res, rerr)
		tr.sending_receipt = false
		if not res then
			tr.receipt_failures = (tr.receipt_failures or 0) + 1
			if tr.pane then ctx.saved(tr.pane, false) end
			if tr.receipt_failures == 1 and rcx then
				rcx:toast("error", "交付回执写入失败，保留分块", tr.id .. " · " .. tostring(rerr))
			end
			tr.pending_receipt = rcpt_req
			tern.timer(
				math.min(60000, 1000 * 2 ^ math.min(tr.receipt_failures - 1, 6)),
				function() flush_receipt(tr) end
			)
			return
		end
		tr.receipt_saved = true
		tr.awaiting_receipt = false
		local item = tr.last_item
		local r_job = res.job or tr.last_job
		if tr.pane and tracks[tr.pane] == tr then
			tracks[tr.pane] = nil
			local ok_saved = item ~= nil and item.state == "succeeded" and not tr.failures and item.pane == tr.pane
			ctx.saved(tr.pane, ok_saved)
		end
		if rcx then
			local outcome = res.outcome
			if outcome == "stale_recorded" then
				rcx:toast(
					"info",
					"交付回执已归档（过期，未覆盖当前结论）",
					tr.id .. " #" .. tostring(tr.index)
				)
			elseif outcome == "duplicate" then
				rcx:toast("info", "交付回执重复，未重复计数", tr.id .. " #" .. tostring(tr.index))
			elseif res.job then
				local r_tasks = res.job.tasks or {}
				local rt = r_tasks[tr.index]
				local r_label = if rt then delivery.verdict_label(rt.delivery_status) else "已记录"
				rcx:toast("info", "交付回执已保存 · " .. r_label, tr.id .. " #" .. tostring(tr.index))
			else
				rcx:toast("info", "交付回执已保存", tr.id .. " #" .. tostring(tr.index))
			end
			if r_job and not has_pending_receipt(r_job.job_id) then
				emit_job_done_toast(rcx, r_job)
				maybe_notify_parent(rcx, r_job, tr.token)
			end
		end
	end)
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
				local fn = tr.ack
				tr.ack = nil
				fn(nil, cx)
			end
			return
		end
		tr.launch = false
		local item = job.tasks[tr.index]
		if tr.ack then
			local fn = tr.ack
			tr.ack = nil
			fn(item, cx)
		end
		if item.done then
			tr.pending, tr.next = nil, nil
			tr.last_job, tr.last_item = job, item
			-- Keep the pane alive until required host-bound delivery receipt is durably saved.
			local receipt_pending = tr.awaiting_receipt == true and tr.receipt_saved ~= true
			if tr.pane and tracks[tr.pane] == tr and not receipt_pending then
				tracks[tr.pane] = nil
				ctx.saved(tr.pane, item.state == "succeeded" and not tr.failures and item.pane == tr.pane)
			elseif tr.pane and receipt_pending then
				ctx.saved(tr.pane, false)
			end
			if tr.pending_receipt and not receipt_pending then tr.pending_receipt = nil end
			if receipt_pending then
				flush_receipt(tr)
			elseif not has_pending_receipt(job.job_id) then
				emit_job_done_toast(cx, job)
				maybe_notify_parent(cx, job, tr.token)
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

local function clear_steer(tr: any)
	if tr.steer_timer and type(tr.steer_timer.cancel) == "function" then
		pcall(function() tr.steer_timer:cancel() end)
	end
	tr.steer_timer = nil
	tr.steer_token = nil
	tr.steer_deadline = nil
	tr.steer_suppressed_event = nil
	tr.steer_reentered = nil
	tr.steer_awaiting_turn = nil
	tr.steer_post_grace_until = nil
end

local function is_steer_active(tr: any, now: number): boolean
	return tr.steer_token ~= nil and tr.steer_deadline ~= nil and now < tr.steer_deadline
end

local function suppressed_priority(ev: string): number
	if ev == "failed" then return 3 end
	if ev == "done" then return 2 end
	if ev == "idle" then return 1 end
	return 0
end

local function record_suppressed_event(tr: any, event: string)
	local prev = tr.steer_suppressed_event
	if not prev or suppressed_priority(event) >= suppressed_priority(prev) then tr.steer_suppressed_event = event end
	tr.steer_reentered = false
end

local function fail(tr: any, state: string, reason: string)
	clear_steer(tr)
	transition(tr, { state = state, done = true, error = reason, can_retry = state == "failed" })
end

local function settle_steer_abort(tr: any, token: string, cx: any?, reason: string?, force_fail: boolean?): boolean
	if tr.terminal or tr.steer_token ~= token then return false end
	local suppressed = tr.steer_suppressed_event
	local reentered = tr.steer_reentered == true
	local pane_gone = false
	if cx and cx.agents ~= nil and tr.pane then
		local ok_list, agents = pcall(function() return cx.agents:list() end)
		if ok_list and type(agents) == "table" then
			local found = false
			for _, a in agents do
				if a.pane == tr.pane then
					found = true
					if a.state == "exited" or a.state == "closed" then pane_gone = true end
					break
				end
			end
			if not found then pane_gone = true end
		end
	end
	clear_steer(tr)
	if pane_gone then
		fail(tr, "lost", reason or "分块已关闭或退出，执行结果无法确认")
		return true
	end
	if force_fail == true or (suppressed ~= nil and not reentered) then
		local state = if suppressed == "failed" then "failed" else "lost"
		local default_msg = if state == "failed"
			then "纠偏未完成，原 turn 已被中断"
			else "纠偏保护窗口已取消或超时，原 turn 已中断且未进入新 turn"
		fail(tr, state, reason or default_msg)
	end
	return true
end

local function expire_steer_if_needed(tr: any, now: number, cx: any?)
	if tr.steer_token ~= nil and tr.steer_deadline ~= nil and now >= tr.steer_deadline then
		settle_steer_abort(
			tr,
			tr.steer_token,
			cx,
			"纠偏保护窗口超时，原 turn 已中断且未确认新 turn",
			false
		)
	end
end

local function nonempty(text: any): string? return if type(text) == "string" and text:find("%S") then text else nil end

local function trim(text: any): string?
	if type(text) ~= "string" then return nil end
	local clean = string.match(text, "^%s*(.-)%s*$")
	return if clean and clean ~= "" then clean else nil
end

local function append_unique_seq(list: { string }, value: string)
	if list[#list] ~= value then table.insert(list, value) end
end

-- Looks up the exact display name declared in Tern's settings.json for `tern acp <id>`.
-- This attributes the host's pre-session placeholder strictly by registry ID, never by model-name filtering.
local function read_custom_acp_name(command: any): string?
	if type(command) ~= "string" then return nil end
	local acp_id = string.match(command, "tern%s+acp%s+([%w_.-]+)")
	if not acp_id or acp_id == "" then return nil end
	local candidates: { string } = {}
	local cfg_dir = tern.getenv("TERN_CONFIG_DIR")
	if type(cfg_dir) == "string" and cfg_dir ~= "" then table.insert(candidates, cfg_dir .. "/settings.json") end
	local xdg = tern.getenv("XDG_CONFIG_HOME")
	if type(xdg) == "string" and xdg ~= "" then table.insert(candidates, xdg .. "/tern/settings.json") end
	local home = tern.getenv("HOME")
	if type(home) == "string" and home ~= "" then
		table.insert(candidates, home .. "/Library/Application Support/Tern/settings.json")
		table.insert(candidates, home .. "/.config/tern/settings.json")
	end
	for _, path in candidates do
		local data = read(path, 1048576)
		local custom = data and data.agents and data.agents.custom
		if type(custom) == "table" then
			for _, entry in custom do
				if type(entry) == "table" and entry.id == acp_id and type(entry.name) == "string" then
					local clean = trim(entry.name)
					if clean then return clean end
				end
			end
		end
	end
	return nil
end

-- Appends any confirmed runner model transition while preserving non-consecutive A -> B -> A switches.
local function record_runner_model(tr: any, model: any)
	local clean = trim(model)
	if not clean then return end
	tr.runner_chain = tr.runner_chain or {}
	append_unique_seq(tr.runner_chain, clean)
	if #tr.runner_chain >= 2 then tr.runner_fallback_used = true end
end

-- Records a Tern AgentBlock.model snapshot separately from authoritative runner chains.
-- In Tern 1.0.8, custom `tern acp <id>` panes transiently expose `settings.agents.custom[id].name`
-- in both `model` and `title` before `session/new` returns `models.currentModelId`.
local function record_host_snapshot(tr: any, agent: any, is_terminal: boolean)
	if type(agent) ~= "table" then return end
	local clean = trim(agent.model)
	if not clean then return end
	tr.host_observed_models = tr.host_observed_models or {}
	append_unique_seq(tr.host_observed_models, clean)
	if tr.custom_acp_checked ~= true and type(agent.command) == "string" then
		tr.custom_acp_checked = true
		tr.custom_acp_name = read_custom_acp_name(agent.command)
	end
	local is_pre_session_registry_echo = tr.session_model_started ~= true
		and tr.custom_acp_name ~= nil
		and clean == tr.custom_acp_name
		and agent.title == clean
		and (is_terminal or agent.last_message == nil)
	if is_pre_session_registry_echo then
		tr.host_init_model = tr.host_init_model or clean
		return
	end
	tr.session_model_started = true
	tr.model_chain = tr.model_chain or {}
	append_unique_seq(tr.model_chain, clean)
	if #tr.model_chain >= 2 then tr.fallback_used = true end
end

local function derived_check_type(task_type: string?): string
	if task_type == "verify" then return "runtime_test" end
	if task_type == "review" then return "static_review" end
	if task_type == "implement" then return "implement" end
	return "chat"
end

local function finish(cx: any, tr: any, agent: any)
	local reply = nil
	local has_runner_evidence = false
	local runner_chain_complete = false
	local runner_gap: string? = nil
	if tr.reply_file then
		local pi = read(tr.reply_file, 1048576)
		if pi and nonempty(pi.error) then
			fail(tr, "failed", pi.error)
			return
		end
		if pi then
			reply = nonempty(pi.reply)
			if type(pi.model_chain) == "table" then
				for _, m in pi.model_chain do
					record_runner_model(tr, m)
					has_runner_evidence = true
				end
			end
			if pi.model then
				record_runner_model(tr, pi.model)
				has_runner_evidence = true
			end
			if pi.fallback_used == true then tr.runner_fallback_used = true end
			-- Pi reply_file contains branch/assistant message observations only (not a trusted runtime chain).
			-- Never set runner_chain_complete = true from pi-dispatch output.
			runner_gap = trim(pi.model_evidence_gap)
				or "Pi 会话分支/助手消息仅作观测（未接入可信运行时完整模型事件链），不能通过模型验收"
		end
	elseif agent and (not tr.recovered or tr.finished) then
		reply = nonempty(agent.last_message)
		local ok, msgs = pcall(function() return cx.agents:transcript(tr.pane, { last = 1 }) end)
		if ok and msgs and msgs[1] and msgs[1].role == "assistant" then reply = nonempty(msgs[1].text) or reply end
	end
	if agent then
		if type(agent.model_chain) == "table" then
			for _, m in agent.model_chain do
				record_runner_model(tr, m)
				has_runner_evidence = true
			end
		end
		if agent.fallback_used == true then tr.runner_fallback_used = true end
		if agent.model_chain_complete == true then runner_chain_complete = true end
		if nonempty(agent.model_evidence_gap) then runner_gap = runner_gap or trim(agent.model_evidence_gap) end
		record_host_snapshot(tr, agent, true)
	end
	local artifact = false
	if not tr.read_only_intent then
		local ok, data = pcall(tern.fs.read, tr.output_file, 2097152)
		artifact = ok and nonempty(data) ~= nil
	end
	if not reply and not artifact then
		if tr.finished and os.time() - tr.finished >= 12 then
			fail(tr, "lost", "结束后没有可核验的回复或产物，保留分块")
		end
		return
	end
	local runner_chain: { string } = tr.runner_chain or {}
	local host_chain: { string } = tr.model_chain or {}
	local evidence_source = "none"
	local final_chain: { string } = {}
	local fallback_used = false
	local actual_model: string? = nil
	local evidence_complete = false
	local evidence_gap: string? = runner_gap
	if runner_chain_complete and #runner_chain > 0 and not runner_gap then
		evidence_source = "runner_chain"
		final_chain = runner_chain
		fallback_used = tr.runner_fallback_used == true or #runner_chain >= 2
		actual_model = runner_chain[#runner_chain]
		evidence_complete = true
	elseif has_runner_evidence and #runner_chain > 0 then
		evidence_source = if tr.reply_file then "pi_branch_observation" else "runner_partial"
		final_chain = runner_chain
		fallback_used = tr.runner_fallback_used == true or #runner_chain >= 2
		actual_model = runner_chain[#runner_chain]
		evidence_complete = false
		evidence_gap = evidence_gap or "执行器仅返回部分模型证据，无法证明本轮完整调用链"
	elseif #host_chain > 0 then
		evidence_source = "host_snapshot"
		final_chain = host_chain
		fallback_used = tr.fallback_used == true or tr.runner_fallback_used == true or #host_chain >= 2
		actual_model = host_chain[#host_chain]
		-- Single-point host AgentBlock.model snapshots cannot prove chain completeness:
		-- current_model_update does not refresh AgentBlock.model and values may be display names.
		evidence_complete = false
		evidence_gap = evidence_gap
			or "宿主仅提供单点 AgentBlock.model 快照（不反映 current_model_update，可能是显示名而非完整模型 ID），无法证明本轮全程未切备"
	else
		evidence_gap = evidence_gap or "未取得任何本轮模型证据"
	end

	-- Extract strict machine-readable ```tern-delivery envelope if present (never guesses natural language prose).
	-- check_type and runtime_test_done authority are derived strictly from the trusted task record.
	local task_check_type = derived_check_type(tr.task_type)
	local task_req_rt = tr.requires_runtime_test == true or tr.task_type == "review"
	if tr.task_type == "review" or tr.task_type == "verify" then
		local envelope, env_err =
			delivery.extract_receipt_envelope(reply, tr.id, tr.index, tr.version, tern.json.decode)
		if envelope then
			tr.awaiting_receipt = true
			tr.receipt_saved = false
			tr.pending_receipt = {
				job_id = tr.id,
				index = tr.index,
				token = tr.token,
				expected_revision = tr.delivery_rev or 0,
				delivery = {
					status = envelope.status,
					check_type = task_check_type,
					version = tr.version,
					blockers = tern.json.array(if type(envelope.blockers) == "table" then envelope.blockers else nil),
					evidence = tern.json.array(if type(envelope.evidence) == "table" then envelope.evidence else nil),
					next_owner = envelope.next_owner,
					requires_runtime_test = task_req_rt,
					runtime_test_done = tr.task_type == "verify" and envelope.runtime_test_done == true,
					runtime_test_result = if tr.task_type == "verify"
							and type(envelope.runtime_test_result) == "string"
						then envelope.runtime_test_result
						else nil,
					receipt_id = "host-" .. bots.new_session_id(),
				},
			}
		elseif env_err then
			tr.awaiting_receipt = true
			tr.receipt_saved = false
			tr.pending_receipt = {
				job_id = tr.id,
				index = tr.index,
				token = tr.token,
				expected_revision = tr.delivery_rev or 0,
				delivery = {
					status = "undetermined",
					check_type = task_check_type,
					version = tr.version,
					requires_runtime_test = task_req_rt,
					runtime_test_done = false,
					blockers = tern.json.array(),
					summary = env_err,
					receipt_id = "host-" .. bots.new_session_id(),
				},
			}
		end
	end

	local patch: any = {
		state = "succeeded",
		done = true,
		reply = reply,
		artifact_exists = artifact,
		actual_model = actual_model,
		fallback_used = fallback_used,
		model_evidence_complete = evidence_complete,
		model_evidence_source = evidence_source,
		model_evidence_gap = evidence_gap,
		manual_model_switch = tr.manual_model_switch == true,
		recovered_mid_run = tr.recovered == true,
	}
	if #final_chain > 0 then patch.model_chain = tern.json.array(final_chain) end
	if tr.host_init_model then patch.host_init_model = tr.host_init_model end
	if type(tr.host_observed_models) == "table" and #tr.host_observed_models > 0 then
		patch.host_observed_models = tern.json.array(tr.host_observed_models)
	end
	clear_steer(tr)
	transition(tr, patch)
end

function jobs.begin_steer(pane: number, token: string, ttl_sec: number?): (boolean, string?)
	local tr = tracks[pane]
	if not tr or tr.terminal then return false, "目标分块无活跃的 dispatch 任务" end
	if type(token) ~= "string" or token == "" then return false, "缺少纠偏 token" end
	local now = steer_now()
	expire_steer_if_needed(tr, now, nil)
	if tr.terminal then return false, "目标任务已结束" end
	if tr.finished ~= nil then return false, "目标任务已进入收尾阶段，不能发起纠偏保护" end
	if is_steer_active(tr, now) then return false, "目标分块已有正在进行的纠偏，请勿并发中断" end
	local ttl = if type(ttl_sec) == "number" and ttl_sec > 0 then ttl_sec else STEER_DEFAULT_TTL_SEC
	tr.steer_token = token
	tr.steer_deadline = now + ttl
	tr.steer_suppressed_event = nil
	tr.steer_reentered = nil
	tr.steer_awaiting_turn = nil
	tr.steer_post_grace_until = nil
	local delay_ms = math.max(100, math.floor(ttl * 1000))
	local ok_t, handle = pcall(tern.timer, delay_ms, function(now_cx: any)
		if tr.terminal or tr.steer_token ~= token then return end
		settle_steer_abort(
			tr,
			token,
			now_cx,
			"纠偏保护窗口超时，原 turn 已中断且未确认新 turn",
			false
		)
	end)
	if ok_t and type(handle) == "table" and type(handle.cancel) == "function" then tr.steer_timer = handle end
	return true, nil
end

function jobs.complete_steer(pane: number, token: string): boolean
	local tr = tracks[pane]
	if not tr or tr.terminal or tr.steer_token ~= token then return false end
	clear_steer(tr)
	tr.finished = nil
	tr.idle = nil
	tr.steer_awaiting_turn = true
	tr.steer_post_grace_until = steer_now() + STEER_POST_GRACE_SEC
	return true
end

function jobs.cancel_steer(pane: number, token: string, cx: any?, reason: string?, force_fail: boolean?): boolean
	local tr = tracks[pane]
	if not tr or tr.terminal or tr.steer_token ~= token then return false end
	return settle_steer_abort(tr, token, cx, reason, force_fail)
end

function jobs.event(cx: any, pane: number, event: string): boolean
	local tr = tracks[pane]
	if not tr then return false end
	if tr.terminal then return true end
	local now = steer_now()
	expire_steer_if_needed(tr, now, cx)
	if tr.terminal then return true end
	if tr.deadline and os.time() >= tr.deadline then
		fail(tr, "timeout", "任务超时；未中断，不自动重派")
	elseif event == "closed" or event == "exited" then
		fail(tr, "lost", "分块已关闭或退出，执行结果无法确认")
	elseif is_steer_active(tr, now) then
		if event == "idle" or event == "done" or event == "failed" then
			record_suppressed_event(tr, event)
		elseif event == "working" and tr.steer_suppressed_event ~= nil then
			tr.steer_reentered = true
		end
	elseif event == "done" then
		tr.steer_awaiting_turn = nil
		tr.steer_post_grace_until = nil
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
		tr.steer_awaiting_turn = nil
		tr.steer_post_grace_until = nil
		fail(tr, "failed", "Agent 报告本轮失败")
	elseif event == "working" or event == "waiting_input" then
		tr.steer_awaiting_turn = nil
		tr.steer_post_grace_until = nil
		for _, a in cx.agents:list() do
			if a.pane == pane then
				record_host_snapshot(tr, a, false)
				break
			end
		end
		if tr.finished then
			fail(tr, "lost", "分块已开始其他交互，无法核实原结果")
		elseif event ~= tr.state then
			local patch: any = { state = event, done = false }
			if type(tr.model_chain) == "table" and #tr.model_chain > 0 then
				patch.model_chain = tern.json.array(tr.model_chain)
				patch.fallback_used = tr.fallback_used == true
			end
			if tr.host_init_model then patch.host_init_model = tr.host_init_model end
			transition(tr, patch)
		end
	end
	return true
end

function jobs.has_active(pane: number): boolean
	local tr = tracks[pane]
	return tr ~= nil and not tr.terminal
end

function jobs.mark_manual_switch(pane: number)
	local tr = tracks[pane]
	if not tr or tr.terminal then return end
	tr.manual_model_switch = true
	transition(tr, { state = tr.state or "working", done = false, manual_model_switch = true })
end

function jobs.reconcile(cx: any)
	if not next(tracks) then return end
	local byPane = {}
	for _, a in cx.agents:list() do
		byPane[a.pane] = a
	end
	for pane, tr in tracks do
		if tr.terminal then continue end
		local now = steer_now()
		expire_steer_if_needed(tr, now, cx)
		if tr.terminal then continue end
		local a = byPane[pane]
		if tr.deadline and os.time() >= tr.deadline then
			fail(tr, "timeout", "等待超时，执行结果未知")
		elseif not a or not ctx.matches(tr) then
			tr.missing = tr.missing or os.time()
			if os.time() - tr.missing >= 15 then fail(tr, "lost", "分块或归属已失联，未重派") end
		else
			tr.missing = nil
			record_host_snapshot(tr, a, false)
			if a.delivery_error then
				fail(tr, "failed", "Agent 未收到请求")
			elseif a.state == "idle" then
				if is_steer_active(tr, now) then
					record_suppressed_event(tr, "idle")
				elseif
					not tr.steer_awaiting_turn
					or (tr.steer_post_grace_until ~= nil and now >= tr.steer_post_grace_until)
				then
					if tr.steer_awaiting_turn then
						tr.steer_awaiting_turn = nil
						tr.steer_post_grace_until = nil
					end
					tr.idle = tr.idle or os.time()
					-- On reload, only a task-specific artifact or Pi receipt proves completion.
					-- The latest chat message may belong to a manual follow-up.
					if tr.finished or tr.recovered then finish(cx, tr, a) end
					if not tr.terminal and os.time() - tr.idle >= 45 then
						fail(tr, "lost", "未收到本轮完成事件，不能确认结果")
					end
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
					sid = t.sid,
					bot = t.bot,
					identity = t.identity,
					output_file = t.output_file,
					reply_file = t.reply_file,
					read_only_intent = t.read_only_intent == true or t.read_only == true,
					task_type = t.task_type,
					version = t.version,
					review_of = t.review_of,
					verify_of = t.verify_of,
					requires_runtime_test = t.requires_runtime_test == true,
					auto_fallback_enabled = t.auto_fallback_enabled == true,
					model_chain = if type(t.model_chain) == "table" then table.clone(t.model_chain) else {},
					host_observed_models = if type(t.host_observed_models) == "table"
						then table.clone(t.host_observed_models)
						else {},
					host_init_model = t.host_init_model,
					model_evidence_source = t.model_evidence_source,
					model_evidence_gap = t.model_evidence_gap,
					manual_model_switch = t.manual_model_switch == true,
					session_model_started = type(t.model_chain) == "table" and #t.model_chain > 0,
					fallback_used = t.fallback_used == true,
					delivery_rev = t.delivery_rev or 0,
					state = t.state,
					recovered = true,
					recovered_mid_run = true,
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

-- Unified preflight helper shared by CLI dispatch, check_dispatch, retry, switch_model, and UI flows.
-- Consumes bots.resolve_route so preflight and launch always evaluate the exact same route.
function jobs.preflight_task(
	task: any,
	request: any,
	config: { [string]: any },
	raw_config: { [string]: any },
	eff_profile_id: string?
): (policy.PreflightResult, { delivery.CandidateRoute }, bots.ResolvedRoute)
	local route = bots.resolve_route(config, raw_config, task, task.use_backup == true, eff_profile_id)
	local impl_bot: string? = task.impl_bot
	local impl_model: string? = task.impl_model
	local impl_model_source: string? = task.impl_model_source
	local impl_chain: { string }? = task.impl_model_chain
	local impl_exists: boolean? = nil
	local impl_state: string? = nil
	local impl_done: boolean? = nil
	local impl_task_type: string? = nil
	local impl_cwd: string? = nil
	local impl_version: string? = nil
	local review_ref = task.review_of
	if type(review_ref) == "table" and type(review_ref.job_id) == "string" and type(review_ref.index) == "number" then
		local impl_job, impl_task = jobs.lookup(review_ref.job_id, review_ref.index)
		if impl_job and impl_task then
			impl_exists = true
			impl_state = impl_task.state
			impl_done = impl_task.done == true
			impl_task_type = impl_task.task_type
			impl_cwd = impl_task.cwd
			impl_version = impl_task.version
			impl_bot = impl_bot or impl_task.bot
			if type(impl_task.actual_model) == "string" and impl_task.actual_model ~= "" then
				impl_model = impl_task.actual_model
				impl_model_source = "actual"
			elseif type(impl_task.model) == "string" and impl_task.model ~= "" then
				impl_model = impl_model or impl_task.model
				impl_model_source = impl_model_source or "configured"
			end
			if type(impl_task.model_chain) == "table" then impl_chain = impl_task.model_chain end
		else
			impl_exists = false
		end
	end
	local alias_map = bots.read_alias_map()
	local pf = policy.check_dispatch_preflight(bots.preflight_request_for_route(route, task, {
		task_type = task.task_type,
		independent_review = task.independent_review == true or request.independent_review == true,
		review_of = review_ref,
		version = task.version or request.version,
		cwd = task.cwd,
		prompt = task.prompt,
		impl_exists = impl_exists,
		impl_state = impl_state,
		impl_done = impl_done,
		impl_task_type = impl_task_type,
		impl_cwd = impl_cwd,
		impl_version = impl_version,
		impl_bot = impl_bot,
		impl_model = impl_model,
		impl_model_source = impl_model_source or "configured",
		impl_model_chain = impl_chain,
		bot = task.bot,
		alias_map = alias_map,
		profile_id = eff_profile_id,
	}))
	local candidates: { delivery.CandidateRoute } = {}
	if not pf.allowed and pf.is_independent_review and impl_bot then
		candidates = bots.candidate_routes(impl_bot, task.bot, {
			review_of = review_ref,
			version = pf.impl_version,
			impl_model = impl_model,
			impl_model_source = impl_model_source or "configured",
			impl_model_chain = impl_chain,
			require_hard_readonly = task.require_hard_readonly == true or route.read_only_intent,
			skip_ref_check = review_ref == nil,
			alias_map = alias_map,
		})
	end
	return pf, candidates, route
end

function jobs.launch(
	cx: any,
	request: any,
	dispatcher: string?,
	token: string,
	alive: () -> boolean,
	respond: (any, any?) -> boolean
)
	local id = request.job_id
	if type(id) ~= "string" or not id:match("^[%w_-]+$") then error("无效任务 ID") end
	local now = os.time()
	local parent_pane = if type(request.anchor) == "number"
			and math.floor(request.anchor) == request.anchor
			and request.anchor > 0
		then request.anchor
		else nil
	local notify_parent = request.notify_parent ~= false and parent_pane ~= nil
	local job: any = {
		job_id = id,
		token = token,
		created_at = now,
		updated_at = now,
		dispatcher = dispatcher or "本机用户",
		window = cx:window_key(),
		session = ctx.session(cx),
		parent_pane = parent_pane,
		parent_bot = if parent_pane then dispatcher else nil,
		parent_sid = if parent_pane
				and type(request.parent_sid) == "string"
				and request.parent_sid ~= ""
			then request.parent_sid
			else nil,
		notify_parent = notify_parent,
		parent_notified = false,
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
	local launch_configs: { any } = {}
	for i, task in request.tasks do
		if not policy.model(task.model) or not policy.model(task.fallback_model) then error("模型名称无效") end
		if not policy.thinking(task.thinking) then error("thinking 无效") end
		if task.resume_of ~= nil then
			local ok_ref, ref_err = policy.is_valid_task_ref(task.resume_of)
			if not ok_ref then error("resume_of 无效：" .. tostring(ref_err)) end
			if task.pane ~= nil then error("不能同时指定 pane 与 resume_of：" .. tostring(task.bot)) end
		end
		local req_profile = task.route_profile or request.route_profile
		if req_profile ~= nil and type(req_profile) ~= "string" then error("route_profile 须为字符串") end
		local config, err, raw_config, eff_profile_id = bots.read_json_for_profile(task.bot, req_profile)
		if err then error(err) end
		local pf, candidates, route = jobs.preflight_task(task, request, config, raw_config, eff_profile_id)
		if not pf.allowed then
			local summary_err = if #pf.reasons > 0
				then table.concat(pf.reasons, "；")
				else "派单未通过策略预检"
			local cand_json: { any } = {}
			for _, c in candidates do
				table.insert(cand_json, {
					profile_id = c.profile_id,
					profile_name = c.profile_name,
					impl_bot = c.impl_bot,
					review_bot = c.review_bot,
					impl_model = c.impl_model,
					review_model = c.review_model,
					read_only_enforcement = c.read_only_enforcement,
					active = c.active,
				})
			end
			respond({
				ok = false,
				error = summary_err,
				code = pf.code,
				bot = task.bot,
				reasons = tern.json.array(pf.reasons),
				conditions = tern.json.array(pf.conditions),
				next_steps = tern.json.array(pf.next_steps),
				candidate_routes = tern.json.array(cand_json),
				read_only_intent = pf.read_only_intent,
				read_only_enforcement = pf.read_only_enforcement,
				require_hard_readonly = pf.require_hard_readonly,
				profile_id = eff_profile_id,
			}, cx)
			return
		end
		local agent = route.agent
		local file = root .. id .. "-" .. i .. "-" .. task.bot .. ".md"
		-- Default legacy requests without engineering flags to explicit "chat" (not_required for delivery).
		local eff_task_type = task.task_type
			or (
				if task.review_of ~= nil or task.independent_review == true
					then "review"
					elseif task.rework_of ~= nil then "implement"
					else "chat"
			)
		local req_rt = if task.requires_runtime_test ~= nil
			then task.requires_runtime_test == true
			else (eff_task_type == "review")
		launch_configs[i] = {
			config = config,
			raw = raw_config,
			profile_id = eff_profile_id,
			pf = pf,
			route = route,
		}
		job.tasks[i] = {
			bot = task.bot,
			cwd = task.cwd or bots.dir(task.bot),
			model = route.model,
			explicit_model = task.model,
			thinking = route.thinking,
			explicit_thinking = task.thinking,
			reuse_pane = task.pane,
			resume_of = task.resume_of,
			reused = false,
			reopened = false,
			agent = agent,
			keep_pane = task.keep_pane == true,
			read_only = pf.read_only_intent and pf.read_only_enforcement == "tool_restricted",
			read_only_intent = pf.read_only_intent,
			read_only_enforcement = pf.read_only_enforcement,
			require_hard_readonly = pf.require_hard_readonly,
			requires_runtime_test = req_rt,
			effective_mcp_policy = route.effective_mcp_policy,
			effective_tools = if route.effective_tools then tern.json.array(route.effective_tools) else nil,
			auto_fallback_enabled = route.auto_fallback_enabled,
			auto_chain = tern.json.array(route.auto_chain),
			task_type = eff_task_type,
			version = task.version or pf.impl_version,
			profile_id = eff_profile_id,
			route_profile = req_profile,
			review_of = task.review_of,
			rework_of = task.rework_of,
			verify_of = task.verify_of,
			identity = bots.new_session_id(),
			fallback_model = route.fallback_model,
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
		local function ack(i, item, ack_cx)
			results[i] = item or job.tasks[i]
			if not item then failed = true end
			remaining -= 1
			if remaining == 0 then
				-- Always respond with the fresh WindowCx from the completing await, never the stale create() cx.
				local written = respond({
					job_id = id,
					async = true,
					results = results,
					error = if failed then "部分启动写入失败，请检查原任务" else nil,
				}, ack_cx)
				if not written or failed then
					for _, r in results do
						if r.pane then ctx.saved(r.pane, false) end
					end
				end
			end
		end
		local batch_reserved: { [number]: boolean } = {}
		local batch_reserved_sids: { [string]: boolean } = {}
		for _, task_rec in job.tasks do
			if type(task_rec.reuse_pane) == "number" then batch_reserved[task_rec.reuse_pane] = true end
		end
		local sync_scan_deadline = os.clock() + BLOCKER_SCAN_BATCH_BUDGET_SEC
		local function validate_launch_context(run_cx: any)
			if
				not run_cx
				or not alive()
				or run_cx:window_key() ~= job.window
				or ctx.session(run_cx) ~= job.session
				or not ctx.anchor(run_cx, request.anchor)
			then
				error("派单窗口或会话已变化")
			end
		end
		local function record_launch_failure(tr: any, t: any, why: any)
			if tr.attempted then
				t.pane = tr.pane
				fail(tr, "lost", "可能已启动，请核对原分块，勿重派：" .. tostring(why))
			else
				local fail_patch: any = {
					state = "failed",
					done = true,
					error = tostring(why),
					not_started = true,
					can_retry = true,
					reused = tr.reused == true,
					reopened = tr.reopened == true,
				}
				if tr.reuse_fallback_reason then fail_patch.reuse_fallback_reason = tr.reuse_fallback_reason end
				if tr.reopen_fallback_reason then fail_patch.reopen_fallback_reason = tr.reopen_fallback_reason end
				transition(tr, fail_patch)
			end
		end
		local function start_task(i: number, t: any, tr: any, run_cx: any, open_blockers_note: string)
			validate_launch_context(run_cx)
			local cfg, problem, raw_cfg = bots.read_json_for_profile(t.bot, t.route_profile)
			local lc = launch_configs[i]
			local re_route = bots.resolve_route(cfg, raw_cfg, request.tasks[i], false, t.profile_id)
			if
				problem
				or re_route.agent ~= t.agent
				or re_route.thinking ~= t.thinking
				or re_route.read_only_enforcement ~= t.read_only_enforcement
				or policy.chain_signature(re_route.auto_chain)
					~= policy.chain_signature(if lc and lc.route then lc.route.auto_chain else nil)
			then
				error("配置异常、权限或自动回退路线已变更")
			end
			local explicit_pane = t.reuse_pane
			local explicit_resume = t.resume_of
			local auto_reuse = false
			local selected_pane: number? = explicit_pane
			local fallback_reason: string? = nil
			local reopen_fallback_reason: string? = nil
			local reuse_hints: { any } = {}
			local preferred_panes, excluded_panes, linked_jobs, preferred_job_by_pane = resolve_linked_panes(t)
			if explicit_pane == nil and explicit_resume == nil and type(ctx.select_reuse) == "function" then
				local sel = ctx.select_reuse(
					run_cx,
					t,
					lc,
					preferred_panes,
					batch_reserved,
					excluded_panes,
					linked_jobs,
					preferred_job_by_pane
				)
				if type(sel) == "table" then
					reuse_hints = if type(sel.hints) == "table" then sel.hints else {}
					if sel.eligible and type(sel.pane) == "number" then
						selected_pane = sel.pane
						auto_reuse = true
						batch_reserved[sel.pane] = true
					elseif type(sel.reason) == "string" and sel.reason ~= "" then
						fallback_reason = sel.reason
					end
				end
			elseif explicit_pane == nil and explicit_resume == nil and policy.is_review_isolation(t) then
				fallback_reason = "独立审查首轮不自动复用（保持干净独立上下文）"
			end
			tr.reuse_fallback_reason = fallback_reason
			t.reuse_fallback_reason = fallback_reason

			local function make_prompt(is_reused: boolean, is_reopened: boolean?): string
				return policy.format_dispatch_prompt(request.tasks[i].prompt, {
					reused = is_reused,
					reopened = is_reopened == true,
					read_only_intent = t.read_only_intent,
					output_file = t.output_file,
					job_id = id,
					index = i,
					task_type = t.task_type,
					version = t.version,
					review_of = t.review_of,
					verify_of = t.verify_of,
					open_blockers_note = open_blockers_note,
				})
			end

			local function run_reopen_select(): policy.ReopenSelection
				local reopen_cands, excluded_refs = resolve_reopen_candidates(t, job.session, id, i)
				if type(ctx.select_reopen) == "function" then
					local custom_sel = ctx.select_reopen(run_cx, t, lc, reopen_cands, excluded_refs)
					if type(custom_sel) ~= "table" then
						return {
							eligible = false,
							reopen = false,
							candidate = nil,
							sid = nil,
							reopened_from = nil,
							source = nil,
							reason = "未取得有效的续聊选择结果",
						}
					end
					return custom_sel
				end
				local lc_route = if lc then lc.route else nil
				local lc_cfg = if lc then lc.config else nil
				return policy.select_reopen_candidate(t, {
					bot = t.bot,
					cwd = t.cwd,
					agent = if lc_route then lc_route.agent else t.agent,
					readOnly = if lc_cfg then lc_cfg.readOnly == true else t.read_only_intent == true,
					read_only_intent = t.read_only_intent == true,
					read_only_enforcement = t.read_only_enforcement,
					require_hard_readonly = t.require_hard_readonly == true,
					profile_id = t.profile_id,
					expected_model = if lc_route then lc_route.model else t.model,
					model = t.explicit_model,
					expected_thinking = if lc_route then lc_route.thinking else t.thinking,
					thinking = t.explicit_thinking,
					auto_fallback_enabled = if lc_route
						then lc_route.auto_fallback_enabled
						else t.auto_fallback_enabled,
					auto_chain = if lc_route then lc_route.auto_chain else t.auto_chain,
					effective_mcp_policy = if lc_route then lc_route.effective_mcp_policy else t.effective_mcp_policy,
					task_type = t.task_type,
					review_of = t.review_of,
					verify_of = t.verify_of,
					rework_of = t.rework_of,
				}, reopen_cands, excluded_refs)
			end

			local did_reuse = false
			local did_reopen = false
			local reopened_from: policy.ReopenRef? = nil
			local sid
			if explicit_resume ~= nil then
				local rsel = run_reopen_select()
				if not rsel.reopen or type(rsel.sid) ~= "string" then
					reopen_fallback_reason = rsel.reason or "resume_of 指定的历史任务不可原地续聊"
					tr.reopen_fallback_reason = reopen_fallback_reason
					t.reopen_fallback_reason = reopen_fallback_reason
					error(reopen_fallback_reason, 0)
				end
				local sid_key = t.bot .. "\0" .. rsel.sid
				if batch_reserved_sids[sid_key] then
					reopen_fallback_reason = "同一批次不能将多个任务续聊到同一个会话 sid"
					tr.reopen_fallback_reason = reopen_fallback_reason
					t.reopen_fallback_reason = reopen_fallback_reason
					error(reopen_fallback_reason, 0)
				end
				batch_reserved_sids[sid_key] = true
				local t_reopen = table.clone(t)
				t_reopen.reopen_sid = rsel.sid
				t_reopen.reopened = true
				t_reopen.reopened_from = rsel.reopened_from
				tr.reopen_sid = rsel.sid
				local ok_reopen, res_sid = pcall(
					function() return ctx.start(run_cx, t_reopen, make_prompt(false, true), request.anchor, tr, lc) end
				)
				if not ok_reopen then
					if not tr.attempted then
						batch_reserved_sids[sid_key] = nil
						tr.reopen_sid = nil
						reopen_fallback_reason = tostring(res_sid)
						tr.reopen_fallback_reason = reopen_fallback_reason
						t.reopen_fallback_reason = reopen_fallback_reason
					end
					error(res_sid, 0)
				end
				did_reopen = true
				reopened_from = rsel.reopened_from
				sid = res_sid
			elseif selected_pane ~= nil then
				local t_try = table.clone(t)
				t_try.reuse_pane = selected_pane
				local ok_reuse, res_sid = pcall(
					function() return ctx.start(run_cx, t_try, make_prompt(true, false), request.anchor, tr, lc) end
				)
				if ok_reuse then
					did_reuse = true
					sid = res_sid
				elseif auto_reuse and not tr.attempted then
					batch_reserved[selected_pane] = nil
					tr.pane = nil
					fallback_reason = tostring(res_sid)
					t.reuse_pane = nil
					did_reuse = false
				else
					error(res_sid, 0)
				end
			end

			if not did_reuse and not did_reopen then
				-- 2nd-level fallback: auto reopen closed session ONLY for rework_of / verify_of.
				-- Independent review_of first round NEVER auto-reopens.
				if policy.is_review_isolation(t) then
					reopen_fallback_reason = "独立审查首轮不自动续聊（保持干净独立上下文）"
				elseif t.rework_of ~= nil or t.verify_of ~= nil then
					local rsel = run_reopen_select()
					if rsel.reopen and type(rsel.sid) == "string" then
						local sid_key = t.bot .. "\0" .. rsel.sid
						if batch_reserved_sids[sid_key] then
							reopen_fallback_reason = "目标历史会话 sid 已被同批其他任务占用"
						else
							batch_reserved_sids[sid_key] = true
							local t_reopen = table.clone(t)
							t_reopen.reopen_sid = rsel.sid
							t_reopen.reopened = true
							t_reopen.reopened_from = rsel.reopened_from
							tr.reopen_sid = rsel.sid
							local ok_reopen, res_sid = pcall(
								function()
									return ctx.start(run_cx, t_reopen, make_prompt(false, true), request.anchor, tr, lc)
								end
							)
							if ok_reopen then
								did_reopen = true
								reopened_from = rsel.reopened_from
								reopen_fallback_reason = nil
								sid = res_sid
							elseif not tr.attempted then
								batch_reserved_sids[sid_key] = nil
								tr.reopen_sid = nil
								tr.pane = nil
								reopen_fallback_reason = tostring(res_sid)
							else
								error(res_sid, 0)
							end
						end
					elseif type(rsel.reason) == "string" and rsel.reason ~= "" then
						reopen_fallback_reason = rsel.reason
					end
				end
				if not did_reopen then sid = ctx.start(run_cx, t, make_prompt(false, false), request.anchor, tr, lc) end
			end

			tr.reused = did_reuse
			tr.reopened = did_reopen
			tr.reopened_from = reopened_from
			tr.reuse_fallback_reason = fallback_reason
			tr.reopen_fallback_reason = reopen_fallback_reason
			tr.sid = sid
			t.reused = did_reuse
			t.reopened = did_reopen
			t.reopened_from = reopened_from
			t.reuse_fallback_reason = fallback_reason
			t.reopen_fallback_reason = reopen_fallback_reason
			t.pane = tr.pane
			tracks[tr.pane] = tr
			local start_patch: any = {
				state = "working",
				done = false,
				sid = sid,
				started_at = os.time(),
				reused = did_reuse,
				reopened = did_reopen,
			}
			if reopened_from then start_patch.reopened_from = reopened_from end
			if fallback_reason then start_patch.reuse_fallback_reason = fallback_reason end
			if reopen_fallback_reason then start_patch.reopen_fallback_reason = reopen_fallback_reason end
			if did_reuse and selected_pane ~= nil then start_patch.reuse_pane = selected_pane end
			if #reuse_hints > 0 then
				t.reusable_pane_hint = reuse_hints[1].pane
				t.reuse_candidates = tern.json.array(reuse_hints)
				start_patch.reusable_pane_hint = reuse_hints[1].pane
				start_patch.reuse_candidates = tern.json.array(reuse_hints)
			end
			transition(tr, start_patch)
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
				read_only_intent = t.read_only_intent == true,
				task_type = t.task_type,
				version = t.version,
				review_of = t.review_of,
				verify_of = t.verify_of,
				requires_runtime_test = t.requires_runtime_test == true,
				auto_fallback_enabled = t.auto_fallback_enabled == true,
				reused = false,
				reopened = false,
				reopened_from = nil,
				reuse_fallback_reason = nil,
				reopen_fallback_reason = nil,
				model_chain = {},
				host_observed_models = {},
				host_init_model = nil,
				fallback_used = false,
				delivery_rev = 0,
				ack = function(item, ack_cx) ack(i, item, ack_cx) end,
			}
			if needs_blocker_scan(t) then
				-- Layer 2: slice blocker scans across tern.timer ticks so large .jobs/ dirs never hit the 50ms await limit.
				local scan: BlockerScanState? = nil
				local scan_initialized = false
				local settled = false
				local function step(now_cx: any, is_timer: boolean)
					if settled then return end
					local ok, why = pcall(function()
						validate_launch_context(now_cx)
						local deadline = if is_timer
							then os.clock() + BLOCKER_SCAN_BATCH_BUDGET_SEC
							else sync_scan_deadline
						if not scan_initialized then
							if os.clock() >= deadline then return false end
							scan_initialized = true
							scan = new_blocker_scan(t, id)
						end
						if scan then
							local processed = 0
							local listed = scan.listed
							while scan.cursor <= #listed do
								if processed >= BLOCKER_SCAN_BATCH_FILES or os.clock() >= deadline then return false end
								local name = listed[scan.cursor]
								scan.cursor += 1
								if scan_blocker_entry(scan, name) then
									processed += 1
								end
							end
						end
						local note = if scan
							then format_open_blockers_list(finalize_blocker_scan(scan.candidates))
							else ""
						settled = true
						start_task(i, t, tr, now_cx, note)
						return true
					end)
					if not ok then
						settled = true
						record_launch_failure(tr, t, why)
						if is_timer and now_cx then ctx.sync(now_cx) end
						return
					end
					if why == true then
						if is_timer and now_cx then ctx.sync(now_cx) end
						return
					end
					local scheduled, sched_err = pcall(tern.timer, 1, function(next_cx: any) step(next_cx, true) end)
					if not scheduled then
						settled = true
						record_launch_failure(tr, t, "无法调度阻塞扫描分批任务：" .. tostring(sched_err))
						if is_timer and now_cx then ctx.sync(now_cx) end
					end
				end
				step(active, false)
			else
				local ok, why = pcall(function() start_task(i, t, tr, active, "") end)
				if not ok then record_launch_failure(tr, t, why) end
			end
		end
		if active then ctx.sync(active) end
	end)
end

return jobs
