--!strict
-- Feishu roster and IPC. The Bots panel owns the shared member and session UI.
local avatars = require("../lib/avatars")
local tf = require("../lib/textfield")
local feishu = {}

function feishu.new(): any
	return {
		filter = tf.new(""),
		members = {},
		by_key = {},
		selected = {},
		status = "loading",
		due = 0,
		revision = 0,
	}
end

function feishu.target(member: any): any return { bot = member.open_id, chat = member.chat_id } end

function feishu.run(s: any, request: any, done: (any) -> (), timeout: number?)
	local function finish(output: any)
		if not s.alive then return end
		done(output)
		s.cx:render()
	end
	local ok = pcall(function()
		tern.process.run({ "python3", "-I", tern.plugin.dir .. "/lib/feishu_bridge.py", "panel" }, {
			stdin = tern.json.encode(request),
			timeout_ms = timeout or 33000,
		}, function(res)
			local parsed, output = pcall(tern.json.decode, res.stdout)
			finish(if res.status == 0
					and parsed
					and type(output) == "table"
				then output
				else {
					status = "bridge_error",
					message = "无法确认飞书组件执行结果。请检查本机 Python 和 lark-cli。",
				})
		end)
	end)
	if not ok then finish({ status = "bridge_error", message = "无法启动飞书组件。" }) end
end

local function apply(s: any, output: any)
	local f = s.feishu
	local account = if output.status == "ready" then output.account else nil
	if account ~= f.account then
		if next(f.selected) then f.selection_stale = true end
		if f.account then
			tf.set(f.filter, "")
			f.search_open = false
		end
		f.selected, f.sel, f.expanded, f.blobs = {}, nil, nil, {}
		if
			s.dialog
			and (
				s.dialog.kind == "feishu-add"
				or s.dialog.kind == "feishu-profile"
				or s.dialog.kind == "feishu-history"
			)
		then
			s.dialog = nil
			s.focus = nil
		end
	end
	f.account, f.identity, f.status, f.message = account, output.identity, output.status, output.message
	f.members, f.by_key = {}, {}
	local blobs = {}
	for _, member in output.members or {} do
		local key = "feishu:" .. account .. ":" .. member.open_id
		member.key = key
		member.remote_name = member.name
		member.name = if member.alias ~= "" then member.alias else member.name
		member.about = if member.note ~= "" then member.note else member.description
		member.seed = key
		member.icon = if member.icon ~= "" then member.icon else nil
		if member.avatar_file then
			local cached = f.blobs and f.blobs[key]
			blobs[key] = if cached and cached.path == member.avatar_file
				then cached
				else { path = member.avatar_file, blob = avatars.load_blob(s.cx, member) }
			member.blob = blobs[key].blob
		end
		f.by_key[key] = member
		table.insert(f.members, member)
	end
	f.blobs = blobs
	for key, target in f.selected do
		local member = f.by_key[key]
		if not member or member.chat_id ~= target.chat then
			f.selected[key] = nil
			f.selection_stale = true
		end
	end
end

function feishu.refresh(s: any)
	local f = s.feishu
	if f.busy then return end
	local revision = f.revision
	f.busy = true
	feishu.run(s, { op = "status" }, function(output)
		f.busy = false
		if revision ~= f.revision then
			f.due = 0
			return
		end
		f.due = tern.now() + 15000
		apply(s, output)
	end)
end

function feishu.tick(s: any)
	local f = s.feishu
	if (s.page == "feishu" or next(f.selected)) and tern.now() >= f.due then feishu.refresh(s) end
end

function feishu.request(s: any, request: any, done: (any) -> ())
	local f = s.feishu
	if not f.account then
		done({ status = "signed_out", message = f.message or "请先刷新并确认飞书账号。" })
		return
	end
	request.account = f.account
	local expected = f.account
	-- Roster reads racing a newer write may finish out of order.
	local updates_roster = request.op == "favorite"
		or request.op == "remove"
		or request.op == "edit"
		or request.op == "reorder"
		or request.op == "open"
	if updates_roster then
		f.revision += 1
	end
	local revision = f.revision
	feishu.run(s, request, function(output)
		if f.account ~= expected then
			done({ status = "account_changed", message = "飞书账号已切换。请重新选择成员。" })
			return
		end
		if output.status == "account_changed" or output.status == "signed_out" then
			apply(s, output)
			feishu.refresh(s)
		elseif output.status == "ready" then
			f.due = tern.now() + 15000
			if output.members and revision == f.revision then apply(s, output) end
		end
		done(output)
	end)
end

function feishu.selected(s: any): { any }
	local selected = {}
	for _, member in s.feishu.members do
		if s.feishu.selected[member.key] then table.insert(selected, member) end
	end
	return selected
end

return feishu
