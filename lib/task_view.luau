--!strict
-- Read-only, in-memory view of ~/bots/.jobs. This module never starts agents or edits records.
local ARCHIVE_KEY = "team_task_archive"
local tf = require("./textfield")

local M = {}
M.PAGE_SIZE = 12
M.STATES = { "working", "waiting_input", "failed", "timeout", "lost", "succeeded" }
M.ACTIONS = { jump = true, interrupt = true, resume = true, retry = true }
local MAX_JOB_BYTES = 16 * 1024 * 1024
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

-- Missing timestamps sort last; ties use stable serialized identity, not directory order.
local function newer(a: any, b: any): boolean
	local at, bt = a.sort_at or 0, b.sort_at or 0
	if at ~= bt then return at > bt end
	if a.job_id ~= b.job_id then return a.job_id < b.job_id end
	return a.index < b.index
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
				done = done,
				retry_of = if type(raw.retry_of) == "table"
					then text(raw.retry_of.job_id) .. " #" .. tostring(raw.retry_of.index)
					else optional_text(task.retry_of),
				can_retry = state == "failed" and task.can_retry == true,
			})
		end
	end
	job.done = job.done or all_done
	job.updated_at = job.updated_at or timestamp(raw.created_at)
	job.sort_at = job.updated_at or job.created_at or 0
	return { job = job, mtime = timestamp(mtime) or 0, size = tonumber(size) or 0 }
end

local function load(filename: string, known: any, now: number): (any, string?)
	local path = root() .. "/" .. filename
	local ok, entry: any = pcall(function()
		-- Optional metadata API: never cache running records without a file version.
		-- Older hosts expose no stat, so completed records are revalidated at most every 30s.
		local fs: any = tern.fs
		local stat: any = fs.stat
		local info = if type(stat) == "function" then (stat :: any)(path) else nil
		if
			known
			and info
			and known.checked_at
			and known.mtime == (timestamp(info.mtime) or 0)
			and known.size == (tonumber(info.size) or 0)
		then
			return known
		end
		if known and not info and known.job.done and known.checked_at and now - known.checked_at < 30000 then
			return known
		end
		local raw = tern.fs.read(path, MAX_JOB_BYTES + 1)
		if #raw > MAX_JOB_BYTES then error("记录超过 16 MiB", 0) end
		local decoded = tern.json.decode(raw)
		local parsed = normalize(decoded, filename, info and info.mtime, info and info.size)
		if parsed then parsed.checked_at = now end
		return parsed
	end)
	if not ok then return nil, filename .. "：" .. tostring(entry) end
	if not entry then return nil, nil end
	return entry, nil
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

-- Listing is necessary to detect new/deleted files; stat/read only visits new or changed JSON files.
function M.refresh(s: any): boolean
	local d = s.tasks or s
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
		d.load_error = if d.loaded
			then "无法读取任务目录：" .. tostring(listed)
			else "暂无任务记录，或任务目录不可读。"
		d.loaded = true
		if d.rows and #d.rows > 0 then d.error = d.load_error end
		return true
	end
	d.load_error = nil
	local seen = {}
	local overrides = read_overrides()
	if not overrides then
		table.insert(errors, "无法读取手动归档标记，暂时不能批量操作。")
	else
		d.overrides = overrides
	end
	local days = M.archive_days(s)
	local epoch = os.time()
	local now = if type((tern :: any).now) == "function" then (tern :: any).now() else os.time() * 1000
	for _, name in files do
		seen[name] = true
		local entry: any, problem = load(name, d.cache and d.cache[name], now)
		if entry then
			d.cache = d.cache or {}
			d.cache[name] = entry
		elseif problem then
			-- Keep the last valid snapshot; a partial write is not proof that a job disappeared.
			if d.cache and d.cache[name] then
				table.insert(errors, problem .. "（暂时保留上次有效记录）")
			else
				table.insert(errors, problem)
			end
		end
	end
	if d.cache then
		for name in d.cache do
			if not seen[name] then d.cache[name] = nil end
		end
	end
	d.jobs = {}
	if d.cache then
		for _, entry in d.cache do
			d.jobs[entry.job.job_id] = entry.job
			entry.job.archived = archived(entry.job, epoch, days)
		end
	end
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
	d.options, d.total = { project = projects, dispatcher = dispatchers, bot = bot_names }, total
	d.loaded, d.error = true, if #errors > 0 then table.concat(errors, "\n") else nil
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

function M.event(s: any, ev: any, dispatch_window: any, confirm_action: any): boolean
	local d = s.tasks or s
	if type(ev) ~= "table" then return false end
	if ev.ev == "edit" then
		if ev.id ~= "task-retry-prompt" and not string.match(tostring(ev.id), "%.task%-retry%-prompt$") then
			return false
		end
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
	}
	if s then s.tasks = d end
	return d
end

function M.state_label(state: string): string
	return ({
		queued = "排队中",
		working = "运行中",
		waiting_input = "待确认",
		failed = "失败",
		timeout = "超时",
		lost = "失联",
		succeeded = "成功",
	})[state] or "未知"
end

return M
