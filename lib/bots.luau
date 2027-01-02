--!strict
-- Shared bot store, metadata, and prompt assembly for ~/bots/<name>/.
-- Used by both host.luau (sidebar block) and window.luau (commands, Carly, launcher).

local tern_types = require("./tern_types")
local profiles = require("./profiles")
local delivery = require("./delivery")
local window_state = require("./window-state")
local memory_select = require("./memory_select")
local policy = require("./team_policy")
type Child = tern_types.Child
type TimerHandle = tern_types.TimerHandle
type WindowCx = tern_types.WindowCx
local tern: tern_types.Api = tern

export type ProfileSummary = profiles.Summary
export type ProfileStore = profiles.Store
export type ProfileBotRow = {
	bot: string,
	agent: string,
	model: string?,
	fallback_agent: string,
	fallback_model: string?,
	fallback_auto: boolean,
	read_only_intent: boolean,
	read_only_mode: string,
}

local HOME = tern.getenv("HOME") or ""
local BOTS = HOME .. "/bots"

local bots = {}
bots.ROOT = BOTS

export type SkillConfig = {
	mode: string,
	include: { string },
	exclude: { string },
	include_workspace: boolean,
}

export type SharedSkillEntry = {
	name: string,
	path: string,
	source: string,
}

export type ResolvedSkills = {
	mode: string,
	no_skills: boolean,
	paths: { string },
	names: { string },
	missing: { string },
}

export type SkillCatalog = { shared: { SharedSkillEntry }, packs: { [string]: { string } } }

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
	skill_config: SkillConfig,
	resolved_skills: ResolvedSkills,
	memory_topics: { string },
	last_tidy: string?,
	agent: string,
	model: string?,
	fallback_model: string?,
	fallback_agent: string,
	thinking: string?,
	add_dirs: { string },
	watch_failures: boolean,
	auto_tidy: boolean,
	read_only: boolean,
	mcps: { string }?,
	config_error: string?,
}

bots.THINKING_CHOICES = table.move(policy.THINKING_CHOICES, 1, #policy.THINKING_CHOICES, 2, { "" }) :: { string }
bots.SKILL_MODES = { "inherit", "allowlist", "denylist" }
bots.SKILL_MODE_LABELS = { inherit = "继承全局", allowlist = "专属白名单", denylist = "全局排除" }
-- OMP rejects the entire launch if `find` is requested without a native judge model.
-- Excluded write-capable tools (including `lsp` and memory writes) so read-only enforcement is verifiable.
bots.OMP_READ_ONLY_TOOLS = "read,grep,glob,web_search,todo,ask"
bots.PI_READ_ONLY_TOOLS = "read,grep,find,ls"

-- Hindsight extracts facts under this mission, so one-off task state and unverified findings stay out of the bank.
bots.RETAIN_MISSION =
	"只保留这个 Bot 本行可复用的长期经验：有效做法、踩坑及已查明的根因、约定、用户对本行工作的偏好。不要记录项目细节、一次性任务状态、排查过程流水、临时配置、未验证的结论和任何密钥。"

bots.AGENTS = { "omp", "pi", "claude", "codex", "agy" }
bots.AGENT_LABELS = { omp = "OMP", pi = "PI", claude = "Claude", codex = "Codex", agy = "AGY" } :: { [string]: string }
bots.MAX_DISPATCH_DEPTH = 2

export type Capabilities = { read_only: boolean, mcps: boolean, skills: boolean, add_dirs: boolean }

function bots.capabilities(agent: string): Capabilities
	local native_policy = agent == "omp" or agent == "pi"
	return {
		read_only = native_policy,
		mcps = native_policy,
		skills = native_policy,
		add_dirs = agent == "omp" or agent == "claude" or agent == "codex" or agent == "agy",
	}
end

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
	if agent == "claude" then
		load_claude_models(cwd, done)
		return
	end
	-- Use the login-shell PATH, not the plugin daemon's PATH.
	local command = if agent == "omp"
		then "omp models --json"
		elseif agent == "pi" then "pi --list-models"
		elseif agent == "agy" then "agy models"
		else "codex debug models"
	local opts: tern_types.ProcessOptions = { timeout_ms = 8000 }
	local started = pcall(
		tern.process.run,
		{ "/bin/zsh", "-lc", "exec " .. command },
		opts,
		function(res: tern_types.ProcessResult)
			local models: { string } = {}
			local labels: { [string]: string }? = nil
			if res.status == 0 then
				if agent == "agy" then
					-- `agy models` prints "id<TAB>label" rows after a progress line without a tab.
					local named: { [string]: string } = {}
					for line in string.gmatch(res.stdout, "[^\r\n]+") do
						local id, label = string.match(line, "^%s*(%S+)\t+(.-)%s*$")
						if id then
							table.insert(models, id)
							if label ~= "" then named[id] = label end
						end
					end
					labels = named
				elseif agent == "pi" then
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
			done(models, labels)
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

-- `dir` -> "device:inode" for each path (symlinks followed), read-only.
-- macOS resolves case and NFC/NFD aliases to one folder, so identity is the only reliable compare.
function bots.dir_identities(
	paths: { string },
	on_done: (ids: { [string]: string }?, err: string?, cx: WindowCx?) -> ()
)
	local argv = { "/usr/bin/stat", "-L", "-f", "%d:%i", "--" }
	for _, p in paths do
		table.insert(argv, p)
	end
	tern.process.run(argv, { timeout_ms = 5000 }):next(function(res, err, cx)
		if not res or res.status ~= 0 then
			on_done(nil, err or (if res then res.stderr else "stat failed"), cx)
			return
		end
		local ids: { [string]: string } = {}
		local i = 0
		for line in string.gmatch(res.stdout, "[^\n]+") do
			i += 1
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
local JOURNAL = ".bot.json.next"
local MAX_CONFIG_BYTES = 64 * 1024
type Config = { [string]: any }
local config_errors: { [Config]: string } = setmetatable({}, { __mode = "k" })

local function decode_file(dir: string, file: string): (Config?, string?, string?)
	local path = dir .. "/" .. file
	local read, raw = pcall(tern.fs.read, path, MAX_CONFIG_BYTES + 1)
	if not read or type(raw) ~= "string" then
		-- exists() alone can report false for unreadable paths or dangling links.
		local checked, exists = pcall(tern.fs.exists, path)
		if checked and not exists then
			local listed, entries = pcall(tern.fs.list, dir)
			if listed and type(entries) == "table" then
				local present = false
				for _, entry in entries do
					if string.lower(entry) == string.lower(file) then
						present = true
						break
					end
				end
				if not present then return nil, nil, nil end
			end
		end
		return nil, file .. " 读取失败（检查权限或 64 KiB 上限）", nil
	end
	if #raw > MAX_CONFIG_BYTES then return nil, file .. " 超过 64 KiB", nil end
	local decoded, data = pcall(tern.json.decode, raw)
	if not decoded or type(data) ~= "table" or not string.match(raw, "^%s*{") then
		return nil, file .. " 不是有效的 JSON 对象", nil
	end
	return data, nil, raw
end

local function read_config(dir: string): (Config, string?, string?)
	local main, main_err = decode_file(dir, "bot.json")
	if main then return main, nil, nil end
	local journal, journal_err, recovery = decode_file(dir, JOURNAL)
	if journal then return journal, nil, recovery end
	local out: Config = {}
	local err = main_err or journal_err
	if err then config_errors[out] = err end
	return out, err, nil
end

function bots.read_raw_json(name: string): (Config, string?)
	local config, err = read_config(bots.dir(name))
	return config, err
end

local function overlay_with_store(
	name: string,
	raw: Config,
	err: string?,
	store: profiles.Store,
	perr: string?
): (Config, string?)
	local combined_err = err or perr
	local out = if not perr and store.active then profiles.resolve(store, name, raw) else raw
	if combined_err then config_errors[out] = combined_err end
	return out, combined_err
end

function bots.read_json(name: string): (Config, string?)
	local raw, err = read_config(bots.dir(name))
	local store, perr = profiles.read(bots.ROOT)
	return overlay_with_store(name, raw, err, store, perr)
end

-- Resolves effective config for an explicit one-off profile (or "__none__" for raw bot.json).
-- Never mutates profiles.json or bot.json.
function bots.read_json_for_profile(name: string, profile_id: string?): (Config, string?, Config, string?)
	local raw, err = read_config(bots.dir(name))
	if profile_id == "__none__" then return table.clone(raw), err, raw, "__none__" end
	local store, perr = profiles.read(bots.ROOT)
	if perr then return raw, err or perr, raw, nil end
	if profile_id ~= nil and profile_id ~= "" then
		if not store.profiles[profile_id] then return raw, "找不到指定预设：" .. profile_id, raw, profile_id end
		return profiles.resolve(store, name, raw, profile_id), err, raw, profile_id
	end
	local eff_id = store.active or "__none__"
	local out = if store.active then profiles.resolve(store, name, raw) else table.clone(raw)
	if err then config_errors[out] = err end
	return out, err, raw, eff_id
end

function bots.read_all_raw_bots(): ({ [string]: Config }, { string })
	local out: { [string]: Config } = {}
	local errs: { string } = {}
	for _, n in bots.list_names() do
		local raw, rerr = read_config(bots.dir(n))
		out[n] = raw
		if rerr then table.insert(errs, n .. "：" .. rerr) end
	end
	return out, errs
end

function bots.diagnose_profiles(live_entries: { any }?, opts: any?): delivery.HealthDiagnosis
	local st, perr = profiles.read(bots.ROOT)
	local raw_bots, bot_errs = bots.read_all_raw_bots()
	local errs: { string } = {}
	if perr then table.insert(errs, "profiles.json：" .. perr) end
	for _, e in bot_errs do
		table.insert(errs, e)
	end
	local merged = if type(opts) == "table" then table.clone(opts) else {}
	if type(merged.errors) == "table" then
		for _, e in merged.errors do
			if type(e) == "string" and e ~= "" then table.insert(errs, e) end
		end
	end
	merged.errors = errs
	return delivery.diagnose_profiles(st, raw_bots, live_entries, merged)
end

function bots.candidate_routes(impl_bot: string, review_bot: string, opts: any?): { delivery.CandidateRoute }
	local st, perr = profiles.read(bots.ROOT)
	if perr then return {} end
	local raw_bots = bots.read_all_raw_bots()
	return delivery.candidate_routes(st, raw_bots, impl_bot, review_bot, opts)
end

local function read_all_raw_bots(): { [string]: Config }
	local out: { [string]: Config } = {}
	for _, n in bots.list_names() do
		local raw = read_config(bots.dir(n))
		out[n] = raw
	end
	return out
end

function bots.profiles_store(): (profiles.Store, string?) return profiles.read(bots.ROOT) end

function bots.profiles_signature(): string return profiles.signature(bots.ROOT) end

function bots.profile_list(): ({ profiles.Summary }, string?)
	local st, err = profiles.read(bots.ROOT)
	return profiles.list(st), err
end

function bots.active_profile(): (profiles.Summary?, string?)
	local st, err = profiles.read(bots.ROOT)
	if err then return nil, err end
	return profiles.active_summary(st), nil
end

function bots.has_model_key(patch: { [string]: any }): boolean
	for k in patch do
		if profiles.is_model_key(k) then return true end
	end
	return false
end

function bots.profile_list_detail(): (
	{ { summary: profiles.Summary, soft_readonly: { string } } },
	profiles.Summary?,
	string?
)
	local st, err = profiles.read(bots.ROOT)
	if err then return {}, nil, err end
	local raw_bots = read_all_raw_bots()
	local out: { { summary: profiles.Summary, soft_readonly: { string } } } = {}
	for _, p in profiles.list(st) do
		table.insert(out, {
			summary = p,
			soft_readonly = profiles.soft_readonly_bots(st, p.id, raw_bots),
		})
	end
	return out, profiles.active_summary(st), nil
end

function bots.soft_readonly_bots(profile_id: string?): { string }
	local st, err = profiles.read(bots.ROOT)
	if err then return {} end
	return profiles.soft_readonly_bots(st, profile_id, read_all_raw_bots())
end

function bots.resolve_profile_matrix(profile_id: string?): { ProfileBotRow }
	local st, err = profiles.read(bots.ROOT)
	local rows: { ProfileBotRow } = {}
	for _, n in bots.list_names() do
		local raw = read_config(bots.dir(n))
		local cfg = if not err and profile_id ~= "" then profiles.resolve(st, n, raw, profile_id) else raw
		local agent = agent_for(cfg)
		local intent = raw.readOnly == true
		local ro_mode = if not intent then "none" elseif bots.capabilities(agent).read_only then "hard" else "soft"
		table.insert(rows, {
			bot = n,
			agent = agent,
			model = if type(cfg.model) == "string" and cfg.model ~= "" then cfg.model else nil,
			fallback_agent = bots.fallback_agent(cfg),
			fallback_model = bots.fallback_model(cfg),
			fallback_auto = cfg.fallbackAuto ~= false,
			read_only_intent = intent,
			read_only_mode = ro_mode,
		})
	end
	return rows
end

export type UseProfileResult = { active: profiles.Summary?, soft_readonly: { string } }

function bots.use_profile(id: string?, on_done: ((UseProfileResult?, string?, any?) -> ())?): UseProfileResult?
	if on_done then
		profiles.set_active(bots.ROOT, id, function(st, err, cx)
			if err or not st then
				on_done(nil, err or "切换预设失败：未返回预设状态", cx)
				return
			end
			local ok_soft, soft = pcall(
				function() return profiles.soft_readonly_bots(st, st.active, read_all_raw_bots()) end
			)
			if not ok_soft then
				on_done(nil, tostring(soft), cx)
				return
			end
			on_done({
				active = profiles.active_summary(st),
				soft_readonly = soft,
			}, nil, cx)
		end)
		return nil
	end
	local st = profiles.set_active(bots.ROOT, id)
	if not st then error("切换预设失败：未返回预设状态", 0) end
	local soft = profiles.soft_readonly_bots(st, st.active, read_all_raw_bots())
	return {
		active = profiles.active_summary(st),
		soft_readonly = soft,
	}
end

function bots.save_profile(
	id: string?,
	name: string,
	note: string?,
	activate: boolean?,
	on_done: ((string?, profiles.Summary?, { string }?, string?, any?) -> ())?
): (string?, profiles.Summary?, { string }?)
	local function prepare(): ({ [string]: Config }, { [string]: Config })
		local st_cur, perr = profiles.read(bots.ROOT)
		if perr then error("保存预设失败：" .. perr, 0) end
		local snapshot: { [string]: Config } = {}
		local raw_bots: { [string]: Config } = {}
		for _, n in bots.list_names() do
			local raw, rerr = read_config(bots.dir(n))
			if rerr then error("保存预设失败：" .. n .. " 的配置损坏：" .. rerr, 0) end
			raw_bots[n] = raw
			snapshot[n] = if st_cur.active then profiles.resolve(st_cur, n, raw) else raw
		end
		return snapshot, raw_bots
	end
	if on_done then
		profiles.enqueue(function(finish)
			local ok_prep, snapshot, raw_bots = pcall(prepare)
			if not ok_prep then
				finish(function() on_done(nil, nil, nil, tostring(snapshot), nil) end)
				return
			end
			local ok_save, err_save = pcall(function()
				profiles.save_snapshot_locked(
					bots.ROOT,
					id,
					name,
					note,
					snapshot,
					activate,
					function(saved_id, next_st, err, cx)
						if err or not saved_id or not next_st then
							finish(
								function()
									on_done(nil, nil, nil, err or "保存预设失败：未返回预设状态", cx)
								end
							)
							return
						end
						local ok_soft, soft = pcall(profiles.soft_readonly_bots, next_st, saved_id, raw_bots)
						if not ok_soft then
							finish(function() on_done(nil, nil, nil, tostring(soft), cx) end)
							return
						end
						finish(function() on_done(saved_id, profiles.active_summary(next_st), soft, nil, cx) end)
					end
				)
			end)
			if not ok_save then finish(function() on_done(nil, nil, nil, tostring(err_save), nil) end) end
		end)
		return nil, nil, nil
	end
	if profiles.is_writing() then error("预设写入正在进行中：请传入回调或稍后重试", 0) end
	local snapshot, raw_bots = prepare()
	local saved_id, next_st = profiles.save_snapshot(bots.ROOT, id, name, note, snapshot, activate)
	if not saved_id or not next_st then error("保存预设失败：未返回预设状态", 0) end
	local soft = profiles.soft_readonly_bots(next_st, saved_id, raw_bots)
	return saved_id, profiles.active_summary(next_st), soft
end

function bots.delete_profile(id: string, on_done: ((profiles.Store?, string?, any?) -> ())?): profiles.Store?
	return profiles.delete(bots.ROOT, id, on_done)
end

-- Enforces dispatch boundaries for a bot-originated dispatch:
--   1. Cannot dispatch to itself or an ancestor bot in the active chain (prevents cycles).
--   2. Cannot exceed bots.MAX_DISPATCH_DEPTH hops.
--   3. Respects optional `dispatchAllow` in the dispatcher's bot.json:
--      - omitted / nil or "*": any target (subject to 1 and 2)
--      - string[]: only listed targets are allowed; empty array denies all dispatches.
function bots.check_dispatch(
	dispatcher: string,
	target: string,
	ancestors: { string }?,
	depth: number?,
	json_opt: { [string]: any }?,
	resolve_name: ((string) -> string?)?
): (boolean, string?)
	if target == dispatcher then return false, "不能把任务派给发起派单的 Bot 自己：" .. target end
	local hops = depth or 0
	if hops >= bots.MAX_DISPATCH_DEPTH then
		return false,
			dispatcher
				.. " 已达到最大转派层级（"
				.. tostring(bots.MAX_DISPATCH_DEPTH)
				.. "），不能继续转派"
	end
	if ancestors then
		for _, anc in ancestors do
			if anc == target then return false, dispatcher .. " 不能把任务回派给上游 Bot：" .. target end
		end
	end
	local json = json_opt or bots.read_json(dispatcher)
	-- Older callers may forward just the first return of read_json.
	local config_err = config_errors[json]
	if config_err then return false, dispatcher .. " 的配置不可用：" .. config_err end
	local allow = json.dispatchAllow
	if allow == nil or allow == "*" then return true, nil end
	if type(allow) == "table" then
		if #allow == 0 then return false, dispatcher .. " 不允许转派任务" end
		for _, entry in allow do
			if type(entry) == "string" and entry ~= "" then
				local resolved = if resolve_name then resolve_name(entry) else entry
				if resolved == target or entry == target then return true, nil end
			end
		end
		return false, dispatcher .. " 不允许将任务转派给 " .. target
	end
	return false, dispatcher .. " 的 dispatchAllow 配置无效"
end

local function write_config_copy(path: string, text: string)
	tern.fs.write(path, text)
	if tern.fs.read(path, MAX_CONFIG_BYTES + 1) ~= text then error("配置写入校验失败：" .. path, 0) end
end

export type WriteGuard = {
	expected_profile_id: (string | boolean)?,
	original_json: Config,
	permission_fields: { string }?,
}

local function check_write_guard(
	name: string,
	patch: { [string]: any },
	has_model: boolean,
	cur: Config,
	read_err: string?,
	st: profiles.Store?,
	perr: string?,
	guard: WriteGuard
)
	if has_model then
		if guard.expected_profile_id == nil then
			error("打开设置时无法确认当前预设，请重新打开设置后再编辑。", 0)
		end
		if not st or perr then error("保存配置失败：" .. (perr or "无法读取预设"), 0) end
		local cur_pid: string | boolean = if st.active then st.active else false
		if cur_pid ~= guard.expected_profile_id then
			error("预设或设置已被修改，请重新打开设置后再编辑。", 0)
		end
	end
	if read_err then error("保存配置失败：" .. read_err, 0) end
	if perr then error("保存配置失败：" .. perr, 0) end
	local current = if st then overlay_with_store(name, cur, read_err, st, perr) else cur
	for key in patch do
		if not window_state.equal(current[key], guard.original_json[key]) then
			error("预设或设置已被修改，请重新打开设置后再编辑。", 0)
		end
	end
	if guard.permission_fields then
		for _, key in guard.permission_fields do
			if not window_state.equal(current[key], guard.original_json[key]) then
				error("权限配置已被修改，请重新打开设置后再确认。", 0)
			end
		end
	end
end

local function write_json_impl(
	name: string,
	patch: { [string]: any },
	on_done: ((boolean, string?, any?) -> ())?,
	in_queue: boolean?,
	guard: WriteGuard?
): boolean
	local model_patch: { [string]: any } = {}
	local base_patch: { [string]: any } = {}
	for k, v in patch do
		if profiles.is_model_key(k) then
			model_patch[k] = v
		else
			base_patch[k] = v
		end
	end
	local has_model = next(model_patch) ~= nil
	if not in_queue and not on_done and has_model and profiles.is_writing() then
		error("预设写入正在进行中：请传入回调或稍后重试", 0)
	end
	local dir = bots.dir(name)
	local main, journal = dir .. "/bot.json", dir .. "/" .. JOURNAL
	local cur, read_err, recovery = read_config(dir)
	if read_err then error("保存配置失败：" .. read_err, 0) end
	local profile_store: profiles.Store? = nil
	local profile_err: string? = nil
	if has_model or guard ~= nil then
		local loaded_st, loaded_err = profiles.read(bots.ROOT)
		if loaded_err then error("保存配置失败：" .. loaded_err, 0) end
		profile_store, profile_err = loaded_st, loaded_err
	end
	if guard ~= nil then check_write_guard(name, patch, has_model, cur, read_err, profile_store, profile_err, guard) end
	local profile_plan: profiles.WritePlan? = nil
	if has_model then
		if profile_store and profile_store.active ~= nil then
			profile_plan = profiles.prepare_patch_bot(bots.ROOT, name, model_patch)
		else
			for k, v in model_patch do
				base_patch[k] = v
			end
		end
	end
	local bot_text: string? = nil
	if next(base_patch) ~= nil then
		for k, v in base_patch do
			if v == tern.json.null then
				cur[k] = nil
			else
				cur[k] = v
			end
		end
		cur.name = name
		local ok, encoded = pcall(tern.json.encode, cur)
		if not ok or type(encoded) ~= "string" then error("保存配置失败：bot.json 无法编码", 0) end
		local text = encoded .. "\n"
		if #text > MAX_CONFIG_BYTES then error("保存配置失败：bot.json 超过 64 KiB", 0) end
		bot_text = text
	end
	-- Both files have passed validation, encoding, and size checks in memory before any disk write.
	if bot_text then
		-- Restore the only valid copy before touching the journal again.
		if recovery then write_config_copy(main, recovery) end
		write_config_copy(journal, bot_text)
		write_config_copy(main, bot_text)
		pcall(tern.fs.remove, journal)
	end
	if profile_plan then
		if on_done then
			local function handle_commit(perr: string?, cx: any?)
				if perr then
					local msg = if bot_text
						then "部分配置已写入（bot.json 已保存，预设写入失败）：" .. perr
						else perr
					on_done(false, msg, cx)
					return
				end
				on_done(true, nil, cx)
			end
			if in_queue then
				profiles.commit_plan_locked(profile_plan, handle_commit)
			else
				profiles.commit_plan(profile_plan, handle_commit)
			end
			return true
		end
		local plan = profile_plan
		local ok_p, perr = pcall(function() profiles.commit_plan(plan) end)
		if not ok_p then
			if bot_text then
				error("部分配置已写入（bot.json 已保存，预设写入失败）：" .. tostring(perr), 0)
			end
			error(tostring(perr), 0)
		end
	elseif on_done then
		on_done(true, nil, nil)
	end
	return true
end

function bots.write_json(name: string, patch: { [string]: any }): boolean
	return write_json_impl(name, patch, nil, false, nil)
end

function bots.write_json_async(
	name: string,
	patch: { [string]: any },
	on_done: (boolean, string?, any?) -> (),
	guard: WriteGuard?
)
	profiles.enqueue(function(finish)
		local ok, err = pcall(write_json_impl, name, patch, function(saved, werr, cx)
			finish(function() on_done(saved, werr, cx) end)
		end, true, guard)
		if not ok then finish(function() on_done(false, tostring(err), nil) end) end
	end)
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

local function skill_entry_name(item: string): string
	if string.sub(item, -3) == ".md" then return string.sub(item, 1, -4) end
	return item
end

function bots.list_skill_entries(dir: string): { { name: string, path: string } }
	if dir == "" or not tern.fs.exists(dir) then return {} end
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return {} end
	local out: { { name: string, path: string } } = {}
	for _, item in entries do
		if type(item) == "string" and string.sub(item, 1, 1) ~= "." then
			local p = dir .. "/" .. item
			if tern.fs.exists(p .. "/SKILL.md") or string.sub(item, -3) == ".md" then
				table.insert(out, { name = skill_entry_name(item), path = p })
			end
		end
	end
	table.sort(
		out,
		function(a: { name: string, path: string }, b: { name: string, path: string }) return a.name < b.name end
	)
	return out
end

function bots.discover_shared_skills(extra_dirs: { string }?): { SharedSkillEntry }
	local roots: { { dir: string, source: string } } = {}
	if extra_dirs then
		for _, d in extra_dirs do
			if type(d) == "string" and d ~= "" then table.insert(roots, { dir = d, source = "custom" }) end
		end
	end
	table.insert(roots, { dir = BOTS .. "/.skills", source = "bots" })
	table.insert(roots, { dir = HOME .. "/.agents/skills", source = "agents" })
	local omp_plugins = HOME .. "/.omp/plugins/node_modules"
	if tern.fs.exists(omp_plugins) then
		local ok, pkgs = pcall(tern.fs.list, omp_plugins)
		if ok and type(pkgs) == "table" then
			table.sort(pkgs)
			for _, pkg in pkgs do
				if type(pkg) == "string" and string.sub(pkg, 1, 1) ~= "." then
					local sdir = omp_plugins .. "/" .. pkg .. "/skills"
					if tern.fs.exists(sdir) then table.insert(roots, { dir = sdir, source = "omp-plugin" }) end
				end
			end
		end
	end
	table.insert(roots, { dir = HOME .. "/.claude/skills", source = "claude" })

	local seen: { [string]: boolean } = {}
	local out: { SharedSkillEntry } = {}
	for _, root in roots do
		for _, entry in bots.list_skill_entries(root.dir) do
			if not seen[entry.name] then
				seen[entry.name] = true
				table.insert(out, { name = entry.name, path = entry.path, source = root.source })
			end
		end
	end
	table.sort(out, function(a: SharedSkillEntry, b: SharedSkillEntry) return a.name < b.name end)
	return out
end

function bots.load_skill_packs(): { [string]: { string } }
	local data = decode_file(BOTS, "skill-packs.json")
	local out: { [string]: { string } } = {}
	if not data then return out end
	for k, v in data do
		if type(k) == "string" and k ~= "" and type(v) == "table" then
			local list: { string } = {}
			for _, item in v do
				if type(item) == "string" and item ~= "" then table.insert(list, item) end
			end
			out[k] = list
		end
	end
	return out
end

function bots.scan_skill_catalog(): SkillCatalog
	return { shared = bots.discover_shared_skills(), packs = bots.load_skill_packs() }
end

local function string_list(raw: any): { string }
	local out: { string } = {}
	if type(raw) ~= "table" then return out end
	local seen: { [string]: boolean } = {}
	for _, item in raw do
		if type(item) == "string" then
			local trimmed = string.gsub(item, "^%s*(.-)%s*$", "%1")
			if trimmed ~= "" and not seen[trimmed] then
				seen[trimmed] = true
				table.insert(out, trimmed)
			end
		end
	end
	return out
end

function bots.read_skill_config(json: { [string]: any }): SkillConfig
	local raw = json.skills
	if type(raw) ~= "table" then return { mode = "inherit", include = {}, exclude = {}, include_workspace = true } end
	local mode = if type(raw.mode) == "string" and bots.SKILL_MODE_LABELS[raw.mode] then raw.mode else "inherit"
	local include_ws = if type(raw.includeWorkspace) == "boolean" then raw.includeWorkspace else true
	return {
		mode = mode,
		include = string_list(raw.include),
		exclude = string_list(raw.exclude),
		include_workspace = include_ws,
	}
end

local function expand_skill_refs(
	refs: { string },
	packs: { [string]: { string } },
	missing_out: { string }?
): { string }
	local out: { string } = {}
	local emitted: { [string]: boolean } = {}
	local visited_packs: { [string]: boolean } = {}
	local function visit(list: { string })
		for _, item in list do
			if string.sub(item, 1, 1) == "@" then
				local pack_name = string.sub(item, 2)
				local pack_items = packs[pack_name]
				if pack_items then
					if not visited_packs[pack_name] then
						visited_packs[pack_name] = true
						visit(pack_items :: { string })
					end
				elseif missing_out and not emitted[item] then
					emitted[item] = true
					table.insert(missing_out :: { string }, item)
				end
			elseif not emitted[item] then
				emitted[item] = true
				table.insert(out, item)
			end
		end
	end
	visit(refs)
	return out
end

function bots.resolve_skills(
	name: string,
	cwd: string?,
	json_opt: { [string]: any }?,
	shared_opt: { SharedSkillEntry }?,
	packs_opt: { [string]: { string } }?
): ResolvedSkills
	local json = json_opt or bots.read_json(name)
	local cfg = bots.read_skill_config(json)
	local priv_entries = bots.list_skill_entries(bots.dir(name) .. "/skills")
	if cfg.mode == "inherit" then
		local priv_names: { string } = {}
		for _, e in priv_entries do
			table.insert(priv_names, e.name)
		end
		local paths: { string } = {}
		if #priv_entries > 0 then table.insert(paths, bots.dir(name) .. "/skills") end
		return { mode = "inherit", no_skills = false, paths = paths, names = priv_names, missing = {} }
	end

	local ws_entries: { { name: string, path: string } } = {}
	if cfg.include_workspace and type(cwd) == "string" and cwd ~= "" and cwd ~= bots.dir(name) then
		ws_entries = bots.list_skill_entries(cwd .. "/.agents/skills")
	end
	local shared = shared_opt or bots.discover_shared_skills()
	local packs = packs_opt or bots.load_skill_packs()

	local by_name: { [string]: string } = {}
	for _, s in shared do
		by_name[s.name] = s.path
	end
	for _, w in ws_entries do
		by_name[w.name] = w.path
	end
	for _, p in priv_entries do
		by_name[p.name] = p.path
	end

	local excluded: { [string]: boolean } = {}
	for _, item in expand_skill_refs(cfg.exclude, packs, nil) do
		excluded[item] = true
	end

	local paths: { string } = {}
	local names: { string } = {}
	local missing: { string } = {}
	local added: { [string]: boolean } = {}
	local function add_resolved(skill_name: string, skill_path: string)
		if excluded[skill_name] or added[skill_name] then return end
		added[skill_name] = true
		table.insert(names, skill_name)
		table.insert(paths, skill_path)
	end

	if cfg.mode == "allowlist" then
		for _, p in priv_entries do
			add_resolved(p.name, p.path)
		end
		for _, w in ws_entries do
			add_resolved(w.name, w.path)
		end
		for _, item in expand_skill_refs(cfg.include, packs, missing) do
			if string.sub(item, 1, 1) == "/" then
				if tern.fs.exists(item) then
					local label = skill_entry_name(string.match(item, "([^/]+)$") or item)
					add_resolved(label, item)
				else
					table.insert(missing, item)
				end
			else
				local found = by_name[item]
				if found then
					add_resolved(item, found)
				else
					table.insert(missing, item)
				end
			end
		end
	else
		-- denylist: deterministic union of private > workspace > shared minus excluded
		local all_names: { string } = {}
		for k in by_name do
			table.insert(all_names, k)
		end
		table.sort(all_names)
		for _, k in all_names do
			add_resolved(k, by_name[k])
		end
	end

	return { mode = cfg.mode, no_skills = true, paths = paths, names = names, missing = missing }
end

-- Reads optional shared model alias map from ~/bots/model-aliases.json. Never guesses aliases.
function bots.read_alias_map(): { [string]: string }
	local path = BOTS .. "/model-aliases.json"
	local ok, raw = pcall(tern.fs.read, path, 65536)
	if not ok or type(raw) ~= "string" then return {} end
	local decoded, data = pcall(tern.json.decode, raw)
	if not decoded or type(data) ~= "table" then return {} end
	local out: { [string]: string } = {}
	for k, v in data do
		if type(k) == "string" and type(v) == "string" and v ~= "" then out[k] = v end
	end
	return out
end

function bots.read_mcps(json: { [string]: any }): { string }?
	if type(json.mcps) ~= "table" then return nil end
	return string_list(json.mcps)
end

-- OMP accepts a named allowlist, or full disable via --no-tools when read_only is enabled.
-- Pi implements full disable (--no-mcp) for both read-only and writable sessions.
function bots.mcp_policy(agent: string, mcps: { string }?, read_only: boolean?): string
	if mcps then
		if #mcps == 0 and (agent == "pi" or (agent == "omp" and read_only == true)) then return "disabled" end
		if agent == "omp" and #mcps > 0 then return "allowlist" end
	end
	return "inherit"
end

export type ResolvedRoute = {
	profile_id: string?,
	agent: string,
	model: string?,
	thinking: string?,
	fallback_agent: string,
	fallback_model: string?,
	manual_backup_model: string?,
	auto_fallback_enabled: boolean,
	auto_chain: { string },
	read_only_intent: boolean,
	effective_tools: { string }?,
	effective_mcp_policy: string,
	read_only_enforcement: string,
	enforcement_note: string,
}

-- Single route resolver consumed identically by preflight, launch, build_command, hot-reuse, retry, and switch_model.
function bots.resolve_route(
	json: { [string]: any },
	raw_json: { [string]: any }?,
	task_override: any?,
	use_backup: boolean?,
	profile_id: string?
): ResolvedRoute
	local configured_agent = agent_for(json)
	local agent = if task_override
			and type(task_override.agent) == "string"
			and bots.AGENT_LABELS[task_override.agent]
		then task_override.agent
		elseif use_backup then bots.fallback_agent(json)
		else configured_agent
	local primary = if type(json.model) == "string" and json.model ~= "" then json.model else nil
	local cfg_fb_agent = bots.fallback_agent(json)
	local cfg_fb = if cfg_fb_agent == agent then bots.fallback_model(json) else nil
	local task_fb = if task_override
			and type(task_override.fallback_model) == "string"
			and task_override.fallback_model ~= ""
		then task_override.fallback_model
		else nil
	local explicit_model = if task_override
			and type(task_override.model) == "string"
			and task_override.model ~= ""
		then task_override.model
		else nil

	local model: string? = nil
	local fallback_model: string? = nil
	if use_backup then
		model = cfg_fb or task_fb or bots.fallback_model(json)
		local allow_return = not (task_override and task_override.allow_return_primary == false)
		fallback_model = if allow_return
				and cfg_fb_agent == agent
				and primary
				and primary ~= model
			then primary
			else nil
	else
		model = explicit_model or primary
		if task_fb ~= nil then
			fallback_model = if task_fb ~= model then task_fb else nil
		elseif cfg_fb and model then
			fallback_model = if model == cfg_fb then primary else cfg_fb
		end
	end

	local auto_fb = agent == "omp"
		and json.fallbackAuto ~= false
		and model ~= nil
		and fallback_model ~= nil
		and fallback_model ~= model
		and not (task_override and task_override.disable_auto_fallback == true)
	local auto_chain: { string } = {}
	if auto_fb and fallback_model then table.insert(auto_chain, fallback_model) end

	local ro_intent = (raw_json and raw_json.readOnly == true) or json.readOnly == true
	local mcps = bots.read_mcps(json)
	local mcp_pol = bots.mcp_policy(agent, mcps, ro_intent)
	local eff_tools: { string }? = nil
	if ro_intent then
		if agent == "omp" then
			eff_tools = {}
			for part in string.gmatch(bots.OMP_READ_ONLY_TOOLS, "[^,]+") do
				table.insert(eff_tools, part)
			end
		elseif agent == "pi" then
			eff_tools = {}
			for part in string.gmatch(bots.PI_READ_ONLY_TOOLS, "[^,]+") do
				table.insert(eff_tools, part)
			end
		end
	end
	local task_thinking = if task_override
			and type(task_override.thinking) == "string"
			and policy.thinking(task_override.thinking)
		then task_override.thinking
		else nil
	local cfg_thinking = if type(json.thinking) == "string" and policy.thinking(json.thinking)
		then json.thinking
		else nil
	local thinking: string? = if agent == "omp" then (task_thinking or cfg_thinking) else nil
	local ro_status = policy.readonly_status(agent, ro_intent, false, eff_tools, mcp_pol)
	return {
		profile_id = profile_id,
		agent = agent,
		model = model,
		thinking = thinking,
		fallback_agent = if task_fb then agent else cfg_fb_agent,
		fallback_model = fallback_model,
		manual_backup_model = task_fb or bots.fallback_model(json),
		auto_fallback_enabled = auto_fb,
		auto_chain = auto_chain,
		read_only_intent = ro_intent,
		effective_tools = eff_tools,
		effective_mcp_policy = mcp_pol,
		read_only_enforcement = ro_status.read_only_enforcement,
		enforcement_note = ro_status.enforcement_note,
	}
end

-- Builds the unified preflight policy request from a ResolvedRoute so CLI, launch, and UI evaluate identical inputs.
function bots.preflight_request_for_route(route: ResolvedRoute, task: any?, extra: any?): { [string]: any }
	local req: { [string]: any } = if type(extra) == "table" then table.clone(extra) else {}
	req.agent = route.agent
	req.model = route.model
	req.fallback_model = route.fallback_model
	req.fallback_agent = route.fallback_agent
	req.fallback_auto = route.auto_fallback_enabled
	req.auto_chain = route.auto_chain
	req.read_only_intent = route.read_only_intent
	req.require_hard_readonly = if task and task.require_hard_readonly ~= nil
		then task.require_hard_readonly == true
		else req.require_hard_readonly == true
	req.effective_tools = route.effective_tools
	req.effective_mcp_policy = route.effective_mcp_policy
	req.profile_id = route.profile_id or req.profile_id
	if req.alias_map == nil then req.alias_map = bots.read_alias_map() end
	return req
end

function bots.agent_policy_error(json: Config, target: string): string?
	local source = agent_for(json)
	if source == target then return nil end
	local caps = bots.capabilities(target)
	local source_caps = bots.capabilities(source)
	local unsupported: { string } = {}
	if source_caps.read_only and json.readOnly == true and not caps.read_only then
		table.insert(unsupported, "只读工具限制")
	end
	local mcps = bots.read_mcps(json)
	local mcp = bots.mcp_policy(source, mcps)
	if mcp ~= "inherit" and bots.mcp_policy(target, mcps) ~= mcp then
		table.insert(unsupported, if mcp == "disabled" then "禁用全部 MCP" else "MCP 白名单")
	end
	-- AGY receives the resolved skill list in its launch prompt, so an allowlist still narrows what it is told about.
	if
		source_caps.skills
		and bots.read_skill_config(json).mode ~= "inherit"
		and not caps.skills
		and target ~= "agy"
	then
		table.insert(unsupported, "技能加载限制")
	end
	if #unsupported == 0 then return nil end
	return (bots.AGENT_LABELS[target] or target)
		.. " 无法保留已生效的限制："
		.. table.concat(unsupported, "、")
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
	local config, err = bots.read_json(name)
	if err then error("保存工作区失败：" .. err, 0) end
	local list = bots.get_workspaces(name, config)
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
	local config, err = bots.read_json(name)
	if err then error("保存工作区失败：" .. err, 0) end
	local list = bots.get_workspaces(name, config)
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

function bots.find_avatar_file(name: string, json_opt: Config?): (string?, string?)
	local dir = bots.dir(name)
	local meta = json_opt or bots.read_json(name)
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

local function bot_meta(name: string, json: Config, config_err: string?, catalog: SkillCatalog?): BotMeta
	local av_file, av_mime = bots.find_avatar_file(name, json)
	local add_dirs: { string } = {}
	if type(json.addDirs) == "table" then
		for _, d in json.addDirs do
			if type(d) == "string" and d ~= "" then table.insert(add_dirs, d) end
		end
	end
	local skill_config = bots.read_skill_config(json)
	local resolved_skills = bots.resolve_skills(
		name,
		nil,
		json,
		if catalog then catalog.shared else nil,
		if catalog then catalog.packs else nil
	)
	local agent = agent_for(json)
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
		skill_config = skill_config,
		resolved_skills = resolved_skills,
		memory_topics = bots.list_memory_topics(name),
		last_tidy = if type(json.lastTidy) == "string" and json.lastTidy ~= "" then json.lastTidy else nil,
		agent = agent,
		model = if type(json.model) == "string" and json.model ~= "" then json.model else nil,
		fallback_model = bots.fallback_model(json),
		fallback_agent = bots.fallback_agent(json),
		thinking = if type(json.thinking) == "string" and json.thinking ~= "" then json.thinking else nil,
		add_dirs = add_dirs,
		watch_failures = json.watchFailures == true,
		auto_tidy = json.autoTidy == true,
		read_only = bots.capabilities(agent).read_only and json.readOnly == true,
		mcps = bots.read_mcps(json),
		config_error = config_err,
	}
end

function bots.get_meta(name: string, catalog: SkillCatalog?, json_opt: Config?): BotMeta
	if json_opt then return bot_meta(name, json_opt, config_errors[json_opt], catalog) end
	local json, err = bots.read_json(name)
	return bot_meta(name, json, err, catalog)
end

function bots.list(catalog_opt: SkillCatalog?): { BotMeta }
	local out: { BotMeta } = {}
	local catalog = catalog_opt
	local store, perr = profiles.read(bots.ROOT)
	for _, name in bots.list_names() do
		local raw, err = read_config(bots.dir(name))
		local json, combined_err = overlay_with_store(name, raw, err, store, perr)
		if not catalog and bots.read_skill_config(json).mode ~= "inherit" then catalog = bots.scan_skill_catalog() end
		table.insert(out, bot_meta(name, json, combined_err, catalog))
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

-- Removes through `rm` without -r, which refuses directories: a folder that happens to carry
-- an avatar name is never deleted with its contents.
function bots.clear_avatar_files(name: string, keep: string?)
	local dir = bots.dir(name)
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok or type(entries) ~= "table" then return end
	local argv = { "/bin/rm", "-f", "--" }
	for _, cand in entries do
		if cand ~= keep and bots.is_avatar_file_name(cand) then table.insert(argv, dir .. "/" .. cand) end
	end
	if #argv > 3 then pcall(function()
		tern.process.run(argv, { timeout_ms = 5000 }):next(function() end)
	end) end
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

function bots.prepare_launch_memory(name: string, checkpoint: () -> ())
	if not bots.is_bot(name) then return end
	local dir = bots.dir(name)
	local raw = bots.read_memory(name)
	memory_select.prepare(raw, { bot_dir = dir, bot_root = BOTS, home = HOME }, checkpoint)
end

local function prompt_text(
	name: string,
	skill_dir: string?,
	resolved_skills: ResolvedSkills?,
	cwd: string?,
	memory_scope: memory_select.Scope?,
	raw_memory: string?
): (string, memory_select.SelectResult)
	local dir = bots.dir(name)
	local source_mem = if raw_memory ~= nil then raw_memory else bots.read_memory(name)
	local mem = memory_select.select(source_mem, {
		cwd = cwd,
		bot_dir = dir,
		bot_root = BOTS,
		home = HOME,
		memory_path = dir .. "/MEMORY.md",
		scope = memory_scope or "session",
	})
	local prompt = bots.read_soul(name) .. "\n" .. string.format(RULES, dir, dir, dir) .. "\n" .. mem.text
	if resolved_skills and resolved_skills.no_skills then
		if #resolved_skills.paths > 0 then
			local lines = { "\n\nSkills selected for this bot (read SKILL.md before using):" }
			for i, p in resolved_skills.paths do
				table.insert(lines, "- " .. (resolved_skills.names[i] or p) .. ": `" .. p .. "`")
			end
			prompt ..= table.concat(lines, "\n")
		else
			prompt ..= "\n\nNo additional skills are listed for this bot."
		end
	elseif skill_dir then
		prompt ..= "\n\nBot skills are in `" .. skill_dir .. "`. Read the relevant SKILL.md before using a skill."
	end
	return prompt, mem
end

function bots.sessions_dir(name: string, tern_session_id: number?): string
	local base = bots.dir(name) .. "/sessions"
	if tern_session_id ~= nil then return base .. "/s-" .. tostring(math.floor(tern_session_id)) end
	return base
end

-- Verifies that an OMP/Pi session JSONL file for `sid` exists under the bot's session directory.
-- Uses exact suffix matching (`_<sid>.jsonl`) after validating `sid` to avoid traversal or prefix collisions.
function bots.session_exists(name: string, sid: string, agent: string, tern_session_id: number?): (boolean, string?)
	if not policy.is_valid_session_id(sid) then return false, "目标 sid 格式非法，已拒绝续聊" end
	if agent ~= "omp" and agent ~= "pi" then return true, nil end
	local base = bots.sessions_dir(name, tern_session_id)
	local dir = if agent == "pi" then base .. "/pi" else base
	local ok_list, entries = pcall(tern.fs.list, dir)
	if not ok_list or type(entries) ~= "table" then
		return false, "无法读取会话目录（" .. dir .. "），已安全回退新开"
	end
	local suffix = "_" .. sid .. ".jsonl"
	local suffix_len = #suffix
	for _, entry in entries do
		if
			type(entry) == "string"
			and #entry > suffix_len
			and string.sub(entry, -suffix_len) == suffix
			and string.match(entry, "^%d%d%d%d%-") ~= nil
		then
			return true, nil
		end
	end
	return false, "未在会话目录找到 sid=" .. sid .. " 的历史会话文件，已安全回退新开"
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

-- Fills title/cwd from each file's first lines via one `head` process, then calls done().
-- Each file emits an explicit end marker only when `head` succeeds, so mid-batch read failures
-- or zero-exit stdout truncation can never misclassify unread files as empty sessions.
function bots.load_session_heads(recs: { SessionRec }, done: () -> ())
	if #recs == 0 then return end
	local argv = {
		"sh",
		"-c",
		'for f in "$@"; do printf "@@%s\\n" "$f"; if head -n 25 "$f"; then printf "\\n@@END\\t%s\\n" "$f"; fi; done',
		"sh",
	}
	for _, r in recs do
		table.insert(argv, r.path)
	end
	local by_path: { [string]: SessionRec } = {}
	for _, r in recs do
		by_path[r.path] = r
	end
	tern.process.run(argv, { timeout_ms = 5000 }, function(res)
		local stdout = if type(res) == "table" and type(res.stdout) == "string" then res.stdout else ""
		local completed_set: { [string]: boolean } = {}
		local cur: SessionRec? = nil
		local line_no = 0
		-- Require a trailing newline on each parsed line so a mid-line truncation of the end marker never matches.
		for line in string.gmatch(stdout, "([^\n]*)\n") do
			local end_path = string.match(line, "^@@END\t(.+)$")
			if end_path then
				if cur and cur.path == end_path then completed_set[end_path] = true end
				cur = nil
				line_no = 0
			else
				local path = string.match(line, "^@@(.+)$")
				if path then
					cur = by_path[path]
					line_no = 0
				elseif cur and line ~= "" then
					line_no += 1
					local ok, t = pcall(tern.json.decode, line)
					if ok and type(t) == "table" then
						if cur.agent == "pi" then
							if t.type == "session" and type(t.cwd) == "string" then
								cur.cwd = t.cwd
							else
								if t.type == "message" or t.type == "session_info" then cur.has_msg = true end
								if cur.title == "" then
									local pt = extract_pi_title(t)
									if pt then cur.title = pt end
								end
							end
						else
							if line_no == 1 and type(t.title) == "string" then
								cur.title = t.title
							elseif line_no == 2 and type(t.cwd) == "string" then
								cur.cwd = t.cwd
							elseif line_no >= 3 then
								cur.has_msg = true
							end
						end
					end
				end
			end
		end
		for _, r: any in recs do
			if completed_set[r.path] then
				r.head_loaded = true
				if r.has_msg == nil then r.has_msg = r.title ~= "" end
			else
				r.head_loaded = false
				if r.has_msg == false then r.has_msg = nil end
			end
		end
		done()
	end)
end

function bots.delete_session(path: string): boolean
	local ok, res = pcall(tern.fs.remove, path)
	return ok and (res :: any) ~= false
end

-- The backup model counts only alongside a distinct primary model.
function bots.fallback_model(json: { [string]: any }): string?
	local backup = json.fallbackModel
	if type(backup) ~= "string" or not string.find(backup, "%S") or type(json.model) ~= "string" then return nil end
	if backup == json.model or not string.find(json.model, "%S") then return nil end
	return backup
end

-- Per-Bot memory of the last few one-off Agent/model picks for a new session, newest first.
local RECENT_LIMIT = 3
local function recent_key(name: string): string return "launch-recent:" .. name end

function bots.recent_launches(name: string): { { agent: string, model: string? } }
	local ok, raw = pcall(tern.kv.get, recent_key(name))
	local out: { { agent: string, model: string? } } = {}
	if not ok or type(raw) ~= "table" then return out end
	for _, item in raw do
		if type(item) == "table" and bots.AGENT_LABELS[item.agent] and #out < RECENT_LIMIT then
			table.insert(out, { agent = item.agent, model = if type(item.model) == "string" then item.model else nil })
		end
	end
	return out
end

function bots.remember_launch(name: string, agent: string, model: string?)
	local list = { { agent = agent, model = model } }
	for _, item in bots.recent_launches(name) do
		if #list >= RECENT_LIMIT then break end
		if item.agent ~= agent or item.model ~= model then table.insert(list, item) end
	end
	pcall((tern.kv :: any).set, recent_key(name), tern.json.array(list))
end

-- The Agent the backup model runs on; the Bot's own Agent unless `fallbackAgent` names another.
function bots.fallback_agent(json: { [string]: any }): string
	return if bots.AGENT_LABELS[json.fallbackAgent] then json.fallbackAgent else agent_for(json)
end

-- The model to launch and the one to fall back to; `use_backup` makes the backup this session's primary.
-- Only a backup on the same Agent can be a fallback partner: switching Agents needs a new conversation.
function bots.launch_models(json: { [string]: any }, model_override: string?, use_backup: boolean?): (string?, string?)
	local primary = if type(json.model) == "string" and json.model ~= "" then json.model else nil
	local backup = bots.fallback_model(json)
	local same_agent = bots.fallback_agent(json) == agent_for(json)
	if use_backup then
		if not backup then error("未配置备用模型", 0) end
		return backup, if same_agent then primary else nil
	end
	local model = model_override or primary
	if not backup or not model or not same_agent then return model, nil end
	return model, if model == backup then primary else backup
end

local function launch_file(dir: string, suffix: string): string
	local path = tern.plugin.data .. "/" .. dir
	tern.fs.mkdir(path)
	return path .. "/" .. tostring(os.time()) .. "-" .. bots.new_session_id() .. suffix
end

function bots.new_reply_file(): string return launch_file("replies", ".json") end

-- agy's built-in toolset minus `swarm`, which custom agents cannot resolve; an omitted list is read-only.
local AGY_TOOLS =
	'["run_command","manage_task","read_file","write_file","edit_file","define_subagent","invoke_subagent","manage_subagents","send_message","search_web","ask_question","update_steps","schedule","run_workflow"]'

-- AGY has no system-prompt flag, so each launch refreshes a hidden global custom agent
-- carrying the Bot persona and shared core memory only; project-specific memory is never
-- written here (new launches pass it via per-session TERN_BOT_AGY_CONTEXT instead).
local function write_agy_agent(
	name: string,
	resolved_skills: ResolvedSkills,
	skill_dir: string?,
	raw_memory: string
): (string, memory_select.SelectResult)
	local id = "tern-bot-" .. name
	local dir = HOME .. "/.gemini/config/agents"
	tern.fs.mkdir(dir)
	local skills = if resolved_skills.no_skills then resolved_skills.paths else { skill_dir }
	local prompt, core_mem = prompt_text(name, skill_dir, resolved_skills, nil, "core", raw_memory)
	tern.fs.write(
		dir .. "/" .. id .. ".md",
		"---\nname: "
			.. tern.json.encode(id)
			.. "\ndescription: "
			.. tern.json.encode("Tern Bot " .. name)
			.. "\nmainAgent: true\nsubagent: false\nhidden: true\ntools: "
			.. AGY_TOOLS
			.. "\nskills: "
			.. tern.json.encode(tern.json.array(skills))
			.. "\n---\n# System Prompt\n"
			.. prompt
			.. "\n"
	)
	return id, core_mem
end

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
	cwd: string?,
	model_override: string?,
	use_backup: boolean?,
	agent_override: string?,
	config_override: Config?,
	route_override: ResolvedRoute?,
	thinking_override: string?
): (string, string?, string, string?, string?)
	local json: Config, config_err: string?
	if config_override ~= nil then
		json, config_err = config_override, config_errors[config_override]
	else
		json, config_err = bots.read_json(name)
	end
	if config_err then error(name .. " 的配置不可用：" .. config_err, 0) end
	local configured_agent = agent_for(json)
	local agent = if sid
		then (resume_agent or "omp")
		elseif route_override then route_override.agent
		elseif use_backup then bots.fallback_agent(json)
		else agent_override or configured_agent
	if not bots.AGENT_LABELS[agent] then error("未知的历史 Agent：" .. agent, 0) end
	local policy_err = bots.agent_policy_error(json, agent)
	if policy_err then error((if sid then "无法恢复历史会话：" else "无法启动：") .. policy_err, 0) end
	if model_override ~= nil and not string.find(model_override, "%S") then error("单次模型不能为空", 0) end
	if thinking_override ~= nil and not policy.thinking(thinking_override) then
		error("单次 thinking 无效：" .. tostring(thinking_override), 0)
	end
	local settings_match = agent == configured_agent
	local caps = bots.capabilities(agent)
	local read_only = bots.capabilities(configured_agent).read_only and json.readOnly == true
	local mcps = bots.read_mcps(json)
	local mcp = bots.mcp_policy(configured_agent, mcps, read_only)
	-- AGY Bots run YOLO; `--typed` passes agy's own flags through Tern's ACP chat.
	local cmd = if agent == "omp"
		then "omp"
		elseif agent == "agy" then "tern acp --typed=agy --dangerously-skip-permissions"
		elseif agent == "pi" then "tern acp tern-bot-pi"
		else "tern acp " .. agent
	local resolved_skills = bots.resolve_skills(name, cwd, json)
	local skill_dir = if resolved_skills.mode == "inherit" then resolved_skills.paths[1] else nil
	if agent == "pi" and resolved_skills.no_skills then
		for _, path in resolved_skills.paths do
			if string.find(path, "[\r\n]") then error("Pi 无法使用含换行的技能路径", 0) end
		end
	end
	local model, other_model = nil, nil
	if route_override then
		model = route_override.model
		other_model = if route_override.auto_fallback_enabled then route_override.auto_chain[1] else nil
	elseif settings_match or use_backup then
		model, other_model = bots.launch_models(json, model_override, use_backup)
	else
		model = model_override
	end
	local tracked_sid: string? = nil
	local prompt_file = if agent == "omp" or agent == "pi" then launch_file("launch-prompts", ".md") else nil
	if prompt_file then
		local text = prompt_text(name, nil, nil, cwd, "session")
		tern.fs.write(prompt_file, text)
	end
	local bank = if type(json.hindsightBank) == "string" and json.hindsightBank ~= ""
		then json.hindsightBank
		else "feige-" .. name
	if agent == "pi" or agent == "agy" then
		cmd = "TERN_BOT_HINDSIGHT_BANK="
			.. bots.shq(bank)
			.. " TERN_BOT_HINDSIGHT_MISSION="
			.. bots.shq(bots.RETAIN_MISSION)
			.. " "
			.. cmd
	end
	if agent == "omp" then
		local overlay = launch_file("launch-prompts", ".yml")
		local text = "memory:\n  backend: hindsight\nhindsight:\n  scoping: global\n  bankId: "
			.. tern.json.encode(bank)
			.. "\n  retainMission: "
			.. tern.json.encode(bots.RETAIN_MISSION)
			.. "\n"
		local auto_off = if route_override then not route_override.auto_fallback_enabled else json.fallbackAuto == false
		if auto_off then
			text ..= "retry:\n  modelFallback: false\n"
		elseif model and other_model then
			-- Chains run both ways unless route_override explicitly pins one direction.
			if route_override and route_override.auto_chain then
				text ..= "retry:\n  modelFallback: true\n  fallbackOn: any\n  fallbackChains:\n    " .. tern.json.encode(
					model
				) .. ": " .. tern.json.encode(tern.json.array(route_override.auto_chain)) .. "\n"
			else
				text ..= "retry:\n  modelFallback: true\n  fallbackOn: any\n  fallbackChains:\n    " .. tern.json.encode(
					model
				) .. ": [" .. tern.json.encode(other_model) .. "]\n    " .. tern.json.encode(other_model) .. ": [" .. tern.json.encode(
					model
				) .. "]\n"
			end
		end
		tern.fs.write(overlay, text)
		cmd = "TERN_BOT_HINDSIGHT_CONFIG=" .. bots.shq(overlay) .. " " .. bots.shq(tern.plugin.dir .. "/lib/omp-bot.sh")
		cmd ..= " --append-system-prompt " .. bots.shq(prompt_file :: string)
		local sessions = bots.sessions_dir(name, tern_session_id)
		tern.fs.mkdir(sessions)
		tracked_sid = sid or bots.new_session_id()
		cmd ..= " --session-dir " .. bots.shq(sessions) .. " --session-id " .. bots.shq(tracked_sid :: string)
		if resolved_skills.no_skills then
			cmd ..= " --no-skills"
			for _, sp in resolved_skills.paths do
				cmd ..= " --skill " .. bots.shq(sp)
			end
		elseif skill_dir then
			cmd ..= " --skill " .. bots.shq(skill_dir)
		end
		if read_only then
			if mcp == "disabled" then
				cmd ..= " --no-tools"
			end
			cmd ..= " --no-lsp --tools " .. bots.shq(bots.OMP_READ_ONLY_TOOLS)
		end
		if mcp == "allowlist" and mcps then
			cmd ..= " --only-mcp " .. bots.shq(table.concat(mcps, ","))
		end
	elseif agent == "pi" then
		-- pi-acp spawns Pi through this wrapper, which installs the Bot's system prompt and session dir.
		local session_dir = bots.sessions_dir(name, tern_session_id)
		local pi_sessions = session_dir .. "/pi"
		tern.fs.mkdir(pi_sessions)
		-- pi-acp discovers --resume targets from its own settings, not Pi's --session-dir flag.
		local index = session_dir .. "/pi-acp"
		tern.fs.mkdir(index)
		tern.fs.write(index .. "/settings.json", tern.json.encode({ sessionDir = pi_sessions, quietStartup = true }))
		tracked_sid = sid or bots.new_session_id()
		cmd = "PI_ACP_PI_COMMAND="
			.. bots.shq(tern.plugin.dir .. "/lib/pi-bot.sh")
			.. " TERN_BOT_PROMPT_FILE="
			.. bots.shq(prompt_file :: string)
			.. " TERN_BOT_SESSION_DIR="
			.. bots.shq(pi_sessions)
			.. ' TERN_BOT_PI_USER_DIR="${PI_CODING_AGENT_DIR-}" PI_CODING_AGENT_DIR='
			.. bots.shq(index)
			.. " "
			.. cmd
		if sid then
			cmd ..= " --resume " .. bots.shq(sid)
		else
			cmd = "TERN_BOT_SESSION_ID=" .. bots.shq(tracked_sid :: string) .. " " .. cmd
		end
		if resolved_skills.no_skills then
			cmd = "TERN_BOT_NO_SKILLS=1 " .. cmd
			if #resolved_skills.paths > 0 then
				local skill_list_file = launch_file("launch-prompts", ".skills")
				tern.fs.write(skill_list_file, table.concat(resolved_skills.paths, "\n") .. "\n")
				cmd = "TERN_BOT_SKILL_LIST_FILE=" .. bots.shq(skill_list_file) .. " " .. cmd
			end
		elseif skill_dir then
			cmd = "TERN_BOT_SKILL_DIR=" .. bots.shq(skill_dir) .. " " .. cmd
		end
		if read_only then cmd = "TERN_BOT_READ_ONLY=1 " .. cmd end
		if mcp == "disabled" then cmd = "TERN_BOT_NO_MCP=1 " .. cmd end
		if reply_file then cmd = "TERN_BOT_REPLY_FILE=" .. bots.shq(reply_file) .. " " .. cmd end
		if prompt and prompt ~= "" then
			cmd ..= " --prompt " .. bots.shq(prompt)
		end
	elseif agent == "agy" then
		local raw_memory = bots.read_memory(name)
		-- Keep the shared global agent file strictly scoped to global/private skills and core memory.
		local global_skills = bots.resolve_skills(name, nil, json)
		local global_skill_dir = if global_skills.mode == "inherit" then global_skills.paths[1] else nil
		local agy_agent_id, core_mem = write_agy_agent(name, global_skills, global_skill_dir, raw_memory)
		-- Bind session-only project memory and workspace skills to this launch's cwd via agy-bot.mjs.
		if not sid and cwd and cwd ~= "" then
			local remaining_budget = math.max(0, memory_select.DEFAULT_TOTAL_BUDGET_BYTES - core_mem.bytes)
			local dir = bots.dir(name)
			local proj_delta = memory_select.select(raw_memory, {
				cwd = cwd,
				bot_dir = dir,
				bot_root = BOTS,
				home = HOME,
				memory_path = dir .. "/MEMORY.md",
				scope = "project_only",
				total_budget_bytes = remaining_budget,
				project_budget_bytes = math.min(memory_select.DEFAULT_PROJECT_BUDGET_BYTES, remaining_budget),
			})
			local global_skill_paths: { [string]: boolean } = {}
			for _, gp in global_skills.paths do
				global_skill_paths[gp] = true
			end
			local ws_skill_lines: { string } = {}
			if resolved_skills.no_skills then
				for i, sp in resolved_skills.paths do
					if not global_skill_paths[sp] then
						table.insert(ws_skill_lines, "- " .. (resolved_skills.names[i] or sp) .. ": `" .. sp .. "`")
					end
				end
			end
			local ctx_parts: { string } = {}
			if proj_delta.text ~= "" then table.insert(ctx_parts, proj_delta.text) end
			if #ws_skill_lines > 0 then
				table.insert(
					ctx_parts,
					"## Workspace Skills (session-only for this cwd; read SKILL.md before using)\n"
						.. table.concat(ws_skill_lines, "\n")
				)
			end
			if #ctx_parts > 0 then
				local context_file = launch_file("launch-prompts", ".md")
				tern.fs.write(context_file, table.concat(ctx_parts, "\n\n") .. "\n")
				cmd = "TERN_BOT_AGY_CONTEXT="
					.. bots.shq(context_file)
					.. " TERN_BOT_AGY_CWD="
					.. bots.shq(cwd)
					.. " "
					.. cmd
			end
		end
		cmd = "PATH=" .. bots.shq(tern.plugin.dir .. "/lib/agy-bin") .. ':"$PATH" ' .. cmd
		cmd ..= " --agent " .. bots.shq(agy_agent_id)
		if sid then
			cmd ..= " --conversation " .. bots.shq(sid)
			tracked_sid = sid
		end
		if prompt and prompt ~= "" then
			cmd ..= " -i " .. bots.shq(prompt)
		end
	else
		if sid then
			cmd ..= " --resume " .. bots.shq(sid)
			tracked_sid = sid
		end
		if prompt and prompt ~= "" then
			local context = prompt_text(name, skill_dir, resolved_skills, cwd, "session")
			cmd ..= " --prompt " .. bots.shq(context .. "\n\n本轮用户消息：\n" .. prompt)
		end
	end
	if model and model ~= "" then
		if agent == "pi" then
			cmd = "PI_ACP_MODEL=" .. bots.shq(model) .. " " .. cmd
		else
			cmd ..= " --model " .. bots.shq(model)
		end
	end
	local thinking: string? = nil
	if agent == "omp" then
		if thinking_override ~= nil then
			thinking = thinking_override
		elseif route_override ~= nil and route_override.agent == "omp" then
			if type(route_override.thinking) == "string" and policy.thinking(route_override.thinking) then
				thinking = route_override.thinking
			elseif type(json.thinking) == "string" and policy.thinking(json.thinking) then
				thinking = json.thinking
			end
		elseif settings_match and type(json.thinking) == "string" and policy.thinking(json.thinking) then
			thinking = json.thinking
		end
	end
	if thinking ~= nil then
		cmd ..= " --thinking " .. bots.shq(thinking)
	end
	if caps.add_dirs and bots.capabilities(configured_agent).add_dirs and type(json.addDirs) == "table" then
		for _, dir in json.addDirs do
			if type(dir) == "string" and dir ~= "" then
				cmd ..= " --add-dir " .. bots.shq(dir)
			end
		end
	end
	if agent == "omp" and prompt and prompt ~= "" then
		cmd ..= " -- " .. bots.shq(prompt)
	end
	return cmd, tracked_sid, agent, model, thinking
end

return bots
