--!strict
local fs = require("@lune/fs")
local process = require("@lune/process")
local mock = require("./mock_tern")
local api = mock.api :: any
api.runtime.os = process.os
mock.env.USERPROFILE = "C:\\Users\\测试 Bot"
-- selene: allow(incorrect_standard_library_use)
tern = api
local bots = require("../lib/bots")
local session_state = require("../lib/session_state")

local temp = process.env.TEMP or process.env.TMPDIR or "/tmp"
local root = temp .. "/tern-bots-history-" .. bots.new_session_id()
local function run(argv: { string }, opts: { stdin: string? }, done: (any) -> ())
	local child = process.create(argv[1], { table.unpack(argv, 2) })
	if opts.stdin then child.stdin:write(opts.stdin) end
	child.stdin:close()
	local stdout, stderr = child.stdout:readToEnd(), child.stderr:readToEnd()
	done({ status = child:status().code, stdout = stdout, stderr = stderr })
end
api.process = { run = run }
api.timer = function(_ms: number, done: () -> ()) done() end

local function record(id: string, agent: string): bots.SessionRec
	return { id = id, agent = agent, title = "", path = root .. "/" .. id .. ".jsonl" }
end

fs.writeDir(root)
local ok, err = pcall(function()
	local missing = record("missing", "omp")
	local omp = record("OMP 中文 [x]'", "omp")
	local pi = record("at-25", "pi")
	local too_late = record("at-26", "pi")
	local empty = record("empty", "omp")
	local cwd = [[C:\My Projects\项目]]
	fs.writeFile(omp.path, mock.encode({ title = "OMP 标题" }) .. "\r\n" .. mock.encode({ cwd = cwd }) .. "\r\n{}")
	local pi_header = mock.encode({ type = "session", cwd = cwd }) .. "\n"
	local title = mock.encode({ type = "session_info", name = "Pi 标题" })
	local invalid = "@@4\n\n" -- Malformed and blank lines count physically and cannot spoof framing.
	fs.writeFile(pi.path, pi_header .. invalid .. string.rep("bad json\n", 21) .. title)
	fs.writeFile(too_late.path, pi_header .. string.rep("\n", 24) .. title)
	fs.writeFile(empty.path, "")
	local calls = 0
	bots.load_session_heads({ missing, omp, pi, too_late, empty }, function()
		calls += 1
	end)
	assert(calls == 1 and missing.has_msg == nil, "missing session must not hide other sessions or itself")
	assert(omp.title == "OMP 标题" and omp.cwd == cwd and omp.has_msg == true, "lost OMP metadata")
	assert(pi.title == "Pi 标题" and pi.cwd == cwd and pi.has_msg == true, "lost line 25 or later records")
	assert(too_late.title == "" and too_late.has_msg == false and too_late.cwd == cwd, "read past line 25")
	assert(empty.has_msg == false, "empty session should be hidden")
	print("ok - real history reader: 25 physical lines, CRLF, Unicode, missing and malformed files")

	api.process.run = function() error("program not found") end
	calls = 0
	bots.load_session_heads({ missing }, function()
		calls += 1
	end)
	assert(calls == 1 and missing.has_msg == nil, "spawn error escaped or hid a session")
	api.process.run = function(_argv, _opts, done)
		done({ status = 1, stdout = "@@1\n@@\n", stderr = "read helper failed" })
	end
	calls = 0
	bots.load_session_heads({ missing }, function()
		calls += 1
	end)
	assert(calls == 1 and missing.has_msg == nil, "failed helper marked a record empty")
	api.process.run = run
	print("ok - history spawn and process failures keep records visible")

	local deletion_error: string? = "not called"
	bots.delete_session(omp.path, function(reason) deletion_error = reason end)
	assert(not fs.isFile(omp.path) and not deletion_error, "failed to delete an existing history file")
	local directory = root .. "/not-a-file.jsonl"
	fs.writeDir(directory)
	fs.writeFile(directory .. "/keep", "untouched")
	deletion_error = nil
	bots.delete_session(directory, function(reason) deletion_error = reason end)
	assert(deletion_error and fs.readFile(directory .. "/keep") == "untouched", "deleted a directory as history")
	print("ok - file-only deletion with errors reported")

	if process.os == "windows" then
		assert(bots.ROOT == "C:/Users/测试 Bot/bots" and session_state.folder_tail(cwd .. "\\") == "项目")
		local bot = bots.dir("test")
		mock.files[bot .. "/bot.json"] = mock.encode({ agent = "pi" })
		local launched, reason = pcall(bots.build_command, "test")
		assert(not launched and string.find(tostring(reason), "只支持 OMP", 1, true))
		local resumed, resume_error = pcall(bots.build_command, "test", "pi-session", nil, nil, 42, "pi")
		assert(not resumed and string.find(tostring(resume_error), "只支持 OMP", 1, true))
		print("ok - Windows profile, cwd tail, and unsupported Pi start/resume")
	end
end)
fs.removeDir(root)
assert(ok, tostring(err))
