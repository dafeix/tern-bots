--!strict
-- Host half: register the Bots sidebar block and answer window continuity/rail queries.
local bots = require("./lib/bots")
local panel = require("./blocks/panel")

local HOST_EPOCH = tern.sha256(tostring(os.time()) .. ":" .. tostring(tern.now()) .. ":" .. bots.new_session_id())

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	if type(ev.data) ~= "table" then return nil end
	if ev.data.op == "rail_epoch" then
		return {
			epoch = HOST_EPOCH,
			os = tern.runtime.os,
			has_rail = if type(ev.data.window) == "string" then panel.has_window_rail(ev.data.window) else nil,
		}
	elseif ev.data.op == "window_rail" and type(ev.data.window) == "string" then
		panel.set_window_rail(ev.data.window, ev.data.enabled == true, ev.data.os)
		return { ok = true, epoch = HOST_EPOCH }
	end
	return nil
end)

tern.block.define("panel", panel)
tern.block.define("inbox", require("./blocks/inbox"))
