--!strict
-- Read-only, in-memory view of ~/bots/.jobs. This module never starts agents or edits records.
local ARCHIVE_KEY = "team_task_archive"
local tf = require("./textfield")
local delivery = require("./delivery")
local policy = require("./team_policy")
local matters = require("./matters")

local M = {}
M.PAGE_SIZE = 12
M.STATES = { "working", "waiting_input", "failed", "timeout", "lost", "succeeded" }
M.ACTIONS = { jump = true, interrupt = true, resume = true, retry = true }
local MAX_JOB_BYTES = 16 * 1024 * 1024
local RAW_SIG_MAX_BYTES = 256 * 1024
local DAY_SECONDS = 86400

local function root(): string return (tern.getenv("HOME") or "") .. "/bots/.jobs" end

local function text(value: any): string return if type(value) == "string" and value ~= "" then value else "未知" end

local function optional_text(value: any): string? return if type(value) == "string" and value ~= "" then value else nil end

local function timestamp(value: any): number?
	local n = tonumber(value)
	return if n and n > 0 then n else nil
end

function M.stamp(value: any): string
	local n = timestamp(value)
	if not n then return "时间未知" end
	-- Both epoch seconds and milliseconds have existed in local records.
	if n > 100000000000 then n = math.floor(n / 1000) end
	return os.date("%Y-%m-%d %H:%M", math.floor(n)) :: string
end

function M.duration(started: any, updated: any): string
	local first, last = timestamp(started), timestamp(updated)
	if not first or not last then return "耗时未知" end
	if first > 100000000000 then first = math.floor(first / 1000) end
	if last > 100000000000 then last = math.floor(last / 1000) end
	local seconds = math.max(0, math.floor(last - first))
	if seconds < 60 then return tostring(seconds) .. " 秒" end
	if seconds < 3600 then return tostring(math.floor(seconds / 60)) .. " 分钟" end
	return string.format("%d 小时 %02d 分", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

local function non_blank(value: any): string?
	if type(value) ~= "string" then return nil end
	return if string.find(value, "%S") then value else nil
end

function M.row_text(row: any): string
	if type(row) ~= "table" then return "尚无回复" end
	return non_blank(row.error) or non_blank(row.reply) or "尚无回复"
end

function M.one_line(value: any, max_chars: number?): string
	if type(value) ~= "string" then return "尚无回复" end
	local collapsed = string.gsub(value, "%s+", " ")
	local flat = string.match(collapsed, "^%s*(.-)%s*$") or ""
	if flat == "" then return "尚无回复" end
	local limit = if max_chars and max_chars > 0 then math.floor(max_chars) else nil
	if not limit then return flat end
	local len = utf8.len(flat)
	if len then
		if len <= limit then return flat end
		local cut = utf8.offset(flat, limit + 1)
		if cut then return string.sub(flat, 1, cut - 1) .. "…" end
		return flat
	end
	if #flat <= limit then return flat end
	return string.sub(flat, 1, limit) .. "…"
end

local function canonical_state(raw: any, done: any): string
	if raw == "idle" or raw == "done" then return if done == true then "succeeded" else "unknown" end
	if raw == "exited" or raw == "closed" then return "lost" end
	if raw == "error" then return "failed" end
	if raw == "queued" then return "queued" end
	if raw == "cancelled" then return "timeout" end
	if type(raw) == "string" and table.find(M.STATES, raw) then return raw end
	return "unknown"
end

function M.archive_days(s: any): number
	local d = s.tasks or s
	local raw: any = nil
	local ok = pcall(function() raw = tern.kv.get("team_archive_days") end)
	if not ok then return d.archive_days or 30 end
	if raw == nil then return 30 end
	local n = tonumber(raw)
	if not n or n ~= n or n < 0 then return d.archive_days or 30 end
	return math.min(36500, math.floor(n))
end

local function archived(raw: any, now: number, days: number): boolean
	if days == 0 then return false end
	if raw.explicit_archive or raw.archived_at ~= nil then return true end
	if raw.done ~= true then return false end
	local stamp = timestamp(raw.updated_at) or timestamp(raw.created_at)
	if not stamp then return false end
	if stamp > 100000000000 then stamp = math.floor(stamp / 1000) end
	local current = if now > 100000000000 then math.floor(now / 1000) else now
	return stamp < current - days * DAY_SECONDS
end

-- Missing timestamps sort last; ties use stable serialized identity ascending for UI list pagination.
local function newer(a: any, b: any): boolean
	local at, bt = a.sort_at or 0, b.sort_at or 0
	if at ~= bt then return at > bt end
	if a.job_id ~= b.job_id then return a.job_id < b.job_id end
	return a.index < b.index
end

-- Canonical superseding order (matches lib/job_store.py `_task_sort_key`, descending: larger is newer):
-- (1) timestamp (updated_at / job.updated_at / created_at), missing timestamps sort last (0);
-- (2) job_id (ASCII/byte lexicographic descending — larger job_id is newer);
-- (3) index (task index within job descending — larger index is newer).
-- Note: per-task delivery_rev/attempt is intentionally NOT used for cross-task ordering
-- (an older blocked review with 2 revisions must not outrank a newer review with 1 revision);
-- cross-version replacement is handled explicitly by rework_of lineage.
local function review_newer(a: any, b: any): boolean
	local at, bt = a.sort_at or 0, b.sort_at or 0
	if at ~= bt then return at > bt end
	if a.job_id ~= b.job_id then return a.job_id > b.job_id end
	return a.index > b.index
end

local function normalize(raw: any, source: string, mtime: any, size: any): any?
	if type(raw) ~= "table" then return nil end
	local id = if type(raw.job_id) == "string" and string.match(raw.job_id, "^[A-Za-z0-9_%-]+$")
		then raw.job_id
		else string.match(source, "^([A-Za-z0-9_%-]+)%.json$") :: any
	if not id or type(raw.tasks) ~= "table" then return nil end
	local job: any = {
		job_id = id,
		dispatcher = text(raw.dispatcher),
		window = if type(raw.window) == "string" then raw.window else nil,
		session = if type(raw.session) == "string" or type(raw.session) == "number" then tostring(raw.session) else nil,
		created_at = timestamp(raw.created_at),
		updated_at = timestamp(raw.updated_at),
		done = raw.done == true,
		explicit_archive = raw.archived == true,
		completed = 0,
		archived_at = timestamp(raw.archived_at),
		source = source,
	}
	job.rows = {}
	local all_done = true
	for i, task in raw.tasks do
		if type(task) == "table" then
			local state = canonical_state(task.state, if task.done == nil then raw.done else task.done)
			if
				(state == "succeeded" or state == "unknown")
				and type(task.error) == "string"
				and string.find(task.error, "%S")
			then
				state = "failed"
			end
			-- Older launches could fail after opening a pane but before recording its ID.
			if state == "failed" and task.can_retry == true and not task.pane and task.not_started ~= true then
				state = "lost"
			end
			local done = if type(task.done) == "boolean"
				then task.done
				else state ~= "working" and state ~= "waiting_input" and state ~= "queued" and state ~= "unknown"
			if not done then
				all_done = false
			else
				job.completed += 1
			end
			local updated = timestamp(task.updated_at) or timestamp(raw.updated_at) or timestamp(raw.created_at)
			local started = timestamp(task.started_at) or timestamp(raw.created_at)
			local parsed_rcpt = delivery.parse_receipt(task)
			local rev_ref: any = nil
			if type(task.review_of) == "table" and type(task.review_of.job_id) == "string" then
				rev_ref = {
					job_id = task.review_of.job_id,
					index = tonumber(task.review_of.index) or 1,
					version = optional_text(task.review_of.version),
				}
			end
			local rwk_ref: any = nil
			if type(task.rework_of) == "table" and type(task.rework_of.job_id) == "string" then
				rwk_ref = {
					job_id = task.rework_of.job_id,
					index = tonumber(task.rework_of.index) or 1,
					version = optional_text(task.rework_of.version),
				}
			end
			local ver_ref: any = nil
			if type(task.verify_of) == "table" and type(task.verify_of.job_id) == "string" then
				ver_ref = {
					job_id = task.verify_of.job_id,
					index = tonumber(task.verify_of.index) or 1,
					version = optional_text(task.verify_of.version),
					attempt = tonumber(task.verify_of.attempt),
				}
			end
			local model_chain: { string }? = nil
			if type(task.model_chain) == "table" then
				local mc: { string } = {}
				for _, m in task.model_chain do
					if type(m) == "string" and m ~= "" then table.insert(mc, m) end
				end
				if #mc > 0 then model_chain = mc end
			end
			local d_history: { any } = {}
			if type(task.delivery_history) == "table" then
				for _, h in task.delivery_history do
					if type(h) == "table" then table.insert(d_history, h) end
				end
			end
			local ro_intent = task.read_only_intent == true or task.readOnly == true or task.read_only == true
			local ro_enforce = optional_text(task.read_only_enforcement)
				or (if task.read_only == true then "tool_restricted" elseif ro_intent then "soft_only" else "none")
			local host_observed: { string }? = nil
			if type(task.host_observed_models) == "table" then
				local ho: { string } = {}
				for _, m in task.host_observed_models do
					if type(m) == "string" and m ~= "" then table.insert(ho, m) end
				end
				if #ho > 0 then host_observed = ho end
			end
			local task_type_opt = optional_text(task.task_type)
			table.insert(job.rows, {
				job = job,
				job_id = id,
				index = i,
				bot = text(task.bot),
				cwd = if type(task.cwd) == "string" and task.cwd ~= "" then task.cwd else nil,
				agent = text(task.agent),
				model = text(task.model),
				fallback_model = optional_text(task.fallback_model),
				actual_model = optional_text(task.actual_model),
				fallback_used = task.fallback_used == true,
				model_chain = model_chain,
				host_observed_models = host_observed,
				host_init_model = optional_text(task.host_init_model),
				model_evidence_source = optional_text(task.model_evidence_source),
				model_evidence_gap = optional_text(task.model_evidence_gap),
				manual_model_switch = task.manual_model_switch == true,
				recovered_mid_run = task.recovered_mid_run == true,
				profile_id = optional_text(task.profile_id),
				task_type = task_type_opt,
				version = optional_text(task.version),
				read_only = task.read_only == true,
				read_only_intent = ro_intent,
				read_only_enforcement = ro_enforce,
				require_hard_readonly = task.require_hard_readonly == true,
				review_of = rev_ref,
				rework_of = rwk_ref,
				verify_of = ver_ref,
				requires_runtime_test = task.requires_runtime_test == true or task_type_opt == "review",
				auto_fallback_enabled = task.auto_fallback_enabled == true,
				model_evidence_complete = task.model_evidence_complete,
				delivery_rev = tonumber(task.delivery_rev) or 0,
				human_accepted = task.human_accepted == true,
				started_at = started,
				updated_at = updated,
				sort_at = updated or started or 0,
				pane = if type(task.pane) == "number" then task.pane else nil,
				sid = if type(task.sid) == "string" then task.sid else nil,
				reply = if type(task.reply) == "string" then task.reply else nil,
				error = if type(task.error) == "string" then task.error else nil,
				output_file = if type(task.output_file) == "string" then task.output_file else nil,
				artifact_exists = task.artifact_exists == true,
				state = state,
				execution_label = delivery.exec_label(state),
				done = done,
				delivery = if type(task.delivery) == "table" then task.delivery else nil,
				delivery_receipt = parsed_rcpt,
				delivery_status = parsed_rcpt.status,
				delivery_label = parsed_rcpt.label,
				delivery_error = parsed_rcpt.error,
				delivery_history = d_history,
				retry_of = if type(raw.retry_of) == "table"
					then text(raw.retry_of.job_id) .. " #" .. tostring(raw.retry_of.index)
					else optional_text(task.retry_of),
				retry_of_ref = if type(raw.retry_of) == "table"
						and type(raw.retry_of.job_id) == "string"
						and tonumber(raw.retry_of.index)
					then { job_id = raw.retry_of.job_id, index = math.floor(tonumber(raw.retry_of.index) :: number) }
					else nil,
				diff_scope = optional_text(task.diff_scope),
				diff_ref = optional_text(task.diff_ref),
				commit = optional_text(task.commit),
				diff = matters.diff_attribution(task),
				can_retry = state == "failed" and task.can_retry == true,
			})
		end
	end
	job.done = job.done or all_done
	job.updated_at = job.updated_at or timestamp(raw.created_at)
	job.sort_at = job.updated_at or job.created_at or 0
	return { job = job, mtime = timestamp(mtime) or 0, size = tonumber(size) or 0 }
end

local function raw_signature(raw: string): string?
	local len = #raw
	if len > RAW_SIG_MAX_BYTES then return nil end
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

local function same_overrides(a: any, b: any): boolean
	if a == b then return true end
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	for k, v in a do
		if b[k] ~= v then return false end
	end
	for k in b do
		if a[k] == nil then return false end
	end
	return true
end

local function archive_expires_at(job: any, days: number): number?
	if days <= 0 or job.explicit_archive or job.archived_at ~= nil or job.done ~= true then return nil end
	local stamp = timestamp(job.updated_at) or timestamp(job.created_at)
	if not stamp then return nil end
	if stamp > 100000000000 then stamp = math.floor(stamp / 1000) end
	return math.floor(stamp + days * DAY_SECONDS) + 1
end

local function next_time_expiry(rows: { any }?, time_filter: string?, epoch: number): number?
	local span = if time_filter == "day" then DAY_SECONDS elseif time_filter == "week" then 7 * DAY_SECONDS else nil
	if not span or not rows then return nil end
	local cutoff = epoch - span
	local min_expire: number? = nil
	for _, row in rows do
		local started = row.started_at
		if type(started) == "number" and started >= cutoff then
			local exp = math.floor(started + span) + 1
			if min_expire == nil or exp < min_expire then min_expire = exp end
		end
	end
	return min_expire
end

local function load(filename: string, known: any, now: number, force_reread: boolean?): (any, string?, boolean)
	local path = root() .. "/" .. filename
	local changed = false
	local ok, entry: any = pcall(function()
		-- Optional metadata API: never cache running records without a file version.
		-- Older hosts expose no stat, so completed records are revalidated at most every 30s.
		local fs: any = tern.fs
		local stat: any = fs.stat
		local info = if type(stat) == "function" then (stat :: any)(path) else nil
		local mtime = if info then (timestamp(info.mtime) or 0) else 0
		local size = if info then (tonumber(info.size) or 0) else 0
		if not force_reread and known and info and known.checked_at and known.mtime == mtime and known.size == size then
			return known
		end
		if
			not force_reread
			and known
			and not info
			and known.job.done
			and known.checked_at
			and now - known.checked_at < 30000
		then
			return known
		end
		local raw = tern.fs.read(path, MAX_JOB_BYTES + 1)
		if #raw > MAX_JOB_BYTES then error("记录超过 16 MiB", 0) end
		local sig = raw_signature(raw)
		if not force_reread and known and sig ~= nil and known.raw_sig == sig then
			known.mtime = mtime
			known.size = size
			known.checked_at = now
			return known
		end
		local decoded = tern.json.decode(raw)
		local parsed = normalize(decoded, filename, info and info.mtime, info and info.size)
		if parsed then
			parsed.checked_at = now
			parsed.raw_sig = sig
			changed = true
		end
		return parsed
	end)
	if not ok then
		local msg = string.gsub(tostring(entry), "\nstack traceback:.*$", "")
		return nil, filename .. "：" .. msg, false
	end
	if not entry then return nil, nil, false end
	return entry, nil, changed
end

-- A single KV write covers the confirmed set. Absence follows the automatic
-- rule; false keeps an explicitly restored old row visible despite its age.
local function read_overrides(): any?
	local ok, data = pcall(tern.kv.get, ARCHIVE_KEY)
	if not ok or (data ~= nil and type(data) ~= "table") then return nil end
	return data or {}
end

local function apply_archive(row: any, overrides: any)
	local manual = overrides[row.key]
	row.eligible = row.done
		and (row.state == "succeeded" or row.state == "failed" or row.state == "lost" or row.state == "timeout")
	row.resolved = row.done and (row.state == "succeeded" or row.state == "failed")
	row.archived = row.eligible and (if type(manual) == "boolean" then manual else row.job.archived)
end

local function recompute_archive(d: any, epoch: number, days: number): (boolean, number?)
	local overrides = d.overrides or {}
	local any_changed = false
	local next_exp: number? = nil
	if d.jobs then
		for _, job in d.jobs do
			local next_arch = archived(job, epoch, days)
			if job.archived ~= next_arch then
				job.archived = next_arch
				any_changed = true
			end
			if not next_arch then
				local exp = archive_expires_at(job, days)
				if exp and (next_exp == nil or exp < next_exp) then next_exp = exp end
			end
		end
	end
	if d.rows then
		for _, row in d.rows do
			local prev_arch = row.archived
			apply_archive(row, overrides)
			if row.archived ~= prev_arch then any_changed = true end
		end
	end
	return any_changed, next_exp
end

-- Listing is necessary to detect new/deleted files; stat/read only visits new or changed JSON files.
function M.refresh(s: any): boolean
	local d = s.tasks or s
	local force_refresh = d.force_refresh == true
	d.force_refresh = nil
	d.rows, d.jobs, d.by_key = d.rows or {}, d.jobs or {}, d.by_key or {}
	local files: { string } = {}
	local dir_ok, listed: any = pcall(tern.fs.list, root())
	local errors = {}
	if dir_ok then
		for _, name in listed do
			if string.match(name, "^[A-Za-z0-9_%-]+%.json$") and not name:match("%-pi%-%d+%.json$") then
				table.insert(files, name)
			end
		end
		table.sort(files)
	else
		local msg = if d.loaded
			then "无法读取任务目录：" .. tostring(listed)
			else "暂无任务记录，或任务目录不可读。"
		local next_err = if d.rows and #d.rows > 0 then msg else d.error
		if not force_refresh and d.loaded and d.load_error == msg and d.error == next_err then return false end
		d.load_error = msg
		d.loaded = true
		if d.rows and #d.rows > 0 then d.error = msg end
		return true
	end
	local had_load_error = d.load_error ~= nil
	d.load_error = nil
	local seen = {}
	local overrides = read_overrides()
	local overrides_changed = false
	if not overrides then
		table.insert(errors, "无法读取手动归档标记，暂时不能批量操作。")
	else
		overrides_changed = d.overrides == nil or not same_overrides(d.overrides, overrides)
		d.overrides = overrides
	end
	local days = M.archive_days(s)
	local epoch = os.time()
	local now = if type((tern :: any).now) == "function" then (tern :: any).now() else os.time() * 1000
	local any_entry_changed = false
	for _, name in files do
		seen[name] = true
		local entry: any, problem, entry_changed = load(name, d.cache and d.cache[name], now, force_refresh)
		if entry then
			d.cache = d.cache or {}
			d.cache[name] = entry
			if entry_changed then any_entry_changed = true end
		elseif problem then
			-- Keep the last valid snapshot; a partial write is not proof that a job disappeared.
			if d.cache and d.cache[name] then
				table.insert(errors, problem .. "（暂时保留上次有效记录）")
			else
				table.insert(errors, problem)
			end
		end
	end
	local removed = false
	if d.cache then
		for name in d.cache do
			if not seen[name] then
				d.cache[name] = nil
				removed = true
			end
		end
	end

	local next_error = if #errors > 0 then table.concat(errors, "\n") else nil
	local error_changed = next_error ~= d.error
	local jobs_changed = force_refresh or not d.loaded or had_load_error or any_entry_changed or removed
	local days_changed = d.last_archive_days ~= days
	local archive_clock_changed = days > 0
		and (
			(d.last_archive_epoch ~= nil and epoch < d.last_archive_epoch)
			or (d.next_archive_at ~= nil and epoch >= d.next_archive_at)
		)

	d.matters = d.matters or matters.init()
	local f_time = if d.filters then d.filters.time else "all"
	local function check_time_filter(): boolean
		if f_time == "day" or f_time == "week" then
			if d.last_time_filter ~= f_time or d.last_time_epoch == nil then
				d.last_time_filter = f_time
				d.last_time_epoch = epoch
				d.next_time_expire_at = next_time_expiry(d.rows, f_time, epoch)
				return false
			end
			local expired = epoch < d.last_time_epoch
				or (d.next_time_expire_at ~= nil and epoch >= d.next_time_expire_at)
			d.last_time_epoch = epoch
			if expired then
				d.now = epoch
				d.next_time_expire_at = next_time_expiry(d.rows, f_time, epoch)
				local sel = d.selected and d.by_key[d.selected]
				if sel and not M.matches(d, sel) then d.selected = nil end
				return true
			end
			return false
		end
		d.last_time_filter = f_time
		d.last_time_epoch = epoch
		d.next_time_expire_at = nil
		return false
	end

	if not jobs_changed then
		if overrides_changed or days_changed or archive_clock_changed then
			local archive_changed, next_exp = recompute_archive(d, epoch, days)
			d.next_archive_at = next_exp
			d.last_archive_days = days
			d.last_archive_epoch = epoch
			d.now = epoch
			d.error = next_error
			local sel = d.selected and d.by_key[d.selected]
			if sel and not M.matches(d, sel) then d.selected = nil end
			local time_changed = check_time_filter()
			local matters_changed = matters.refresh(d.matters, d.by_key, false)
			return overrides_changed
				or days_changed
				or archive_changed
				or error_changed
				or matters_changed
				or time_changed
		end
		d.last_archive_epoch = epoch
		d.error = next_error
		local time_changed = check_time_filter()
		local matters_changed = matters.refresh(d.matters, d.by_key, false)
		return error_changed or matters_changed or time_changed
	end

	d.jobs = {}
	local next_archive_at: number? = nil
	if d.cache then
		for _, entry in d.cache do
			d.jobs[entry.job.job_id] = entry.job
			local is_arch = archived(entry.job, epoch, days)
			entry.job.archived = is_arch
			if not is_arch then
				local exp = archive_expires_at(entry.job, days)
				if exp and (next_archive_at == nil or exp < next_archive_at) then next_archive_at = exp end
			end
		end
	end
	d.next_archive_at = next_archive_at
	d.last_archive_days = days
	d.last_archive_epoch = epoch
	d.now = epoch
	local any_rows, total = {}, 0
	for _, job in d.jobs do
		total += 1
		for _, row in job.rows do
			table.insert(any_rows, row)
		end
	end
	table.sort(any_rows, newer)
	d.rows, d.by_key = any_rows, {}
	local projects, dispatchers, bot_names = {}, {}, {}
	for _, row: any in any_rows do
		row.key = row.job_id .. ":" .. tostring(row.index)
		d.by_key[row.key] = row
		apply_archive(row, d.overrides or {})
		local project = M.project(row)
		projects[project or "未知"] = true
		dispatchers[row.job.dispatcher] = true
		bot_names[row.bot] = true
	end
	-- FIRST cross-check independent review / verify rows against their referenced implementation task's
	-- actual models/chain so authoritative verdict precedence runs BEFORE superseding decisions.
	for _, row: any in any_rows do
		if row.review_of and row.delivery_receipt and not row.delivery_error then
			local impl_key = row.review_of.job_id .. ":" .. tostring(row.review_of.index)
			local impl_row = d.by_key[impl_key]
			local rcpt = row.delivery_receipt
			if impl_row then
				local vres = policy.verify_review_result(row, impl_row, nil)
				if vres.status == "blocked" then
					rcpt.model_check_status = "blocked"
					rcpt.model_check_reasons = vres.reasons
					row.delivery_status = "review_blocked"
					row.delivery_label = delivery.verdict_label("review_blocked", math.max(1, rcpt.open_blocking_count))
				elseif vres.status == "unverified" then
					rcpt.model_check_status = "unverified"
					rcpt.model_check_reasons = vres.reasons
					if
						row.delivery_status == "passed"
						or row.delivery_status == "pending_verification"
						or row.delivery_status == "pending_confirm"
					then
						row.delivery_status = "unverified"
						row.delivery_label = delivery.verdict_label("unverified")
					end
				elseif vres.status == "ok" and rcpt.model_check_status == nil then
					rcpt.model_check_status = "ok"
					if type(row.delivery) == "table" and row.task_type == "review" then
						local eval_rcpt: any = table.clone(row.delivery)
						eval_rcpt.model_check = { status = "ok", reasons = vres.reasons }
						local eval_task: any = table.clone(row)
						eval_task.delivery = eval_rcpt
						local reparsed = delivery.parse_receipt(eval_task)
						if not reparsed.error then
							row.delivery_status = reparsed.status
							row.delivery_label = reparsed.label
						end
					end
				end
			end
		end
	end
	-- Mark superseded review/rework rounds while keeping old evidence fully viewable.
	-- Program-enforced rule: an unreturned, error, unverified, undetermined, mismatched, or blocker-omitting
	-- review NEVER supersedes an old blocked review.
	local function all_open_blockers_disposed(old_row: any, new_row: any): boolean
		local old_rcpt = old_row and old_row.delivery_receipt
		if not old_rcpt or type(old_rcpt.blockers) ~= "table" then return true end
		local open_ids: { string } = {}
		for _, b in old_rcpt.blockers do
			if type(b) == "table" and b.status ~= "resolved" and (b.severity == "high" or b.severity == "medium") then
				table.insert(open_ids, tostring(b.id or ""))
			end
		end
		if #open_ids == 0 then return true end
		local new_rcpt = new_row and new_row.delivery_receipt
		if not new_rcpt or type(new_rcpt.blockers) ~= "table" then return false end
		local by_id: { [string]: any } = {}
		for _, nb in new_rcpt.blockers do
			if type(nb) == "table" and type(nb.id) == "string" and nb.id ~= "" then by_id[nb.id] = nb end
		end
		for _, bid in open_ids do
			local nb = by_id[bid]
			if not nb then return false end
			if new_row.delivery_status == "review_blocked" then
				if nb.status ~= "resolved" and nb.status ~= "open" then return false end
			else
				if nb.status ~= "resolved" then return false end
			end
		end
		return true
	end
	local function valid_rework_for_blocked(src: any, rwk: any): boolean
		if not src or not rwk or not rwk.rework_of then return false end
		if src.delivery_status ~= "review_blocked" then return false end
		if rwk.task_type ~= "implement" then return false end
		if rwk.state ~= "succeeded" or rwk.done ~= true then return false end
		if not src.cwd or not rwk.cwd or rwk.cwd ~= src.cwd then return false end
		if not src.version or src.version == "" then return false end
		if not rwk.version or rwk.version == "" then return false end
		if rwk.rework_of.version ~= src.version then return false end
		if rwk.version == src.version then return false end
		return true
	end
	local function is_trusted_replacement(
		old_row: any,
		cand: any,
		expected_cwd: string?,
		expected_ver: string?,
		is_rework_ver: boolean
	): boolean
		if not old_row or not cand or cand == old_row then return false end
		if cand.task_type ~= "review" then return false end
		if cand.state ~= "succeeded" or cand.done ~= true then return false end
		if cand.delivery_error or not cand.delivery_receipt then return false end
		if not expected_cwd or cand.cwd ~= expected_cwd then return false end
		if not expected_ver or expected_ver == "" or cand.version ~= expected_ver then return false end
		local rcpt_ver = cand.delivery_receipt.version
		if not rcpt_ver or rcpt_ver ~= expected_ver then return false end
		if is_rework_ver and old_row.version and cand.version == old_row.version then return false end
		if cand.delivery_receipt.model_check_status ~= "ok" then return false end
		if
			cand.delivery_status == "undetermined"
			or cand.delivery_status == "unverified"
			or cand.delivery_status == "pending_review"
			or cand.delivery_status == "pending_confirm"
		then
			return false
		end
		if old_row.delivery_status == "review_blocked" then
			if not all_open_blockers_disposed(old_row, cand) then return false end
		end
		return true
	end
	local rework_for_review: { [string]: any } = {}
	for _, row: any in any_rows do
		if row.rework_of then
			local src_key = row.rework_of.job_id .. ":" .. tostring(row.rework_of.index)
			local src_row = d.by_key[src_key]
			if valid_rework_for_blocked(src_row, row) then
				local prev_rwk = rework_for_review[src_key]
				if not prev_rwk or review_newer(row, prev_rwk) then rework_for_review[src_key] = row end
			end
		end
	end
	local reviews_for_impl_list: { [string]: { any } } = {}
	for _, row: any in any_rows do
		if row.task_type == "review" or row.task_type == "verify" then
			row.superseded = nil
			row.superseded_by = nil
		end
		if row.review_of and row.task_type == "review" then
			local impl_key = row.review_of.job_id .. ":" .. tostring(row.review_of.index)
			local list = reviews_for_impl_list[impl_key]
			if not list then
				list = {}
				reviews_for_impl_list[impl_key] = list
			end
			table.insert(list, row)
		end
	end
	for _, list in reviews_for_impl_list do
		table.sort(list, review_newer)
	end
	for _, row: any in any_rows do
		local best_cand: any = nil
		if row.review_of and row.task_type == "review" then
			local impl_key = row.review_of.job_id .. ":" .. tostring(row.review_of.index)
			local list = reviews_for_impl_list[impl_key] or {}
			for _, cand in list do
				if
					cand ~= row
					and review_newer(cand, row)
					and is_trusted_replacement(row, cand, row.cwd, row.version, false)
				then
					best_cand = cand
					break
				end
			end
		end
		if
			(row.task_type == "review" or row.task_type == "verify" or row.task_type == nil)
			and rework_for_review[row.key]
		then
			local rwk = rework_for_review[row.key]
			local list = reviews_for_impl_list[rwk.key] or {}
			for _, cand in list do
				if is_trusted_replacement(row, cand, rwk.cwd, rwk.version, true) then
					if not best_cand or review_newer(cand, best_cand) then best_cand = cand end
					break
				end
			end
		end
		if best_cand then
			row.superseded = true
			row.superseded_by = best_cand.key
		end
	end
	-- Re-check verify rows against their linked review's current revision and superseding state.
	for _, row: any in any_rows do
		if row.task_type == "verify" then
			local rcpt = if row.delivery_receipt and not row.delivery_error then row.delivery_receipt else nil
			local vref = row.verify_of
			local rref = row.review_of
			local v_status: string? = nil
			local v_code: string? = nil
			local v_reason: string? = nil
			local v_superseded_by: string? = nil
			if not vref or not rref then
				v_status, v_reason = "unverified", "实测缺少 review_of 或 verify_of 绑定"
			else
				local rev_row = d.by_key[vref.job_id .. ":" .. tostring(vref.index)]
				local impl_row = d.by_key[rref.job_id .. ":" .. tostring(rref.index)]
				if not rev_row or not impl_row then
					v_status, v_reason = "unverified", "无法定位关联的独立复审或实现任务"
				elseif row.bot == impl_row.bot then
					v_status, v_reason = "blocked", "实测验收不能由实现者自己承担"
				elseif rev_row.cwd ~= row.cwd or impl_row.cwd ~= row.cwd then
					v_status, v_reason = "blocked", "实测项目目录与实现/复审不一致"
				elseif not row.version or rev_row.version ~= row.version or impl_row.version ~= row.version then
					v_status, v_reason = "blocked", "实测版本与实现/复审不一致"
				elseif
					not rev_row.review_of
					or rev_row.review_of.job_id ~= rref.job_id
					or rev_row.review_of.index ~= rref.index
					or rev_row.review_of.version ~= row.version
				then
					v_status, v_reason = "blocked", "关联复审与实测指向的不是同一实现任务"
				elseif vref.attempt == nil or vref.attempt ~= rev_row.delivery_rev or rev_row.delivery_rev < 1 then
					v_status, v_reason = "blocked", "verify_of.attempt 与复审当前 revision 不一致"
				elseif rev_row.superseded == true then
					local sup_by_key = rev_row.superseded_by
					local sup_row = if type(sup_by_key) == "string" then d.by_key[sup_by_key] else nil
					local sup_ver = if sup_row and type(sup_row.version) == "string" then sup_row.version else nil
					local diff_version = sup_ver ~= nil and row.version ~= nil and sup_ver ~= row.version
					local self_blocked = rcpt ~= nil
						and (
							rcpt.runtime_test_result == "failed"
							or rcpt.open_blocking_count > 0
							or rcpt.model_check_status == "blocked"
							or rcpt.raw_status == "review_blocked"
						)
					if row.superseded == true then
						-- Direct Case 2 rework targeting this verify row already passed a trusted re-review
						-- that disposed its blockers. Keep it; do not overwrite with Case 1 VERIFY_SELF_BLOCKED_ACTIVE.
						v_superseded_by = row.superseded_by
						v_status, v_code, v_reason =
							"blocked",
							"VERIFY_REVIEW_SUPERSEDED",
							"本实测已被返修后新版复审（"
								.. tostring(v_superseded_by or "新版")
								.. "）替代，旧实测证据仅作只读保留"
					elseif self_blocked and not diff_version then
						-- Same-version review replacement (Case 1) MUST NOT swallow an active verify failure/blocker.
						v_status = "blocked"
						v_code = "VERIFY_SELF_BLOCKED_ACTIVE"
						v_reason = "关联复审虽已被同版本新版复审（"
							.. tostring(sup_by_key or "新版")
							.. "）替代，但本实测仍存在未处置的阻塞/失败，保留为活跃阻塞"
					else
						v_superseded_by = sup_by_key or "新版"
						v_status, v_code, v_reason =
							"blocked",
							"VERIFY_REVIEW_SUPERSEDED",
							"关联复审已被新版复审（"
								.. tostring(v_superseded_by)
								.. "）替代，旧实测证据仅作只读保留，请重新针对新版复审发起实测"
					end
				elseif rev_row.delivery_status == "review_blocked" then
					v_status, v_reason = "blocked", "关联复审处于阻塞状态"
				elseif rev_row.delivery_status ~= "pending_verification" then
					v_status, v_reason =
						"unverified",
						"关联复审状态非可信待实测（当前：" .. tostring(rev_row.delivery_status) .. "）"
				end
			end
			if v_code == "VERIFY_REVIEW_SUPERSEDED" then
				row.superseded = true
				row.superseded_by = v_superseded_by
				if rcpt then
					rcpt.verify_check_status = "blocked"
					if v_reason then rcpt.verify_check_reasons = { v_reason } end
					if
						row.delivery_status == "passed"
						or row.delivery_status == "pending_verification"
						or row.delivery_status == "pending_confirm"
					then
						row.delivery_status = "unverified"
						row.delivery_label = delivery.verdict_label("unverified")
					end
				end
			elseif rcpt and v_status == "blocked" then
				rcpt.verify_check_status = "blocked"
				if v_reason then rcpt.verify_check_reasons = { v_reason } end
				row.delivery_status = "review_blocked"
				row.delivery_label = delivery.verdict_label("review_blocked", math.max(1, rcpt.open_blocking_count))
			elseif rcpt and v_status == "unverified" then
				rcpt.verify_check_status = "unverified"
				if v_reason then rcpt.verify_check_reasons = { v_reason } end
				if
					row.delivery_status == "passed"
					or row.delivery_status == "pending_verification"
					or row.delivery_status == "pending_confirm"
				then
					row.delivery_status = "unverified"
					row.delivery_label = delivery.verdict_label("unverified")
				end
			elseif rcpt and v_status == nil and rcpt.verify_check_status == nil then
				rcpt.verify_check_status = "ok"
				if type(row.delivery) == "table" then
					local eval_rcpt: any = table.clone(row.delivery)
					eval_rcpt.verify_check = { status = "ok" }
					if rcpt.model_check_status then
						eval_rcpt.model_check = { status = rcpt.model_check_status, reasons = rcpt.model_check_reasons }
					end
					local eval_task: any = table.clone(row)
					eval_task.delivery = eval_rcpt
					local reparsed = delivery.parse_receipt(eval_task)
					if not reparsed.error then
						row.delivery_status = reparsed.status
						row.delivery_label = reparsed.label
					end
				end
			end
		end
	end
	d.options, d.total = { project = projects, dispatcher = dispatchers, bot = bot_names }, total
	d.loaded, d.error = true, next_error
	d.matters = d.matters or matters.init()
	matters.refresh(d.matters, d.by_key, force_refresh or nil)
	d.last_time_filter = f_time
	d.last_time_epoch = epoch
	d.next_time_expire_at = next_time_expiry(d.rows, f_time, epoch)
	local selected = d.selected and d.by_key[d.selected]
	if selected and not M.matches(d, selected) then d.selected = nil end
	return true
end

function M.project(row: any): string?
	if not row.cwd then return nil end
	return row.cwd
end

function M.matches_except_state(d: any, row: any): boolean
	local f = d.filters
	if f.project ~= "all" and (M.project(row) or "未知") ~= f.project then return false end
	if f.dispatcher ~= "all" and row.job.dispatcher ~= f.dispatcher then return false end
	if f.bot ~= "all" and row.bot ~= f.bot then return false end
	if f.time == "day" and (not row.started_at or row.started_at < (d.now or os.time()) - DAY_SECONDS) then
		return false
	end
	if f.time == "week" and (not row.started_at or row.started_at < (d.now or os.time()) - 7 * DAY_SECONDS) then
		return false
	end
	if f.archive == "active" and row.archived then return false end
	if f.archive == "archived" and not row.archived then return false end
	return true
end

function M.matches(d: any, row: any): boolean
	if not M.matches_except_state(d, row) then return false end
	return d.filters.state == "all" or row.state == d.filters.state
end

-- Computes exact facet counts respecting all non-state filters (project/dispatcher/bot/time/archive),
-- sharing the exact same state predicate used when clicking a facet chip or dropdown option.
function M.facet_counts(s: any): {
	all: number,
	queued: number,
	working: number,
	waiting_input: number,
	failed: number,
	timeout: number,
	lost: number,
	succeeded: number,
	unknown: number,
	abnormal: number,
}
	local d = s.tasks or s
	d.now = os.time()
	local counts = {
		all = 0,
		queued = 0,
		working = 0,
		waiting_input = 0,
		failed = 0,
		timeout = 0,
		lost = 0,
		succeeded = 0,
		unknown = 0,
		abnormal = 0,
	}
	for _, row in (d.rows or {}) do
		if M.matches_except_state(d, row) then
			counts.all += 1
			local st = row.state
			if st == "queued" then
				counts.queued += 1
			elseif st == "working" then
				counts.working += 1
			elseif st == "waiting_input" then
				counts.waiting_input += 1
			elseif st == "failed" then
				counts.failed += 1
			elseif st == "timeout" then
				counts.timeout += 1
			elseif st == "lost" then
				counts.lost += 1
			elseif st == "succeeded" then
				counts.succeeded += 1
			else
				counts.unknown += 1
			end
		end
	end
	counts.abnormal = counts.timeout + counts.lost
	return counts
end

function M.visible(s: any): { any }
	local d = s.tasks or s
	d.now = os.time()
	local rows = {}
	for _, row in d.rows do
		if M.matches(d, row) then table.insert(rows, row) end
	end
	d.filtered = rows
	d.pages = math.max(1, math.ceil(#rows / M.PAGE_SIZE))
	d.page = math.max(1, math.min(d.page or 1, d.pages))
	return rows
end

function M.page_rows(s: any): { any }
	local d = s.tasks or s
	local all = M.visible(s)
	local out = {}
	for i = (d.page - 1) * M.PAGE_SIZE + 1, math.min(d.page * M.PAGE_SIZE, #all) do
		table.insert(out, all[i])
	end
	return out
end

function M.selected(s: any): any?
	local d = s.tasks or s
	return if d.selected then d.by_key[d.selected] else nil
end

function M.locate(s: any, job_id: any, index: any): any?
	local d = s.tasks or s
	if type(job_id) ~= "string" or type(index) ~= "number" or index < 1 or index % 1 ~= 0 then return nil end
	return d.by_key[job_id .. ":" .. tostring(index)]
end

local function stale_error(d: any, message: string)
	d.error = message
	d.action_pending = false
	return true
end

local function confirmed_run(s: any, dispatch_window: any, row: any, action: string, prompt: string?)
	local d = s.tasks or s
	d.action_pending = row.key
	local ok, sent = pcall(dispatch_window, s, {
		op = "task_action",
		action = action,
		job_id = row.job_id,
		index = row.index,
		prompt = prompt,
		use_fallback = if action == "retry" and d.use_fallback then true else nil,
	})
	d.action_pending = nil
	if not ok or sent == false then
		d.error = "未能提交任务操作：" .. tostring(sent)
	else
		d.error = nil
	end
	return true
end

-- Every task operation goes through the host's confirmation UI. No action is dispatched here
-- until that UI calls the closure; retry additionally requires a fresh non-empty instruction.
local function confirm_task(s: any, dispatch_window: any, confirm_action: any, row: any, action: string)
	if type(confirm_action) ~= "function" then
		return stale_error(s.tasks or s, "任务操作需要确认界面，请集成 confirm_action。")
	end
	local d = s.tasks or s
	if d.action_pending then return true end
	local title, detail, label = "", "", ""
	if action == "jump" then
		title, label = "跳转到任务分块？", "跳转"
		detail = "将在对应窗口定位 " .. row.bot .. " 的任务 #" .. tostring(row.index) .. "。"
	elseif action == "interrupt" then
		title, label = "中断这个任务？", "中断任务"
		detail = "将向 "
			.. row.bot
			.. " 的任务发送中断。未保存的工作可能停止；不会删除任务记录或交付物。"
	elseif action == "resume" then
		title, label = "恢复这个会话？", "恢复会话"
		detail =
			"将按任务记录中的 Agent 和会话能力尝试恢复。原分块已关闭时可能无法恢复，结果以窗口提示为准。"
	else
		title, label = "重试这个失败任务？", "填写新指令"
		detail = "将创建关联旧任务的新任务，不会重发原指令或重复成功项。"
	end
	local confirm: any = confirm_action
	confirm(s, title, detail, label, function()
		local current = M.locate(s, row.job_id, row.index)
		if not current or current ~= row then
			stale_error(d, "任务记录已更新，请刷新后重新选择操作。")
			return
		end
		if action == "jump" then
			if not row.pane or (row.state ~= "working" and row.state ~= "waiting_input") then
				stale_error(d, "任务已不在运行或待确认状态，或缺少分块编号，无法跳转。")
				return
			end
		elseif action == "interrupt" then
			if row.state ~= "working" and row.state ~= "waiting_input" then
				stale_error(d, "任务已不在运行或待确认状态，未发送中断。")
				return
			end
		elseif action == "resume" then
			if not row.sid and not row.job.session then
				stale_error(d, "旧记录没有会话编号，无法恢复。请先联系集成方核对记录。")
				return
			end
		elseif action == "retry" then
			if not row.can_retry then
				stale_error(d, "仅失败且明确允许重试的任务可重试。未派发新任务。")
				return
			end
			-- This second prompt is deliberately not pre-populated from a stored original prompt.
			d.retry_prompt = tf.new("")
			d.use_fallback = false
			d.fallback_model = row.fallback_model
			d.retry_target = row.key
			return
		end
		confirmed_run(s, dispatch_window, row, action)
	end)
	return true
end

local function filter_event(d: any, kind: string, value: any): boolean
	local filters = d.filters
	local allowed: any = {
		project = true,
		dispatcher = true,
		bot = true,
		archive = { all = true, active = true, archived = true },
		time = { all = true, day = true, week = true },
		state = {
			all = true,
			queued = true,
			unknown = true,
			working = true,
			waiting_input = true,
			failed = true,
			timeout = true,
			lost = true,
			succeeded = true,
		},
	}
	if type(value) ~= "string" or not allowed[kind] then return false end
	if type(allowed[kind]) == "table" and not allowed[kind][value] then return false end
	if
		(kind == "project" or kind == "dispatcher" or kind == "bot")
		and value ~= "all"
		and not d.options[kind][value]
	then
		return false
	end
	if filters[kind] ~= value and d.checked then d.checked = {} end
	filters[kind] = value
	d.page = 1
	return true
end

local function confirm_archive(s: any, archive: boolean, all: boolean, confirm: any): boolean
	local d = s.tasks or s
	local scope = if all then "当前筛选结果（含所有页）" else "勾选任务"
	local label = if archive then "归档" else "取消归档"
	local targets, skipped = {}, 0
	for _, row in M.visible(s) do
		if not all and not (d.checked and d.checked[row.key]) then continue end
		if row.eligible and (not all or row.resolved) and row.archived ~= archive then
			table.insert(targets, row)
		else
			skipped += 1
		end
	end
	if #targets == 0 then return stale_error(d, "没有可" .. label .. "的已结束任务。") end
	if type(confirm) ~= "function" then return stale_error(d, "无法打开归档确认。") end
	local detail = scope
		.. "："
		.. label
		.. " "
		.. #targets
		.. " 条，跳过 "
		.. skipped
		.. " 条。\n"
		.. (if all
			then "仅归档成功或失败的任务。"
			elseif archive then "仅处理勾选的已结束记录。"
			else "恢复后不再因保留天数自动隐藏，仍可手动归档。")
		.. "不关闭会话，不删除记录或交付物。"
	local show: any = confirm
	show(s, label .. " " .. #targets .. " 条任务？", detail, "确认" .. label, function()
		-- Freeze identities, not a query: later arrivals are never included. Re-read
		-- the affected files and other windows' marks before the single write.
		for _, prior in targets do
			local entry = d.cache[prior.job.source]
			if entry then entry.checked_at = nil end
		end
		M.refresh(s)
		if d.load_error or d.error then return end
		local next_marks = table.clone(d.overrides)
		for _, prior in targets do
			local row = d.by_key[prior.key]
			if
				not row
				or not row.eligible
				or row.archived == archive
				or row.bot ~= prior.bot
				or row.started_at ~= prior.started_at
				or row.state ~= prior.state
				or not M.matches(d, row)
			then
				d.error = "任务状态已变化，本批未保存，请重新选择。"
				return
			end
			next_marks[row.key] = archive
		end
		local ok, saved = pcall(tern.kv.set :: any, ARCHIVE_KEY, next_marks)
		if not ok or saved == false then
			d.error = "归档标记未保存，请重试。"
			return
		end
		d.overrides = next_marks
		for _, prior in targets do
			apply_archive(d.by_key[prior.key], next_marks)
		end
		d.checked, d.page = nil, 1
		d.notice = "已" .. label .. " " .. #targets .. " 条任务"
	end)
	return true
end

function M.matter_of_row(s: any, row: any): any?
	local d = s.tasks or s
	local ms = d.matters
	if not ms or not row or not ms.task_to_matter then return nil end
	local mid = ms.task_to_matter[row.key]
	return if mid and ms.by_id then ms.by_id[mid] else nil
end

function M.matter_event(s: any, act: string, value: any, ev: any, dispatch_window: any, confirm_action: any): boolean
	local d = s.tasks or s
	d.matters = d.matters or matters.init()
	local ms = d.matters
	if ev and ev.ev == "edit" then
		local eid = tostring(ev.id or "")
		if eid ~= "matter-create-title" and not string.match(eid, "%.matter%-create%-title$") then return false end
		if not ms.creating_for or type(ev.text) ~= "string" then return true end
		ms.create_title = ms.create_title or tf.new("")
		tf.apply_edit(
			ms.create_title,
			tonumber(ev.from) or 0,
			tonumber(ev.to) or tonumber(ev.from) or 0,
			ev.text,
			tonumber(ev.cursor),
			false
		)
		return true
	end
	if act == "task-view-mode" then
		if value == "jobs" or value == "matters" then
			d.view_mode = value
			d.open_filter = nil
			ms.picker_for = nil
			ms.creating_for = nil
		end
		return true
	end
	if not string.match(act, "^matter%-") then return false end
	ms.notice = nil
	if act == "matter-select" and type(value) == "string" then
		if ms.by_id and ms.by_id[value] then
			ms.selected = value
			d.view_mode = "matters"
			d.selected = nil
			ms.picker_for = nil
			ms.creating_for = nil
		end
		return true
	end
	if act == "matter-close-detail" then
		ms.selected = nil
		return true
	end
	if act == "matter-toggle-archived" then
		ms.show_archived = not ms.show_archived
		return true
	end
	if act == "matter-open-task" and type(value) == "string" then
		local jid, idx = string.match(value, "^(.+):(%d+)$")
		local row = M.locate(s, jid, tonumber(idx))
		if not row then
			d.error = "找不到该任务记录：" .. value
			return true
		end
		if not M.matches(d, row) then
			d.filters = {
				project = "all",
				dispatcher = "all",
				bot = "all",
				time = "all",
				state = "all",
				archive = if row.archived then "archived" else "active",
			}
		end
		d.view_mode = "jobs"
		d.selected = row.key
		d.page = 1
		return true
	end
	if act == "matter-open-diff" and type(value) == "string" then
		local m = ms.by_id and ms.by_id[value]
		if not m or type(m.project) ~= "string" or m.project == "" then
			d.error = "此事项缺少项目路径，无法打开 Diff。"
			return true
		end
		if type(dispatch_window) ~= "function" then return stale_error(d, "当前页面未集成打开入口。") end
		local ok, res = pcall(dispatch_window, s, { op = "open_diff", cwd = m.project })
		if not ok or res == false then d.error = "未能打开 Diff：" .. tostring(res) end
		return true
	end
	if act == "matter-open-artifact" and type(value) == "string" then
		if type(dispatch_window) ~= "function" then return stale_error(d, "当前页面未集成打开入口。") end
		local m = ms.selected and ms.by_id and ms.by_id[ms.selected]
		local allowed = false
		if m and type(m.rounds) == "table" then
			for _, r in m.rounds do
				for _, st in (r.steps or {}) do
					if st.output_file == value and st.artifact_exists == true then
						allowed = true
						break
					end
				end
				if allowed then break end
			end
		end
		if not allowed then return stale_error(d, "该产物不存在或不属于当前事项。") end
		local ok, res = pcall(dispatch_window, s, { op = "open", path = value })
		if not ok or res == false then d.error = "未能打开产物：" .. tostring(res) end
		return true
	end
	if act == "matter-archive" or act == "matter-restore" then
		local mid = if type(value) == "string" then value else ms.selected
		local m = mid and ms.by_id and ms.by_id[mid]
		if not m or m.corrupt then return stale_error(d, "事项不存在或文件损坏，无法操作。") end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成事项写入入口。")
		end
		local do_archive = act == "matter-archive"
		local function run()
			local ok, res = pcall(dispatch_window, s, {
				op = "matter",
				sub = if do_archive then "archive" else "restore",
				body = { id = mid },
			})
			if not ok or res == false then
				d.error = "未能提交事项操作：" .. tostring(res)
			else
				ms.notice = if do_archive
					then "已提交归档请求（刷新后更新）"
					else "已提交恢复请求（刷新后更新）"
				d.error = nil
			end
		end
		if type(confirm_action) == "function" then
			local label = if do_archive then "归档" else "恢复"
			local confirm: any = confirm_action
			confirm(
				s,
				label .. "事项「" .. m.title .. "」？",
				if do_archive
					then "归档后从默认事项列表隐藏；不删除事项记录、任务记录或交付物，可随时恢复。"
					else "恢复后将重新出现在默认事项列表中。",
				"确认" .. label,
				run
			)
		else
			run()
		end
		return true
	end
	if act == "matter-unlink" and type(value) == "string" then
		local mid, jid, idx_s = string.match(value, "^([^|]+)|(.+):(%d+)$")
		if not mid or not jid or not idx_s then return stale_error(d, "取消关联参数无效。") end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成事项写入入口。")
		end
		local ok, res = pcall(dispatch_window, s, {
			op = "matter",
			sub = "unlink",
			body = { id = mid, job_id = jid, index = tonumber(idx_s) },
		})
		if not ok or res == false then
			d.error = "未能取消关联：" .. tostring(res)
		else
			ms.notice = "已提交取消关联请求（刷新后更新）"
			d.error = nil
		end
		return true
	end
	if act == "matter-join-open" then
		local row = M.selected(s)
		if not row then return stale_error(d, "请先选择一个任务。") end
		if not row.cwd then return stale_error(d, "该任务缺少项目路径，无法加入事项。") end
		if ms.task_to_matter and ms.task_to_matter[row.key] then
			return stale_error(
				d,
				"该任务已属于事项 " .. ms.task_to_matter[row.key] .. "，不能重复加入。"
			)
		end
		ms.picker_for = row.key
		ms.creating_for = nil
		return true
	end
	if act == "matter-join-cancel" then
		ms.picker_for = nil
		ms.creating_for = nil
		return true
	end
	if act == "matter-join-pick" and type(value) == "string" then
		local row = M.selected(s)
		if not row or ms.picker_for ~= row.key then return stale_error(d, "任务选择已变化，请重试。") end
		local m = ms.by_id and ms.by_id[value]
		if not m or m.corrupt then return stale_error(d, "目标事项不可用。") end
		local row_proj = matters.norm_project(row.cwd)
		if not row_proj or m.project ~= row_proj then
			return stale_error(d, "跨项目拒绝加入：任务项目与事项项目完整路径不一致。")
		end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成事项写入入口。")
		end
		local ok, res = pcall(dispatch_window, s, {
			op = "matter",
			sub = "link",
			body = { id = m.id, job_id = row.job_id, index = row.index, version = row.version },
		})
		ms.picker_for = nil
		if not ok or res == false then
			d.error = "未能加入事项：" .. tostring(res)
		else
			ms.notice = "已提交加入事项「" .. m.title .. "」请求（刷新后更新）"
			d.error = nil
		end
		return true
	end
	if act == "matter-create-open" then
		local row = M.selected(s)
		if row then
			if not row.cwd then return stale_error(d, "该任务缺少项目路径，无法创建事项。") end
			if ms.task_to_matter and ms.task_to_matter[row.key] then
				return stale_error(
					d,
					"该任务已属于事项 " .. ms.task_to_matter[row.key] .. "，不能重复加入。"
				)
			end
			ms.creating_for = { job_id = row.job_id, index = row.index, version = row.version, project = row.cwd }
		else
			local proj = if d.filters and d.filters.project ~= "all" then d.filters.project else nil
			ms.creating_for = { project = proj }
		end
		ms.create_title = tf.new("")
		ms.picker_for = nil
		return true
	end
	if act == "matter-create-submit" then
		if not ms.creating_for then return true end
		local title = string.match(if ms.create_title then ms.create_title.text else "", "^%s*(.-)%s*$")
		if title == "" then
			d.error = "请填写事项标题。"
			return true
		end
		local proj = ms.creating_for.project
		local norm_p, perr = matters.norm_project(proj)
		if not norm_p then
			d.error = perr
				or "请先在任务筛选中指定项目绝对路径，或从某个任务详情新建事项。"
			return true
		end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成事项写入入口。")
		end
		local body: any = { title = title, project = norm_p }
		if ms.creating_for.job_id and ms.creating_for.index then
			body.tasks = {
				{
					job_id = ms.creating_for.job_id,
					index = ms.creating_for.index,
					version = ms.creating_for.version,
				},
			}
		end
		local ok, res = pcall(dispatch_window, s, { op = "matter", sub = "create", body = body })
		if not ok or res == false then
			d.error = "未能创建事项：" .. tostring(res)
		else
			ms.creating_for = nil
			ms.create_title = nil
			ms.notice = "已提交新建事项「" .. tostring(title) .. "」请求（刷新后更新）"
			d.error = nil
		end
		return true
	end
	return false
end

function M.event(s: any, ev: any, dispatch_window: any, confirm_action: any): boolean
	local d = s.tasks or s
	if type(ev) ~= "table" then return false end
	if ev.ev == "edit" then
		local eid = tostring(ev.id or "")
		if eid == "matter-create-title" or string.match(eid, "%.matter%-create%-title$") then
			return M.matter_event(s, "", nil, ev, dispatch_window, confirm_action)
		end
		if eid ~= "task-retry-prompt" and not string.match(eid, "%.task%-retry%-prompt$") then return false end
		if not d.retry_target or type(ev.text) ~= "string" then return true end
		tf.apply_edit(
			d.retry_prompt,
			tonumber(ev.from) or 0,
			tonumber(ev.to) or tonumber(ev.from) or 0,
			ev.text,
			tonumber(ev.cursor),
			true
		)
		return true
	end
	local act = if type(ev.act) == "string" then ev.act else nil
	local value = ev.value
	if type(act) ~= "string" then return false end
	if value == nil then
		local action, argument = string.match(act, "^([^=]+)=(.*)$")
		if action then
			act, value = action, argument
		end
	end
	if act == "task-view-mode" or string.match(act, "^matter%-") then
		return M.matter_event(s, act, value, ev, dispatch_window, confirm_action)
	end
	if string.match(act, "^task%-") then d.notice = nil end
	if act == "task-multi" then
		d.checked = if d.checked then nil else {}
		d.settings, d.open_filter = false, nil
		return true
	end
	if act == "task-check" and d.checked then
		local row = d.by_key[value]
		if row and row.eligible and M.matches(d, row) then d.checked[value] = if d.checked[value] then nil else true end
		return true
	end
	if act == "task-select-all" and d.checked then
		local checked, complete = {}, true
		for _, row in M.visible(s) do
			if not row.eligible then continue end
			checked[row.key] = true
			if not d.checked[row.key] then complete = false end
		end
		d.checked = if complete then {} else checked
		return true
	end
	if act == "task-archive-all" or act == "task-archive" or act == "task-restore" then
		return confirm_archive(s, act ~= "task-restore", act == "task-archive-all", confirm_action)
	end
	if act == "task-refresh" then
		-- Explicit refresh is not a cache hit: it must expose terminal corrections too.
		if d.cache then
			for _, entry in d.cache do
				entry.checked_at = nil
			end
		end
		if d.matters and d.matters.cache then table.clear(d.matters.cache) end
		d.force_refresh = true
		return M.refresh(s)
	end
	if act == "task-page-prev" or act == "task-page-next" then
		M.visible(s)
		d.page = math.max(1, math.min(d.pages, d.page + (if act == "task-page-prev" then -1 else 1)))
		return true
	end
	if act == "task-settings" then
		d.checked = nil
		d.settings = not d.settings
		d.archive_days = M.archive_days(s)
		d.archive_input = tf.new(tostring(d.archive_days))
		d.retry_target = nil
		return true
	end
	if act == "task-archive-edit" then
		if not d.settings then return false end
		local n = tonumber(value)
		if not n or n < 0 or n > 36500 or n % 1 ~= 0 then return true end
		local kv: any = tern.kv
		local ok, saved = pcall(function()
			local setter: any = kv.set
			if type(setter) ~= "function" then error("当前宿主不支持保存归档设置", 0) end
			return (setter :: any)("team_archive_days", n)
		end)
		if not ok or saved == false then
			d.error = "归档天数未保存：" .. tostring(saved)
		else
			d.archive_days = n
			d.error = nil
			M.refresh(s)
		end
		return true
	end
	if act == "task-detail" then
		local job_id, index = string.match(value, "^(.+):(%d+)$")
		local row = M.locate(s, job_id, tonumber(index))
		if not row then return true end
		d.selected = row.key
		return true
	end
	if act == "task-close-detail" then
		d.selected, d.retry_target = nil, nil
		if d.matters then
			d.matters.picker_for = nil
			d.matters.creating_for = nil
		end
		return true
	end
	if act == "task-filter-clear" then
		if d.checked then d.checked = {} end
		d.filters =
			{ project = "all", dispatcher = "all", bot = "all", time = "all", state = "all", archive = "active" }
		d.page = 1
		return true
	end
	local kind = string.match(act, "^task%-filter%-(%a+)$")
	if kind then return filter_event(d, kind, value) end
	if act == "task-open-artifact" or act == "task-open-diff" then
		local row = M.selected(s)
		if not row then return stale_error(d, "任务记录已更新，请重新选择。") end
		local path = if act == "task-open-artifact" then row.output_file else row.cwd
		if type(path) ~= "string" or path == "" then return stale_error(d, "此旧记录没有对应路径。") end
		if act == "task-open-artifact" and not row.artifact_exists then
			return stale_error(d, "任务记录的产物已不存在，无法打开。")
		end
		if type(dispatch_window) ~= "function" then return stale_error(d, "当前页面未集成打开入口。") end
		local payload = if act == "task-open-artifact"
			then { op = "open", path = path }
			else { op = "open_diff", cwd = path }
		local ok, result = pcall(dispatch_window, s, payload)
		if not ok or result == false then d.error = "未能打开：" .. tostring(result) end
		return true
	end
	if act == "task-use-fallback" and d.retry_target and d.fallback_model then
		d.use_fallback = not d.use_fallback
		return true
	end
	if act == "task-retry-cancel" then
		d.retry_target = nil
		return true
	end
	if act == "task-retry-submit" then
		local job_id: any, index: any = nil, nil
		if type(d.retry_target) == "string" then
			job_id, index = string.match(d.retry_target, "^(.+):(%d+)$")
		end
		local row = M.locate(s, job_id, tonumber(index))
		if not row or not row.can_retry or M.selected(s) ~= row then
			return stale_error(d, "任务状态已变化，未重试。")
		end
		local prompt = string.match(d.retry_prompt.text, "^%s*(.-)%s*$")
		if prompt == "" then
			d.error = "请重新输入本次重试指令；原指令未保存，也不会自动重发。"
			return true
		end
		d.retry_target = nil
		return confirmed_run(s, dispatch_window, row, "retry", prompt)
	end
	if
		act == "task-confirm-passed"
		or act == "task-confirm-pending-verify"
		or act == "task-confirm-resolve-blockers"
	then
		-- Fail closed: do not synthesize user authority or cancel runtime-test / blocker gates without
		-- an unforgeable host user-confirmation capability.
		d.error =
			"宿主未提供可证明的人工确认入口（同 UID 文件权限不构成 OS 隔离，不可凭请求布尔值授权）；当前验收状态与实测门槛保持不变。请通过同版独立 verify 任务写入实测证据。"
		d.notice = nil
		return true
	end
	if act == "task-rework-open" then
		local row = M.selected(s)
		if not row then return stale_error(d, "请先选择任务。") end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成返修派单入口。")
		end
		if type(confirm_action) ~= "function" then return stale_error(d, "返修派单需要确认界面。") end
		local next_owner = (row.delivery_receipt and row.delivery_receipt.next_owner)
			or (if row.rework_of then row.bot else nil)
			or row.bot
		local detail = "基于审查阻塞 "
			.. row.job_id
			.. " #"
			.. tostring(row.index)
			.. (if row.version then " · 版本 " .. row.version else "")
			.. "\n将由「"
			.. next_owner
			.. "」发起返修任务（不自动重发原指令，不改写全局默认预设）。"
		local confirm: any = confirm_action
		confirm(s, "确认派发返修任务？", detail, "确认派返修", function()
			local current = M.locate(s, row.job_id, row.index)
			if not current or current ~= row then
				stale_error(d, "任务记录已更新，请刷新后重试。")
				return
			end
			local ok, sent = pcall(dispatch_window, s, {
				op = "dispatch_rework",
				source_job_id = row.job_id,
				source_index = row.index,
				bot = next_owner,
				cwd = row.cwd,
				version = row.version,
				review_bot = row.bot,
			})
			if not ok or sent == false then
				d.error = "未能提交返修派单：" .. tostring(sent)
			else
				d.notice = "已发起返修派单请求（等待执行确认）"
				d.error = nil
			end
		end)
		return true
	end
	if act == "task-rereview-open" then
		local row = M.selected(s)
		if not row then return stale_error(d, "请先选择任务。") end
		if type(dispatch_window) ~= "function" then
			return stale_error(d, "当前页面未集成复审派单入口。")
		end
		local ok, sent = pcall(dispatch_window, s, {
			op = "open_dispatch_check",
			impl_job_id = row.job_id,
			impl_index = row.index,
			impl_bot = row.bot,
			impl_model = row.actual_model or row.model,
			impl_model_source = if row.actual_model then "actual" else "configured",
			impl_model_chain = row.model_chain,
			version = row.version,
			cwd = row.cwd,
		})
		if not ok or sent == false then
			d.error = "未能打开复审预检：" .. tostring(sent)
		else
			d.error = nil
		end
		return true
	end
	local action = string.match(act, "^task%-(jump)$")
		or string.match(act, "^task%-(interrupt)$")
		or string.match(act, "^task%-(resume)$")
		or string.match(act, "^task%-(retry)$")
	if not action or not M.ACTIONS[action] then return false end
	if type(dispatch_window) ~= "function" then return stale_error(d, "当前页面未集成任务操作入口。") end
	local row = M.selected(s)
	if not row then return stale_error(d, "请先选择任务。") end
	return confirm_task(s, dispatch_window, confirm_action, row, action)
end

function M.init(s: any): any
	local d = {
		rows = {},
		jobs = {},
		cache = {},
		by_key = {},
		filters = { project = "all", dispatcher = "all", bot = "all", time = "all", state = "all", archive = "active" },
		page = 1,
		archive_days = 30,
		options = { project = {}, dispatcher = {}, bot = {} },
		total = 0,
		view_mode = "jobs",
		matters = matters.init(),
	}
	if s then s.tasks = d end
	return d
end

function M.board_summary(s: any, diag: any): delivery.BoardSummary
	local d = s.tasks or s
	return delivery.summarize_board(diag, d.rows)
end

function M.delivery_label(status: string?, open_blocking_count: number?): string
	return delivery.verdict_label(status, open_blocking_count)
end

function M.state_label(state: string): string return delivery.exec_label(state) end

return M
