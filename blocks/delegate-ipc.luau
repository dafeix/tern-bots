--!strict
local process = require("./feishu-process")
local IPC = {}

function IPC.run(mode: string, payload: any?, timeout_ms: number, finish: (any, WindowCx?) -> ())
	process.run(
		"feishu_delegate.py",
		{ mode, "--state-dir", tern.plugin.data },
		if payload then tern.json.encode(payload) else nil,
		timeout_ms,
		function(result, cx)
			if result and result.status == 0 then
				local decoded, output = pcall(tern.json.decode, result.stdout)
				if decoded and type(output) == "table" then
					finish(output, cx)
					return
				end
			end
			finish({
				ok = false,
				message = if payload and payload.op == "send"
					then "无法确认发送结果。请先到飞书核对，不要直接重发。"
					else "无法读取本机大飞分身收件箱。请检查本机 Python。",
			}, cx)
		end
	)
end

return IPC
