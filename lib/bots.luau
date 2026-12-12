--!strict
-- Shared bot store, metadata, and prompt assembly for ~/bots/<name>/.
-- Used by both host.luau (sidebar block) and window.luau (commands, Carly, launcher).

local platform = require("./platform")
local tern_types = require("./tern_types")
type Child = tern_types.Child
type TimerHandle = tern_types.TimerHandle
type WindowCx = tern_types.WindowCx
local tern: tern_types.Api = tern

local HOME = platform.path((if platform.windows then tern.getenv("USERPROFILE") else nil) or tern.getenv("HOME") or "")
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

-- Hindsight extracts facts under this mission, so one-off task state and unverified findings stay out of the bank.
bots.RETAIN_MISSION =
	"只保留这个 Bot 本行可复用的长期经验：有效做法、踩坑及已查明的根因、约定、用户对本行工作的偏好。不要记录项目细节、一次性任务状态、排查过程流水、临时配置、未验证的结论和任何密钥。"

bots.AGENTS = if platform.windows then { "omp" } else { "omp", "pi", "claude", "codex" }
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
					if msg.result and pcall(send, 2, "session/new", { cwd = cwd, mcpServers = tern.json.array() }) then
						return
					end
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
	if ok then
		timer = tern.timer(8000, function() finish({}) end)
	else
		finish({})
	end
end

function bots.load_models(agent: string, cwd: string, done: ({ string }, { [string]: string }?) -> ())
	if platform.windows and agent ~= "omp" then
		done({})
		return
	end
	if agent == "claude" then
		load_claude_models(cwd, done)
		return
	end
	-- Use the login-shell PATH, not the plugin daemon's PATH.
	local command = if agent == "omp"
		then "omp models --json"
		elseif agent == "pi" then "pi --list-models"
		else "codex debug models"
	local opts: tern_types.ProcessOptions = { timeout_ms = 8000 }
	local started = pcall(
		tern.process.run,
		if platform.windows then { "omp.exe", "models", "--json" } else { "/bin/zsh", "-lc", "exec " .. command },
		opts,
		function(res: tern_types.ProcessResult)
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
							local id = if agent == "omp"
								then model.selector
								elseif model.visibility == "list" then model.slug
								else nil
							if type(id) == "string" then table.insert(models, id) end
						end
					end
				end
			end
			done(models)
		end
	)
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

function bots.shq(s: string): string return "'" .. string.gsub(s, "'", "'\\''") .. "'" end

function bots.valid_name(name: string?): boolean
	if type(name) ~= "string" then return false end
	if not string.find(name, "%S") then return false end
	if string.sub(name, 1, 1) == "." then return false end
	if string.find(name, "[/\\:%z\r\n]") then return false end
	return true
end

function bots.dir(name: string): string return BOTS .. "/" .. name end

function bots.is_bot(name: string): boolean
	return bots.valid_name(name) and tern.fs.exists(bots.dir(name) .. "/SOUL.md")
end

function bots.list_names(): { string }
	if not tern.fs.exists(BOTS) then return {} end
	local ok, entries = pcall(tern.fs.list, BOTS)
	if not ok or type(entries) ~= "table" then return {} end
	local out: { string } = {}
	for _, name in entries do
		if bots.is_bot(name) then table.insert(out, name) end
	end
	table.sort(out)
	return out
end

-- The one watcher rule shared by panel and window: first by folder name.
function bots.watcher_bot(): string?
	for _, n in bots.list_names() do
		if bots.read_json(n).watchFailures == true then return n end
	end
	return nil
end

local FAILURE_TTL = 24 * 3600

function bots.is_recent_failure(raw: any): boolean
	if type(raw) ~= "table" or type(raw.line) ~= "string" or type(raw.at) ~= "number" then return false end
	local age = os.time() - raw.at
	return age >= 0 and age < FAILURE_TTL
end

-- `dir` -> "device:inode" for each path (links followed), read-only.
-- Compare real identities, not spellings: Windows has case aliases and junctions, macOS has case and NFC/NFD aliases.
function bots.dir_identities(
	paths: { string },
	on_done: (ids: { [string]: string }?, err: string?, cx: WindowCx?) -> ()
)
	local argv
	local opts: tern_types.ProcessOptions = { timeout_ms = 5000 }
	if platform.windows then
		local bash = platform.git_program("bin/bash.exe")
		if not bash then
			on_done(nil, "Windows 派单需要 Git for Windows")
			return
		end
		-- MSYS executables parse a native command line differently; pass the paths on stdin.
		argv = { bash, "-c", 'mapfile -t paths; exec /usr/bin/stat -L -c %d:%i -- "${paths[@]}"' }
		opts.stdin = table.concat(paths, "\n") .. "\n"
	else
		argv = { "/usr/bin/stat", "-L", "-f", "%d:%i", "--" }
		for _, p in paths do
			table.insert(argv, p)
		end
	end
	tern.process.run(argv, opts):next(function(res, err, cx)
		if not res or res.status ~= 0 then
			on_done(nil, err or (if res then res.stderr else "stat failed"), cx)
			return
		end
		local ids: { [string]: string } = {}
		local i = 0
		for line in string.gmatch(res.stdout, "[^\r\n]+") do
			i += 1
			if not string.match(line, "^%d+:%d+$") then
				on_done(nil, "stat 返回了无效目录标识", cx)
				return
			end
			if paths[i] then ids[paths[i]] = line end
		end
		if i ~= #paths then
			on_done(nil, "stat 输出行数不符", cx)
			return
		end
		on_done(ids, nil, cx)
	end)
end

-- tern.fs.write truncates before writing and has no rename, so bot.json is journaled: the full
-- new text lands in JOURNAL first, and a bot.json cut short (disk full) reads from the journal.
local JOURNAL = "/.bot.json.next"

local function decode_file(path: string): { [string]: any }?
	if not tern.fs.exists(path) then return nil end
	local ok, raw = pcall(tern.fs.read, path, 65536)
	if not ok or type(raw) ~= "string" then return nil end
	local ok2, data = pcall(tern.json.decode, raw)
	if not ok2 or type(data) ~= "table" then return nil end
	-- Copy into a plain object: decoded arrays may carry a host JSON tag.
	-- selene: allow(manual_table_clone)
	local out: { [string]: any } = {}
	for k, v in data do
		out[k] = v
	end
	return out
end

function bots.read_json(name: string): { [string]: any }
	local dir = bots.dir(name)
	return decode_file(dir .. "/bot.json") or decode_file(dir .. JOURNAL) or {}
end

-- Returns false (nothing written) when the metadata cannot be encoded; raises when a write fails.
function bots.write_json(name: string, patch: { [string]: any }): boolean
	local dir = bots.dir(name)
	local main, journal = dir .. "/bot.json", dir .. JOURNAL
	-- The journal may be the only readable copy (last bot.json write cut short): put it back as
	-- bot.json before the journal is reused, so one more failure cannot lose both.
	if tern.fs.exists(journal) and not decode_file(main) and decode_file(journal) then
		tern.fs.write(main, tern.fs.read(journal, 65536))
		if not decode_file(main) then error("bot.json 恢复失败", 0) end
	end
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
	if not ok or type(encoded) ~= "string" then return false end
	tern.fs.write(journal, encoded .. "\n")
	tern.fs.write(main, encoded .. "\n")
	pcall(tern.fs.remove, journal)
	return true
end

function bots.first_line(name: string): string
	local text = bots.read_soul(name)
	for line in string.gmatch(text, "[^\n]+") do
		if string.sub(line, 1, 1) ~= "#" and string.find(line, "%S") then return (string.gsub(line, "^%s+", "")) end
	end
	return ""
end

local MAX_DOCUMENT_BYTES = 1024 * 1024

-- Keep the string return for prompt/summary callers. Editors must check the
-- error and distinguish a missing optional index from an existing empty one.
local function read_document(path: string, optional_dir: string?): (string, string?, boolean?)
	local ok, text = pcall(tern.fs.read, path, MAX_DOCUMENT_BYTES)
	if ok then return text, nil, false end
	if optional_dir then
		local listed, entries = pcall(tern.fs.list, optional_dir)
		if listed then
			local missing = true
			for _, entry in entries do
				if string.lower(entry) == "memory.md" then
					missing = false
					break
				end
			end
			if missing then return "", nil, true end
		end
	end
	return "", tostring(text), nil
end

function bots.count_memories(name: string): number
	local text = bots.read_memory(name)
	local count = 0
	for line in string.gmatch(text, "[^\n]+") do
		if string.match(line, "^%s*[-*]") then
			count += 1
		end
	end
	return count
end

function bots.read_soul(name: string): (string, string?, boolean?) return read_document(bots.dir(name) .. "/SOUL.md") end

function bots.write_soul(name: string, text: string) tern.fs.write(bots.dir(name) .. "/SOUL.md", text) end

function bots.read_memory(name: string): (string, string?, boolean?)
	local dir = bots.dir(name)
	return read_document(dir .. "/MEMORY.md", dir)
end

function bots.write_memory(name: string, text: string) tern.fs.write(bots.dir(name) .. "/MEMORY.md", text) end

function bots.list_memory_topics(name: string): { string }
	local dir = bots.dir(name) .. "/memory"
	if not tern.fs.exists(dir) then return {} end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return {} end
	local out: { string } = {}
	for _, f in entries do
		if string.sub(f, -3) == ".md" and string.sub(f, 1, 1) ~= "." then table.insert(out, f) end
	end
	table.sort(out)
	return out
end

function bots.read_memory_topic(name: string, topic_file: string): (string, string?, boolean?)
	if not bots.valid_name(topic_file) or string.sub(topic_file, -3) ~= ".md" then
		return "", "主题文件名无效", nil
	end
	return read_document(bots.dir(name) .. "/memory/" .. topic_file)
end

function bots.write_memory_topic(
	name: string,
	topic_file: string,
	text: string,
	create_only: boolean?
): (boolean, string?)
	if not bots.valid_name(topic_file) or string.sub(topic_file, -3) ~= ".md" then
		return false, "主题文件名无效"
	end
	local dir = bots.dir(name) .. "/memory"
	local path = dir .. "/" .. topic_file
	tern.fs.mkdir(dir)
	if create_only and (tern.fs.exists(path) or table.find(tern.fs.list(dir), topic_file)) then
		return false, "主题已存在：" .. topic_file
	end
	tern.fs.write(path, text)
	return true, nil
end

function bots.delete_memory_topic(name: string, topic_file: string): boolean
	if not bots.valid_name(topic_file) or string.sub(topic_file, -3) ~= ".md" then return false end
	local p = bots.dir(name) .. "/memory/" .. topic_file
	if not tern.fs.exists(p) then return false end
	local ok = pcall(tern.fs.remove, p)
	return ok
end

function bots.list_skills(name: string): { string }
	local dir = bots.dir(name) .. "/skills"
	if not tern.fs.exists(dir) then return {} end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return {} end
	local out: { string } = {}
	for _, item in entries do
		if string.sub(item, 1, 1) ~= "." then
			local p = dir .. "/" .. item
			if tern.fs.exists(p .. "/SKILL.md") or string.sub(item, -3) == ".md" then table.insert(out, item) end
		end
	end
	table.sort(out)
	return out
end

function bots.skill_path(name: string, skill: string): string?
	if not bots.valid_name(skill) then return nil end
	local dir = bots.dir(name) .. "/skills"
	if string.sub(skill, -3) == ".md" then return dir .. "/" .. skill end
	return dir .. "/" .. skill .. "/SKILL.md"
end

function bots.read_skill(name: string, skill: string): (string, string?, boolean?)
	local path = bots.skill_path(name, skill)
	if not path then return "", "技能名无效", nil end
	return read_document(path)
end

-- Asks Pi's own frontmatter parser (lib/skill-check.sh) whether Pi will load a skill file with
-- `text`; `done` gets the reason when Pi would skip it, nil when it loads or Pi is not installed.
function bots.check_skill(text: string, done: (reason: string?) -> ())
	if platform.windows then
		done(nil) -- Pi's validator is unavailable; OMP still loads the skill itself.
		return
	end
	local script = tern.plugin.dir .. "/lib/skill-check.sh"
	-- Login shell for the user's PATH (pi, node), like load_models.
	local started = pcall(function()
		tern.process.run(
			{ "/bin/zsh", "-lc", 'exec /bin/bash "$0"', script },
			{ timeout_ms = 10000, stdin = text },
			function(res) done(if res.status == 3 then (string.gsub(res.stdout, "%s+$", "")) else nil) end
		)
	end)
	if not started then done(nil) end
end

function bots.write_skill(name: string, skill: string, text: string): (boolean, string?)
	local path = bots.skill_path(name, skill)
	if not path or not tern.fs.exists(path) then return false, "技能文件不存在：" .. skill end
	tern.fs.write(path, text)
	return true, nil
end

function bots.create_skill(name: string, skill: string, text: string): (boolean, string)
	local clean = string.gsub(skill, "^%s*(.-)%s*$", "%1")
	clean = string.gsub(clean, "%.[mM][dD]$", "")
	-- A folder skill must not look like a flat .md skill to skill_path.
	local path = bots.skill_path(name, clean)
	if not path or string.lower(string.sub(clean, -3)) == ".md" then return false, "技能名无效" end
	local dir = bots.dir(name) .. "/skills"
	local sdir = dir .. "/" .. clean
	tern.fs.mkdir(dir)
	local entries = tern.fs.list(dir)
	if
		tern.fs.exists(sdir)
		or tern.fs.exists(sdir .. ".md")
		or table.find(entries, clean)
		or table.find(entries, clean .. ".md")
	then
		return false, "技能已存在：" .. clean
	end
	tern.fs.mkdir(sdir)
	local written, err = pcall(function()
		tern.fs.write(path, text)
		return true
	end)
	if not written then
		-- tern.fs.remove is recursive with no empty-only variant; leave the folder rather than risk
		-- deleting a file another process just created. Report it so the user can clean up.
		return false, tostring(err) .. "（已创建的目录 skills/" .. clean .. " 未删除）"
	end
	return true, clean
end

function bots.delete_skill(name: string, skill: string): boolean
	if not bots.valid_name(skill) then return false end
	local dir = bots.dir(name) .. "/skills"
	local target = dir .. "/" .. skill
	if not tern.fs.exists(target) then return false end
	local ok = pcall(tern.fs.remove, target)
	return ok
end

function bots.skills_dir(name: string): string?
	local list = bots.list_skills(name)
	if #list == 0 then return nil end
	return bots.dir(name) .. "/skills"
end

function bots.get_workspaces(name: string, json_opt: { [string]: any }?): { string }
	local json = json_opt or bots.read_json(name)
	local out: { string } = {}
	if type(json.workspaces) == "table" then
		for _, w in json.workspaces do
			if type(w) == "string" and w ~= "" then table.insert(out, w) end
		end
	end
	return out
end

function bots.add_workspace(name: string, path: string): boolean
	if not bots.is_bot(name) or type(path) ~= "string" or path == "" then return false end
	local list = bots.get_workspaces(name, nil)
	for _, w in list do
		if w == path then return true end
	end
	table.insert(list, 1, path)
	if #list > 8 then table.remove(list) end
	bots.write_json(name, { workspaces = tern.json.array(list) })
	return true
end

function bots.remove_workspace(name: string, path: string)
	if not bots.is_bot(name) then return end
	local list = bots.get_workspaces(name, nil)
	local next_list: { string } = {}
	for _, w in list do
		if w ~= path then table.insert(next_list, w) end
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
		if mime and tern.fs.exists(p) then return p, mime end
	end
	for _, cand in { "avatar.png", "avatar.jpg", "avatar.jpeg", "avatar.webp", "avatar.gif", "avatar.svg" } do
		local p = dir .. "/" .. cand
		if tern.fs.exists(p) then return p, bots.mime_for_ext(cand) end
	end
	return nil, nil
end

function bots.get_meta(name: string): BotMeta
	local json = bots.read_json(name)
	local av_file, av_mime = bots.find_avatar_file(name)
	local add_dirs: { string } = {}
	if type(json.addDirs) == "table" then
		for _, d in json.addDirs do
			if type(d) == "string" and d ~= "" then table.insert(add_dirs, d) end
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

function bots.create(
	name: string,
	soul_text: string?,
	icon: string?,
	template_skills: { [string]: string }?
): (boolean, string?)
	local trimmed = string.gsub(name, "^%s*(.-)%s*$", "%1")
	if not bots.valid_name(trimmed) then return false, "Invalid bot name" end
	local dir = bots.dir(trimmed)
	if tern.fs.exists(dir) then return false, "Bot already exists: " .. trimmed end
	tern.fs.mkdir(dir .. "/memory")
	tern.fs.mkdir(dir .. "/skills")
	local soul = if soul_text and string.find(soul_text, "%S")
		then soul_text
		else "# "
			.. trimmed
			.. "\n\n你是"
			.. trimmed
			.. "。在这里写下你的人设：语气、准则、禁忌。\n"
	tern.fs.write(dir .. "/SOUL.md", soul)
	tern.fs.write(
		dir .. "/MEMORY.md",
		"# Memory\n\n一行一条事实，最新在前，带日期，不存密钥。详细内容放 memory/<topic>.md。\n"
	)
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
	if icon and icon ~= "" then meta.icon = icon end
	bots.write_json(trimmed, meta)
	return true, nil
end

function bots.delete(name: string): boolean
	if not bots.valid_name(name) then return false end
	local dir = bots.dir(name)
	if not tern.fs.exists(dir) then return false end
	local ok = pcall(tern.fs.remove, dir)
	return ok
end

-- Plugin-managed avatar files only: legacy `avatar.<ext>` (any case) and import's
-- `avatar-<unix time>-<6 digits>.<ext>`.
function bots.is_avatar_file_name(file: string): boolean
	local lower = string.lower(file)
	return bots.mime_for_ext(lower) ~= nil
		and (
			string.match(lower, "^avatar%.%a+$") ~= nil
			or string.match(lower, "^avatar%-%d%d%d%d%d%d%d%d%d%d+%-%d%d%d%d%d%d%.%a+$") ~= nil
		)
end

-- tern.fs.remove is recursive. Never remove a directory that happens to have a managed file name.
local function remove_files(paths: { string }, done: ((string?) -> ())?)
	local started, problem = pcall(function()
		local argv
		local opts: tern_types.ProcessOptions = { timeout_ms = 5000 }
		if platform.windows then
			argv = platform.powershell([[
foreach ($path in (ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()))) {
    try { [IO.File]::Delete($path) } catch { [Console]::Error.WriteLine($_.Exception.Message) }
}
]])
			opts.stdin = tern.json.encode(paths)
		else
			argv = { "/bin/rm", "-f", "--" }
			for _, path in paths do
				table.insert(argv, path)
			end
		end
		tern.process.run(argv, opts, function(res)
			if not done then return end
			local err = string.gsub(res.stderr, "%s+$", "")
			if err == "" and (res.status ~= 0 or res.timed_out) then err = "无法删除文件" end
			done(if err ~= "" then err else nil)
		end)
	end)
	if not started and done then done(tostring(problem)) end
end

function bots.clear_avatar_files(name: string, keep: string?)
	local dir = bots.dir(name)
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return end
	local paths = {}
	for _, cand in entries do
		if cand ~= keep and bots.is_avatar_file_name(cand) then table.insert(paths, dir .. "/" .. cand) end
	end
	if #paths > 0 then remove_files(paths) end
end

function bots.clear_avatar(name: string)
	if not bots.is_bot(name) then return end
	-- Old files go only once bot.json no longer points at them (a failed write raises first).
	if
		not bots.write_json(name, {
			avatarFile = tern.json.null,
			avatarBlob = tern.json.null,
			icon = tern.json.null,
		})
	then
		error("保存头像设置失败：bot.json 无法编码", 0)
	end
	bots.clear_avatar_files(name)
end

function bots.set_icon(name: string, icon: string)
	if not bots.is_bot(name) then return end
	if not bots.write_json(name, {
		avatarFile = tern.json.null,
		avatarBlob = tern.json.null,
		icon = icon,
	}) then
		error("保存头像设置失败：bot.json 无法编码", 0)
	end
	bots.clear_avatar_files(name)
end

local function prompt_text(name: string, skill_dir: string?): string
	local dir = bots.dir(name)
	local prompt = bots.read_soul(name) .. "\n" .. string.format(RULES, dir, dir, dir) .. "\n" .. bots.read_memory(name)
	if skill_dir then
		prompt ..= "\n\nBot skills are in `" .. skill_dir .. "`. Read the relevant SKILL.md before using a skill."
	end
	return prompt
end

function bots.sessions_dir(name: string, tern_session_id: number?): string
	local base = bots.dir(name) .. "/sessions"
	if tern_session_id ~= nil then return base .. "/s-" .. tostring(math.floor(tern_session_id)) end
	return base
end

-- Lowercase UUID (v7-shaped) for `omp --session-id` / `pi --session-id`.
function bots.new_session_id(): string
	local function hex(n: number): string
		local t = {}
		for i = 1, n do
			t[i] = string.format("%x", math.random(0, 15))
		end
		return table.concat(t)
	end
	return hex(8)
		.. "-"
		.. hex(4)
		.. "-7"
		.. hex(3)
		.. "-"
		.. string.format("%x", math.random(8, 11))
		.. hex(3)
		.. "-"
		.. hex(12)
end

export type SessionRec = {
	id: string,
	agent: string,
	title: string,
	ts: number?, -- unix seconds (UTC instant the session was created)
	cwd: string?,
	path: string,
	has_msg: boolean?,
}

local function parse_stamp(stamp: string): number?
	local y, mo, d, h, mi, s = string.match(stamp, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d)%-(%d%d)%-(%d%d)")
	if not y then return nil end
	-- os.time interprets the table as local time; shift by the local UTC offset.
	local local_t = os.time({
		year = tonumber(y) :: number,
		month = tonumber(mo) :: number,
		day = tonumber(d) :: number,
		hour = tonumber(h),
		min = tonumber(mi),
		sec = tonumber(s),
	})
	local now = os.time()
	local function as_local_time(date: typeof(os.date("*t", 0))): number
		return os.time({
			year = date.year,
			month = date.month,
			day = date.day,
			hour = date.hour,
			min = date.min,
			sec = date.sec,
			isdst = date.isdst,
		})
	end
	local offset = as_local_time(os.date("*t", now)) - as_local_time(os.date("!*t", now))
	return local_t + offset
end

type SessionFile = { file: string, path: string, agent: string }

local function collect_session_files(dir: string, agent: string, files: { SessionFile })
	if not tern.fs.exists(dir) then return end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return end
	for _, f in entries do
		if string.match(f, "^%d%d%d%d%-.-_[%w%-]+%.jsonl$") then
			table.insert(files, { file = f, path = dir .. "/" .. f, agent = agent })
		end
	end
end

-- Newest-first sessions stored under ~/bots/<name>/sessions/s-<tern_session_id>/{omp|pi}
-- (plus legacy top-level files when tern_session_id == nil).
-- Titles/cwd are filled by bots.load_session_heads (files can be many MB).
function bots.list_sessions(name: string, limit: number, tern_session_id: number?): ({ SessionRec }, number)
	local files: { SessionFile } = {}
	if tern_session_id ~= nil then
		local sdir = bots.sessions_dir(name, tern_session_id)
		collect_session_files(sdir, "omp", files)
		collect_session_files(sdir .. "/pi", "pi", files)
	else
		collect_session_files(bots.sessions_dir(name, nil), "omp", files)
	end
	table.sort(files, function(a: SessionFile, b: SessionFile) return a.file > b.file end)
	local out: { SessionRec } = {}
	for i = 1, math.min(limit, #files) do
		local item = files[i]
		local stamp, id = string.match(item.file, "^(.-)_([%w%-]+)%.jsonl$")
		-- collect_session_files only inserts matching names.
		local rec: SessionRec = {
			id = id :: string,
			agent = item.agent,
			title = "",
			ts = parse_stamp(stamp :: string),
			cwd = nil,
			path = item.path,
		}
		table.insert(out, rec)
	end
	return out, #files
end

local function extract_pi_title(t: { [string]: any }): string?
	if t.type == "session_info" and type(t.name) == "string" and t.name ~= "" then return t.name end
	local message: { [string]: any }? = if type(t.message) == "table" then t.message :: { [string]: any } else nil
	if t.type == "message" and message and message.role == "user" then
		local content = message.content
		if type(content) == "string" and content ~= "" then
			return (string.gsub(string.sub(content, 1, 80), "%s+", " "))
		elseif type(content) == "table" then
			for _, part in content do
				if
					type(part) == "table"
					and part.type == "text"
					and type(part.text) == "string"
					and part.text ~= ""
				then
					return (string.gsub(string.sub(part.text, 1, 80), "%s+", " "))
				end
			end
		end
	end
	return nil
end

-- Each successful read emits its index, up to 25 space-prefixed lines, and a terminator.
-- A failed file (or a truncated process response) is not mistaken for an empty conversation.
local function read_session_heads(recs: { SessionRec }, done: () -> ())
	local argv
	local opts: tern_types.ProcessOptions = { timeout_ms = 5000 }
	if platform.windows then
		argv = platform.powershell([[
$i = 0
foreach ($path in (ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()))) {
    $i++
    try { $lines = @(Get-Content -LiteralPath $path -Encoding UTF8 -TotalCount 25) } catch { continue }
    [Console]::WriteLine('@@' + $i)
    foreach ($line in $lines) { [Console]::WriteLine(' ' + $line) }
    [Console]::WriteLine('@@')
}
]])
		local paths = {}
		for _, r in recs do
			table.insert(paths, r.path)
		end
		opts.stdin = tern.json.encode(paths)
	else
		local script = [[
i=0
for f in "$@"; do
	i=$((i + 1))
	lines=$(/usr/bin/head -n 25 "$f") || continue
	printf '@@%s\n' "$i"
	printf '%s\n' "$lines" | /usr/bin/sed 's/^/ /'
	printf '@@\n'
done
]]
		argv = { "/bin/sh", "-c", script, "sh" }
		for _, r in recs do
			table.insert(argv, r.path)
		end
	end
	tern.process.run(argv, opts, function(res)
		if res.status == 0 and not res.timed_out then
			local cur: SessionRec? = nil
			local line_no = 0
			for line in string.gmatch(res.stdout, "[^\r\n]+") do
				if line == "@@" then
					if cur and cur.has_msg == nil then cur.has_msg = cur.title ~= "" end
					cur = nil
				elseif string.sub(line, 1, 1) == " " then
					if cur and line_no < 25 then
						line_no += 1
						local ok, t = pcall(tern.json.decode, string.sub(line, 2))
						if ok and type(t) == "table" then
							if cur.agent == "pi" then
								if t.type == "session" and type(t.cwd) == "string" then
									cur.cwd = t.cwd
								else
									if t.type == "message" or t.type == "session_info" then cur.has_msg = true end
									if cur.title == "" then cur.title = extract_pi_title(t) or "" end
								end
							elseif line_no == 1 and type(t.title) == "string" then
								cur.title = t.title
							elseif line_no == 2 and type(t.cwd) == "string" then
								cur.cwd = t.cwd
							elseif line_no >= 3 then
								cur.has_msg = true
							end
						end
					end
				else
					local index = tonumber(string.match(line, "^@@(%d+)$"))
					cur = if index then recs[index] else nil
					line_no = 0
				end
			end
		end
		done()
	end)
end

function bots.load_session_heads(recs: { SessionRec }, done: () -> ())
	if #recs == 0 then return end
	-- Starting a missing executable can throw synchronously from panel.view.
	if not pcall(read_session_heads, recs, done) then tern.timer(0, done) end
end

function bots.delete_session(path: string, done: (string?) -> ()) remove_files({ path }, done) end

local function launch_file(dir: string, suffix: string): string
	local path = tern.plugin.data .. "/" .. dir
	tern.fs.mkdir(path)
	return path .. "/" .. tostring(os.time()) .. "-" .. bots.new_session_id() .. suffix
end

function bots.new_reply_file(): string return launch_file("replies", ".json") end

function bots.cleanup_launch_files()
	-- Allow suspended starts and outstanding replies ample time to finish.
	local cutoff = os.time() - 24 * 60 * 60
	for _, dir in { "launch-prompts", "replies" } do
		local path = tern.plugin.data .. "/" .. dir
		local ok, files = pcall(tern.fs.list, path)
		if ok then
			for _, file in files do
				local at = tonumber(string.match(file, "^(%d+)%-[0-9a-f%-]+%."))
				if at and at < cutoff then pcall(tern.fs.remove, path .. "/" .. file) end
			end
		end
	end
end

-- Saved sidebar history supports both OMP and Pi, scoped per Tern session id when supplied.
function bots.build_command(
	name: string,
	sid: string?,
	prompt: string?,
	reply_file: string?,
	tern_session_id: number?,
	resume_agent: string?,
	cwd: string?
): (string, string?, string)
	local json = bots.read_json(name)
	local agent: string = if sid then (resume_agent or "omp") else agent_for(json)
	local bash: string? = nil
	if platform.windows then
		if agent ~= "omp" then error("Windows 上的 Bot 会话只支持 OMP，不能启动 " .. agent, 0) end
		bash = platform.git_program("bin/bash.exe")
		if not bash then error("Windows 启动 OMP Bot 需要 Git for Windows 的 bash.exe", 0) end
	end
	local cmd = if agent == "omp" then "omp" else "tern acp " .. agent
	local skill_dir = bots.skills_dir(name)
	local tracked_sid: string? = nil
	local prompt_file = if agent == "omp" or agent == "pi" then launch_file("launch-prompts", ".md") else nil
	if prompt_file then tern.fs.write(prompt_file, prompt_text(name, nil)) end
	if agent == "omp" then
		-- Each Bot keeps its own Hindsight bank (hindsightBank overrides the feige-<name> default).
		-- The overlay only names the bank; omp-bot.sh adds the tenant key from hindsight.env.
		local bank = if type(json.hindsightBank) == "string" and json.hindsightBank ~= ""
			then json.hindsightBank
			else "feige-" .. name
		local overlay = launch_file("launch-prompts", ".yml")
		tern.fs.write(
			overlay,
			"memory:\n  backend: hindsight\nhindsight:\n  scoping: global\n  bankId: "
				.. tern.json.encode(bank)
				.. "\n  retainMission: "
				.. tern.json.encode(bots.RETAIN_MISSION)
				.. "\n"
		)
		cmd = "TERN_BOT_HINDSIGHT_CONFIG="
			.. bots.shq(overlay)
			.. (if bash then " exec /bin/bash " else " ")
			.. bots.shq(tern.plugin.dir .. "/lib/omp-bot.sh")
		cmd ..= " --append-system-prompt " .. bots.shq(prompt_file :: string)
		local sessions = bots.sessions_dir(name, tern_session_id)
		tern.fs.mkdir(sessions)
		tracked_sid = sid or bots.new_session_id()
		cmd ..= " --session-dir " .. bots.shq(sessions) .. " --session-id " .. bots.shq(tracked_sid :: string)
		if skill_dir then
			cmd ..= " --skill " .. bots.shq(skill_dir)
		end
	elseif agent == "pi" then
		-- pi-acp spawns Pi through this wrapper, which installs the Bot's system prompt and session dir.
		local pi_sessions = bots.sessions_dir(name, tern_session_id) .. "/pi"
		tern.fs.mkdir(pi_sessions)
		tracked_sid = sid or bots.new_session_id()
		cmd = "PI_ACP_PI_COMMAND="
			.. bots.shq(tern.plugin.dir .. "/lib/pi-bot.sh")
			.. " TERN_BOT_PROMPT_FILE="
			.. bots.shq(prompt_file :: string)
			.. " TERN_BOT_SESSION_DIR="
			.. bots.shq(pi_sessions)
			.. " PI_ACP_SESSION_DIR="
			.. bots.shq(pi_sessions)
			.. " "
			.. cmd
		if sid then
			cmd ..= " --resume " .. bots.shq(sid)
		else
			cmd = "TERN_BOT_SESSION_ID=" .. bots.shq(tracked_sid :: string) .. " " .. cmd
		end
		if skill_dir then cmd = "TERN_BOT_SKILL_DIR=" .. bots.shq(skill_dir) .. " " .. cmd end
		if reply_file then cmd = "TERN_BOT_REPLY_FILE=" .. bots.shq(reply_file) .. " " .. cmd end
		if prompt and prompt ~= "" then
			cmd ..= " --prompt " .. bots.shq(prompt)
		end
	else
		if prompt and prompt ~= "" then
			local context = prompt_text(name, skill_dir)
			cmd ..= " --prompt " .. bots.shq(context .. "\n\n本轮用户消息：\n" .. prompt)
		end
	end
	local settings_match = agent == agent_for(json)
	if settings_match and type(json.model) == "string" and json.model ~= "" then
		if agent == "pi" then
			cmd = "PI_ACP_MODEL=" .. bots.shq(json.model) .. " " .. cmd
		else
			cmd ..= " --model " .. bots.shq(json.model)
		end
	end
	local thinking = json.thinking
	if
		agent == "omp"
		and settings_match
		and type(thinking) == "string"
		and thinking ~= ""
		and table.find(bots.THINKING_CHOICES, thinking)
	then
		cmd ..= " --thinking " .. bots.shq(thinking)
	end
	if (agent == "omp" or agent == "claude" or agent == "codex") and type(json.addDirs) == "table" then
		for _, dir in json.addDirs do
			if type(dir) == "string" and dir ~= "" then
				cmd ..= " --add-dir " .. bots.shq(dir)
			end
		end
	end
	if agent == "omp" and prompt and prompt ~= "" then
		cmd ..= " -- " .. bots.shq(prompt)
	end
	if bash then
		-- Keep POSIX quoting and arbitrary prompt text out of the PowerShell command line.
		local script = launch_file("launch-prompts", ".sh")
		tern.fs.write(script, "unset TERN_BOT_LAUNCH_SCRIPT\nexport MSYS2_ARG_CONV_EXCL='*'\n" .. cmd .. "\n")
		local function ps(s: string): string return "'" .. string.gsub(s, "'", "''") .. "'" end
		-- Pass the script path in the environment to avoid PowerShell/MSYS argument re-parsing.
		-- The parent shell may change cwd when its startup path contains brackets.
		cmd = platform.powershell_command(
			"Set-Location -LiteralPath "
				.. ps(platform.path(cwd or bots.dir(name)))
				.. " -ErrorAction Stop; $env:TERN_BOT_LAUNCH_SCRIPT = "
				.. ps(platform.path(script))
				.. "; & "
				.. ps(bash)
				.. " -c 'set -f; IFS=; exec /bin/bash -- $TERN_BOT_LAUNCH_SCRIPT'; exit $LASTEXITCODE"
		)
	end
	return cmd, tracked_sid, agent
end

return bots
