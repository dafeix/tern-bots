--!strict
local mock = require("./mock_tern")
-- Lune's module loader shares injected globals with required modules.
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local function mock_ui_el(tag: string, props: any?, kids: any?): any
	return { tag = tag, props = props or {}, children = kids or {} }
end
local mock_api: any = mock.api
mock_api.ui = {
	el = mock_ui_el,
	node = function(kind: string, props: any?, kids: any?): any
		return { kind = kind, props = props or {}, children = kids or {} }
	end,
	col = function(kids: any): any return { kind = "col", props = {}, children = kids or {} } end,
	row = function(kids: any): any return { kind = "row", props = {}, children = kids or {} } end,
	button = function(label: string, props: any?): any return { kind = "button", label = label, props = props or {} } end,
}
mock_api.pane = { list = function() return {} end }
mock_api.timer = mock_api.timer or function(_ms: number, _fn: () -> ()) end
local bots = require("../lib/bots")
local panel = require("../blocks/panel")
local tf = require("../lib/textfield")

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
				-- AGY global agent file never passes unmarked memory through verbatim (B2a).
				excludes(agent_file, "test memory")
				contains(agent_file, HOME .. "/MEMORY.md")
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

test("thinking override, route_override relaxation, precedence, and invalid rejection", function()
	-- bot.json is claude with thinking="high", route_override targets omp -> thinking applies.
	settings("claude", "claude-model", "high")
	local route_omp_no_th: bots.ResolvedRoute = {
		profile_id = "p1",
		agent = "omp",
		model = "omp/model",
		fallback_agent = "omp",
		fallback_model = nil,
		manual_backup_model = nil,
		auto_fallback_enabled = false,
		auto_chain = {},
		read_only_intent = false,
		effective_tools = nil,
		effective_mcp_policy = "inherit",
		read_only_enforcement = "none",
		enforcement_note = "",
	}
	local cmd_fb, _, ag_fb, _, th_fb =
		bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, nil, nil, nil, nil, route_omp_no_th)
	assert(ag_fb == "omp" and th_fb == "high")
	contains(cmd_fb, " --thinking 'high'")

	-- route_override.thinking overrides bot.json.thinking.
	local route_omp_med = table.clone(route_omp_no_th)
	route_omp_med.thinking = "medium"
	local cmd_rt, _, _, _, th_rt =
		bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, nil, nil, nil, nil, route_omp_med)
	assert(th_rt == "medium")
	contains(cmd_rt, " --thinking 'medium'")

	-- explicit thinking_override overrides route_override.thinking and bot.json.thinking.
	local cmd_ov, _, _, _, th_ov =
		bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, nil, nil, nil, nil, route_omp_med, "xhigh")
	assert(th_ov == "xhigh")
	contains(cmd_ov, " --thinking 'xhigh'")

	-- route_override targeting claude must NOT leak into an omp resume.
	local route_claude = table.clone(route_omp_med)
	route_claude.agent = "claude"
	local cmd_res, _, ag_res, _, th_res =
		bots.build_command("test", SID, nil, nil, 42, "omp", nil, nil, nil, nil, nil, route_claude)
	assert(ag_res == "omp" and th_res == nil)
	excludes(cmd_res, " --thinking ")

	-- Non-omp target never emits --thinking even when thinking_override is valid.
	local cmd_cl, _, ag_cl, _, th_cl =
		bots.build_command("test", nil, PROMPT, nil, 42, nil, nil, nil, nil, nil, nil, nil, "high")
	assert(ag_cl == "claude" and th_cl == nil)
	excludes(cmd_cl, " --thinking ")

	-- Invalid thinking_override fails explicitly.
	for _, bad in { "", "   ", "unsupported", " high ", 123 :: any } do
		local ok, err = pcall(bots.build_command, "test", nil, PROMPT, nil, 42, nil, nil, nil, nil, nil, nil, nil, bad)
		assert(
			not ok and string.find(tostring(err), "thinking", 1, true) ~= nil,
			"expected rejection for " .. tostring(bad)
		)
	end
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
		alive = true,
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

test("M5 panel history paginates beyond 150 sessions, lazily loads heads, and resets page", function()
	local sdir = HOME .. "/sessions/s-7"
	mock.directories[HOME .. "/sessions"] = { "s-7" }
	local files: { string } = {}
	for i = 1, 155 do
		table.insert(files, string.format("2026-12-%02dT10-00-%02d-000Z_sid-%03d.jsonl", (i % 28) + 1, i % 60, i))
	end
	mock.directories[sdir] = files
	mock.directories[sdir .. "/pi"] = {}
	mock.directories["/mock home/bots/other"] = { "SOUL.md" }
	mock.files["/mock home/bots/other/SOUL.md"] = "other"
	table.insert(mock.directories["/mock home/bots"], "other")

	local head_batches: { number } = {}
	local orig_run = tern.process.run
	tern.process.run = function(argv: { string }, _opts: any, cb: (any) -> ())
		-- Count file paths passed after "sh" arg and emit valid OMP session heads with messages.
		local paths = {}
		local lines = {}
		for i = 5, #argv do
			table.insert(paths, argv[i])
			table.insert(lines, "@@" .. argv[i])
			table.insert(lines, '{"title":"会话 ' .. tostring(i - 4) .. '"}')
			table.insert(lines, '{"cwd":"/mock home/bots/test"}')
			table.insert(lines, '{"type":"message","role":"user"}')
			table.insert(lines, "@@END\t" .. argv[i])
		end
		table.insert(head_batches, #paths)
		cb({ status = 0, stdout = table.concat(lines, "\n") .. "\n", stderr = "" })
	end

	local function collect(node: any, out: { texts: { string }, hist: number, keys: { string } })
		if type(node) ~= "table" then return end
		if node.props then
			if type(node.props.text) == "string" then table.insert(out.texts, node.props.text) end
			if type(node.props.key) == "string" then
				table.insert(out.keys, node.props.key)
				if string.sub(node.props.key, 1, 5) == "hist:" then
					out.hist += 1
				end
			end
		end
		if type(node.children) == "table" then
			for _, c in node.children do
				collect(c, out)
			end
		end
	end

	local ok, err = pcall(function()
		local state, action = mock_panel()
		mock.kv["window_state:mock"] = {
			session = 7,
			panels = { ["1"] = 7 },
			live = {
				{ pane = 99, bot = "test", cwd = HOME, state = "idle", sid = "sid-001" },
				{ pane = 100, bot = "test", cwd = HOME, state = "idle", sid = "sid-002" },
			},
			nav = {},
			intercom = {},
			feishu = {},
		}
		state.tern_session_id = 7
		state.sel = "test"
		state.expanded = "test"
		state.show_older = {}
		state.hist_page = {}
		state.feishu = { members = {}, selected = {} }
		state.delegate = { summary = {} }
		state.ask = tf.new("")
		state.query = tf.new("")
		state.multi = {}
		state.live = {
			test = {
				{ pane = 99, bot = "test", cwd = HOME, state = "idle", sid = "sid-001" },
				{ pane = 100, bot = "test", cwd = HOME, state = "idle", sid = "sid-002" },
			},
		}

		-- H2: the sidebar carries no history rows and loads no heads until the dialog opens.
		local v_side = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).main, v_side)
		assert(v_side.hist == 0, "sidebar must show no history rows, got " .. tostring(v_side.hist))
		assert(#head_batches == 0, "sidebar must not load history heads")

		-- Dialog page 1: 155 total - 2 open = 153 displayable -> page 1 shows 150 and loads 150 heads.
		action("open-history", "test")
		local v1 = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).layer, v1)
		assert(v1.hist == 150, "expected 150 history rows on page 1, got " .. tostring(v1.hist))
		assert(table.find(v1.texts, "1 / 2 · 153 条") ~= nil, "missing page 1 indicator")
		assert(head_batches[1] == 150, "expected 150 heads loaded on page 1, got " .. tostring(head_batches[1]))

		-- Switch to page 2: shows remaining 3 items!
		action("hist-page", "test\t2")
		local v2 = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).layer, v2)
		assert(v2.hist == 3, "expected 3 history rows on page 2, got " .. tostring(v2.hist))
		assert(table.find(v2.texts, "2 / 2 · 153 条") ~= nil, "missing page 2 indicator")
		assert(head_batches[2] == 3, "expected 3 newly loaded heads on page 2, got " .. tostring(head_batches[2]))

		-- Switching bot resets page back to 1.
		action("select", "other")
		action("select", "test")
		local v3 = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).layer, v3)
		assert(v3.hist == 150 and table.find(v3.texts, "1 / 2 · 153 条") ~= nil, "switching bot must reset hist page")

		-- Changing search resets page back to 1.
		action("hist-page", "test\t2")
		panel.event(
			state,
			{ ev = "edit", id = "main.search", from = 0, to = 0, text = "t", cursor = 1, window = "mock" },
			state.cx
		)
		local v4 = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).layer, v4)
		assert(v4.hist == 150, "search edit must reset hist page")

		-- Page 2 resume-session and del-session locate the 151st+ record from h.list.
		action("clear-search")
		action("hist-page", "test\t2")
		local v_p2 = { texts = {}, hist = 0, keys = {} }
		collect(panel.view(state, state.cx).layer, v_p2)
		local p2_sid: string? = nil
		for _, k in v_p2.keys do
			if string.sub(k, 1, 5) == "hist:" then
				p2_sid = string.sub(k, 6)
				break
			end
		end
		assert(p2_sid ~= nil, "missing page 2 session key")

		local opened_links: { string } = {}
		local orig_kv_set = (mock.api.kv :: any).set;
		(mock.api.kv :: any).set = function(k: string, v: any)
			mock.kv[k] = v
			return true
		end
		state.cx.open = function(_self: any, url: string) table.insert(opened_links, url) end
		action("del-session", "test\t" .. (p2_sid :: string))
		assert(state.confirm ~= nil, "del-session on page 2 must open confirm dialog")
		assert(
			string.find(state.confirm.detail, p2_sid :: string, 1, true) ~= nil
				or string.find(state.confirm.detail, "会话", 1, true) ~= nil
		)
		action("confirm-cancel")
		action("resume-session", "test\t" .. (p2_sid :: string))
		assert(state.hist == nil, "resume-session on page 2 must clear hist cache after dispatching resume")
		assert(#opened_links == 1, "resume-session on page 2 must dispatch window resume link")
		local nonce = string.match(opened_links[1], "^tern%-bots://action%?n=(.+)$")
		assert(nonce ~= nil)
		local payload = mock.api.json.decode(mock.kv["launch:" .. (nonce :: string)])
		assert(payload.op == "resume" and payload.bot == "test" and payload.sid == p2_sid, "wrong resume payload");
		(mock.api.kv :: any).set = orig_kv_set
	end)
	tern.process.run = orig_run
	assert(ok, err)
end)

test("M5 partial head load timeout keeps unread sessions visible and loaded=false", function()
	local sdir = HOME .. "/sessions/s-9"
	mock.directories[HOME .. "/sessions"] = { "s-9" }
	mock.directories[sdir] = {
		"2026-12-03T10-00-00-000Z_sid-a.jsonl",
		"2026-12-02T10-00-00-000Z_sid-b.jsonl",
		"2026-12-01T10-00-00-000Z_sid-c.jsonl",
	}
	mock.directories[sdir .. "/pi"] = {}

	local orig_run = tern.process.run
	-- Simulate timeout after emitting sid-a completely and truncating sid-b (sid-c never emitted).
	tern.process.run = function(argv: { string }, _opts: any, cb: (any) -> ())
		local p1, p2 = argv[5], argv[6]
		local out = "@@"
			.. p1
			.. '\n{"title":"已读空会话"}\n{"cwd":"/mock home/bots/test"}\n@@END\t'
			.. p1
			.. "\n@@"
			.. p2
			.. '\n{"title":""}\n'
		cb({ status = 124, stdout = out, stderr = "timeout" })
	end
	local ok, err = pcall(function()
		local state, action = mock_panel()
		mock.kv["window_state:mock"] = {
			session = 9,
			panels = { ["1"] = 9 },
			live = {},
			nav = {},
			intercom = {},
			feishu = {},
		}
		state.tern_session_id = 9
		state.sel = "test"
		state.expanded = "test"
		state.show_older = { test = true }
		state.hist_page = {}
		state.feishu = { members = {}, selected = {} }
		state.delegate = { summary = {} }
		state.ask = tf.new("")
		state.query = tf.new("")
		state.multi = {}

		local function hist_keys(tree: any): { string }
			local out: { string } = {}
			local function walk(node: any)
				if type(node) ~= "table" then return end
				if node.props and type(node.props.key) == "string" and string.sub(node.props.key, 1, 5) == "hist:" then
					table.insert(out, node.props.key)
				end
				if type(node.children) == "table" then
					for _, c in node.children do
						walk(c)
					end
				end
			end
			walk(tree)
			return out
		end

		-- Opening the history dialog kicks off the partial head load.
		action("open-history", "test")
		panel.view(state, state.cx)
		local recs = state.hist.list
		-- sid-a completed; sid-b was truncated on timeout; sid-c was never returned.
		assert(recs[1].head_loaded == true and recs[1].has_msg == true)
		assert(recs[2].head_loaded == false and recs[2].has_msg == nil, "truncated rec must stay unread/visible")
		assert(recs[3].head_loaded == false and recs[3].has_msg == nil, "missing rec must stay unread/visible")
		assert(state.hist.loaded[recs[1].path] == true)
		assert(state.hist.loaded[recs[2].path] == nil)
		assert(state.hist.loaded[recs[3].path] == nil)

		-- Re-render keeps all 3 visible (none falsely hidden as empty).
		local keys = hist_keys(panel.view(state, state.cx).layer)
		assert(#keys == 3, "expected all 3 rows visible after partial timeout, got " .. tostring(#keys))
	end)
	tern.process.run = orig_run
	assert(ok, err)
end)

test("M5 zero-exit mid-batch read failure and stdout truncation keep unread sessions visible", function()
	local orig_run = tern.process.run
	local ok, err = pcall(function()
		-- Case 1: middle file fails `head` (no @@END marker), last file succeeds, batch exits 0.
		local recs1: { any } = {
			{ path = "/tmp/s1.jsonl", id = "s1", title = "", cwd = "", agent = "omp" },
			{ path = "/tmp/s2.jsonl", id = "s2", title = "", cwd = "", agent = "omp" },
			{ path = "/tmp/s3.jsonl", id = "s3", title = "", cwd = "", agent = "omp" },
		}
		tern.process.run = function(_argv: { string }, _opts: any, cb: (any) -> ())
			local out = "@@/tmp/s1.jsonl\n"
				.. '{"title":"首条"}\n{"cwd":"/tmp"}\n@@END\t/tmp/s1.jsonl\n'
				.. "@@/tmp/s2.jsonl\n"
				.. "@@/tmp/s3.jsonl\n"
				.. '{"title":"末条"}\n{"cwd":"/tmp"}\n@@END\t/tmp/s3.jsonl\n'
			cb({ status = 0, stdout = out, stderr = "head: /tmp/s2.jsonl: Permission denied" })
		end
		local done1 = false
		bots.load_session_heads(recs1, function() done1 = true end)
		assert(done1)
		assert(recs1[1].head_loaded == true and recs1[1].has_msg == true)
		assert(recs1[2].head_loaded == false and recs1[2].has_msg == nil, "failed mid-batch file must stay unread")
		assert(recs1[3].head_loaded == true and recs1[3].has_msg == true)

		-- Case 2: exit code 0, but stdout truncated mid-way through the last file (no complete @@END\n).
		local recs2: { any } = {
			{ path = "/tmp/a1.jsonl", id = "a1", title = "", cwd = "", agent = "omp" },
			{ path = "/tmp/a2.jsonl", id = "a2", title = "", cwd = "", agent = "omp" },
		}
		tern.process.run = function(_argv: { string }, _opts: any, cb: (any) -> ())
			local out = "@@/tmp/a1.jsonl\n"
				.. '{"title":""}\n{"cwd":"/tmp"}\n@@END\t/tmp/a1.jsonl\n'
				.. "@@/tmp/a2.jsonl\n"
				.. '{"title":""}\n@@END\t/tmp/a2.jsonl' -- truncated before trailing newline
			cb({ status = 0, stdout = out, stderr = "" })
		end
		local done2 = false
		bots.load_session_heads(recs2, function() done2 = true end)
		assert(done2)
		assert(
			recs2[1].head_loaded == true and recs2[1].has_msg == false,
			"completed empty session should be marked empty"
		)
		assert(recs2[2].head_loaded == false and recs2[2].has_msg == nil, "stdout-truncated last file must stay unread")
	end)
	tern.process.run = orig_run
	assert(ok, err)
end)

test("session_exists checks exact OMP/Pi session files and rejects traversal", function()
	local omp_dir = HOME .. "/sessions/s-42"
	local pi_dir = omp_dir .. "/pi"
	mock.directories[omp_dir] = {
		"2026-12-27T00-31-06-661Z_02825d8b-63a2-7fa2-9c94-24f18bab694e.jsonl",
		"2026-12-27T00-31-06-661Z_prefix-other.jsonl",
	}
	mock.directories[pi_dir] = {
		"2026-12-27T01-00-00-000Z_11111111-2222-7333-8444-555555555555.jsonl",
	}
	local ok_omp = bots.session_exists("test", "02825d8b-63a2-7fa2-9c94-24f18bab694e", "omp", 42)
	assert(ok_omp == true)
	local miss_omp, why_omp = bots.session_exists("test", "99999999-2222-7333-8444-555555555555", "omp", 42)
	assert(not miss_omp and why_omp ~= nil)
	local partial_omp = bots.session_exists("test", "other", "omp", 42)
	assert(not partial_omp, "suffix must match after underscore exactly")
	local bad_sid = bots.session_exists("test", "../escape", "omp", 42)
	assert(not bad_sid, "traversal sid must be rejected")
	local ok_pi = bots.session_exists("test", "11111111-2222-7333-8444-555555555555", "pi", 42)
	assert(ok_pi == true)
	local miss_pi = bots.session_exists("test", "02825d8b-63a2-7fa2-9c94-24f18bab694e", "pi", 42)
	assert(not miss_pi, "omp session file must not satisfy pi lookup")
	local ok_claude = bots.session_exists("test", "02825d8b-63a2-7fa2-9c94-24f18bab694e", "claude", 42)
	assert(ok_claude == true)
end)

print(string.format("%d tests passed", passed))
