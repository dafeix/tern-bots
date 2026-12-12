--!strict
-- The persistent KV contract shared by the window and sidebar block.
local bots = require("./bots")
local platform = require("./platform")
local tern_types = require("./tern_types")
local tern: tern_types.Api = tern

local state = {}

state.keys = table.freeze({
	ACTIVE_SESSION_ID = "active_session_id",
	AUTO_TIDY_TASK_ID = "auto_tidy_task_id",
	BOT_ORDER = "bot_order",
	FEISHU_PANES = "feishu_acp_panes",
	FOCUSED_CWD = "focused_cwd",
	FOCUSED_PANE = "focused_pane",
	LAST_FAILURE = "last_failure",
	LAUNCH_PREFIX = "launch:",
	LIVE_PANES = "live_panes",
	LIVE_SIDS = "live_sids",
	LIVE_SNAPSHOT = "live_snapshot",
	PANEL_SESSIONS = "panel_sessions",
	PARENT_PANES = "parent_panes",
	WINDOW_NAV = "window_nav",
})

local function session_key(sid: number?): string
	return if sid ~= nil then "s-" .. tostring(math.floor(sid)) else "default"
end

function state.kv_for_session(base: string, sid: number?): string return base .. ":" .. session_key(sid) end

function state.read_last_failure(sid: number?): { [string]: any }?
	local ok, raw = pcall(tern.kv.get, state.kv_for_session(state.keys.LAST_FAILURE, sid))
	return if ok and bots.is_recent_failure(raw) then raw else nil
end

function state.folder_tail(path: string?): string
	if not path or path == "" then return "" end
	return string.match(platform.path(path), "([^/]+)/*$") or path
end

return state
