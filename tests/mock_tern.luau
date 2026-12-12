--!strict
local serde = require("@lune/serde")

local files: { [string]: string } = {}
local directories: { [string]: { string } } = {}
local kv: { [string]: any } = {}

local env: { [string]: string } = { HOME = "/mock home" }
local mock = {
	runtime = { os = "macos" },
	getenv = function(name: string): string? return env[name] end,
	plugin = { dir = "/mock plugin", data = "/mock data" },
	kv = { get = function(key: string): any return kv[key] end },
	json = {
		decode = function(text: string): any return serde.decode("json", text) end,
		encode = function(value: any): string return serde.encode("json", value) end,
	},
	fs = {
		exists = function(path: string): boolean return files[path] ~= nil or directories[path] ~= nil end,
		list = function(path: string): { string }
			return table.clone(assert(directories[path], "missing mock directory: " .. path))
		end,
		read = function(path: string): string return assert(files[path], "missing mock file: " .. path) end,
		write = function(path: string, text: string) files[path] = text end,
		mkdir = function(path: string) directories[path] = directories[path] or {} end,
	},
}

return {
	api = mock,
	env = env,
	files = files,
	directories = directories,
	kv = kv,
	encode = function(value: any): string return serde.encode("json", value) end,
	reset = function()
		table.clear(files)
		table.clear(directories)
		table.clear(kv)
	end,
}
