--!strict
-- Multi-profile model/agent routing overlay stored in ~/bots/profiles.json.
-- Profiles override only provider/model routing fields; per-bot identity, skills,
-- dispatchAllow, workspaces, readOnly intent, and hindsightBank stay in bot.json.

local tern_types = require("./tern_types")
local policy = require("./team_policy")

local tern: tern_types.Api = tern

local profiles = {}

local FILE_NAME = "profiles.json"
local JOURNAL_NAME = ".profiles.json.journal"
local MAX_BYTES = 262144
local MAX_PROFILES = 32

local VALID_AGENTS: { [string]: boolean } = {
	omp = true,
	pi = true,
	claude = true,
	codex = true,
	agy = true,
}

profiles.MODEL_KEYS = {
	"agent",
	"model",
	"fallbackAgent",
	"fallbackModel",
	"fallbackAuto",
	"thinking",
}

local MODEL_KEY_SET: { [string]: boolean } = {}
for _, k in profiles.MODEL_KEYS do
	MODEL_KEY_SET[k] = true
end

export type RoutePatch = {
	agent: string?,
	model: string?,
	fallbackAgent: string?,
	fallbackModel: string?,
	fallbackAuto: boolean?,
	thinking: string?,
}

export type ProfileDef = {
	name: string,
	note: string?,
	defaults: RoutePatch?,
	overrides: { [string]: RoutePatch }?,
}

export type Store = {
	version: number,
	active: string?,
	order: { string },
	profiles: { [string]: ProfileDef },
}

export type Summary = {
	id: string,
	name: string,
	note: string,
	active: boolean,
	defaults: RoutePatch?,
	overrides: { [string]: RoutePatch },
}

function profiles.is_model_key(key: string): boolean return MODEL_KEY_SET[key] == true end

function profiles.is_valid_id(id: any): boolean
	return type(id) == "string"
		and #id >= 1
		and #id <= 32
		and string.lower(id) ~= "none"
		and string.match(id, "^[A-Za-z0-9][A-Za-z0-9_-]*$") ~= nil
end

function profiles.slug_from_name(name: string, existing: { [string]: any }): string
	local lowered = string.lower(name)
	local ascii = string.gsub(lowered, "[^a-z0-9_-]+", "-")
	ascii = string.gsub(ascii, "^[-_]+", "")
	ascii = string.gsub(ascii, "[-_]+$", "")
	local base = if #ascii >= 2 then string.sub(ascii, 1, 24) else ""
	if base == "" or not profiles.is_valid_id(base) then
		local h = 2166136261
		for i = 1, #name do
			h = bit32.bxor(h, string.byte(name, i))
			h = (bit32.lshift(h, 24) + h * 403) % 4294967296
		end
		base = string.format("p-%08x", h)
	end
	if not existing[base] then return base end
	for i = 2, 99 do
		local cand = string.sub(base, 1, 28) .. "-" .. tostring(i)
		if not existing[cand] then return cand end
	end
	error("预设 ID 冲突过多，请更换名称", 0)
end

local function trim(s: string): string return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", "")) end

local function route_non_empty(r: RoutePatch?): boolean
	if not r then return false end
	return r.agent ~= nil
		or r.model ~= nil
		or r.fallbackAgent ~= nil
		or r.fallbackModel ~= nil
		or r.fallbackAuto ~= nil
		or r.thinking ~= nil
end

local function validate_route(route: any, label: string): (RoutePatch?, string?)
	if route == nil then return nil, nil end
	if type(route) ~= "table" then return nil, label .. " 必须是对象" end
	local out: RoutePatch = {}
	if route.agent ~= nil then
		if type(route.agent) ~= "string" or not VALID_AGENTS[route.agent] then
			return nil, label .. ".agent 无效：" .. tostring(route.agent)
		end
		out.agent = route.agent
	end
	if route.model ~= nil then
		if type(route.model) ~= "string" or not policy.model(route.model) then
			return nil, label .. ".model 无效：" .. tostring(route.model)
		end
		out.model = route.model
	end
	if route.fallbackAgent ~= nil then
		if type(route.fallbackAgent) ~= "string" or not VALID_AGENTS[route.fallbackAgent] then
			return nil, label .. ".fallbackAgent 无效：" .. tostring(route.fallbackAgent)
		end
		out.fallbackAgent = route.fallbackAgent
	end
	if route.fallbackModel ~= nil then
		if type(route.fallbackModel) ~= "string" or not policy.model(route.fallbackModel) then
			return nil, label .. ".fallbackModel 无效：" .. tostring(route.fallbackModel)
		end
		out.fallbackModel = route.fallbackModel
	end
	if route.fallbackAuto ~= nil then
		if type(route.fallbackAuto) ~= "boolean" then return nil, label .. ".fallbackAuto 须为布尔值" end
		out.fallbackAuto = route.fallbackAuto
	end
	if route.thinking ~= nil then
		if type(route.thinking) ~= "string" or not policy.thinking(route.thinking) then
			return nil, label .. ".thinking 无效：" .. tostring(route.thinking)
		end
		out.thinking = route.thinking
	end
	return out, nil
end

local function empty_store(): Store
	return {
		version = 1,
		active = nil,
		order = {},
		profiles = {},
	}
end

local function decode_file(root: string, file: string): (any?, string?, string?)
	local path = root .. "/" .. file
	local ok, raw = pcall(tern.fs.read, path, MAX_BYTES + 1)
	if not ok or type(raw) ~= "string" then
		local checked, exists = pcall(tern.fs.exists, path)
		if checked and not exists then
			local root_ok, root_exists = pcall(tern.fs.exists, root)
			if root_ok and not root_exists then return nil, nil, nil end
			local listed, entries = pcall(tern.fs.list, root)
			if listed and type(entries) == "table" then
				local present = false
				for _, entry in entries do
					if string.lower(entry) == string.lower(file) then
						present = true
						break
					end
				end
				if not present then return nil, nil, nil end
			end
		end
		return nil, file .. " 读取失败（检查权限或 256 KiB 上限）", nil
	end
	if #raw > MAX_BYTES then return nil, file .. " 超过 256 KiB", nil end
	local decoded, data = pcall(tern.json.decode, raw)
	if not decoded or type(data) ~= "table" or not string.match(raw, "^%s*{") then
		return nil, file .. " 不是有效的 JSON 对象", nil
	end
	return data, nil, raw
end

local function normalize_store(data: any): (Store?, string?)
	if type(data) ~= "table" then return nil, "profiles.json 顶层必须是 JSON 对象" end
	if data.version ~= nil and data.version ~= 1 then
		return nil, "不支持的 profiles.json 版本：" .. tostring(data.version)
	end
	local raw_profiles = if data.profiles == nil then {} else data.profiles
	if type(raw_profiles) ~= "table" then return nil, "profiles.json 的 profiles 字段必须是对象" end
	local cleaned: { [string]: ProfileDef } = {}
	local count = 0
	for id, def in raw_profiles do
		count += 1
		if count > MAX_PROFILES then return nil, "预设数量超过上限（" .. tostring(MAX_PROFILES) .. "）" end
		if not profiles.is_valid_id(id) then return nil, "预设 ID 无效：" .. tostring(id) end
		if type(def) ~= "table" then return nil, "预设 " .. id .. " 必须是对象" end
		local name = if type(def.name) == "string" then trim(def.name) else ""
		if name == "" or #name > 96 then return nil, "预设 " .. id .. " 缺少有效名称" end
		local note = if type(def.note) == "string" then trim(def.note) else nil
		if note == "" then note = nil end
		local defaults, derr = validate_route(def.defaults, id .. ".defaults")
		if derr then return nil, derr end
		local overrides: { [string]: RoutePatch } = {}
		if def.overrides ~= nil then
			if type(def.overrides) ~= "table" then return nil, id .. ".overrides 必须是对象" end
			for bot_name, r in def.overrides do
				if type(bot_name) ~= "string" or bot_name == "" then
					return nil, id .. ".overrides 包含无效 Bot 名称"
				end
				local parsed, rerr = validate_route(r, id .. ".overrides." .. bot_name)
				if rerr then return nil, rerr end
				if parsed and route_non_empty(parsed) then overrides[bot_name] = parsed end
			end
		end
		cleaned[id] = {
			name = name,
			note = note,
			defaults = if route_non_empty(defaults) then defaults else nil,
			overrides = if next(overrides) ~= nil then overrides else nil,
		}
	end
	local order: { string } = {}
	local seen: { [string]: boolean } = {}
	if type(data.order) == "table" then
		for _, id in data.order do
			if type(id) == "string" and cleaned[id] and not seen[id] then
				seen[id] = true
				table.insert(order, id)
			end
		end
	end
	local extra: { string } = {}
	for id in cleaned do
		if not seen[id] then table.insert(extra, id) end
	end
	table.sort(extra)
	for _, id in extra do
		table.insert(order, id)
	end
	local active: string? = nil
	if data.active ~= nil then
		if type(data.active) ~= "string" or not cleaned[data.active] then
			return nil, "激活的预设不存在：" .. tostring(data.active)
		end
		active = data.active
	end
	return {
		version = 1,
		active = active,
		order = order,
		profiles = cleaned,
	}, nil
end

local function read_store_raw(root: string): (Store, string?, string?)
	local main, main_err = decode_file(root, FILE_NAME)
	if main then
		local st, nerr = normalize_store(main)
		if st then return st, nil, nil end
		return empty_store(), nerr, nil
	end
	local journal, journal_err, recovery = decode_file(root, JOURNAL_NAME)
	if journal then
		local st, nerr = normalize_store(journal)
		if st then return st, nil, recovery end
		return empty_store(), main_err or nerr, nil
	end
	local err = main_err or journal_err
	return empty_store(), err, nil
end

local function file_signature(root: string, file: string): string
	local path = root .. "/" .. file
	local checked, exists = pcall(tern.fs.exists, path)
	if checked and not exists then return "missing" end
	local ok, raw = pcall(tern.fs.read, path, MAX_BYTES + 1)
	if not ok or type(raw) ~= "string" then return "err" end
	local len = #raw
	if len > MAX_BYTES then return "oversize:" .. tostring(len) end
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

-- Cheap fingerprint used by UI ticks to detect active/content changes
-- (including same-second, same-length rewrites) without scanning bot.json files.
function profiles.signature(root: string): string
	return file_signature(root, FILE_NAME) .. "|" .. file_signature(root, JOURNAL_NAME)
end

function profiles.read(root: string): (Store, string?)
	local st, err = read_store_raw(root)
	return st, err
end

local function await_op(start: () -> any, on_done: (err: string?, cx: any?) -> ())
	local ok, op = pcall(start)
	if not ok then
		on_done(tostring(op), nil)
		return
	end
	if op == nil then
		on_done(nil, nil)
		return
	end
	local next_fn = (op :: any).next
	if type(next_fn) ~= "function" then
		on_done("fs 操作未返回有效的 Awaitable", nil)
		return
	end
	local done = false
	local function finish(err: string?, cx: any?)
		if done then return end
		done = true
		on_done(err, cx)
	end
	local sync_called = false
	local sync_err: string? = nil
	local sync_cx: any = nil
	local in_next = true
	local reg_ok, reg_err = pcall(next_fn, op, function(_res: any?, op_err: any?, cx: any?)
		local msg = if op_err ~= nil then tostring(op_err) else nil
		if in_next then
			sync_called = true
			sync_err = msg
			sync_cx = cx
		else
			finish(msg, cx)
		end
	end)
	in_next = false
	if not reg_ok then
		finish(tostring(reg_err), nil)
	elseif sync_called then
		finish(sync_err, sync_cx)
	end
end

local function write_copy(path: string, text: string, on_done: (err: string?, cx: any?) -> ())
	await_op(function() return tern.fs.write(path, text) end, function(werr, cx)
		if werr ~= nil then
			on_done(werr, cx)
			return
		end
		local ok, read_back = pcall(tern.fs.read, path, MAX_BYTES + 1)
		if not ok then
			on_done(tostring(read_back), cx)
			return
		end
		if read_back ~= text then
			on_done("预设写入校验失败：" .. path, cx)
			return
		end
		on_done(nil, cx)
	end)
end

export type WritePlan = {
	root: string,
	text: string,
	recovery: string?,
}

local function encode_store(store: Store): string
	local payload: { [string]: any } = {
		version = 1,
		active = store.active,
		order = tern.json.array(store.order),
		profiles = store.profiles,
	}
	local ok, encoded = pcall(tern.json.encode, payload)
	if not ok or type(encoded) ~= "string" then error("无法编码 profiles.json", 0) end
	local text = encoded .. "\n"
	if #text > MAX_BYTES then error("profiles.json 超过 256 KiB 上限", 0) end
	return text
end

local function write_store_text(root: string, text: string, recovery: string?, on_done: (err: string?, cx: any?) -> ())
	local main_path = root .. "/" .. FILE_NAME
	local journal_path = root .. "/" .. JOURNAL_NAME
	local function remove_journal(last_cx: any)
		await_op(
			function() return tern.fs.remove(journal_path) end,
			function(_rerr, rcx) on_done(nil, if rcx ~= nil then rcx else last_cx) end
		)
	end
	local function write_main()
		write_copy(main_path, text, function(err, cx)
			if err then
				on_done(err, cx)
				return
			end
			remove_journal(cx)
		end)
	end
	local function write_journal()
		write_copy(journal_path, text, function(err, cx)
			if err then
				on_done(err, cx)
				return
			end
			write_main()
		end)
	end
	if recovery then
		write_copy(main_path, recovery, function(err, cx)
			if err then
				on_done(err, cx)
				return
			end
			write_journal()
		end)
	else
		write_journal()
	end
end

local function write_store(root: string, store: Store, recovery: string?, on_done: (err: string?, cx: any?) -> ())
	local ok, text = pcall(encode_store, store)
	if not ok then
		on_done(tostring(text), nil)
		return
	end
	write_store_text(root, text, recovery, on_done)
end

type QueueFinish = (after: (() -> ())?) -> ()
type QueueJob = (finish: QueueFinish) -> ()

local BUSY_SYNC_ERR = "预设写入正在进行中：请传入回调或稍后重试"
local write_queue: { QueueJob } = {}
local write_queue_active = false

local function pump_write_queue()
	if write_queue_active then return end
	local job = table.remove(write_queue, 1)
	if not job then return end
	write_queue_active = true
	local finished = false
	local function finish(after: (() -> ())?)
		if finished then return end
		finished = true
		local cb_ok = true
		local cb_err: any = nil
		if after then
			cb_ok, cb_err = pcall(after)
		end
		write_queue_active = false
		pump_write_queue()
		if not cb_ok then error(cb_err, 0) end
	end
	local ok, err = pcall(job, finish)
	if not ok then
		finish(nil)
		error(err, 0)
	end
end

local function require_write_queue()
	if not write_queue_active then error("内部错误：须在 profiles.enqueue 内调用", 0) end
end

local function run_sync_in_queue(fn: () -> (any, any)): (any, any)
	if write_queue_active then error(BUSY_SYNC_ERR, 0) end
	write_queue_active = true
	local ok, r1, r2 = pcall(fn)
	write_queue_active = false
	pump_write_queue()
	if not ok then error(r1, 0) end
	return r1, r2
end

-- Same-VM FIFO single-flight queue for preset writes. Callers must perform
-- read -> validate -> build -> commit inside `job` and invoke `finish` on every exit path.
function profiles.is_writing(): boolean return write_queue_active end

function profiles.enqueue(job: QueueJob)
	table.insert(write_queue, job)
	pump_write_queue()
end

local function settle_store(
	root: string,
	store: Store,
	recovery: string?,
	on_done: ((Store?, string?, any?) -> ())?
): Store?
	if on_done then
		write_store(root, store, recovery, function(err, cx)
			if err then
				on_done(nil, err, cx)
			else
				on_done(store, nil, cx)
			end
		end)
		return nil
	end
	local finished = false
	local write_err: string? = nil
	write_store(root, store, recovery, function(err)
		finished = true
		write_err = err
	end)
	if not finished then error("预设写入未完成：异步文件系统需要传入回调", 0) end
	if write_err then error(write_err, 0) end
	return store
end

local function apply_layer(out: { [string]: any }, layer: RoutePatch?)
	if not layer then return end
	-- When a layer changes primary agent or model without declaring a fallback,
	-- clear stale fallbackAgent/fallbackModel from lower layers so dead providers do not linger.
	if layer.agent ~= nil or layer.model ~= nil then
		out.fallbackAgent = nil
		out.fallbackModel = nil
	end
	if layer.agent ~= nil then out.agent = layer.agent end
	if layer.model ~= nil then out.model = layer.model end
	if layer.fallbackAgent ~= nil then out.fallbackAgent = layer.fallbackAgent end
	if layer.fallbackModel ~= nil then out.fallbackModel = layer.fallbackModel end
	if layer.fallbackAuto ~= nil then out.fallbackAuto = layer.fallbackAuto end
	if layer.thinking ~= nil then out.thinking = layer.thinking end
end

-- Applies a profile (or active profile when profile_id is omitted) on top of raw bot.json.
-- Returns a fresh cloned table; never mutates raw_cfg.
function profiles.resolve(
	store: Store,
	bot_name: string,
	raw_cfg: { [string]: any },
	profile_id: string?
): { [string]: any }
	local out = table.clone(raw_cfg)
	local pid = if profile_id ~= nil then profile_id else store.active
	if not pid then return out end
	local def = store.profiles[pid]
	if not def then return out end
	apply_layer(out, def.defaults)
	apply_layer(out, if def.overrides then def.overrides[bot_name] else nil)
	return out
end

function profiles.list(store: Store): { Summary }
	local out: { Summary } = {}
	for _, id in store.order do
		local def = store.profiles[id]
		if def then
			local ov: { [string]: RoutePatch } = def.overrides or {}
			local item: Summary = {
				id = id,
				name = def.name,
				note = def.note or "",
				active = store.active == id,
				defaults = def.defaults,
				overrides = ov,
			}
			table.insert(out, item)
		end
	end
	return out
end

function profiles.active_summary(store: Store): Summary?
	if not store.active then return nil end
	local def = store.profiles[store.active]
	if not def then return nil end
	local ov: { [string]: RoutePatch } = def.overrides or {}
	return {
		id = store.active,
		name = def.name,
		note = def.note or "",
		active = true,
		defaults = def.defaults,
		overrides = ov,
	}
end

-- Returns sorted list of bots whose raw bot.json requests readOnly=true
-- but whose effective agent under profile_id does not support native physical read-only.
function profiles.soft_readonly_bots(
	store: Store,
	profile_id: string?,
	raw_bots: { [string]: { [string]: any } }
): { string }
	local degraded: { string } = {}
	for name, raw in raw_bots do
		if raw.readOnly == true then
			local resolved = profiles.resolve(store, name, raw, profile_id)
			local agent = if type(resolved.agent) == "string" then resolved.agent else "omp"
			if agent ~= "omp" and agent ~= "pi" then table.insert(degraded, name) end
		end
	end
	table.sort(degraded)
	return degraded
end

local function set_active_impl(root: string, id: string?, on_done: ((Store?, string?, any?) -> ())?): Store?
	local st, err, recovery = read_store_raw(root)
	if err then
		local msg = "切换预设失败：" .. err
		if on_done then
			on_done(nil, msg, nil)
			return nil
		end
		error(msg, 0)
	end
	if id ~= nil and id ~= "" then
		if not st.profiles[id] then
			local msg = "找不到预设：" .. id
			if on_done then
				on_done(nil, msg, nil)
				return nil
			end
			error(msg, 0)
		end
		st.active = id
	else
		st.active = nil
	end
	return settle_store(root, st, recovery, on_done)
end

function profiles.set_active(root: string, id: string?, on_done: ((Store?, string?, any?) -> ())?): Store?
	if on_done then
		profiles.enqueue(function(finish)
			local ok, err = pcall(function()
				set_active_impl(root, id, function(st, serr, cx)
					finish(function() on_done(st, serr, cx) end)
				end)
			end)
			if not ok then finish(function() on_done(nil, tostring(err), nil) end) end
		end)
		return nil
	end
	local st = run_sync_in_queue(function() return set_active_impl(root, id, nil), nil end)
	return st :: Store
end

local function save_snapshot_impl(
	root: string,
	id: string?,
	name: string,
	note: string?,
	bot_configs: { [string]: { [string]: any } },
	activate: boolean?,
	on_done: ((string?, Store?, string?, any?) -> ())?
): (string?, Store?)
	local function fail(msg: string): (string?, Store?)
		if on_done then
			on_done(nil, nil, msg, nil)
			return nil, nil
		end
		error(msg, 0)
	end
	local clean_name = trim(name)
	if clean_name == "" or #clean_name > 96 then return fail("预设名称不能为空且不超过 96 字节") end
	local st, err, recovery = read_store_raw(root)
	if err then return fail("保存预设失败：" .. err) end
	local target_id = if id and trim(id) ~= "" then trim(id) else profiles.slug_from_name(clean_name, st.profiles)
	if not profiles.is_valid_id(target_id) then
		return fail("预设 ID 仅允许字母、数字、_ 或 -（1–32 位）")
	end
	local is_new = st.profiles[target_id] == nil
	if is_new and #st.order >= MAX_PROFILES then
		return fail("预设数量已达上限（" .. tostring(MAX_PROFILES) .. "）")
	end
	local overrides: { [string]: RoutePatch } = {}
	for bot_name, cfg in bot_configs do
		if type(bot_name) == "string" and bot_name ~= "" and type(cfg) == "table" then
			local route: { [string]: any } = {}
			for _, k in profiles.MODEL_KEYS do
				local v = cfg[k]
				if v ~= nil and v ~= "" then route[k] = v end
			end
			if route.agent == nil then route.agent = "omp" end
			local parsed, verr = validate_route(route, bot_name)
			if verr then return fail("保存预设失败：" .. verr) end
			if parsed and route_non_empty(parsed) then overrides[bot_name] = parsed end
		end
	end
	local clean_note = if type(note) == "string" then trim(note) else nil
	if clean_note == "" then clean_note = nil end
	st.profiles[target_id] = {
		name = clean_name,
		note = clean_note,
		defaults = nil,
		overrides = if next(overrides) ~= nil then overrides else nil,
	}
	if is_new then table.insert(st.order, target_id) end
	if activate ~= false then st.active = target_id end
	if on_done then
		write_store(root, st, recovery, function(werr, cx)
			if werr then
				on_done(nil, nil, werr, cx)
			else
				on_done(target_id, st, nil, cx)
			end
		end)
		return nil, nil
	end
	settle_store(root, st, recovery, nil)
	return target_id, st
end

function profiles.save_snapshot_locked(
	root: string,
	id: string?,
	name: string,
	note: string?,
	bot_configs: { [string]: { [string]: any } },
	activate: boolean?,
	on_done: (string?, Store?, string?, any?) -> ()
)
	require_write_queue()
	save_snapshot_impl(root, id, name, note, bot_configs, activate, on_done)
end

function profiles.save_snapshot(
	root: string,
	id: string?,
	name: string,
	note: string?,
	bot_configs: { [string]: { [string]: any } },
	activate: boolean?,
	on_done: ((string?, Store?, string?, any?) -> ())?
): (string?, Store?)
	if on_done then
		profiles.enqueue(function(finish)
			local ok, err = pcall(function()
				save_snapshot_impl(root, id, name, note, bot_configs, activate, function(saved_id, st, serr, cx)
					finish(function() on_done(saved_id, st, serr, cx) end)
				end)
			end)
			if not ok then finish(function() on_done(nil, nil, tostring(err), nil) end) end
		end)
		return nil, nil
	end
	local saved_id, st = run_sync_in_queue(
		function() return save_snapshot_impl(root, id, name, note, bot_configs, activate, nil) end
	)
	return saved_id :: string?, st :: Store?
end

local function delete_impl(root: string, id: string, on_done: ((Store?, string?, any?) -> ())?): Store?
	local st, err, recovery = read_store_raw(root)
	if err then
		local msg = "删除预设失败：" .. err
		if on_done then
			on_done(nil, msg, nil)
			return nil
		end
		error(msg, 0)
	end
	if not st.profiles[id] then
		local msg = "找不到预设：" .. id
		if on_done then
			on_done(nil, msg, nil)
			return nil
		end
		error(msg, 0)
	end
	st.profiles[id] = nil
	local next_order: { string } = {}
	for _, existing in st.order do
		if existing ~= id then table.insert(next_order, existing) end
	end
	st.order = next_order
	if st.active == id then st.active = nil end
	return settle_store(root, st, recovery, on_done)
end

function profiles.delete(root: string, id: string, on_done: ((Store?, string?, any?) -> ())?): Store?
	if on_done then
		profiles.enqueue(function(finish)
			local ok, err = pcall(function()
				delete_impl(root, id, function(st, derr, cx)
					finish(function() on_done(st, derr, cx) end)
				end)
			end)
			if not ok then finish(function() on_done(nil, tostring(err), nil) end) end
		end)
		return nil
	end
	local st = run_sync_in_queue(function() return delete_impl(root, id, nil), nil end)
	return st :: Store
end

-- Validates, merges, and encodes a per-bot patch against the active profile without writing to disk.
-- Callers that also update bot.json can pre-validate both sides before committing either file.
function profiles.prepare_patch_bot(root: string, bot_name: string, model_patch: { [string]: any }): WritePlan?
	local st, err, recovery = read_store_raw(root)
	if err then error("更新预设失败：" .. err, 0) end
	local active_id = st.active
	if not active_id then return nil end
	local def = st.profiles[active_id]
	if not def then return nil end
	local overrides = if def.overrides then table.clone(def.overrides) else {}
	local cur: { [string]: any } = {}
	apply_layer(cur, def.defaults)
	apply_layer(cur, overrides[bot_name])
	for _, k in profiles.MODEL_KEYS do
		local v = model_patch[k]
		if v == tern.json.null then
			cur[k] = nil
		elseif v ~= nil then
			cur[k] = v
		end
	end
	local parsed, verr = validate_route(cur, active_id .. "." .. bot_name)
	if verr then error("更新预设失败：" .. verr, 0) end
	overrides[bot_name] = if route_non_empty(parsed) then parsed else nil
	def.overrides = if next(overrides) ~= nil then overrides else nil
	local text = encode_store(st)
	return {
		root = root,
		text = text,
		recovery = recovery,
	}
end

local function commit_plan_impl(plan: WritePlan, on_done: ((string?, any?) -> ())?)
	if on_done then
		write_store_text(plan.root, plan.text, plan.recovery, on_done)
		return
	end
	local finished = false
	local write_err: string? = nil
	write_store_text(plan.root, plan.text, plan.recovery, function(err)
		finished = true
		write_err = err
	end)
	if not finished then error("预设写入未完成：异步文件系统需要传入回调", 0) end
	if write_err then error(write_err, 0) end
end

function profiles.commit_plan_locked(plan: WritePlan, on_done: (string?, any?) -> ())
	require_write_queue()
	commit_plan_impl(plan, on_done)
end

function profiles.commit_plan(plan: WritePlan, on_done: ((string?, any?) -> ())?)
	if on_done then
		profiles.enqueue(function(finish)
			local ok, err = pcall(function()
				commit_plan_impl(plan, function(cerr, cx)
					finish(function() on_done(cerr, cx) end)
				end)
			end)
			if not ok then finish(function() on_done(tostring(err), nil) end) end
		end)
		return
	end
	run_sync_in_queue(function()
		commit_plan_impl(plan, nil)
		return nil, nil
	end)
end

function profiles.patch_bot(
	root: string,
	bot_name: string,
	model_patch: { [string]: any },
	on_done: ((boolean?, string?, any?) -> ())?
): boolean?
	if on_done then
		profiles.enqueue(function(finish)
			local ok, plan = pcall(profiles.prepare_patch_bot, root, bot_name, model_patch)
			if not ok then
				finish(function() on_done(nil, tostring(plan), nil) end)
				return
			end
			if not plan then
				finish(function() on_done(false, nil, nil) end)
				return
			end
			local ok_c, err_c = pcall(function()
				commit_plan_impl(plan, function(err, cx)
					if err then
						finish(function() on_done(nil, err, cx) end)
					else
						finish(function() on_done(true, nil, cx) end)
					end
				end)
			end)
			if not ok_c then finish(function() on_done(nil, tostring(err_c), nil) end) end
		end)
		return nil
	end
	local patched = run_sync_in_queue(function()
		local plan = profiles.prepare_patch_bot(root, bot_name, model_patch)
		if not plan then return false, nil end
		commit_plan_impl(plan, nil)
		return true, nil
	end)
	return patched :: boolean
end

return profiles
