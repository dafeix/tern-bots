--!strict
local serde = require("@lune/serde")

local files: { [string]: string } = {}
local directories: { [string]: { string } } = {}
local kv: { [string]: any } = {}
local read_errors: { [string]: boolean } = {}
local hidden_paths: { [string]: boolean } = {}
local list_counts: { [string]: number } = {}
local read_counts: { [string]: number } = {}
local write_failures: { [string]: number } = {}

local array_tag = {}
local null = {}
local EMPTY_ARRAY_TOKEN = "__tern_mock_empty_array__"
local NULL_TOKEN = "__tern_mock_null__"

-- Lune's codec maps both an empty array and an empty object to an empty table.
local function decode(text: string): any
	local parts: { string } = {}
	local cursor, from = 1, 1
	while true do
		local at = string.find(text, '["%[n]', cursor)
		if not at then break end
		local char = string.sub(text, at, at)
		cursor = at + 1
		if char == '"' then
			while true do
				local stop = string.find(text, '["\\]', cursor)
				if not stop then break end
				if string.sub(text, stop, stop) == '"' then
					cursor = stop + 1
					break
				end
				cursor = stop + 2
			end
		else
			local finish = string.match(text, if char == "[" then "^%[%s*%]()" else "^null()", at)
			if finish then
				table.insert(parts, string.sub(text, from, at - 1))
				table.insert(parts, '"' .. (if char == "[" then EMPTY_ARRAY_TOKEN else NULL_TOKEN) .. '"')
				cursor, from = finish, finish
			end
		end
	end
	table.insert(parts, string.sub(text, from))
	local function restore(value: any): any
		if value == EMPTY_ARRAY_TOKEN then return setmetatable({}, array_tag) end
		if value == NULL_TOKEN then return null end
		if type(value) == "table" then
			for key, item in value do
				value[key] = restore(item)
			end
		end
		return value
	end
	return restore(serde.decode("json", table.concat(parts)))
end

local function encode(value: any): string
	local function prepare(item: any): any
		if item == null then return NULL_TOKEN end
		if type(item) ~= "table" then return item end
		if getmetatable(item) == array_tag and next(item) == nil then return EMPTY_ARRAY_TOKEN end
		local out = {}
		for key, child in item do
			out[key] = prepare(child)
		end
		return out
	end
	local raw = serde.encode("json", prepare(value))
	raw = string.gsub(raw, '"' .. EMPTY_ARRAY_TOKEN .. '"', "[]")
	return (string.gsub(raw, '"' .. NULL_TOKEN .. '"', "null"))
end

local mock = {
	getenv = function(name: string): string? return if name == "HOME" then "/mock home" else nil end,
	plugin = { dir = "/mock plugin", data = "/mock data" },
	kv = { get = function(key: string): any return kv[key] end },
	now = function(): number return 0 end,
	process = { run = function() error("mock disables process execution") end },
	json = {
		decode = decode,
		encode = encode,
		array = function(value: { any }?): { any } return setmetatable(value or {}, array_tag) end,
		null = null,
	},
	fs = {
		exists = function(path: string): boolean
			return not hidden_paths[path] and (files[path] ~= nil or directories[path] ~= nil)
		end,
		list = function(path: string): { string }
			list_counts[path] = (list_counts[path] or 0) + 1
			return table.clone(assert(directories[path], "missing mock directory: " .. path))
		end,
		read = function(path: string, max_bytes: number?): string
			read_counts[path] = (read_counts[path] or 0) + 1
			assert(not read_errors[path], "permission denied: " .. path)
			local raw = assert(files[path], "missing mock file: " .. path)
			return if max_bytes then string.sub(raw, 1, max_bytes) else raw
		end,
		write = function(path: string, value: string)
			local limit = write_failures[path]
			files[path] = if limit then string.sub(value, 1, limit) else value
		end,
		mkdir = function(path: string) directories[path] = directories[path] or {} end,
		remove = function(path: string)
			files[path], directories[path] = nil, nil
		end,
	},
}

return {
	api = mock,
	files = files,
	directories = directories,
	kv = kv,
	encode = encode,
	read_errors = read_errors,
	hidden_paths = hidden_paths,
	list_counts = list_counts,
	read_counts = read_counts,
	write_failures = write_failures,
	reset = function()
		table.clear(files)
		table.clear(directories)
		table.clear(kv)
		table.clear(read_errors)
		table.clear(hidden_paths)
		table.clear(list_counts)
		table.clear(read_counts)
		table.clear(write_failures)
	end,
}
