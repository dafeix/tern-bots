--!strict
local mock = require("./mock_tern")
-- Lune's module loader shares injected globals with required modules.
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local bots = require("../lib/bots")
local panel = require("../blocks/panel")

local HOME = "/mock home/bots/test"
local CONFIG = HOME .. "/bot.json"
local JOURNAL = HOME .. "/.bot.json.next"
local SID = "persisted-id"
local PROMPT = "It's a test"
local QUOTED_PROMPT = [=['It'\''s a test']=]
local passed = 0

local function test(name: string, run: () -> ())
	mock.reset()
	mock.directories["/mock home/bots"] = { "test" }
	mock.directories[HOME] = { "SOUL.md", "MEMORY.md", "skills" }
	mock.files[HOME .. "/SOUL.md"] = "test persona"
	mock.files[HOME .. "/MEMORY.md"] = "test memory"
	mock.directories[HOME .. "/skills"] = { "demo.md" }
	local ok, why = pcall(run)
	assert(ok, name .. ": " .. tostring(why))
	passed += 1
	print("ok - " .. name)
end

local function settings(agent: string, model: string?, thinking: string?)
	mock.files[HOME .. "/bot.json"] = mock.encode({
		agent = agent,
		model = model,
		thinking = thinking,
		addDirs = { "/keep space", "", 5, "/second" },
	})
end

local function contains(value: string, part: string)
	assert(string.find(value, part, 1, true), "missing " .. part .. " in " .. value)
end

local function excludes(value: string, part: string)
	assert(not string.find(value, part, 1, true), "unexpected " .. part .. " in " .. value)
end

local function check_prompt_file(command: string, flag: string)
	local escaped_flag = string.gsub(flag, "%-", "%%-")
	local prompt_path = assert(string.match(command, escaped_flag .. "'(/mock data/launch%-prompts/[%w%-]+%.md)'"))
	local text = assert(mock.files[prompt_path])
	contains(text, "test persona")
	contains(text, "test memory")
	contains(text, HOME)
	excludes(text, PROMPT)
end

local function check_add_dirs(command: string)
	contains(command, " --add-dir '/keep space' --add-dir '/second'")
	local _, count = string.gsub(command, " --add%-dir ", "")
	assert(count == 2)
end

for _, agent in { "omp", "pi", "claude", "codex", "agy" } do
	test(agent .. " launches with matching settings and a non-empty prompt", function()
		settings(agent, "test/model", "high")
		local command, id, actual_agent = bots.build_command("test", nil, PROMPT, "/mock reply", 42)
		assert(actual_agent == agent)
		if agent == "pi" then
			contains(command, "PI_ACP_MODEL='test/model'")
			excludes(command, " --model ")
		else
			contains(command, " --model 'test/model'")
		end
		contains(command, QUOTED_PROMPT:sub(2))
		if agent == "omp" then
			contains(command, "TERN_BOT_HINDSIGHT_CONFIG='/mock data/launch-prompts/")
			contains(command, " '/mock plugin/lib/omp-bot.sh' --append-system-prompt ")
			local overlay = assert(string.match(command, "TERN_BOT_HINDSIGHT_CONFIG='([^']+)'"))
			contains(assert(mock.files[overlay]), 'bankId: "feige-test"')
			contains(assert(mock.files[overlay]), "backend: hindsight")
			contains(assert(mock.files[overlay]), "retainMission: ")
			contains(assert(mock.files[overlay]), "一次性任务状态")
			excludes(command, "TENANT")
			excludes(command, "hindsight.env")
			local tracked = assert(id)
			assert(tracked:match("^%x+%-%x+%-7%x+%-[89ab]%x+%-%x+$") and #tracked == 36)
			check_prompt_file(command, " --append-system-prompt ")
			contains(command, " --session-dir '" .. HOME .. "/sessions/s-42' --session-id '" .. tracked .. "'")
			contains(command, " --skill '" .. HOME .. "/skills'")
			contains(command, " --thinking 'high'")
			contains(command, " -- " .. QUOTED_PROMPT)
			assert(mock.directories[HOME .. "/sessions/s-42"])
			assert(mock.directories["/mock data/launch-prompts"])
			check_add_dirs(command)
		elseif agent == "pi" then
			local tracked = assert(id)
			contains(command, "tern acp tern-bot-pi --prompt " .. QUOTED_PROMPT)
			contains(command, "TERN_BOT_HINDSIGHT_BANK='feige-test'")
			contains(command, "PI_ACP_PI_COMMAND='/mock plugin/lib/pi-bot.sh'")
			contains(command, "TERN_BOT_SESSION_ID='" .. tracked .. "'")
			check_prompt_file(command, "TERN_BOT_PROMPT_FILE=")
			contains(command, "TERN_BOT_SESSION_DIR='" .. HOME .. "/sessions/s-42/pi'")
			contains(command, "PI_CODING_AGENT_DIR='" .. HOME .. "/sessions/s-42/pi-acp'")
			contains(assert(mock.files[HOME .. "/sessions/s-42/pi-acp/settings.json"]), HOME .. "/sessions/s-42/pi")
			contains(command, "TERN_BOT_SKILL_DIR='" .. HOME .. "/skills'")
			contains(command, "TERN_BOT_REPLY_FILE='/mock reply'")
			assert(mock.directories[HOME .. "/sessions/s-42/pi"])
			assert(mock.directories["/mock data/launch-prompts"])
			excludes(command, " --add-dir ")
			excludes(command, " --thinking ")
		else
			assert(id == nil)
			if agent == "agy" then
				contains(command, "tern acp --typed=agy --dangerously-skip-permissions ")
				contains(command, "TERN_BOT_HINDSIGHT_BANK='feige-test'")
				contains(command, " --agent 'tern-bot-test' -i " .. QUOTED_PROMPT)
				excludes(command, " --prompt ")
				excludes(command, "test persona")
				local agent_file = assert(mock.files["/mock home/.gemini/config/agents/tern-bot-test.md"])
				contains(agent_file, 'name: "tern-bot-test"')
				contains(agent_file, "mainAgent: true")
				contains(agent_file, '"run_command"')
				contains(agent_file, "\n---\n# System Prompt\ntest persona")
				contains(agent_file, "test memory")
				contains(agent_file, HOME .. "/skills")
			else
				assert(command:sub(1, #("tern acp " .. agent)) == "tern acp " .. agent)
				contains(command, " --prompt 'test persona")
				contains(command, "test memory")
				contains(command, HOME .. "/skills")
				contains(command, "本轮用户消息")
			end
			assert(not mock.directories["/mock data/launch-prompts"])
			check_add_dirs(command)
			excludes(command, " --thinking ")
		end
	end)

	test(agent .. " omits prompt and unset model/thinking", function()
		settings(agent, "", "")
		local function check_omitted(prompt: string?)
			local command = bots.build_command("test", nil, prompt, nil, 42)
			excludes(command, " --prompt ")
			excludes(command, " -i ")
			excludes(command, " -- ")
			excludes(command, " --model ")
			excludes(command, " --thinking ")
		end
		check_omitted("")
		check_omitted(nil)
	end)
end

test("omp bank defaults to feige-<name>, hindsightBank overrides it", function()
	mock.files[HOME .. "/bot.json"] = mock.encode({ agent = "omp", hindsightBank = "shared-中文" })
	local command = bots.build_command("test", nil, nil, nil, 42)
	local overlay = assert(string.match(command, "TERN_BOT_HINDSIGHT_CONFIG='([^']+)'"))
	contains(assert(mock.files[overlay]), 'bankId: "shared-中文"')
	for _, agent in { "pi", "agy" } do
		local resumed = bots.build_command("test", SID, nil, nil, 42, agent)
		contains(resumed, "TERN_BOT_HINDSIGHT_BANK='shared-中文'")
		excludes(resumed, "feige-test")
	end
end)

test("resume preserves id and agent without leaking settings from another agent", function()
	settings("claude", "claude-model", "high")
	local omp, omp_id, omp_agent = bots.build_command("test", SID, nil, nil, 42)
	assert(omp_id == SID and omp_agent == "omp")
	contains(omp, " --session-id '" .. SID .. "'")
	excludes(omp, " --model ")
	excludes(omp, " --thinking ")
	local pi, pi_id, pi_agent = bots.build_command("test", SID, nil, nil, 42, "pi")
	assert(pi_id == SID and pi_agent == "pi")
	contains(pi, "tern acp tern-bot-pi --resume '" .. SID .. "'")
	excludes(pi, "TERN_BOT_SESSION_ID=")
	excludes(pi, " --model ")
end)

test("OMP ignores unrecognized thinking", function()
	settings("omp", nil, "unsupported")
	local command = bots.build_command("test", SID, nil, nil, 42)
	excludes(command, " --thinking ")
end)

test("list_sessions isolates Tern ids, merges OMP/Pi newest-first and reports total before limit", function()
	local base = HOME .. "/sessions"
	local old_omp = "2025-01-01T09-00-00_omp-old.jsonl"
	local new_omp = "2025-01-03T09-00-00_omp-new.jsonl"
	local pi_mid = "2025-01-02T09-00-00_pi-mid.jsonl"
	mock.directories[base] = { "s-42", "s-43", "2025-01-06T09-00-00_legacy.jsonl" }
	mock.directories[base .. "/s-42"] = { old_omp, "pi", new_omp, "invalid.jsonl" }
	mock.directories[base .. "/s-42/pi"] = { pi_mid }
	mock.directories[base .. "/s-43"] = { "2025-01-05T09-00-00_other-omp.jsonl" }
	mock.directories[base .. "/s-43/pi"] = { "2025-01-04T09-00-00_other-pi.jsonl" }

	local all, total = bots.list_sessions("test", 10, 42)
	assert(#all == 3 and total == 3)
	assert(all[1].id == "omp-new" and all[1].agent == "omp" and all[1].path == base .. "/s-42/" .. new_omp)
	assert(all[2].id == "pi-mid" and all[2].agent == "pi" and all[2].path == base .. "/s-42/pi/" .. pi_mid)
	assert(all[3].id == "omp-old" and all[3].agent == "omp")
	assert(assert(all[1].ts) > assert(all[2].ts) and assert(all[2].ts) > assert(all[3].ts))
	local limited, limited_total = bots.list_sessions("test", 2, 42)
	assert(#limited == 2 and limited_total == 3 and limited[2].id == "pi-mid")
	local other, other_total = bots.list_sessions("test", 10, 43)
	assert(#other == 2 and other_total == 2 and other[1].id == "other-omp" and other[2].id == "other-pi")
	local legacy, legacy_total = bots.list_sessions("test", 10, nil)
	assert(#legacy == 1 and legacy_total == 1 and legacy[1].id == "legacy")
	local missing, missing_total = bots.list_sessions("test", 10, 44)
	assert(#missing == 0 and missing_total == 0)
end)

test("check_dispatch enforces self, cycle, depth, and dispatchAllow rules", function()
	local ok, why = bots.check_dispatch("coord", "coord", {}, 0, { dispatchAllow = "*" })
	assert(not ok and string.find(why :: string, "自己", 1, true))

	ok, why = bots.check_dispatch("coord", "worker", {}, 0, { dispatchAllow = "*" })
	assert(ok and why == nil)

	ok, why = bots.check_dispatch("coord", "worker", {}, 0, {})
	assert(ok and why == nil)

	ok, why = bots.check_dispatch("worker", "reviewer", { "coord" }, 1, { dispatchAllow = { "reviewer" } })
	assert(ok and why == nil)

	ok, why = bots.check_dispatch("worker", "other", { "coord" }, 1, { dispatchAllow = { "reviewer" } })
	assert(not ok and string.find(why :: string, "不允许将任务转派给 other", 1, true))

	ok, why = bots.check_dispatch("reviewer", "worker", { "worker", "coord" }, 1, { dispatchAllow = {} })
	assert(not ok and string.find(why :: string, "回派给上游", 1, true))

	ok, why = bots.check_dispatch("leaf", "other", {}, 0, { dispatchAllow = {} })
	assert(not ok and string.find(why :: string, "不允许转派任务", 1, true))

	ok, why = bots.check_dispatch("reviewer", "other", { "worker", "coord" }, bots.MAX_DISPATCH_DEPTH, {
		dispatchAllow = "*",
	})
	assert(not ok and string.find(why :: string, "最大转派层级", 1, true))

	ok, why = bots.check_dispatch(
		"worker",
		"reviewer",
		{},
		0,
		{ dispatchAllow = { "REVIEWER" } },
		function(n) return if n == "REVIEWER" then "reviewer" else nil end
	)
	assert(ok and why == nil)
end)

test("resolve_skills enforces precedence, packs, cycles, missing, and denylist", function()
	local shared_bots = "/mock home/bots/.skills"
	local shared_agents = "/mock home/.agents/skills"
	local omp_plugin = "/mock home/.omp/plugins/node_modules/overseer-omp/skills"
	local ws = "/mock work/repo"

	mock.directories[shared_bots] = { "shared-a", "collide" }
	mock.files[shared_bots .. "/shared-a/SKILL.md"] = "shared a"
	mock.files[shared_bots .. "/collide/SKILL.md"] = "shared collide"

	mock.directories[shared_agents] = { "ego-browser", "shared-a" }
	mock.files[shared_agents .. "/ego-browser/SKILL.md"] = "ego"
	mock.files[shared_agents .. "/shared-a/SKILL.md"] = "agents shared a"

	mock.directories["/mock home/.omp/plugins/node_modules"] = { "overseer-omp" }
	mock.directories[omp_plugin] = { "overseer-subworktree" }
	mock.files[omp_plugin .. "/overseer-subworktree/SKILL.md"] = "worktree"

	mock.directories[ws .. "/.agents/skills"] = { "ws-only", "collide" }
	mock.files[ws .. "/.agents/skills/ws-only/SKILL.md"] = "ws only"
	mock.files[ws .. "/.agents/skills/collide/SKILL.md"] = "ws collide"

	mock.directories[HOME .. "/skills"] = { "demo.md", "collide" }
	mock.files[HOME .. "/skills/collide/SKILL.md"] = "private collide"

	mock.files["/mock home/bots/skill-packs.json"] = mock.encode({
		qa = { "ego-browser", "@loopA" },
		loopA = { "shared-a", "@loopB" },
		loopB = { "@loopA", "overseer-subworktree" },
	})

	local shared = bots.discover_shared_skills()
	local by_name: { [string]: string } = {}
	for _, s in shared do
		by_name[s.name] = s.path
	end
	assert(by_name["shared-a"] == shared_bots .. "/shared-a")
	assert(by_name["ego-browser"] == shared_agents .. "/ego-browser")
	assert(by_name["overseer-subworktree"] == omp_plugin .. "/overseer-subworktree")

	local res = bots.resolve_skills("test", ws, {
		skills = {
			mode = "allowlist",
			include = { "@qa", "missing-skill", "@missing-pack", "/no/such/skill" },
			exclude = {},
			includeWorkspace = true,
		},
	})
	assert(res.no_skills == true and res.mode == "allowlist")
	local path_by_name: { [string]: string } = {}
	for i, n in res.names do
		path_by_name[n] = res.paths[i]
	end
	assert(path_by_name["collide"] == HOME .. "/skills/collide")
	assert(path_by_name["demo"] == HOME .. "/skills/demo.md")
	assert(path_by_name["ws-only"] == ws .. "/.agents/skills/ws-only")
	assert(path_by_name["ego-browser"] == shared_agents .. "/ego-browser")
	assert(path_by_name["shared-a"] == shared_bots .. "/shared-a")
	assert(path_by_name["overseer-subworktree"] == omp_plugin .. "/overseer-subworktree")
	assert(#res.missing == 3)

	local deny = bots.resolve_skills("test", ws, {
		skills = {
			mode = "denylist",
			exclude = { "ego-browser", "ws-only" },
			includeWorkspace = true,
		},
	})
	assert(deny.no_skills == true and deny.mode == "denylist")
	assert(not table.find(deny.names, "ego-browser"))
	assert(not table.find(deny.names, "ws-only"))
	assert(table.find(deny.names, "overseer-subworktree") ~= nil)
	assert(table.find(deny.names, "collide") ~= nil)
end)

test("build_command wires allowlist skills, readOnly, and mcps for omp/pi/claude", function()
	local shared_agents = "/mock home/.agents/skills"
	mock.directories[shared_agents] = { "ego-browser" }
	mock.files[shared_agents .. "/ego-browser/SKILL.md"] = "ego"

	mock.files[HOME .. "/bot.json"] = mock.encode({
		agent = "omp",
		readOnly = true,
		mcps = { "github", "context7" },
		skills = { mode = "allowlist", include = { "ego-browser" }, includeWorkspace = false },
	})
	local omp_cmd = bots.build_command("test", nil, PROMPT, nil, 42, nil, "/mock work/repo")
	contains(omp_cmd, " --no-skills ")
	contains(omp_cmd, " --skill '" .. HOME .. "/skills/demo.md'")
	contains(omp_cmd, " --skill '" .. shared_agents .. "/ego-browser'")
	contains(omp_cmd, " --tools '" .. bots.OMP_READ_ONLY_TOOLS .. "'")
	contains(omp_cmd, " --only-mcp 'github,context7'")

	mock.files[HOME .. "/bot.json"] = mock.encode({
		agent = "pi",
		readOnly = true,
		mcps = {},
		skills = { mode = "allowlist", include = { "ego-browser" }, includeWorkspace = false },
	})
	local pi_cmd = bots.build_command("test", nil, PROMPT, nil, 42, nil, "/mock work/repo")
	contains(pi_cmd, "TERN_BOT_NO_SKILLS=1 ")
	contains(pi_cmd, "TERN_BOT_READ_ONLY=1 ")
	contains(pi_cmd, "TERN_BOT_NO_MCP=1 ")
	local list_file = assert(string.match(pi_cmd, "TERN_BOT_SKILL_LIST_FILE='([^']+)'"))
	local list_text = assert(mock.files[list_file])
	contains(list_text, HOME .. "/skills/demo.md")
	contains(list_text, shared_agents .. "/ego-browser")

	mock.files[HOME .. "/bot.json"] = mock.encode({
		agent = "claude",
		skills = { mode = "allowlist", include = { "ego-browser" }, includeWorkspace = false },
	})
	local claude_cmd = bots.build_command("test", nil, PROMPT, nil, 42, nil, "/mock work/repo")
	contains(claude_cmd, "Skills selected for this bot")
	contains(claude_cmd, "ego-browser")
end)

test("missing configuration can be initialized and patches preserve JSON field types", function()
	local config, err = bots.read_json("test")
	assert(next(config) == nil and err == nil)
	assert(bots.add_workspace("test", "/mock work/repo"))
	local workspaces = bots.get_workspaces("test")
	assert(#workspaces == 1 and workspaces[1] == "/mock work/repo")
	mock.files[CONFIG] = '{"agent":"pi","mcps":[],"extra":{"empty":{},"array":[[]],"null":null},"remove":true}'
	assert(bots.write_json("test", { model = "a/b", remove = mock.api.json.null }))
	local raw = assert(mock.files[CONFIG])
	contains(raw, '"mcps":[]')
	contains(raw, '"array":[[]]')
	contains(raw, '"empty":{}')
	contains(raw, '"null":null')
	excludes(raw, '"remove"')
	assert(not mock.files[JOURNAL])
end)

test("bad configuration blocks launches, dispatch, avatar changes and automatic workspace writes", function()
	for _, raw in { "{", "[]", "null", "{}" .. string.rep(" ", 65535) } do
		mock.files[CONFIG] = raw
		local config, err = bots.read_json("test")
		assert(type(config) == "table" and next(config) == nil and err ~= nil)
		assert(not bots.check_dispatch("test", "worker", nil, nil, config))
		assert(not bots.check_dispatch("test", "worker", nil, nil))
		assert(not pcall(bots.build_command, "test", nil, PROMPT))
		assert(not pcall(bots.add_workspace, "test", "/mock work/repo"))
		assert(not pcall(bots.remove_workspace, "test", "/mock work/repo"))
		assert(not pcall(bots.set_icon, "test", "star"))
		assert(not pcall(bots.clear_avatar, "test"))
		assert(mock.files[CONFIG] == raw and mock.files[JOURNAL] == nil)
		assert(not mock.directories["/mock data/launch-prompts"])
	end
end)

test("a denied read is distinct from absence even when exists returns false", function()
	local raw = '{"agent":"pi","dispatchAllow":[]}'
	mock.files[CONFIG] = raw
	mock.read_errors[CONFIG] = true
	local _, err = bots.read_json("test")
	contains(assert(err), "读取失败")
	mock.hidden_paths[CONFIG] = true
	table.insert(mock.directories[HOME], "BOT.JSON")
	local _, hidden_err = bots.read_json("test")
	contains(assert(hidden_err), "读取失败")
	assert(not pcall(bots.write_json, "test", { model = "changed" }))
	assert(mock.files[CONFIG] == raw and mock.files[JOURNAL] == nil)
end)

test("write size includes the newline and respects the same boundary as reads", function()
	local value = string.rep("x", 65536 - #'{"name":"test","padding":""}\n')
	assert(bots.write_json("test", { padding = value }))
	local boundary = assert(mock.files[CONFIG])
	assert(#boundary == 65536)
	assert(bots.read_json("test").padding == value)
	local ok, err = pcall(bots.write_json, "test", { padding = value .. "x" })
	assert(not ok)
	contains(tostring(err), "超过 64 KiB")
	assert(mock.files[CONFIG] == boundary and mock.files[JOURNAL] == nil)
end)

test("partial journal writes keep the main copy and partial main writes keep the journal", function()
	local original = '{"agent":"pi","mcps":[],"model":"first"}'
	mock.files[CONFIG] = original
	mock.write_failures[JOURNAL] = 6
	assert(not pcall(bots.write_json, "test", { model = "second" }))
	assert(mock.files[CONFIG] == original and bots.read_json("test").model == "first")
	mock.write_failures[JOURNAL] = nil
	mock.write_failures[CONFIG] = 6
	assert(not pcall(bots.write_json, "test", { model = "second" }))
	local recovery = mock.files[JOURNAL]
	local journal_config, err = bots.read_json("test")
	assert(journal_config.model == "second" and err == nil)
	assert(not pcall(bots.write_json, "test", { model = "third" }))
	assert(mock.files[JOURNAL] == recovery and bots.read_json("test").model == "second")
	mock.write_failures[CONFIG] = nil
	assert(bots.write_json("test", { watchFailures = true }))
	local result = assert(mock.files[CONFIG])
	contains(result, '"mcps":[]')
	contains(result, '"model":"second"')
	contains(result, '"watchFailures":true')
	assert(not mock.files[JOURNAL])
end)

test("capabilities reflect plugin launch controls", function()
	for agent, expected in
		{
			omp = { true, true, true, true },
			pi = { true, true, true, false },
			claude = { false, false, false, true },
			codex = { false, false, false, true },
		}
	do
		local caps = bots.capabilities(agent)
		assert(caps.read_only == expected[1] and caps.mcps == expected[2])
		assert(caps.skills == expected[3] and caps.add_dirs == expected[4])
	end
end)

test("heterogeneous recovery carries effective restrictions or reports the unsupported restriction", function()
	mock.files[CONFIG] = '{"agent":"omp","readOnly":true,"skills":{"mode":"allowlist"}}'
	local pi = bots.build_command("test", SID, nil, nil, 42, "pi")
	contains(pi, "TERN_BOT_READ_ONLY=1")
	contains(pi, "TERN_BOT_NO_SKILLS=1")
	local ok, err = pcall(bots.build_command, "test", SID, nil, nil, 42, "codex")
	assert(not ok)
	contains(tostring(err), "只读工具限制")
	contains(tostring(err), "技能加载限制")
	mock.files[CONFIG] = '{"agent":"pi","mcps":[]}'
	ok, err = pcall(bots.build_command, "test", SID, nil, nil, 42, "omp")
	assert(not ok)
	contains(tostring(err), "禁用全部 MCP")
	mock.files[CONFIG] = '{"agent":"omp","mcps":["review"]}'
	ok, err = pcall(bots.build_command, "test", SID, nil, nil, 42, "pi")
	assert(not ok)
	contains(tostring(err), "MCP 白名单")
end)

test("legacy unsupported settings leave existing bots and historical agents available", function()
	mock.files[CONFIG] = '{"agent":"claude","readOnly":true,"mcps":["unused"],"skills":{"mode":"allowlist"}}'
	local claude = bots.build_command("test", nil, PROMPT)
	contains(claude, "tern acp claude")
	excludes(claude, " --tools ")
	assert(not bots.get_meta("test").read_only)
	local codex, recovered = bots.build_command("test", SID, PROMPT, nil, 42, "codex")
	contains(codex, "tern acp codex --resume '" .. SID .. "'")
	assert(recovered == SID)
	local agy = bots.build_command("test", SID, nil, nil, 42, "agy")
	contains(
		agy,
		"tern acp --typed=agy --dangerously-skip-permissions --agent 'tern-bot-test' --conversation '" .. SID .. "'"
	)
	local omp = bots.build_command("test", SID, nil, nil, 42, "omp")
	excludes(omp, " --only-mcp ")
	excludes(omp, " --tools ")
	mock.files[CONFIG] = '{"agent":"pi","mcps":["unused"],"addDirs":["/unused"]}'
	local pi = bots.build_command("test", nil, nil)
	excludes(pi, "TERN_BOT_NO_MCP=")
	local historic = bots.build_command("test", SID, nil, nil, 42, "omp")
	excludes(historic, " --only-mcp ")
	excludes(historic, " --add-dir ")
end)

test("model overrides affect only the intended launch on any agent", function()
	for _, agent in bots.AGENTS do
		settings(agent, "default-model", nil)
		local before = mock.files[CONFIG]
		local launch = bots.build_command("test", nil, PROMPT, nil, 42, nil, "/mock repo", "temporary's-model")
		local flag = if agent == "pi" then "PI_ACP_MODEL=" else " --model "
		contains(launch, flag .. bots.shq("temporary's-model"))
		excludes(launch, "default-model")
		assert(mock.files[CONFIG] == before)
		contains(bots.build_command("test", nil, PROMPT), flag .. "'default-model'")
	end
	local launch = bots.build_command("test", SID, nil, nil, 42, "pi", nil, "temporary")
	contains(launch, "PI_ACP_MODEL='temporary'")
	assert(not pcall(bots.build_command, "test", nil, nil, nil, nil, nil, nil, "   "))
end)

test("OMP launches chain the primary and backup models both ways", function()
	mock.files[CONFIG] = mock.encode({ agent = "omp", model = "kiro/a", fallbackModel = "envision/b" })
	local function overlay(command: string): string
		return assert(mock.files[assert(string.match(command, "TERN_BOT_HINDSIGHT_CONFIG='([^']+)'"))])
	end
	local cmd, _, _, model = bots.build_command("test", nil, PROMPT, nil, 42)
	assert(model == "kiro/a")
	contains(cmd, " --model 'kiro/a'")
	local text = overlay(cmd)
	contains(text, "fallbackOn: any")
	contains(text, '"kiro/a": ["envision/b"]')
	contains(text, '"envision/b": ["kiro/a"]')
	local backup, _, _, picked = bots.build_command("test", nil, nil, nil, 42, nil, nil, nil, true)
	assert(picked == "envision/b")
	contains(backup, " --model 'envision/b'")
	contains(overlay(backup), '"envision/b": ["kiro/a"]')
	local resumed = bots.build_command("test", SID, nil, nil, 42, "omp", nil, "envision/b")
	contains(overlay(resumed), '"kiro/a": ["envision/b"]')
	mock.files[CONFIG] = mock.encode({ agent = "omp", model = "kiro/a", fallbackModel = "kiro/a" })
	excludes(overlay(bots.build_command("test", nil, PROMPT, nil, 42)), "retry:")
	assert(not pcall(bots.build_command, "test", nil, nil, nil, 42, nil, nil, nil, true))
	mock.files[CONFIG] = mock.encode({ agent = "pi", model = "kiro/a", fallbackModel = "envision/b" })
	contains(bots.build_command("test", nil, nil, nil, 42, nil, nil, nil, true), "PI_ACP_MODEL='envision/b'")
end)

test("OMP keeps a manual-only backup selectable without enabling automatic failover", function()
	mock.files[CONFIG] =
		mock.encode({ agent = "omp", model = "kiro/a", fallbackModel = "envision/b", fallbackAuto = false })
	local function verify_no_auto(command: string)
		local path = assert(string.match(command, "TERN_BOT_HINDSIGHT_CONFIG='([^']+)'"))
		local text = assert(mock.files[path])
		contains(text, "modelFallback: false")
		excludes(text, "fallbackChains")
	end
	verify_no_auto(bots.build_command("test", nil, PROMPT, nil, 42))
	local backup, _, _, picked = bots.build_command("test", nil, nil, nil, 42, nil, nil, nil, true)
	assert(picked == "envision/b")
	contains(backup, " --model 'envision/b'")
	verify_no_auto(backup)
	local resumed = bots.build_command("test", SID, nil, nil, 42, "omp", nil, "envision/b")
	contains(resumed, " --model 'envision/b'")
	verify_no_auto(resumed)
end)

test("a one-off agent pick launches that agent and model, and read-only Bots still refuse AGY", function()
	mock.files[CONFIG] = mock.encode({ agent = "omp", model = "kiro/a", fallbackModel = "kiro/b" })
	local cmd, _, agent, model = bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, "gpt-x", nil, "codex")
	assert(agent == "codex" and model == "gpt-x", tostring(agent) .. " " .. tostring(model))
	contains(cmd, "tern acp codex")
	excludes(cmd, "kiro/")
	mock.files[CONFIG] = mock.encode({ agent = "omp", readOnly = true })
	local ok, why = pcall(bots.build_command, "test", nil, PROMPT, nil, 42, nil, nil, nil, nil, "agy")
	assert(not ok and string.find(tostring(why), "只读工具限制", 1, true), tostring(why))
end)

test("recent launches keep the newest three distinct picks per Bot", function()
	mock.api.kv.set = function(key: string, value: any)
		mock.kv[key] = value
		return true
	end
	bots.remember_launch("test", "omp", "kiro/a")
	bots.remember_launch("test", "agy", "gemini-n")
	bots.remember_launch("test", "codex", nil)
	bots.remember_launch("test", "omp", "kiro/a")
	bots.remember_launch("test", "pi", "envision/x")
	local list = bots.recent_launches("test")
	assert(#list == 3, tostring(#list))
	assert(list[1].agent == "pi" and list[2].agent == "omp" and list[3].agent == "codex")
	assert(#bots.recent_launches("other") == 0)
end)

test("a backup on another agent launches that agent and never chains OMP to it", function()
	mock.files[CONFIG] =
		mock.encode({ agent = "omp", model = "kiro/a", fallbackAgent = "agy", fallbackModel = "gemini-n" })
	local primary, _, agent = bots.build_command("test", nil, PROMPT, nil, 42)
	assert(agent == "omp")
	excludes(assert(mock.files[assert(string.match(primary, "TERN_BOT_HINDSIGHT_CONFIG='([^']+)'"))]), "fallbackChains")
	local backup, _, backup_agent, model = bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, nil, true)
	assert(backup_agent == "agy" and model == "gemini-n")
	contains(backup, "tern acp --typed=agy")
	contains(backup, " --model 'gemini-n'")
	excludes(backup, "kiro/a")
end)

test("Pi rejects skill paths that cannot be represented in its line-delimited launch file", function()
	local skill_path = "/mock work/skill\nnext-path"
	mock.files[skill_path] = "skill"
	mock.files[CONFIG] = mock.encode({ agent = "pi", skills = { mode = "allowlist", include = { skill_path } } })
	local ok, err = pcall(bots.build_command, "test", nil, PROMPT)
	assert(not ok)
	contains(tostring(err), "含换行的技能路径")
	assert(not mock.directories["/mock data/launch-prompts"])
end)

test("team listing takes one shared skill and pack snapshot per round", function()
	local root = "/mock home/bots"
	local shared = root .. "/.skills"
	local packs = root .. "/skill-packs.json"
	table.insert(mock.directories[root], "worker")
	mock.files[root .. "/worker/SOUL.md"] = "worker"
	mock.files[root .. "/worker/bot.json"] = '{"skills":{"mode":"allowlist","include":["@review"]}}'
	mock.files[CONFIG] = '{"skills":{"mode":"allowlist","include":["@review"]}}'
	mock.files[packs] = '{"review":["qa"]}'
	mock.directories[shared] = { "qa.md" }
	local items = bots.list()
	assert(#items == 2)
	for _, meta in items do
		assert(table.find(meta.resolved_skills.names, "qa"))
	end
	assert(mock.list_counts[shared] == 1 and mock.read_counts[packs] == 1 and mock.read_counts[CONFIG] == 1)
	mock.files[packs] = '{"review":["missing"]}'
	assert(bots.list()[1].resolved_skills.missing[1] == "missing")
	assert(mock.list_counts[shared] == 2 and mock.read_counts[packs] == 2)
end)

local function mock_panel()
	local toasts: { string } = {}
	local cx: any = {
		pane = 1,
		frame = function() end,
		render = function() end,
		toast = function(_self, _kind, _title, detail) table.insert(toasts, detail) end,
	}
	local state: any = {
		cx = cx,
		page = "team",
		window = "mock",
		live = {},
		bots = bots.list(),
		avatar_cache = {},
		blobs = {},
		query = { text = "" },
	}
	return state,
		function(act: string, value: string?)
			panel.event(state, { ev = "action", act = act, value = value, window = "mock" }, cx)
		end,
		toasts
end

test("settings visually selected dispatch targets require confirmation and preserve Pi MCP disable", function()
	local raw = '{"agent":"pi","mcps":[],"model":" configured ","custom":{"value":true}}'
	mock.files[CONFIG] = raw
	mock.files["/mock home/bots/worker/SOUL.md"] = "worker"
	table.insert(mock.directories["/mock home/bots"], "worker")
	local state, action = mock_panel()
	action("settings", "test")
	assert(state.dialog.mcp_mode == "disabled" and state.dialog.dispatch_mode == "all")
	action("set-dispatch-mode", "list")
	action("set-dispatch-target", "worker")
	action("dlg-save-settings")
	contains(state.confirm.detail, "仅允许转派给 worker")
	assert(mock.files[CONFIG] == raw)
	action("confirm-cancel")
	assert(mock.files[CONFIG] == raw and state.dialog.dispatch_targets[1] == "worker")
	action("dlg-save-settings")
	action("confirm-accept")
	assert(state.dialog == nil)
	contains(assert(mock.files[CONFIG]), '"mcps":[]')
	contains(assert(mock.files[CONFIG]), '"model":" configured "')
	assert(bots.read_json("test").custom.value == true)
	assert(bots.check_dispatch("test", "worker", {}, 0))
	assert(not bots.check_dispatch("test", "outsider", {}, 0))
	action("settings", "test")
	action("set-dispatch-target", "worker")
	action("dlg-save-settings")
	contains(state.confirm.detail, "禁止转派")
	action("confirm-accept")
	contains(assert(mock.files[CONFIG]), '"dispatchAllow":[]')
end)

test("settings preserve dormant fields and reject stale permission confirmations", function()
	mock.files[CONFIG] = '{"agent":"claude","readOnly":true,"mcps":["legacy"],"skills":{"mode":"allowlist"}}'
	local state, action, toasts = mock_panel()
	action("settings", "test")
	assert(state.dialog.mcp_mode == "legacy")
	action("set-tog-ro")
	action("set-model", "new-model")
	action("dlg-save-settings")
	assert(state.dialog == nil and state.confirm == nil)
	local raw = assert(mock.files[CONFIG])
	contains(raw, '"readOnly":true')
	contains(raw, '"mcps":["legacy"]')
	contains(raw, '"model":"new-model"')
	action("settings", "test")
	action("set-dispatch-mode", "list")
	action("dlg-save-settings")
	assert(state.confirm)
	bots.write_json("test", { dispatchAllow = { "concurrent" } })
	action("confirm-accept")
	assert(state.dialog and bots.read_json("test").dispatchAllow[1] == "concurrent")
	contains(toasts[#toasts], "配置已变化")
end)

test("an unreadable settings dialog remains non-writing until its file is repaired", function()
	mock.files[CONFIG] = "{"
	local state, action = mock_panel()
	action("settings", "test")
	assert(state.dialog.config_error)
	action("set-model", "new-model")
	action("dlg-save-settings")
	assert(mock.files[CONFIG] == "{" and state.confirm == nil)
	mock.files[CONFIG] = '{"agent":"codex","model":"restored"}'
	action("reload-settings")
	assert(state.dialog.config_error == nil and state.dialog.model.text == "restored")
end)

test("settings reject Agent changes that drop an applied restriction", function()
	local raw = '{"agent":"pi","mcps":[]}'
	mock.files[CONFIG] = raw
	local state, action = mock_panel()
	action("settings", "test")
	action("set-agent", "claude")
	action("dlg-save-settings")
	assert(state.confirm == nil and mock.files[CONFIG] == raw)
	contains(state.dialog.err, "禁用全部 MCP")
	action("set-agent", "pi")
	action("set-mcp", "inherit")
	action("set-agent", "claude")
	action("dlg-save-settings")
	contains(state.confirm.detail, "MCP 将继承 Agent 默认")
	action("confirm-accept")
	local config = bots.read_json("test")
	assert(config.agent == "claude" and config.mcps == nil)
end)

test("settings switch an allowlisted Bot to AGY after confirming the prompt-only skill list", function()
	mock.files[CONFIG] = '{"agent":"omp","skills":{"mode":"allowlist","include":["x"]}}'
	local state, action = mock_panel()
	action("settings", "test")
	action("set-agent", "agy")
	action("dlg-save-settings")
	assert(state.dialog.err == nil)
	contains(state.confirm.detail, "技能限制仅作为首条消息里的技能清单")
	action("confirm-accept")
	local config = bots.read_json("test")
	assert(config.agent == "agy" and config.skills.mode == "allowlist")
	mock.files[CONFIG] = '{"agent":"omp","readOnly":true}'
	action("settings", "test")
	action("set-agent", "agy")
	action("dlg-save-settings")
	contains(state.dialog.err, "只读工具限制")
end)

test("skill permission confirmation preserves untouched nested fields", function()
	local raw = '{"skills":{"mode":"allowlist","include":[],"note":"custom"}}'
	mock.files[CONFIG] = raw
	mock.files[HOME .. "/skills/demo.md"] = "private skill"
	local state, action = mock_panel()
	action("skills", "test")
	action("skill-tog-ws")
	assert(state.confirm and state.dialog.skill_cfg.include_workspace)
	assert(mock.files[CONFIG] == raw)
	action("confirm-accept")
	assert(not state.dialog.skill_cfg.include_workspace)
	contains(assert(mock.files[CONFIG]), '"include":[]')
	contains(assert(mock.files[CONFIG]), '"note":"custom"')
end)

print(string.format("%d tests passed", passed))
