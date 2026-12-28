--!strict
local IPC = {}

function IPC.run(mode: string, payload: any?, timeout_ms: number, finish: (any, WindowCx?) -> ())
	local homebrew = if tern.runtime.os == "macos" and tern.fs.exists("/opt/homebrew/bin/python3")
		then "/opt/homebrew/bin/python3"
		else "python3"
	-- Importing the bridge must not write bytecode under Tern's watched plugin directory.
	local script = tern.plugin.dir .. "/lib/feishu_delegate.py"
	local ok = pcall(function()
		tern.process.run({ homebrew, "-I", "-B", script, mode, "--state-dir", tern.plugin.data }, {
			stdin = if payload then tern.json.encode(payload) else nil,
			timeout_ms = timeout_ms,
		}, function(result, cx)
			local decoded, output = pcall(tern.json.decode, result.stdout)
			if result.status == 0 and decoded and type(output) == "table" then
				finish(output, cx)
			else
				finish({
					ok = false,
					message = if payload and payload.op == "send"
						then "无法确认发送结果。请先到飞书核对，不要直接重发。"
						else "无法读取本机大飞分身收件箱。",
				}, cx)
			end
		end)
	end)
	if not ok then finish({ ok = false, message = "无法启动本机大飞分身收件组件。" }, nil) end
end

return IPC
