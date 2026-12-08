--!strict
-- Persona bots beside Carly: left sidebar toggle, live bot tracking, chrome tab titles & widget,
-- workspace launch, quick ask, memory tidy-up, and Carly delegation.

local bots = require("./lib/bots")

local KIND = "tern-bots.panel"
local WIDTH = 38
local LIVE_KV_KEY = "live_panes"
local prev_focus: { [number]: number } = {}
local AUTO_TIDY_TASK_KV = "auto_tidy_task_id"
local LAST_FAILURE_KV = "last_failure"

export type LiveBotEntry = {
	pane: number,
	tab: number?,
	bot: string,
	cwd: string,
	state: string,
	last_message: string?,
	sid: string?,
}
-- Pane -> bot name (persisted in kv so reloads keep tracking active tabs/panes)
local function read_live_map(): { [string]: string }
	local ok, raw = pcall(tern.kv.get, LIVE_KV_KEY)
	if ok and type(raw) == "table" then
		local out: { [string]: string } = {}
		for k, v in raw do
			if type(k) == "string" and type(v) == "string" then
				out[k] = v
			end
		end
		return out
	end
	return {}
end

local function write_live_map(map: { [string]: string })
	pcall(tern.kv.set, LIVE_KV_KEY, map)
end

local LIVE_SIDS_KV = "live_sids"
-- Pane -> omp session id, so the history list can hide sessions that are open.
local function read_live_sids(): { [string]: string }
	local ok, raw = pcall(tern.kv.get, LIVE_SIDS_KV)
	local out: { [string]: string } = {}
	if ok and type(raw) == "table" then
		for k, v in raw do
			if type(k) == "string" and type(v) == "string" then
				out[k] = v
			end
		end
	end
	return out
end

local function register_live_pane(pane: number, bot: string)
	local map = read_live_map()
	map[tostring(pane)] = bot
	write_live_map(map)
end

local function unregister_live_pane(pane: number)
	local map = read_live_map()
	local k = tostring(pane)
	if map[k] ~= nil then
		map[k] = nil
		write_live_map(map)
	end
end

local function find_pane(cx: WindowCx, id: number?): PaneInfo?
	if id == nil then
		return nil
	end
	for _, p in cx.session:panes() do
		if p.pane == id then
			return p
		end
	end
	return nil
end

local function focused_cwd(cx: WindowCx): string?
	local f = cx.session:focused()
	if not f then
		return nil
	end
	local p = find_pane(cx, f)
	if p and type(p.cwd) == "string" and p.cwd ~= "" and p.block ~= KIND then
		return p.cwd
	end
	-- If sidebar is currently focused, check the previous focused pane or active tab's other panes
	local pf = prev_focus[f]
	if pf then
		local pp = find_pane(cx, pf)
		if pp and type(pp.cwd) == "string" and pp.cwd ~= "" then
			return pp.cwd
		end
	end
	local tab = if p then p.tab else nil
	if tab then
		for _, op in cx.session:panes() do
			if op.tab == tab and op.pane ~= f and op.block ~= KIND and type(op.cwd) == "string" and op.cwd ~= "" then
				return op.cwd
			end
		end
	end
	return nil
end

local function folder_tail(path: string?): string
	if not path or path == "" then
		return ""
	end
	return string.match(path, "([^/]+)/*$") or path
end

local function collect_live_bots(cx: WindowCx): { LiveBotEntry }
	local map = read_live_map()
	local agents = cx.agents:list()
	local pane_tab: { [number]: number } = {}
	for _, p in cx.session:panes() do
		if p.tab then
			pane_tab[p.pane] = p.tab
		end
	end

	local alive_panes: { [string]: boolean } = {}
	local out: { LiveBotEntry } = {}
	local sids = read_live_sids()
	for _, a in agents do
		local k = tostring(a.pane)
		alive_panes[k] = true
		local bot_name = map[k]
		if not bot_name then
			-- Also infer from cwd == ~/bots/<name> if launched manually
			for _, n in bots.list_names() do
				if a.cwd == bots.dir(n) then
					bot_name = n
					map[k] = n
					break
				end
			end
		end
		if bot_name and bots.is_bot(bot_name) then
			local preview = if type(a.last_message) == "string" and a.last_message ~= ""
				then string.gsub(string.sub(a.last_message, 1, 140), "%s+", " ")
				else nil
			table.insert(out, {
				pane = a.pane,
				tab = pane_tab[a.pane],
				bot = bot_name,
				cwd = a.cwd,
				state = a.state,
				last_message = preview,
				sid = sids[k],
			})
		end
	end

	-- Prune dead panes from live map
	local pruned = false
	for k, _ in map do
		if not alive_panes[k] then
			map[k] = nil
			pruned = true
		end
	end
	if pruned then
		write_live_map(map)
	end
	local sids_pruned = false
	for k, _ in sids do
		if not alive_panes[k] then
			sids[k] = nil
			sids_pruned = true
		end
	end
	if sids_pruned then
		pcall(tern.kv.set, LIVE_SIDS_KV, sids)
	end
	return out
end

local function sync_live_snapshot(cx: WindowCx)
	local entries = collect_live_bots(cx)
	pcall(tern.kv.set, "live_snapshot", tern.json.array(entries))
	local fcwd = focused_cwd(cx)
	pcall(tern.kv.set, "focused_cwd", fcwd)
	tern.chrome.refresh()
end

local function read_last_failure(): { [string]: any }?
	local ok, raw = pcall(tern.kv.get, LAST_FAILURE_KV)
	if ok and type(raw) == "table" and type(raw.line) == "string" then
		return raw
	end
	return nil
end

local function find_watcher_bot(): string?
	for _, m in bots.list() do
		if m.watch_failures then
			return m.name
		end
	end
	return nil
end

local function ensure_auto_tidy_schedule()
	local any_auto = false
	for _, m in bots.list() do
		if m.auto_tidy then
			any_auto = true
			break
		end
	end
	local ok_id, saved_id = pcall(tern.kv.get, AUTO_TIDY_TASK_KV)
	local existing_id = if ok_id and type(saved_id) == "number" then saved_id else nil

	if not any_auto then
		if existing_id then
			pcall(tern.carly.cancel, existing_id)
			pcall(tern.kv.set, AUTO_TIDY_TASK_KV, nil)
		end
		return
	end

	if existing_id then
		for _, t in tern.carly.tasks() do
			if t.id == existing_id then
				return
			end
		end
	end

	local ok_sched, new_id = pcall(tern.carly.schedule, {
		title = "Bots daily memory tidy-up",
		when = "daily 23:30",
		once = false,
		prompt = "Check plugins[\"tern-bots\"].list_bots() and run plugins[\"tern-bots\"].tidy_auto_bots() to summarize recent memories for bots that opted into auto-tidy.",
	})
	if ok_sched and type(new_id) == "number" then
		pcall(tern.kv.set, AUTO_TIDY_TASK_KV, new_id)
	end
end
local function panel_side(cx: WindowCx, tab: number, pane: number): string?
	local layout = cx.session:layout(tab)
	local function find(node: any, split: string?, index: number): string?
		if node.pane == pane then
			if split == "right" then
				return if index == 1 then "left" else "right"
			end
			if split == "down" then
				return if index == 1 then "up" else "down"
			end
			return nil
		end
		for i = 1, 2 do
			if node[i] then
				local side = find(node[i], node.split, i)
				if side then
					return side
				end
			end
		end
		return nil
	end
	return if layout then find(layout.root, nil, 0) else nil
end

-- The pane new bot sessions split off: the focused pane, or when the Bots panel
-- itself has focus, the pane that had focus before it (else any other pane in its tab).
local function anchor_pane(cx: WindowCx): number?
	local f = cx.session:focused()
	if not f then
		return nil
	end
	local p = find_pane(cx, f)
	if p and p.block ~= KIND then
		return f
	end
	local pf = prev_focus[f]
	local pp = find_pane(cx, pf)
	if p and pp and pp.tab == p.tab and pp.block ~= KIND then
		return pf
	end
	if p and p.tab then
		for _, op in cx.session:panes() do
			if op.tab == p.tab and op.pane ~= f and op.block ~= KIND then
				return op.pane
			end
		end
	end
	return f
end

-- Keep the sidebar and existing layout intact. Prefer growing the Bot area
-- over repeatedly shrinking the dispatcher's pane.
local function bot_split(cx: WindowCx, anchor: number): (number?, ("right" | "down")?)
	local tab = cx.session:tab_of(anchor)
	local layout = if tab then cx.session:layout(tab) else nil
	if not layout or not layout.root then return nil, nil end
	local live = read_live_map()
	local sidebar: { [number]: boolean } = {}
	for _, p in cx.session:panes() do
		if p.tab == tab and p.block == KIND then sidebar[p.pane] = true end
	end
	local best: number? = nil
	local direction: ("right" | "down")? = nil
	local best_rank, best_area = 0, 0
	local function visit(node: any, width: number, height: number)
		if node.pane then
			if sidebar[node.pane] and node.pane ~= anchor then return end
			local right = width >= 0.44 and height >= 0.24
			local down = width >= 0.22 and height >= 0.48
			if not right and not down then return end
			local rank = if live[tostring(node.pane)] then 3 elseif node.pane == anchor then 2 else 1
			local area = width * height
			if rank > best_rank or (rank == best_rank and area > best_area) then
				best, best_rank, best_area = node.pane, rank, area
				-- Shares are normalized to the tab; bias a wide workspace toward columns.
				direction = if right and (not down or width * 1.8 >= height) then "right" else "down"
			end
			return
		end
		local ratio = node.ratio
		if node.split == "right" then
			visit(node[1], width * ratio, height)
			visit(node[2], width * (1 - ratio), height)
		else
			visit(node[1], width, height * ratio)
			visit(node[2], width, height * (1 - ratio))
		end
	end
	visit(layout.root, 1, 1)
	return best, direction
end

-- Opens beside or below an existing block, falling back to a tab if none fits.
-- `prompt` is the first message; `session_id` resumes sidebar history.
local function start_bot(cx: WindowCx, name: string, prompt: string, cwd_override: string?, session_id: string?, anchor_override: number?, reply_file: string?): (number, string)
	if not bots.is_bot(name) then
		error("no bot named " .. name)
	end
	local cmd, sid, agent = bots.build_command(name, session_id, prompt, reply_file)
	local target_cwd = if type(cwd_override) == "string" and cwd_override ~= "" then cwd_override else bots.dir(name)
	local anchor = anchor_override or anchor_pane(cx)
	local pane: number? = nil
	if anchor then
		local target, direction = bot_split(cx, anchor)
		if target and direction then
			pane = cx.layout:split(target, direction, { cwd = target_cwd, command = cmd })
		end
	end
	if pane == nil then
		pane = cx.layout:new_tab({ cwd = target_cwd, command = cmd })
	end
	if pane == nil then
		error("无法打开新会话")
	end
	register_live_pane(pane, name)
	if sid then
		local sids = read_live_sids()
		sids[tostring(pane)] = sid
		pcall(tern.kv.set, LIVE_SIDS_KV, sids)
	end
	sync_live_snapshot(cx)
	return pane, agent
end

-- Local CLI bridge. Only claim explicit opens of private dispatch request files.
tern.route.open(function(req, cx)
	local path = req.path
	local prefix = bots.ROOT .. "/.dispatch-"
	if req.origin ~= "cli" or string.sub(path, 1, #prefix) ~= prefix then return nil end
	local token = string.match(string.sub(path, #prefix + 1), "^([A-Za-z0-9]+)/request%.json$")
	if not token then return nil end
	local result_path = prefix .. token .. "/result.json"
	if tern.fs.exists(result_path) or not tern.fs.exists(path) then return { handled = true } end
	local function respond(value)
		if tern.fs.exists(path) then tern.fs.write(result_path, tern.json.encode(value)) end
	end
	local ok, problem = pcall(function()
		local request = tern.json.decode(tern.fs.read(path, 65536))
		if type(request) ~= "table" then error("请求必须是 JSON 对象") end
		if request.op == "list" then
			local entries = {}
			for _, name in bots.list_names() do
				local meta = bots.get_meta(name)
				table.insert(entries, { bot = name, about = meta.about, agent = meta.agent, model = meta.model })
			end
			respond({ bots = tern.json.array(entries) })
			return
		end
		local tasks = request.tasks
		if request.op ~= "dispatch" or type(tasks) ~= "table" or #tasks == 0 or #tasks > 8 then
			error("每批必须提供 1–8 项任务")
		end
		for _, task in tasks do
			if type(task) ~= "table" or type(task.bot) ~= "string" or task.bot == "嘎子" or not bots.is_bot(task.bot)
				or type(task.prompt) ~= "string" or not string.find(task.prompt, "%S")
				or (task.cwd ~= nil and (type(task.cwd) ~= "string" or string.sub(task.cwd, 1, 1) ~= "/" or not tern.fs.exists(task.cwd))) then
				error("任务须指定有效的非嘎子 Bot、非空 prompt；cwd 若提供，须为存在的绝对路径")
			end
		end
		local anchor = request.anchor
		if anchor ~= nil and (type(anchor) ~= "number" or not find_pane(cx, anchor)) then
			error("找不到发起派单的 Tern 分块")
		end
		local results = {}
		local remaining = #tasks
		local function finish(index, result)
			results[index] = result
			remaining -= 1
			if remaining == 0 then respond({ results = results }) end
		end
		for index, task in tasks do
			local result: { [string]: any } = { bot = task.bot }
			local launched, failure = pcall(function()
				local reply_file = prefix .. token .. "/pi-" .. tostring(index) .. ".json"
				local pane, agent = start_bot(cx, task.bot, task.prompt, task.cwd, nil, anchor, reply_file)
				result.pane = pane
				-- If the old tab was full, grow the new one for the rest of this batch.
				if anchor == nil or cx.session:tab_of(anchor) ~= cx.session:tab_of(pane) then
					anchor = pane
				end
				-- Launch-time prompts can arrive after the pane first reports idle.
				local deadline = tern.now() + 115000
				if agent == "pi" then
					local function collect_pi()
						if not tern.fs.exists(path) then return end
						if tern.fs.exists(reply_file) then
							local reply = tern.json.decode(tern.fs.read(reply_file))
							result.reply = reply.reply
							result.error = reply.error
							finish(index, result)
						elseif tern.now() >= deadline then
							result.error = "等待 Pi 首轮回复超时；请检查分块"
							finish(index, result)
						else
							tern.timer(300, collect_pi)
						end
					end
					tern.timer(300, collect_pi)
					return
				end
				local function wait_for_reply(active_cx: WindowCx?)
					if not tern.fs.exists(path) then return end
					local remaining_ms = math.floor(deadline - tern.now())
					if not active_cx or remaining_ms <= 0 then
						result.error = "等待 Bot 回复超时；请检查分块和产物"
						finish(index, result)
						return
					end
					active_cx.agents:wait(pane, { timeout = remaining_ms }):next(function(text, err)
						if not err and (not text or text == "") then
							tern.timer(500, wait_for_reply)
						else
							result.error = err
							result.reply = text
							finish(index, result)
						end
					end)
				end
				wait_for_reply(cx)
			end)
			if not launched then
				result.error = tostring(failure)
				finish(index, result)
			end
		end
	end)
	if not ok then respond({ error = tostring(problem) }) end
	return { handled = true }
end)

local function focus_bot_pane(cx: WindowCx, pane: number): boolean
	for _, p in cx.session:panes() do
		if p.pane == pane then
			cx.layout:focus(pane)
			return true
		end
	end
	return false
end

local function toggle_sidebar(cx: WindowCx)
	local f = cx.session:focused()
	local fi = find_pane(cx, f)
	local tab = if fi then fi.tab else nil
	if tab == nil then
		return
	end

	local existing: number? = nil
	for _, p in cx.session:panes() do
		if p.block == KIND and p.tab == tab then
			existing = p.pane
			break
		end
	end

	if existing ~= nil then
		if f == existing then
			cx.layout:close(existing)
			local pf = prev_focus[existing]
			if pf ~= nil then
				for _, p in cx.session:panes() do
					if p.pane == pf then
						cx.layout:focus(pf)
						break
					end
				end
			end
			return
		end
		cx.layout:focus(existing)
		if f ~= nil then
			prev_focus[existing] = f
		end
		return
	end

	pcall(tern.fs.remove, tern.plugin.data .. "/panel-cols")
	local new_pane = if f ~= nil then cx.layout:split(f, "left", { block = KIND }) else nil
	if new_pane == nil then
		new_pane = cx:new_block(KIND, {}, "split")
	end
	if new_pane == nil then
		cx:toast("error", "Bots sidebar unavailable", "Run tern plugin reload tern-bots")
		return
	end
	if f ~= nil then
		prev_focus[new_pane] = f
	end

	tern.timer(400, function(cx2: WindowCx)
		local ok, data = pcall(tern.fs.read, tern.plugin.data .. "/panel-cols")
		if not ok or type(data) ~= "string" then
			return
		end
		local c = tonumber(data)
		local placed = panel_side(cx2, tab :: number, new_pane :: number)
		if c ~= nil and c > WIDTH + 2 and (placed == "left" or placed == "right") then
			cx2.layout:resize(new_pane :: number, if placed == "left" then "right" else "left", -(c - WIDTH))
		end
	end)
end

local function pick_bot(cx: WindowCx, placeholder: string, cb: (name: string, cx: WindowCx) -> ())
	local names = bots.list_names()
	if #names == 0 then
		cx:toast("error", "No bots", "Create ~/bots/<name>/SOUL.md or open the Bots sidebar.")
		return
	end
	local items: { PickItem } = {}
	for _, n in names do
		table.insert(items, { label = n, detail = bots.first_line(n), icon = "sparkle" })
	end
	cx:pick({ items = items, placeholder = placeholder, icon = "sparkle" }):next(function(item, _, picked_cx)
		if item and picked_cx then
			cb(item.label, picked_cx)
		end
	end)
end

local function run_tidy_up(cx: WindowCx, bot_name: string)
	if not bots.is_bot(bot_name) then
		cx:toast("error", "整理记忆失败", "Bot 不存在: " .. bot_name)
		return
	end

	-- Gather recent transcripts from live panes of this bot (if any)
	local excerpts: { string } = {}
	for _, entry in collect_live_bots(cx) do
		if entry.bot == bot_name then
			local ok, msgs = pcall(function()
				return cx.agents:transcript(entry.pane, { last = 20 })
			end)
			if ok and type(msgs) == "table" and #msgs > 0 then
				table.insert(excerpts, "### 活跃会话 (" .. folder_tail(entry.cwd) .. ")")
				for _, m in msgs do
					local text = string.sub(m.text or "", 1, 500)
					if text ~= "" then
						table.insert(excerpts, "- " .. m.role .. ": " .. string.gsub(text, "\n", " "))
					end
				end
			end
		end
	end

	local mem = bots.read_memory(bot_name)
	local topics = bots.list_memory_topics(bot_name)
	local topics_str = if #topics > 0 then table.concat(topics, ", ") else "(无)"
	local chat_dump = if #excerpts > 0 then table.concat(excerpts, "\n") else "(当前无活跃会话记录；请梳理并精简现有 MEMORY.md，去重合并并归档过长细节到 memory/<topic>.md)"

	local prompt = table.concat({
		"整理记忆任务：请维护你作为「" .. bot_name .. "」的长期记忆。",
		"要求：",
		"1. 保持 " .. bots.dir(bot_name) .. "/MEMORY.md 精炼（建议不超过 60 行）：每条事实一行、以 `- ` 开头、最新在前、带日期 YYYY-MM-DD、绝不记录密钥/Token。",
		"2. 把长篇技术细节、项目上下文或过时流水归档到 `" .. bots.dir(bot_name) .. "/memory/<topic>.md`，并在 MEMORY.md 中保留简短索引。",
		"3. 从下面近期活跃对话中提取值得长期记住的事实（主人偏好、项目约定、关键结论）写入 MEMORY.md。",
		"4. 完成后只回复一句简短整理摘要。",
		"",
		"现有 memory/ 主题文件：" .. topics_str,
		"",
		"近期对话摘录：",
		chat_dump,
		"",
		"当前 MEMORY.md：",
		mem,
	}, "\n")

	cx:toast("info", "开始整理记忆", bot_name .. " 正在梳理 MEMORY.md…")
	local pane = start_bot(cx, bot_name, prompt, bots.dir(bot_name))
	local today = os.date("%Y-%m-%d %H:%M")
	cx.agents:wait(pane, { timeout = 115000 }):next(function(text, err)
		if err then
			cx:toast("error", bot_name .. " 整理记忆失败", tostring(err))
		else
			bots.write_json(bot_name, { lastTidy = today })
			cx:toast("success", bot_name .. " 记忆已整理", string.sub(text or "MEMORY.md 已更新", 1, 120))
		end
	end)
end

-- Chrome: tab titles show "🤖 <bot> · <folder>" for bot tabs
tern.chrome.tab_title(function(tab: TabInfo): string?
	if tab.name then
		return nil
	end
	local map = read_live_map()
	local bot = map[tostring(tab.pane)]
	if not bot then
		return nil
	end
	local tail = folder_tail(tab.cwd)
	if tail == "" or tail == bot then
		return bot
	end
	return bot .. " · " .. tail
end)

-- Chrome: footer widget showing live bot status & quick jump card
tern.chrome.widget("bots", {
	name = "Bots",
	description = "Live persona bots status & jump card",
	icon = "sparkle",
	styles = { "text" },
	render = function(_pane)
		local ok, entries = pcall(tern.kv.get, "live_snapshot")
		local list: { LiveBotEntry } = if ok and type(entries) == "table" then entries else {}
		if #list == 0 then
			return {
				text = "Bots",
				tone = "muted",
				title = "No running bots · click to toggle sidebar",
				command = "plugin.tern-bots.sidebar",
			}
		end

		local working = 0
		local waiting = 0
		local card: { WidgetCardRow } = {}
		for _, e in list do
			local st_label = "空闲"
			local tone = "muted"
			if e.state == "working" then
				working += 1
				st_label = "运行中"
				tone = "accent"
			elseif e.state == "waiting_input" then
				waiting += 1
				st_label = "等你确认"
				tone = "warn"
			elseif e.state == "exited" then
				st_label = "已退出"
			end
			local tail = folder_tail(e.cwd)
			local label_text = e.bot .. (if tail ~= "" and tail ~= e.bot then " · " .. tail else "")
			table.insert(card, {
				id = "pane:" .. tostring(e.pane),
				label = label_text,
				text = st_label,
				tone = tone,
				actions = {
					{ id = "jump", label = "切换" },
					if e.state == "working" then { id = "interrupt", label = "中断" } else nil,
				},
			})
		end

		local fail = read_last_failure()
		if fail and (#list == 0 or working == 0 and waiting == 0) then
			local target_bot = find_watcher_bot() or (bots.list_names()[1])
			if target_bot then
				table.insert(card, {
					id = "diagnose-last",
					label = "最近失败 (exit " .. tostring(fail.status or 1) .. ")",
					text = string.sub(fail.line or "", 1, 60),
					tone = "error",
					actions = {
						{ id = "diagnose", label = "让 " .. target_bot .. " 诊断" },
					},
				})
			end
		end

		local summary = ""
		local tone = "muted"
		if waiting > 0 then
			summary = tostring(waiting) .. " 待确认"
			if working > 0 then
				summary ..= " · " .. tostring(working) .. " 运行"
			end
			tone = "warn"
		elseif working > 0 then
			summary = tostring(working) .. " 运行中"
			tone = "accent"
		elseif fail and find_watcher_bot() then
			summary = "命令失败 · 点此诊断"
			tone = "error"
		else
			summary = tostring(#list) .. " 在线"
		end

		return {
			text = summary,
			tone = tone,
			command = "plugin.tern-bots.sidebar",
			card = card,
		}
	end,
})

local function build_failure_prompt(cx: WindowCx, fail: { [string]: any }): string
	local excerpt = ""
	if type(fail.pane) == "number" then
		local ok, read_res = pcall(function()
			return cx.session:read(fail.pane, { as = "text", lines = 50, scrollback = true })
		end)
		if ok and type(read_res) == "string" then
			excerpt = read_res
		end
	end
	if excerpt == "" and type(fail.excerpt) == "string" then
		excerpt = fail.excerpt
	end
	return table.concat({
		"终端命令失败，请直接分析根因并给出最小修复建议：",
		"- 目录：" .. tostring(fail.cwd or ""),
		"- 命令：`" .. tostring(fail.line or "") .. "`",
		"- 退出码：" .. tostring(fail.status or 1),
		"",
		"最近终端输出：",
		"```",
		string.sub(excerpt, -4000),
		"```",
	}, "\n")
end

local function diagnose_failure(cx: WindowCx, bot_name: string, fail: { [string]: any })
	local prompt = build_failure_prompt(cx, fail)
	local cwd = if type(fail.cwd) == "string" and fail.cwd ~= "" then fail.cwd else focused_cwd(cx)
	start_bot(cx, bot_name, prompt, cwd)
end

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "bots" then
		return nil
	end
	if ev.row == "diagnose-last" and ev.act == "diagnose" then
		local fail = read_last_failure()
		local target = find_watcher_bot() or (bots.list_names()[1])
		if fail and target then
			diagnose_failure(cx, target, fail)
			pcall(tern.kv.set, LAST_FAILURE_KV, nil)
			tern.chrome.refresh()
			return true
		end
		return false
	end
	local pane_str = string.match(ev.row, "^pane:(%d+)$")
	if not pane_str then
		return nil
	end
	local pane = tonumber(pane_str)
	if ev.act == "jump" then
		if pane and focus_bot_pane(cx, pane) then
			return true
		end
		cx:toast("error", "Bot 会话已关闭")
		sync_live_snapshot(cx)
		return true
	elseif ev.act == "interrupt" and pane then
		pcall(function()
			cx.agents:interrupt(pane)
		end)
		cx:toast("info", "已发送中断 (Ctrl-C)")
		sync_live_snapshot(cx)
		return true
	end
	return nil
end)
tern.command({
	id = "sidebar",
	title = "Bots: Toggle Sidebar",
	icon = "sparkle",
	keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+b" else "ctrl+alt+shift+b" },
	run = function(cx)
		toggle_sidebar(cx)
	end,
})

tern.command({
	id = "talk",
	title = "Talk to a bot…",
	icon = "sparkle",
	run = function(cx)
		pick_bot(cx, "Which bot?", function(name, picked_cx)
			start_bot(picked_cx, name, "你好")
		end)
	end,
})

tern.command({
	id = "talk-here",
	title = "Talk to a bot in current directory…",
	icon = "folder",
	run = function(cx)
		local cwd = focused_cwd(cx)
		pick_bot(cx, "Which bot in " .. (folder_tail(cwd) ~= "" and folder_tail(cwd) or "current dir") .. "?", function(name, picked_cx)
			start_bot(picked_cx, name, "你好", cwd)
		end)
	end,
})

tern.command({
	id = "new",
	title = "New bot…",
	icon = "plus",
	run = function(cx)
		cx:prompt({ placeholder = "Bot name (becomes the folder name)", action = "create" }):next(function(name)
			if not name or not bots.valid_name(name) then
				return
			end
			local ok, err = bots.create(name)
			if not ok then
				cx:toast("error", "Bot not created", err or "")
				return
			end
			cx:open(bots.dir(name) .. "/SOUL.md", "beside")
		end)
	end,
})

tern.command({
	id = "edit-soul",
	title = "Edit a bot's SOUL.md…",
	icon = "file",
	run = function(cx)
		pick_bot(cx, "Edit which bot?", function(name, picked_cx)
			picked_cx:open(bots.dir(name) .. "/SOUL.md", "beside")
		end)
	end,
})

-- Live tracking events
tern.on("window_start", function(cx: WindowCx)
	sync_live_snapshot(cx)
	ensure_auto_tidy_schedule()
end)

tern.on("focus", function(_ev: any, cx: WindowCx)
	local fcwd = focused_cwd(cx)
	pcall(tern.kv.set, "focused_cwd", fcwd)
end)

tern.on("command_finished", function(ev: CommandFinishedEvent, cx: WindowCx)
	if ev.status == 0 or not ev.line or ev.line == "" then
		return
	end
	-- Ignore interactive TUIs/editors exiting or user Ctrl-C (130)
	if ev.status == 130 or ev.status == 143 then
		return
	end
	local map = read_live_map()
	if map[tostring(ev.pane)] then
		return
	end
	local pinfo = find_pane(cx, ev.pane)
	local cwd = if pinfo and type(pinfo.cwd) == "string" then pinfo.cwd else focused_cwd(cx)
	local excerpt = ""
	local ok, read_res = pcall(function()
		return cx.session:read(ev.pane, { as = "text", lines = 45, scrollback = true })
	end)
	if ok and type(read_res) == "string" then
		excerpt = string.sub(read_res, -4000)
	end
	local fail = {
		pane = ev.pane,
		line = ev.line,
		status = ev.status,
		cwd = cwd,
		excerpt = excerpt,
		at = os.time(),
	}
	pcall(tern.kv.set, LAST_FAILURE_KV, fail)
	tern.chrome.refresh()
	local watcher = find_watcher_bot()
	if watcher then
		cx:toast("warn", "命令失败 (exit " .. tostring(ev.status) .. ")", string.sub(ev.line, 1, 50) .. " · 可点底部 Bots 让 " .. watcher .. " 诊断")
	end
end)

tern.on("agent_state", function(_ev: AgentStateEvent, cx: WindowCx)
	sync_live_snapshot(cx)
end)

tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	local map = read_live_map()
	local bot = map[tostring(ev.pane)]
	if bot and (ev.result == "exited" or ev.result == "closed") then
		unregister_live_pane(ev.pane)
	elseif bot and ev.result == "done" then
		if cx.session:focused() ~= ev.pane then
			local preview = "点状态栏或侧栏查看"
			local ok, msgs = pcall(function()
				return cx.agents:transcript(ev.pane, { last = 1 })
			end)
			if ok and type(msgs) == "table" and #msgs > 0 then
				local txt = msgs[#msgs].text or ""
				if txt ~= "" then
					preview = string.gsub(string.sub(txt, 1, 80), "%s+", " ")
				end
			end
			cx:toast("info", bot .. " 已完成回复", preview)
		end
	end
	sync_live_snapshot(cx)
end)

tern.on("pane_closed", function(ev: any, cx: WindowCx)
	prev_focus[ev.pane] = nil
	unregister_live_pane(ev.pane)
	sync_live_snapshot(cx)
end)
tern.route.link(function(link: any, cx: WindowCx)
	local q = string.match(link.url, "^tern%-bots://action%?n=([^&]+)$")
	if not q then
		return nil
	end
	local key = "launch:" .. q
	local ok, raw = pcall(tern.kv.get, key)
	if not ok or type(raw) ~= "string" then
		return { handled = true }
	end
	pcall(tern.kv.set, key, nil)

	local ok2, payload = pcall(tern.json.decode, raw)
	if not ok2 or type(payload) ~= "table" then
		return { handled = true }
	end

	if payload.op == "resume" and type(payload.bot) == "string" and type(payload.sid) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else nil
			start_bot(cx, payload.bot, "", cwd, payload.sid)
		end)
		if not ok3 then
			cx:toast("error", "恢复会话失败", tostring(err3))
		end
	elseif payload.op == "chat" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else nil
			local prompt = if type(payload.prompt) == "string" and payload.prompt ~= "" then payload.prompt else "你好"
			start_bot(cx, payload.bot, prompt, cwd)
		end)
		if not ok3 then
			cx:toast("error", "启动失败", tostring(err3))
		end
	elseif payload.op == "chat_here" and type(payload.bot) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = focused_cwd(cx)
			if cwd then
				bots.add_workspace(payload.bot, cwd)
			end
			start_bot(cx, payload.bot, "你好", cwd)
		end)
		if not ok3 then
			cx:toast("error", "启动失败", tostring(err3))
		end
	elseif payload.op == "broadcast" and type(payload.bots) == "table" and type(payload.prompt) == "string" then
		local ok3, err3 = pcall(function()
			local cwd = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else focused_cwd(cx)
			for _, b in payload.bots do
				if type(b) == "string" and bots.is_bot(b) then
					local reused = false
					for _, e in collect_live_bots(cx) do
						if e.bot == b and (e.state == "idle" or e.state == "waiting_input") then
							cx.agents:ask(e.pane, payload.prompt)
							reused = true
							break
						end
					end
					if not reused then
						start_bot(cx, b, payload.prompt, cwd)
					end
				end
			end
			cx:toast("info", "已群发给 " .. tostring(#payload.bots) .. " 个 Bot", string.sub(payload.prompt, 1, 60))
		end)
		if not ok3 then
			cx:toast("error", "群发失败", tostring(err3))
		end
	elseif payload.op == "diagnose" and type(payload.bot) == "string" then
		local fail = read_last_failure()
		if fail then
			diagnose_failure(cx, payload.bot, fail)
			pcall(tern.kv.set, LAST_FAILURE_KV, nil)
			tern.chrome.refresh()
		else
			cx:toast("info", "最近没有失败的终端命令")
		end
	elseif payload.op == "focus_pane" and type(payload.pane) == "number" then
		if not focus_bot_pane(cx, payload.pane) then
			cx:toast("error", "该 Bot 会话已不在窗口内")
			sync_live_snapshot(cx)
		end
	elseif payload.op == "interrupt_pane" and type(payload.pane) == "number" then
		pcall(function()
			cx.agents:interrupt(payload.pane)
		end)
		cx:toast("info", "已发送中断 (Ctrl-C)")
		sync_live_snapshot(cx)
	elseif payload.op == "stop_pane" and type(payload.pane) == "number" then
		pcall(function()
			cx.agents:stop(payload.pane)
		end)
		unregister_live_pane(payload.pane)
		sync_live_snapshot(cx)
	elseif payload.op == "ask_live" and type(payload.pane) == "number" and type(payload.text) == "string" then
		local ok3, err3 = pcall(function()
			cx.agents:ask(payload.pane, payload.text)
			cx:toast("info", "已发送给 " .. (payload.bot or "Bot"), string.sub(payload.text, 1, 60))
		end)
		if not ok3 then
			cx:toast("error", "发送失败", tostring(err3))
		end
	elseif payload.op == "tidy" and type(payload.bot) == "string" then
		run_tidy_up(cx, payload.bot)
	elseif payload.op == "sync_schedule" then
		ensure_auto_tidy_schedule()
	elseif payload.op == "bind_here" and type(payload.bot) == "string" then
		local cwd = focused_cwd(cx)
		if cwd then
			bots.add_workspace(payload.bot, cwd)
			cx:toast("success", "已绑定工作区", payload.bot .. " → " .. folder_tail(cwd))
		else
			cx:toast("error", "未检测到当前目录")
		end
	elseif payload.op == "open" and type(payload.path) == "string" then
		cx:open(payload.path, "beside")
	end
	return { handled = true }
end)

tern.carly.export("list_bots", {
	sig = "() -> {{name: string, about: string, live: {{pane: number, cwd: string, state: string}}}}",
	doc = "The persona bots under ~/bots with their SOUL.md first line and any currently running panes.",
}, function(_cx: any)
	local ok, snap = pcall(tern.kv.get, "live_snapshot")
	local live_by_bot: { [string]: { any } } = {}
	if ok and type(snap) == "table" then
		for _, e in snap do
			if type(e.bot) == "string" then
				live_by_bot[e.bot] = live_by_bot[e.bot] or {}
				table.insert(live_by_bot[e.bot], { pane = e.pane, cwd = e.cwd, state = e.state })
			end
		end
	end
	local out = {}
	for _, n in bots.list_names() do
		table.insert(out, {
			name = n,
			about = bots.first_line(n),
			live = tern.json.array(live_by_bot[n] or {}),
		})
	end
	return tern.json.array(out)
end)

tern.carly.export("ask_bot", {
	sig = "(bot: string, prompt: string, cwd?: string) -> string",
	doc = "Runs one task as persona bot `bot` (reuses an idle live pane if present, otherwise opens a new tab in `cwd` or ~/bots/<bot>) and returns its last reply.",
}, function(bot: string, prompt: string, cwd: string?, cx: WindowCx, call: ExportCall)
	local target_pane: number? = nil
	if not cwd or cwd == "" then
		for _, e in collect_live_bots(cx) do
			if e.bot == bot and (e.state == "idle" or e.state == "waiting_input") then
				target_pane = e.pane
				break
			end
		end
	end
	local pane: number
	if target_pane then
		pane = target_pane
		cx.agents:ask(pane, prompt)
	else
		pane = start_bot(cx, bot, prompt, cwd)
	end
	cx.agents:wait(pane, { timeout = 115000 }):next(function(text, err)
		if err then
			call:fail(err)
		else
			call:reply(text or "")
		end
	end)
	return call:wait(120000)
end)

tern.carly.export("broadcast_bots", {
	sig = "(bots: {string}, prompt: string, cwd?: string) -> {{bot: string, pane: number, reply: string?, error: string?}}",
	doc = "Sends `prompt` to multiple persona bots in parallel and returns each bot's reply.",
}, function(bot_names: { string }, prompt: string, cwd: string?, cx: WindowCx, call: ExportCall)
	local list: { string } = {}
	if type(bot_names) == "table" then
		for _, b in bot_names do
			if type(b) == "string" and bots.is_bot(b) then
				table.insert(list, b)
			end
		end
	end
	if #list == 0 then
		call:reply(tern.json.array({}))
		return
	end
	local results: { any } = {}
	local remaining = #list
	for i, b in list do
		local pane: number? = nil
		if not cwd or cwd == "" then
			for _, e in collect_live_bots(cx) do
				if e.bot == b and (e.state == "idle" or e.state == "waiting_input") then
					pane = e.pane
					break
				end
			end
		end
		if pane then
			cx.agents:ask(pane, prompt)
		else
			pane = start_bot(cx, b, prompt, cwd)
		end
		cx.agents:wait(pane :: number, { timeout = 115000 }):next(function(text, err)
			results[i] = {
				bot = b,
				pane = pane,
				reply = if err then nil else (text or ""),
				error = if err then tostring(err) else nil,
			}
			remaining -= 1
			if remaining == 0 then
				call:reply(tern.json.array(results))
			end
		end)
	end
	return call:wait(120000)
end)

tern.carly.export("tidy_auto_bots", {
	sig = "() -> {string}",
	doc = "Runs memory tidy-up for every bot with autoTidy enabled.",
}, function(cx: WindowCx)
	local triggered: { string } = {}
	for _, m in bots.list() do
		if m.auto_tidy then
			run_tidy_up(cx, m.name)
			table.insert(triggered, m.name)
		end
	end
	return tern.json.array(triggered)
end)

tern.carly.context(function()
	local names = bots.list_names()
	if #names == 0 then
		return nil
	end
	return "Persona bots you can delegate to with plugins[\"tern-bots\"].ask_bot(name, prompt, cwd?), broadcast_bots(bots, prompt, cwd?), or list_bots(): " .. table.concat(names, ", ")
end)
