--!strict
-- Window-side scheduling keeps receipts live without an open Bots panel.
local IPC = require("./delegate-ipc")
local INBOX = "tern-bots.inbox"
local PANEL = "tern-bots.panel"
local D = {}
local pending = 0
local scan_running, draft_running = false, false
local scan_due, draft_due = 0, 0
local REFRESH_MS = 3500
local RETRY_MS = 30000

local function local_panel(cx: WindowCx): number?
	local focused = cx.session:focused()
	local info = if focused then cx.session:pane(focused) else nil
	if not info or cx.hosts:current().kind ~= "local" then return nil end
	for _, p in cx.session:panes() do
		if p.block == PANEL and p.tab == info.tab and not p.parked then return p.pane end
	end
	return nil
end

local function state(count: number)
	if pending == count then return end
	pending = count
	tern.chrome.refresh()
end

function D.rows(): { any }
	if pending < 1 then return {} end
	return {
		{
			id = "feishu-inbox",
			label = "大飞分身 · 回复建议",
			text = tostring(pending) .. " 条待处理",
			tone = "accent",
			actions = { { id = "open-feishu-inbox", label = "查看建议" } },
		},
	}
end

function D.open(cx: WindowCx, id: string?)
	if cx.hosts:current().kind ~= "local" then
		cx:toast("info", "大飞分身 · 回复建议", "请在本机 Tern 会话中打开。")
		return
	end
	local focused = cx.session:focused()
	local info = if focused then cx.session:pane(focused) else nil
	local from_sidebar = info ~= nil and info.block == PANEL
	local content_anchor: number? = nil
	if info then
		for _, p in cx.session:panes() do
			if p.tab ~= info.tab or p.parked or p.floating then continue end
			if p.block == INBOX then
				cx.layout:focus(p.pane)
				cx.session:event(p.pane, { ev = "action", id = "main", act = "delegate-open", value = id })
				return
			end
			if from_sidebar and not content_anchor and p.block ~= PANEL then content_anchor = p.pane end
		end
	end
	-- Clicking the sidebar focuses it. Split the main content instead; if the sidebar is the whole tab,
	-- open below it to preserve the available width.
	local anchor = content_anchor or focused
	local opts = if anchor
		then {
			target = anchor,
			dir = if from_sidebar and not content_anchor then "down" else "right",
			ratio = 0.5,
			focus = true,
		}
		else { focus = true }
	local pane = cx:new_block(INBOX, {}, if anchor then "split" else "beside", opts)
	if pane then
		-- An open event is ephemeral; restoring a saved block must not mark anything read.
		cx.session:event(pane, { ev = "action", id = "main", act = "delegate-open", value = id })
	else
		cx:toast("error", "大飞分身 · 回复建议", "Run tern plugin reload tern-bots")
	end
end

local function schedule()
	tern.timer(REFRESH_MS, function(cx)
		if not cx then
			schedule()
			return
		end
		-- Claim only from a local tab. Non-local windows never transfer personal content.
		if cx.hosts:current().kind ~= "local" then
			schedule()
			return
		end
		IPC.run("panel", { op = "notify" }, 8000, function(output, fresh)
			schedule()
			if not output.ok then return end
			local id = if type(output.id) == "string" and string.match(output.id, "^[%w_%-]+$") then output.id else nil
			local count = tonumber(output.count) or 0
			if id and count > 0 and fresh and fresh.hosts:current().kind == "local" then
				local panel = local_panel(fresh)
				if panel then
					fresh.session:event(
						panel,
						{ ev = "action", id = "main", act = "delegate-notice", value = tostring(count) .. ":" .. id }
					)
				else
					-- The window toast API has no action button. The Bots widget retains
					-- a direct action to this receipt without reopening the panel by itself.
					fresh:toast(
						"info",
						"飞书 · 大飞分身",
						if count == 1
							then "收到新的待回复消息 · Bots → 查看建议"
							else tostring(count) .. " 条新待处理 · Bots → 查看建议"
					)
				end
			end
			local urgent = tonumber(output.urgent) or 0
			if urgent > 0 and fresh and fresh.hosts:current().kind == "local" then
				fresh:toast(
					"error",
					"飞书 · 重要消息",
					(if urgent == 1 then "1 条重要待回复" else tostring(urgent) .. " 条重要待回复")
						.. " · Bots → 查看建议"
				)
			end
			state(tonumber(output.pending) or 0)
			if not fresh or fresh.hosts:current().kind ~= "local" then return end
			if not output.enabled then
				scan_due, draft_due = 0, 0
				return
			end
			local now = tern.now()
			-- The backend shares the scan cooldown across windows; a slow model never holds that lock.
			if not scan_running and now >= scan_due then
				scan_running = true
				IPC.run("scan", nil, 90000, function(result)
					scan_running = false
					scan_due = tern.now() + (if result.ok then tonumber(result.wait_ms) or 0 else RETRY_MS)
				end)
			end
			if output.needs_draft and not draft_running and now >= draft_due then
				draft_running = true
				IPC.run("draft", nil, 160000, function(result)
					draft_running = false
					if not result.ok or result.health then draft_due = tern.now() + RETRY_MS end
				end)
			end
		end)
	end)
end

function D.start() schedule() end
return D
