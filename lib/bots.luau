--!strict
-- Shared bot store, metadata, and prompt assembly for ~/bots/<name>/.
-- Used by both host.luau (sidebar block) and window.luau (commands, Carly, launcher).

local HOME = tern.getenv("HOME") or ""
local BOTS = HOME .. "/bots"

local bots = {}
bots.ROOT = BOTS

export type BotMeta = {
	name: string,
	role: string?,
	about: string,
	icon: string?,
	avatar_file: string?,
	avatar_blob: string?,
	avatar_mime: string?,
	seed: string?,
	memory_count: number,
	workspaces: { string },
	skills: { string },
	memory_topics: { string },
	last_tidy: string?,
	agent: string,
	model: string?,
	thinking: string?,
	add_dirs: { string },
	watch_failures: boolean,
	auto_tidy: boolean,
}

bots.THINKING_CHOICES = { "", "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto" }

bots.AGENTS = { "omp", "pi", "claude", "codex" }
bots.AGENT_LABELS = { omp = "OMP", pi = "PI", claude = "Claude", codex = "Codex" }

local function agent_for(json: { [string]: any }): string
	return if bots.AGENT_LABELS[json.agent] then json.agent else "omp"
end

local function load_claude_models(cwd: string, done: ({ string }, { [string]: string }?) -> ())
	local adapter = tern.plugin.dir .. "/../../agents/claude/node_modules/.bin/claude-agent-acp"
	local child: Child? = nil
	local timer: TimerHandle? = nil
	local finished = false
	local function send(id: number, method: string, params: any)
		(child :: Child):write(tern.json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "\n")
	end
	local function finish(models: { string }, labels: { [string]: string }?)
		if finished then return end
		finished = true
		if timer then timer:cancel() end
		if child then pcall(function() (child :: Child):kill() end) end
		done(models, labels)
	end
	local ok = pcall(function()
		child = tern.process.spawn({ "/bin/zsh", "-lc", 'exec "$1"', "zsh", adapter }, {
			cwd = cwd,
			stdout = function(line)
				if finished then return end
				local decoded, msg = pcall(tern.json.decode, line)
				if not decoded or type(msg) ~= "table" then return end
				if msg.id == 1 then
					if msg.result and pcall(send, 2, "session/new", { cwd = cwd, mcpServers = tern.json.array() }) then return end
					finish({})
				elseif msg.id == 2 then
					local models, labels = {}, {}
					for _, config in (msg.result and msg.result.configOptions) or {} do
						if config.category == "model" then
							for _, choice in config.options do
								if type(choice.value) == "string" and choice.value ~= "default" then
									table.insert(models, choice.value)
									labels[choice.value] = choice.name
								end
							end
							break
						end
					end
					finish(models, labels)
				end
			end,
			exit = function() finish({}) end,
		})
		send(1, "initialize", { protocolVersion = 1, clientCapabilities = {} })
	end)
	if ok then timer = tern.timer(8000, function() finish({}) end) else finish({}) end
end

function bots.load_models(agent: string, cwd: string, done: ({ string }, { [string]: string }?) -> ())
	if agent == "claude" then
		load_claude_models(cwd, done)
		return
	end
	-- Use the login-shell PATH, not the plugin daemon's PATH.
	local command = if agent == "omp" then "omp models --json"
		elseif agent == "pi" then "pi --list-models"
		else "codex debug models"
	local started = pcall(tern.process.run, { "/bin/zsh", "-lc", "exec " .. command }, { timeout_ms = 8000 }, function(res)
		local models: { string } = {}
		if res.status == 0 then
			if agent == "pi" then
				for line in string.gmatch(res.stdout, "[^\r\n]+") do
					local provider, id = string.match(line, "^%s*(%S+)%s+(%S+)")
					if provider and id and not (provider == "provider" and id == "model") then
						table.insert(models, provider .. "/" .. id)
					end
				end
			else
				local ok, catalog = pcall(tern.json.decode, res.stdout)
				if ok and type(catalog) == "table" and type(catalog.models) == "table" then
					for _, model in catalog.models do
						local id = if agent == "omp" then model.selector elseif model.visibility == "list" then model.slug else nil
						if type(id) == "string" then table.insert(models, id) end
					end
				end
			end
		end
		done(models)
	end)
	if not started then done({}) end
end

local RULES = table.concat({
	"",
	"## Home",
	"",
	"- Your bot home folder is `%s`. SOUL.md is who you are; change it only when your owner asks.",
	"- `%s/MEMORY.md` is your memory index: one line per fact, date it, newest first, never store secrets. Details go in `%s/memory/<topic>.md`.",
	"- Update your bot's MEMORY.md when you learn something durable about your owner or their work (even when working inside another project directory).",
	"",
}, "\n")

function bots.shq(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

function bots.valid_name(name: string?): boolean
	if type(name) ~= "string" then
		return false
	end
	if not string.find(name, "%S") then
		return false
	end
	if string.sub(name, 1, 1) == "." then
		return false
	end
	if string.find(name, "[/\\:%z\r\n]") then
		return false
	end
	return true
end

function bots.dir(name: string): string
	return BOTS .. "/" .. name
end

function bots.is_bot(name: string): boolean
	return bots.valid_name(name) and tern.fs.exists(bots.dir(name) .. "/SOUL.md")
end

function bots.list_names(): { string }
	if not tern.fs.exists(BOTS) then
		return {}
	end
	local ok, entries = pcall(tern.fs.list, BOTS)
	if not ok or type(entries) ~= "table" then
		return {}
	end
	local out: { string } = {}
	for _, name in entries do
		if bots.is_bot(name) then
			table.insert(out, name)
		end
	end
	table.sort(out)
	return out
end

function bots.read_json(name: string): { [string]: any }
	local path = bots.dir(name) .. "/bot.json"
	if not tern.fs.exists(path) then
		return {}
	end
	local ok, raw = pcall(tern.fs.read, path, 65536)
	if not ok or type(raw) ~= "string" then
		return {}
	end
	local ok2, data = pcall(tern.json.decode, raw)
	if ok2 and type(data) == "table" then
		local out: { [string]: any } = {}
		for k, v in data do
			out[k] = v
		end
		return out
	end
	return {}
end

function bots.write_json(name: string, patch: { [string]: any })
	local cur = bots.read_json(name)
	for k, v in patch do
		if v == tern.json.null then
			cur[k] = nil
		else
			cur[k] = v
		end
	end
	cur.name = name
	local ok, encoded = pcall(tern.json.encode, cur)
	if ok and type(encoded) == "string" then
		tern.fs.write(bots.dir(name) .. "/bot.json", encoded .. "\n")
	end
end

function bots.first_line(name: string): string
	local text = bots.read_soul(name)
	for line in string.gmatch(text, "[^\n]+") do
		if string.sub(line, 1, 1) ~= "#" and string.find(line, "%S") then
			return (string.gsub(line, "^%s+", ""))
		end
	end
	return ""
end

function bots.count_memories(name: string): number
	local path = bots.dir(name) .. "/MEMORY.md"
	if not tern.fs.exists(path) then
		return 0
	end
	local ok, text = pcall(tern.fs.read, path, 65536)
	if not ok or type(text) ~= "string" then
		return 0
	end
	local count = 0
	for line in string.gmatch(text, "[^\n]+") do
		if string.match(line, "^%s*[-*]") then
			count += 1
		end
	end
	return count
end

function bots.read_soul(name: string): string
	local ok, text = pcall(tern.fs.read, bots.dir(name) .. "/SOUL.md", 65536)
	return if ok and type(text) == "string" then text else ""
end

function bots.write_soul(name: string, text: string)
	tern.fs.write(bots.dir(name) .. "/SOUL.md", text)
end

function bots.read_memory(name: string): string
	local path = bots.dir(name) .. "/MEMORY.md"
	if not tern.fs.exists(path) then
		return ""
	end
	local ok, text = pcall(tern.fs.read, path, 65536)
	return if ok and type(text) == "string" then text else ""
end

function bots.write_memory(name: string, text: string)
	tern.fs.write(bots.dir(name) .. "/MEMORY.md", text)
end

function bots.list_memory_topics(name: string): { string }
	local dir = bots.dir(name) .. "/memory"
	if not tern.fs.exists(dir) then
		return {}
	end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then
		return {}
	end
	local out: { string } = {}
	for _, f in entries do
		if string.sub(f, -3) == ".md" and string.sub(f, 1, 1) ~= "." then
			table.insert(out, f)
		end
	end
	table.sort(out)
	return out
end

function bots.read_memory_topic(name: string, topic_file: string): string
	if string.find(topic_file, "[/\\]") or string.sub(topic_file, 1, 1) == "." then
		return ""
	end
	local p = bots.dir(name) .. "/memory/" .. topic_file
	if not tern.fs.exists(p) then
		return ""
	end
	local ok, text = pcall(tern.fs.read, p, 65536)
	return if ok and type(text) == "string" then text else ""
end

function bots.write_memory_topic(name: string, topic_file: string, text: string)
	if not bots.valid_name(topic_file) or string.sub(topic_file, -3) ~= ".md" then
		return
	end
	tern.fs.mkdir(bots.dir(name) .. "/memory")
	tern.fs.write(bots.dir(name) .. "/memory/" .. topic_file, text)
end

function bots.delete_memory_topic(name: string, topic_file: string): boolean
	if not bots.valid_name(topic_file) or string.sub(topic_file, -3) ~= ".md" then
		return false
	end
	local p = bots.dir(name) .. "/memory/" .. topic_file
	if not tern.fs.exists(p) then
		return false
	end
	return pcall(tern.fs.remove, p)
end

function bots.list_skills(name: string): { string }
	local dir = bots.dir(name) .. "/skills"
	if not tern.fs.exists(dir) then
		return {}
	end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then
		return {}
	end
	local out: { string } = {}
	for _, item in entries do
		if string.sub(item, 1, 1) ~= "." then
			local p = dir .. "/" .. item
			if tern.fs.exists(p .. "/SKILL.md") or string.sub(item, -3) == ".md" then
				table.insert(out, item)
			end
		end
	end
	table.sort(out)
	return out
end

function bots.skill_path(name: string, skill: string): string?
	if not bots.valid_name(skill) then
		return nil
	end
	local dir = bots.dir(name) .. "/skills"
	if string.sub(skill, -3) == ".md" then
		return dir .. "/" .. skill
	end
	return dir .. "/" .. skill .. "/SKILL.md"
end

function bots.read_skill(name: string, skill: string): string
	local p = bots.skill_path(name, skill)
	if not p or not tern.fs.exists(p) then
		return ""
	end
	local ok, text = pcall(tern.fs.read, p, 65536)
	return if ok and type(text) == "string" then text else ""
end

function bots.write_skill(name: string, skill: string, text: string): boolean
	local clean = string.gsub(skill, "^%s*(.-)%s*$", "%1")
	clean = string.gsub(clean, "%.md$", "")
	if not bots.valid_name(clean) then
		return false
	end
	local sdir = bots.dir(name) .. "/skills/" .. clean
	tern.fs.mkdir(sdir)
	tern.fs.write(sdir .. "/SKILL.md", text)
	return true
end

function bots.delete_skill(name: string, skill: string): boolean
	if not bots.valid_name(skill) then
		return false
	end
	local dir = bots.dir(name) .. "/skills"
	local target = dir .. "/" .. skill
	if not tern.fs.exists(target) then
		return false
	end
	return pcall(tern.fs.remove, target)
end

function bots.skills_dir(name: string): string?
	local list = bots.list_skills(name)
	if #list == 0 then
		return nil
	end
	return bots.dir(name) .. "/skills"
end

function bots.get_workspaces(name: string, json_opt: { [string]: any }?): { string }
	local json = json_opt or bots.read_json(name)
	local out: { string } = {}
	if type(json.workspaces) == "table" then
		for _, w in json.workspaces do
			if type(w) == "string" and w ~= "" then
				table.insert(out, w)
			end
		end
	end
	return out
end

function bots.add_workspace(name: string, path: string): boolean
	if not bots.is_bot(name) or type(path) ~= "string" or path == "" then
		return false
	end
	local list = bots.get_workspaces(name, nil)
	for _, w in list do
		if w == path then
			return true
		end
	end
	table.insert(list, 1, path)
	if #list > 8 then
		table.remove(list)
	end
	bots.write_json(name, { workspaces = tern.json.array(list) })
	return true
end

function bots.remove_workspace(name: string, path: string)
	if not bots.is_bot(name) then
		return
	end
	local list = bots.get_workspaces(name, nil)
	local next_list: { string } = {}
	for _, w in list do
		if w ~= path then
			table.insert(next_list, w)
		end
	end
	bots.write_json(name, { workspaces = tern.json.array(next_list) })
end

function bots.mime_for_ext(path: string): string?
	local ext = string.lower(string.match(path, "%.([^./\\]+)$") or "")
	if ext == "png" then return "image/png" end
	if ext == "jpg" or ext == "jpeg" then return "image/jpeg" end
	if ext == "gif" then return "image/gif" end
	if ext == "webp" then return "image/webp" end
	if ext == "svg" then return "image/svg+xml" end
	return nil
end

function bots.ext_for_mime(mime: string): string
	if mime == "image/jpeg" then return "jpg" end
	if mime == "image/gif" then return "gif" end
	if mime == "image/webp" then return "webp" end
	if mime == "image/svg+xml" then return "svg" end
	return "png"
end

function bots.find_avatar_file(name: string): (string?, string?)
	local dir = bots.dir(name)
	local meta = bots.read_json(name)
	if type(meta.avatarFile) == "string" and meta.avatarFile ~= "" then
		local p = dir .. "/" .. meta.avatarFile
		local mime = bots.mime_for_ext(meta.avatarFile)
		if mime and tern.fs.exists(p) then
			return p, mime
		end
	end
	for _, cand in { "avatar.png", "avatar.jpg", "avatar.jpeg", "avatar.webp", "avatar.gif", "avatar.svg" } do
		local p = dir .. "/" .. cand
		if tern.fs.exists(p) then
			return p, bots.mime_for_ext(cand)
		end
	end
	return nil, nil
end

function bots.get_meta(name: string): BotMeta
	local json = bots.read_json(name)
	local av_file, av_mime = bots.find_avatar_file(name)
	local add_dirs: { string } = {}
	if type(json.addDirs) == "table" then
		for _, d in json.addDirs do
			if type(d) == "string" and d ~= "" then
				table.insert(add_dirs, d)
			end
		end
	end
	return {
		name = name,
		role = if type(json.role) == "string" and json.role ~= "" then json.role else nil,
		about = bots.first_line(name),
		icon = if type(json.icon) == "string" and json.icon ~= "" then json.icon else nil,
		avatar_file = av_file,
		avatar_blob = if type(json.avatarBlob) == "string" and json.avatarBlob ~= "" then json.avatarBlob else nil,
		avatar_mime = av_mime,
		seed = if type(json.seed) == "string" and json.seed ~= "" then json.seed else name,
		memory_count = bots.count_memories(name),
		workspaces = bots.get_workspaces(name, json),
		skills = bots.list_skills(name),
		memory_topics = bots.list_memory_topics(name),
		last_tidy = if type(json.lastTidy) == "string" and json.lastTidy ~= "" then json.lastTidy else nil,
		agent = agent_for(json),
		model = if type(json.model) == "string" and json.model ~= "" then json.model else nil,
		thinking = if type(json.thinking) == "string" and json.thinking ~= "" then json.thinking else nil,
		add_dirs = add_dirs,
		watch_failures = json.watchFailures == true,
		auto_tidy = json.autoTidy == true,
	}
end

function bots.list(): { BotMeta }
	local out: { BotMeta } = {}
	for _, name in bots.list_names() do
		table.insert(out, bots.get_meta(name))
	end
	return out
end

function bots.create(name: string, soul_text: string?, icon: string?, template_skills: { [string]: string }?): (boolean, string?)
	local trimmed = string.gsub(name, "^%s*(.-)%s*$", "%1")
	if not bots.valid_name(trimmed) then
		return false, "Invalid bot name"
	end
	local dir = bots.dir(trimmed)
	if tern.fs.exists(dir) then
		return false, "Bot already exists: " .. trimmed
	end
	tern.fs.mkdir(dir .. "/memory")
	tern.fs.mkdir(dir .. "/skills")
	local soul = if soul_text and string.find(soul_text, "%S")
		then soul_text
		else "# " .. trimmed .. "\n\n你是" .. trimmed .. "。在这里写下你的人设：语气、准则、禁忌。\n"
	tern.fs.write(dir .. "/SOUL.md", soul)
	tern.fs.write(dir .. "/MEMORY.md", "# Memory\n\n一行一条事实，最新在前，带日期，不存密钥。详细内容放 memory/<topic>.md。\n")
	if template_skills then
		for skill_name, skill_md in template_skills do
			if bots.valid_name(skill_name) then
				local sdir = dir .. "/skills/" .. skill_name
				tern.fs.mkdir(sdir)
				tern.fs.write(sdir .. "/SKILL.md", skill_md)
			end
		end
	end
	local meta: { [string]: any } = { name = trimmed, seed = trimmed }
	if icon and icon ~= "" then
		meta.icon = icon
	end
	bots.write_json(trimmed, meta)
	return true, nil
end

function bots.delete(name: string): boolean
	if not bots.valid_name(name) then
		return false
	end
	local dir = bots.dir(name)
	if not tern.fs.exists(dir) then
		return false
	end
	local ok = pcall(tern.fs.remove, dir)
	return ok
end

function bots.clear_avatar_files(name: string)
	local dir = bots.dir(name)
	for _, cand in { "avatar.png", "avatar.jpg", "avatar.jpeg", "avatar.webp", "avatar.gif", "avatar.svg" } do
		local p = dir .. "/" .. cand
		if tern.fs.exists(p) then
			pcall(tern.fs.remove, p)
		end
	end
end

function bots.clear_avatar(name: string)
	if not bots.is_bot(name) then
		return
	end
	bots.clear_avatar_files(name)
	bots.write_json(name, {
		avatarFile = tern.json.null,
		avatarBlob = tern.json.null,
		icon = tern.json.null,
	})
end

function bots.set_icon(name: string, icon: string)
	if not bots.is_bot(name) then
		return
	end
	bots.clear_avatar_files(name)
	bots.write_json(name, {
		avatarFile = tern.json.null,
		avatarBlob = tern.json.null,
		icon = icon,
	})
end

local function prompt_text(name: string, skill_dir: string?): string
	local dir = bots.dir(name)
	local prompt = bots.read_soul(name) .. "\n" .. string.format(RULES, dir, dir, dir) .. "\n" .. bots.read_memory(name)
	if skill_dir then
		prompt ..= "\n\nBot skills are in `" .. skill_dir .. "`. Read the relevant SKILL.md before using a skill."
	end
	return prompt
end

function bots.sessions_dir(name: string): string
	return bots.dir(name) .. "/sessions"
end

-- Lowercase UUID (v7-shaped) for `omp --session-id`.
function bots.new_session_id(): string
	local function hex(n: number): string
		local t = {}
		for i = 1, n do
			t[i] = string.format("%x", math.random(0, 15))
		end
		return table.concat(t)
	end
	return hex(8) .. "-" .. hex(4) .. "-7" .. hex(3) .. "-" .. string.format("%x", math.random(8, 11)) .. hex(3) .. "-" .. hex(12)
end

export type SessionRec = {
	id: string,
	title: string,
	ts: number?, -- unix seconds (UTC instant the session was created)
	cwd: string?,
	path: string,
}

local function parse_stamp(stamp: string): number?
	local y, mo, d, h, mi, s = string.match(stamp, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d)%-(%d%d)%-(%d%d)")
	if not y then
		return nil
	end
	-- os.time interprets the table as local time; shift by the local UTC offset.
	local local_t = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
	local now = os.time()
	local offset = os.time(os.date("*t", now)) - os.time(os.date("!*t", now))
	return local_t + offset
end

-- Newest-first sessions stored under ~/bots/<name>/sessions (omp --session-dir).
-- Titles/cwd are filled by bots.load_session_heads (files can be many MB).
function bots.list_sessions(name: string, limit: number): ({ SessionRec }, number)
	local dir = bots.sessions_dir(name)
	local out: { SessionRec } = {}
	if not tern.fs.exists(dir) then
		return out, 0
	end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then
		return out, 0
	end
	local files: { string } = {}
	for _, f in entries do
		if string.match(f, "^%d%d%d%d%-.-_[%w%-]+%.jsonl$") then
			table.insert(files, f)
		end
	end
	table.sort(files, function(a, b)
		return a > b
	end)
	for i = 1, math.min(limit, #files) do
		local f = files[i]
		local stamp, id = string.match(f, "^(.-)_([%w%-]+)%.jsonl$")
		local rec: SessionRec = { id = id, title = "", ts = parse_stamp(stamp), cwd = nil, path = dir .. "/" .. f }
		table.insert(out, rec)
	end
	return out, #files
end

-- Fills title/cwd from each file's first two lines via one `head` process, then calls done().
function bots.load_session_heads(recs: { SessionRec }, done: () -> ())
	if #recs == 0 then
		return
	end
	local argv = { "sh", "-c", 'for f in "$@"; do printf "@@%s\\n" "$f"; head -n 2 "$f"; done', "sh" }
	for _, r in recs do
		table.insert(argv, r.path)
	end
	local by_path: { [string]: SessionRec } = {}
	for _, r in recs do
		by_path[r.path] = r
	end
	tern.process.run(argv, { timeout_ms = 5000 }, function(res)
		local cur: SessionRec? = nil
		local line_no = 0
		for line in string.gmatch(res.stdout, "([^\n]*)\n?") do
			local path = string.match(line, "^@@(.+)$")
			if path then
				cur = by_path[path]
				line_no = 0
			elseif cur and line ~= "" then
				line_no += 1
				local ok, t = pcall(tern.json.decode, line)
				if ok and type(t) == "table" then
					if line_no == 1 and type(t.title) == "string" then
						cur.title = t.title
					elseif line_no == 2 and type(t.cwd) == "string" then
						cur.cwd = t.cwd
					end
				end
			end
		end
		done()
	end)
end

-- The sidebar's saved history is OMP; other agents retain their native history.
function bots.build_command(name: string, sid: string?, prompt: string?, reply_file: string?): (string, string?, string)
	local json = bots.read_json(name)
	local agent = if sid then "omp" else agent_for(json)
	local cmd = if agent == "omp" then "omp" else "tern acp " .. agent
	local skill_dir = bots.skills_dir(name)
	local tracked_sid: string? = nil
	if agent == "omp" then
		local prompt_file = bots.dir(name) .. "/.prompt.md"
		tern.fs.write(prompt_file, prompt_text(name, nil))
		cmd ..= " --append-system-prompt " .. bots.shq(prompt_file)
		local sessions = bots.sessions_dir(name)
		tern.fs.mkdir(sessions)
		tracked_sid = sid or bots.new_session_id()
		cmd ..= " --session-dir " .. bots.shq(sessions) .. " --session-id " .. bots.shq(tracked_sid :: string)
		if skill_dir then cmd ..= " --skill " .. bots.shq(skill_dir) end
	elseif agent == "pi" then
		-- pi-acp spawns Pi through this wrapper, which installs the Bot's system prompt.
		local prompt_file = bots.dir(name) .. "/.prompt.md"
		tern.fs.write(prompt_file, prompt_text(name, skill_dir))
		cmd = "PI_ACP_PI_COMMAND=" .. bots.shq(tern.plugin.dir .. "/lib/pi-bot.sh")
			.. " TERN_BOT_PROMPT_FILE=" .. bots.shq(prompt_file) .. " " .. cmd
		if reply_file then cmd = "TERN_BOT_REPLY_FILE=" .. bots.shq(reply_file) .. " " .. cmd end
		cmd ..= " --prompt " .. bots.shq(if prompt and prompt ~= "" then prompt else "你好")
	else
		local context = prompt_text(name, skill_dir)
		local request = if prompt and prompt ~= "" then prompt else "你好"
		cmd ..= " --prompt " .. bots.shq(context .. "\n\n本轮用户消息：\n" .. request)
	end
	local settings_match = agent == agent_for(json)
	if settings_match and type(json.model) == "string" and json.model ~= "" then
		cmd ..= " --model " .. bots.shq(json.model)
	end
	local thinking = json.thinking
	if agent == "omp" and settings_match and type(thinking) == "string" and thinking ~= "" and table.find(bots.THINKING_CHOICES, thinking) then
		cmd ..= " --thinking " .. bots.shq(thinking)
	end
	if type(json.addDirs) == "table" then
		for _, dir in json.addDirs do
			if type(dir) == "string" and dir ~= "" then
				cmd ..= " --add-dir " .. bots.shq(dir)
			end
		end
	end
	if agent == "omp" and prompt and prompt ~= "" then cmd ..= " -- " .. bots.shq(prompt) end
	return cmd, tracked_sid, agent
end

return bots
