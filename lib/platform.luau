--!strict
local tern_types = require("./tern_types")
local tern: tern_types.Api = tern

local platform = {}
platform.windows = tern.runtime.os == "windows"

function platform.path(path: string): string return if platform.windows then (string.gsub(path, "\\", "/")) else path end

function platform.git_program(relative: string): string?
	local git = (tern.getenv("ProgramFiles") or "C:/Program Files") .. "/Git/" .. relative
	if tern.fs.exists(git) then return platform.path(git) end
	local local_appdata = tern.getenv("LOCALAPPDATA")
	if local_appdata then
		git = local_appdata .. "/Programs/Git/" .. relative
		if tern.fs.exists(git) then return platform.path(git) end
	end
	return nil
end

-- Pass paths as data on stdin, never as part of a PowerShell command.
function platform.powershell(script: string): { string }
	return {
		"powershell.exe",
		"-NoLogo",
		"-NoProfile",
		"-NonInteractive",
		"-STA",
		"-Command",
		"$ErrorActionPreference = 'Stop'; [Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false);\n"
			.. script,
	}
end

function platform.powershell_command(script: string): string
	-- Launch.command is parsed by Tern's configurable shell first. Pass an
	-- ASCII argument rather than exposing paths or PowerShell quoting to it.
	local bytes = buffer.create(2 * #script)
	local offset = 0
	for _, cp in utf8.codes(script) do
		if cp >= 0x10000 then
			cp -= 0x10000
			buffer.writeu16(bytes, offset, 0xD800 + bit32.rshift(cp, 10))
			offset += 2
			cp = 0xDC00 + bit32.band(cp, 0x3FF)
		end
		buffer.writeu16(bytes, offset, cp)
		offset += 2
	end
	return "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand "
		.. tern.base64.encode(buffer.readstring(bytes, 0, offset))
end

return platform
