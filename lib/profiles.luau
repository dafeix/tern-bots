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
	return r.agent ~= nil or r.model ~= nil or r.fallbackAgent ~= nil or r.fallbackModel ~= nil or r.fallbackAuto ~= nil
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

local function write_copy(path: string, text: string)
	tern.fs.write(path, text)
	if tern.fs.read(path, MAX_BYTES + 1) ~= text then error("预设写入校验失败：" .. path, 0) end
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

local function write_store_text(root: string, text: string, recovery: string?)
	local main_path = root .. "/" .. FILE_NAME
	local journal_path = root .. "/" .. JOURNAL_NAME
	if recovery then write_copy(main_path, recovery) end
	write_copy(journal_path, text)
	write_copy(main_path, text)
	pcall(tern.fs.remove, journal_path)
end

local function write_store(root: string, store: Store, recovery: string?)
	local text = encode_store(store)
	write_store_text(root, text, recovery)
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

function profiles.set_active(root: string, id: string?): Store
	local st, err, recovery = read_store_raw(root)
	if err then error("切换预设失败：" .. err, 0) end
	if id ~= nil and id ~= "" then
		if not st.profiles[id] then error("找不到预设：" .. id, 0) end
		st.active = id
	else
		st.active = nil
	end
	write_store(root, st, recovery)
	return st
end

function profiles.save_snapshot(
	root: string,
	id: string?,
	name: string,
	note: string?,
	bot_configs: { [string]: { [string]: any } },
	activate: boolean?
): (string, Store)
	local clean_name = trim(name)
	if clean_name == "" or #clean_name > 96 then error("预设名称不能为空且不超过 96 字节", 0) end
	local st, err, recovery = read_store_raw(root)
	if err then error("保存预设失败：" .. err, 0) end
	local target_id = if id and trim(id) ~= "" then trim(id) else profiles.slug_from_name(clean_name, st.profiles)
	if not profiles.is_valid_id(target_id) then
		error("预设 ID 仅允许字母、数字、_ 或 -（1–32 位）", 0)
	end
	local is_new = st.profiles[target_id] == nil
	if is_new and #st.order >= MAX_PROFILES then
		error("预设数量已达上限（" .. tostring(MAX_PROFILES) .. "）", 0)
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
			if verr then error("保存预设失败：" .. verr, 0) end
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
	write_store(root, st, recovery)
	return target_id, st
end

function profiles.delete(root: string, id: string): Store
	local st, err, recovery = read_store_raw(root)
	if err then error("删除预设失败：" .. err, 0) end
	if not st.profiles[id] then error("找不到预设：" .. id, 0) end
	st.profiles[id] = nil
	local next_order: { string } = {}
	for _, existing in st.order do
		if existing ~= id then table.insert(next_order, existing) end
	end
	st.order = next_order
	if st.active == id then st.active = nil end
	write_store(root, st, recovery)
	return st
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

function profiles.commit_plan(plan: WritePlan) write_store_text(plan.root, plan.text, plan.recovery) end

function profiles.patch_bot(root: string, bot_name: string, model_patch: { [string]: any }): boolean
	local plan = profiles.prepare_patch_bot(root, bot_name, model_patch)
	if not plan then return false end
	profiles.commit_plan(plan)
	return true
end

return profiles
