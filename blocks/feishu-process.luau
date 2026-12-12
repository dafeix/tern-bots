--!strict
local process = {}

local function windows_path(path: string): string return (string.gsub(path, "\\", "/")) end

local function windows_candidates(): { string }
	-- The Store alias and py.exe may install Python. Do not run either launcher.
	local candidates: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(exe: string)
		local key = string.lower(exe)
		if not seen[key] and tern.fs.exists(exe) then
			seen[key] = true
			table.insert(candidates, exe)
		end
	end
	for entry in string.gmatch(tern.getenv("PATH") or "", "[^;]+") do
		local dir = windows_path((string.gsub(entry, '^"(.*)"$', "%1")))
		if string.match(dir, "^%a:/") and not string.find(string.lower(dir) .. "/", "/windowsapps/", 1, true) then
			add(string.gsub(dir, "/+$", "") .. "/python.exe")
		end
	end
	local appdata = tern.getenv("LOCALAPPDATA")
	if appdata then
		local root = windows_path(appdata) .. "/Programs/Python"
		local ok, versions = pcall(tern.fs.list, root)
		if ok then
			local installed: { number } = {}
			for _, folder in versions do
				local minor = tonumber(string.match(folder, "^Python3(%d+)$"))
				if minor and minor >= 10 then table.insert(installed, minor) end
			end
			table.sort(installed, function(a, b) return a > b end)
			for _, minor in installed do
				add(root .. "/Python3" .. tostring(minor) .. "/python.exe")
			end
		end
	end
	return candidates
end

local detected: string? = nil
local function windows_python(done: (string?) -> ())
	if detected then
		done(detected)
		return
	end
	local candidates = windows_candidates()
	local function probe(first: number)
		for index = first, #candidates do
			local exe = candidates[index]
			local ok, wait = pcall(tern.process.run, {
				exe,
				"-I",
				"-S",
				"-c",
				"import sys; print('tern-feishu-python' if sys.version_info >= (3, 10) else '')",
			}, { timeout_ms = 2000 })
			if ok then
				wait:next(function(result)
					if result and result.status == 0 and string.match(result.stdout, "^tern%-feishu%-python%s*$") then
						detected = exe
						done(exe)
					else
						probe(index + 1)
					end
				end)
				return
			end
		end
		done(nil)
	end
	probe(1)
end

function process.run(script: string, args: { string }, stdin: string?, timeout: number, finish: (any, WindowCx?) -> ())
	local function launch(command: string?)
		if not command then
			finish(nil, nil)
			return
		end
		local argv = { command, "-B", "-X", "utf8", "-I", tern.plugin.dir .. "/lib/" .. script }
		for _, arg in args do
			table.insert(argv, arg)
		end
		local ok, wait = pcall(tern.process.run, argv, { stdin = stdin, timeout_ms = timeout })
		if not ok then
			finish(nil, nil)
			return
		end
		wait:next(function(result, _, cx) finish(result, cx) end)
	end
	local override = tern.getenv("TERN_FEISHU_PYTHON")
	if override and override ~= "" then
		local valid = tern.runtime.os ~= "windows"
			or string.match(string.lower(windows_path(override)), "^%a:/.*%.exe$")
		launch(if valid then override else nil)
	elseif tern.runtime.os == "windows" then
		windows_python(launch)
	else
		local homebrew = "/opt/homebrew/bin/python3"
		launch(if tern.runtime.os == "macos" and tern.fs.exists(homebrew) then homebrew else "python3")
	end
end

return process
