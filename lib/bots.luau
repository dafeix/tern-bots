--!strict
-- Shared bot store, metadata, and prompt assembly for ~/bots/<name>/.
-- Used by both host.luau (sidebar block) and window.luau (commands, Carly, launcher).

local HOME = tern.getenv("HOME") or ""
local BOTS = HOME .. "/bots"

local bots = {}
bots.ROOT = BOTS

export type BotMeta = {
	name: string,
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
	model: string?,
	thinking: string?,
	add_dirs: { string },
	watch_failures: boolean,
	auto_tidy: boolean,
}

bots.THINKING_CHOICES = { "", "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto" }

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
	local ok, text = pcall(tern.fs.read, bots.dir(name) .. "/SOUL.md", 4096)
	if not ok or type(text) ~= "string" then
		return ""
	end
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

function bots.write_prompt(name: string): string
	local dir = bots.dir(name)
	local soul = bots.read_soul(name)
	local mem = bots.read_memory(name)
	local rules = string.format(RULES, dir, dir, dir)
	local path = dir .. "/.prompt.md"
	tern.fs.write(path, soul .. "\n" .. rules .. "\n" .. mem)
	return path
end

function bots.build_command(name: string): string
	local prompt_file = bots.write_prompt(name)
	local json = bots.read_json(name)
	local cmd = "omp --append-system-prompt " .. bots.shq(prompt_file)
	if type(json.model) == "string" and json.model ~= "" then
		cmd ..= " --model " .. bots.shq(json.model)
	end
	if type(json.thinking) == "string" and json.thinking ~= "" then
		cmd ..= " --thinking " .. bots.shq(json.thinking)
	end
	if type(json.addDirs) == "table" then
		for _, d in json.addDirs do
			if type(d) == "string" and d ~= "" then
				cmd ..= " --add-dir " .. bots.shq(d)
			end
		end
	end
	local sdir = bots.skills_dir(name)
	if sdir then
		cmd ..= " --skill " .. bots.shq(sdir)
	end
	return cmd
end

return bots
