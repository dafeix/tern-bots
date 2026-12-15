--!strict
local mock = require("./mock_tern")
-- Lune's module loader shares injected globals with required modules.
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local bots = require("../lib/bots")

local HOME = "/mock home/bots/test"
local SID = "persisted-id"
local PROMPT = "It's a test"
local QUOTED_PROMPT = [=['It'\''s a test']=]
local passed = 0

local function test(name: string, run: () -> ())
	mock.reset()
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

for _, agent in { "omp", "pi", "claude", "codex" } do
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
			contains(command, "tern acp pi --prompt " .. QUOTED_PROMPT)
			contains(command, "PI_ACP_PI_COMMAND='/mock plugin/lib/pi-bot.sh'")
			contains(command, "TERN_BOT_SESSION_ID='" .. tracked .. "'")
			check_prompt_file(command, "TERN_BOT_PROMPT_FILE=")
			contains(command, "TERN_BOT_SESSION_DIR='" .. HOME .. "/sessions/s-42/pi'")
			contains(command, "PI_ACP_SESSION_DIR='" .. HOME .. "/sessions/s-42/pi'")
			contains(command, "TERN_BOT_SKILL_DIR='" .. HOME .. "/skills'")
			contains(command, "TERN_BOT_REPLY_FILE='/mock reply'")
			assert(mock.directories[HOME .. "/sessions/s-42/pi"])
			assert(mock.directories["/mock data/launch-prompts"])
			excludes(command, " --add-dir ")
			excludes(command, " --thinking ")
		else
			assert(id == nil)
			assert(command:sub(1, #("tern acp " .. agent)) == "tern acp " .. agent)
			contains(command, " --prompt 'test persona")
			contains(command, "test memory")
			contains(command, HOME .. "/skills")
			contains(command, "本轮用户消息")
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
	contains(pi, "tern acp pi --resume '" .. SID .. "'")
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
	contains(claude_cmd, "Allowed skills for this bot")
	contains(claude_cmd, "ego-browser")
end)

print(string.format("%d tests passed", passed))
