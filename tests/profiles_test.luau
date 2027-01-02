--!strict
local mock = require("./mock_tern")
-- selene: allow(incorrect_standard_library_use)
tern = mock.api
local bots = require("../lib/bots")
local profiles = require("../lib/profiles")

local ROOT = "/mock home/bots"
local PROFILES_FILE = ROOT .. "/profiles.json"
local PROFILES_JOURNAL = ROOT .. "/.profiles.json.journal"
local passed = 0

local function add_bot(name: string, cfg: { [string]: any })
	local dir = ROOT .. "/" .. name
	mock.directories[ROOT] = mock.directories[ROOT] or {}
	table.insert(mock.directories[ROOT], name)
	mock.directories[dir] = { "SOUL.md", "MEMORY.md", "bot.json" }
	mock.files[dir .. "/SOUL.md"] = "# " .. name .. "\n测试角色"
	mock.files[dir .. "/MEMORY.md"] = "# Memory\n"
	cfg.name = name
	mock.files[dir .. "/bot.json"] = mock.encode(cfg) .. "\n"
end

local function test(name: string, run: () -> ())
	mock.reset()
	mock.directories[ROOT] = {}
	add_bot("嘎子", {
		agent = "omp",
		model = "envision/gpt-6.2-sol",
		fallbackModel = "envision_xbpm/gpt-6.3-astra",
		role = "统筹",
	})
	add_bot("翠花", {
		agent = "omp",
		model = "envision/glm-5.3",
		fallbackModel = "envision_xbpm/deepseek-v4-pro",
		readOnly = true,
		role = "审查",
	})
	add_bot("铁柱", {
		agent = "omp",
		model = "envision_xbpm/gpt-6.2-sol",
		fallbackModel = "envision/gpt-6.2-sol",
		role = "实现",
	})
	local ok, why = pcall(run)
	assert(ok, name .. ": " .. tostring(why))
	passed += 1
	print("ok - " .. name)
end

test("missing profiles.json keeps existing bot.json behavior intact", function()
	local st, err = bots.profiles_store()
	assert(err == nil)
	assert(st.active == nil)
	assert(#st.order == 0)
	local gz, gerr = bots.read_json("嘎子")
	assert(gerr == nil)
	assert(gz.agent == "omp")
	assert(gz.model == "envision/gpt-6.2-sol")
	assert(gz.fallbackModel == "envision_xbpm/gpt-6.3-astra")
end)

test("defaults and overrides overlay without mutating bot.json and clear stale fallbacks", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "personal-mix",
		order = { "personal-mix", "personal-agy" },
		profiles = {
			["personal-mix"] = {
				name = "个人 · 混合",
				note = "Codex 只读 + AGY Helium",
				defaults = {
					agent = "agy",
					model = "gemini-helium-high",
					fallbackModel = "gemini-helium-medium",
				},
				overrides = {
					["嘎子"] = {
						agent = "omp",
						model = "aiclient2api-codex/gpt-6.2-sol",
						fallbackAgent = "agy",
						fallbackModel = "gemini-helium-high",
					},
					["翠花"] = {
						agent = "omp",
						model = "aiclient2api-codex/gpt-6.2-sol",
					},
				},
			},
			["personal-agy"] = {
				name = "个人 · 全 AGY",
				defaults = { agent = "agy", model = "gemini-helium-high" },
				overrides = {
					["嘎子"] = { agent = "omp", model = "aiclient2api-codex/gpt-6.2-sol" },
				},
			},
		},
	})

	local gz = bots.read_json("嘎子")
	assert(gz.agent == "omp")
	assert(gz.model == "aiclient2api-codex/gpt-6.2-sol")
	assert(gz.fallbackAgent == "agy")
	assert(gz.fallbackModel == "gemini-helium-high")
	assert(gz.role == "统筹")

	-- 翠花 overrides primary without fallback -> clears both raw fallback AND defaults.fallbackModel
	local ch = bots.read_json("翠花")
	assert(ch.agent == "omp")
	assert(ch.model == "aiclient2api-codex/gpt-6.2-sol")
	assert(ch.fallbackModel == nil)
	assert(ch.fallbackAgent == nil)
	assert(ch.readOnly == true)

	-- 铁柱 inherits defaults
	local tz = bots.read_json("铁柱")
	assert(tz.agent == "agy")
	assert(tz.model == "gemini-helium-high")
	assert(tz.fallbackModel == "gemini-helium-medium")

	-- Raw bot.json stays completely untouched
	local raw_tz = bots.read_raw_json("铁柱")
	assert(raw_tz.agent == "omp")
	assert(raw_tz.model == "envision_xbpm/gpt-6.2-sol")
end)

test("soft read-only degrades under AGY and auto-restores physical read-only under OMP", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "personal-agy",
		order = { "personal-agy", "personal-mix" },
		profiles = {
			["personal-agy"] = {
				name = "个人 · 全 AGY",
				defaults = { agent = "agy", model = "gemini-helium-high" },
			},
			["personal-mix"] = {
				name = "个人 · 混合",
				defaults = { agent = "agy", model = "gemini-helium-high" },
				overrides = {
					["翠花"] = { agent = "omp", model = "aiclient2api-codex/gpt-6.2-sol" },
				},
			},
		},
	})

	-- Under personal-agy: 翠花 has readOnly intent in bot.json, degrades to soft read-only and still launches on AGY
	local soft = bots.soft_readonly_bots("personal-agy")
	assert(#soft == 1 and soft[1] == "翠花")
	local meta_agy = bots.get_meta("翠花")
	assert(meta_agy.agent == "agy")
	assert(meta_agy.read_only == false)
	local cmd_agy, _, actual_agy = bots.build_command("翠花", nil, "审一下", nil, 1)
	assert(actual_agy == "agy")
	assert(string.find(cmd_agy, "--model 'gemini-helium-high'", 1, true) ~= nil)

	-- Switch to personal-mix: 翠花 returns to OMP and physical read-only automatically revives
	local res = bots.use_profile("personal-mix")
	assert(res.active and res.active.id == "personal-mix")
	assert(#res.soft_readonly == 0)
	local meta_omp = bots.get_meta("翠花")
	assert(meta_omp.agent == "omp")
	assert(meta_omp.read_only == true)
	local cmd_omp, _, actual_omp = bots.build_command("翠花", nil, "审一下", nil, 1)
	assert(actual_omp == "omp")
	assert(string.find(cmd_omp, "--tools ", 1, true) ~= nil)
	assert(string.find(cmd_omp, "--model 'aiclient2api-codex/gpt-6.2-sol'", 1, true) ~= nil)
end)

test("write_json routes model keys to active profile and non-model keys to bot.json", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "personal-mix",
		order = { "personal-mix" },
		profiles = {
			["personal-mix"] = {
				name = "个人 · 混合",
				defaults = { agent = "agy", model = "gemini-helium-high" },
			},
		},
	})

	bots.write_json("铁柱", {
		model = "gemini-neon-high",
		autoTidy = true,
	})

	-- Effective config sees both changes
	local eff = bots.read_json("铁柱")
	assert(eff.model == "gemini-neon-high")
	assert(eff.autoTidy == true)

	-- Raw bot.json got autoTidy, NOT the profile model override
	local raw = bots.read_raw_json("铁柱")
	assert(raw.autoTidy == true)
	assert(raw.model == "envision_xbpm/gpt-6.2-sol")

	-- Deactivating profile restores raw model and routes subsequent writes to bot.json
	bots.use_profile(nil)
	local back = bots.read_json("铁柱")
	assert(back.model == "envision_xbpm/gpt-6.2-sol")
	bots.write_json("铁柱", { model = "envision/gpt-6.2-sol" })
	assert(bots.read_raw_json("铁柱").model == "envision/gpt-6.2-sol")
end)

test("save_profile snapshot, overwrite preserving order, and delete active profile", function()
	local id1, active1, soft1 = bots.save_profile(nil, "公司 · Envision", "双网关", true)
	assert(profiles.is_valid_id(id1))
	assert(active1 and active1.id == id1 and active1.name == "公司 · Envision")
	assert(#soft1 == 0)

	local id2 = bots.save_profile("custom-agy", "个人测试", "备注", false)
	assert(id2 == "custom-agy")
	local plist = bots.profile_list()
	assert(#plist == 2 and plist[1].id == id1 and plist[2].id == "custom-agy")
	assert(plist[1].active == true and plist[2].active == false)

	-- Overwrite existing id keeps order
	bots.save_profile(id1, "公司 · 新名", "新备注", true)
	local plist2 = bots.profile_list()
	assert(#plist2 == 2 and plist2[1].id == id1 and plist2[1].name == "公司 · 新名")

	-- Deleting active profile falls back cleanly to nil (raw bot.json)
	bots.delete_profile(id1)
	local active_after = bots.active_profile()
	assert(active_after == nil)
	local plist3 = bots.profile_list()
	assert(#plist3 == 1 and plist3[1].id == "custom-agy")
end)

test("corrupt profiles.json surfaces error and recovers from journal when main is missing", function()
	mock.files[PROFILES_FILE] = "{not valid json"
	local _, perr = bots.profiles_store()
	assert(perr ~= nil)
	local _, berr = bots.read_json("嘎子")
	assert(berr ~= nil)
	local ok_write = pcall(bots.write_json, "嘎子", { model = "envision/gpt-6.2-sol" })
	assert(not ok_write)

	-- Journal recovery when main is absent
	mock.files[PROFILES_FILE] = nil
	mock.files[PROFILES_JOURNAL] = mock.encode({
		version = 1,
		active = "recovered",
		order = { "recovered" },
		profiles = {
			recovered = {
				name = "恢复预设",
				defaults = { agent = "agy", model = "gemini-helium-high" },
			},
		},
	})
	local st, jerr = bots.profiles_store()
	assert(jerr == nil)
	assert(st.active == "recovered")
	assert(bots.read_json("嘎子").agent == "agy")
end)

test("partial model patch preserves existing fallbackModel and fallbackAgent in active profile", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "personal-mix",
		order = { "personal-mix" },
		profiles = {
			["personal-mix"] = {
				name = "个人 · 混合",
				defaults = { agent = "agy", model = "gemini-helium-high" },
				overrides = {
					["嘎子"] = {
						agent = "omp",
						model = "aiclient2api-codex/gpt-6.2-sol",
						fallbackAgent = "agy",
						fallbackModel = "gemini-helium-high",
					},
				},
			},
		},
	})
	bots.write_json("嘎子", { model = "aiclient2api-codex/gpt-6.3-astra" })
	local eff = bots.read_json("嘎子")
	assert(eff.model == "aiclient2api-codex/gpt-6.3-astra")
	assert(eff.fallbackAgent == "agy")
	assert(eff.fallbackModel == "gemini-helium-high")

	-- Explicit tern.json.null removes fallback as expected
	bots.write_json("嘎子", { fallbackModel = tern.json.null, fallbackAgent = tern.json.null })
	local eff2 = bots.read_json("嘎子")
	assert(eff2.fallbackModel == nil)
	assert(eff2.fallbackAgent == nil)
end)

test("split write rejects oversized bot.json before touching profiles.json", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "personal-mix",
		order = { "personal-mix" },
		profiles = {
			["personal-mix"] = {
				name = "个人 · 混合",
				defaults = { agent = "agy", model = "gemini-helium-high" },
			},
		},
	})
	local before_profiles = mock.files[PROFILES_FILE]
	local huge = string.rep("x", 70000)
	local ok = pcall(bots.write_json, "铁柱", {
		model = "gemini-neon-high",
		role = huge,
	})
	assert(not ok)
	-- profiles.json must remain untouched when bot.json fails size validation
	assert(mock.files[PROFILES_FILE] == before_profiles)
	assert(bots.read_json("铁柱").model == "gemini-helium-high")
end)

test("schema error in valid JSON does not silently fall back to old journal, and limits are enforced", function()
	-- Valid JSON with invalid schema must fail and NOT silently recover an older journal
	mock.files[PROFILES_FILE] = mock.encode({ version = 99, profiles = {} })
	mock.files[PROFILES_JOURNAL] = mock.encode({
		version = 1,
		active = "old",
		order = { "old" },
		profiles = { old = { name = "旧预设", defaults = { agent = "agy" } } },
	})
	local _, verr = bots.profiles_store()
	assert(verr ~= nil)

	-- Exceeding 256 KiB is rejected
	mock.files[PROFILES_JOURNAL] = nil
	mock.files[PROFILES_FILE] = string.rep(" ", 262145)
	local _, big_err = bots.profiles_store()
	assert(big_err ~= nil)

	-- Exceeding 32 profiles is rejected
	local many: { [string]: any } = {}
	for i = 1, 33 do
		many["p" .. tostring(i)] = { name = "预设 " .. tostring(i) }
	end
	mock.files[PROFILES_FILE] = mock.encode({ version = 1, profiles = many })
	local _, count_err = bots.profiles_store()
	assert(count_err ~= nil)
end)

test("invalid profile id, reserved 'none', agent, or model are rejected", function()
	assert(not profiles.is_valid_id("../evil"))
	assert(not profiles.is_valid_id(""))
	assert(not profiles.is_valid_id("none"))
	assert(not profiles.is_valid_id("NONE"))
	assert(profiles.is_valid_id("personal-mix_1"))

	local ok_none = pcall(bots.save_profile, "none", "测试", nil, true)
	assert(not ok_none)

	local ok_bad_id = pcall(bots.save_profile, "bad id!", "测试", nil, true)
	assert(not ok_bad_id)

	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "bad",
		order = { "bad" },
		profiles = {
			bad = {
				name = "坏预设",
				defaults = { agent = "unknown-agent" },
			},
		},
	})
	local _, err_agent = bots.profiles_store()
	assert(err_agent ~= nil)
end)

test("profiles overlay thinking with defaults/overrides/task precedence and reject invalid values", function()
	mock.files[PROFILES_FILE] = mock.encode({
		version = 1,
		active = "think-p",
		order = { "think-p" },
		profiles = {
			["think-p"] = {
				name = "思考预设",
				defaults = { agent = "omp", model = "gw/m1", thinking = "low" },
				overrides = {
					["铁柱"] = { thinking = "high" },
				},
			},
		},
	})
	-- 嘎子 inherits defaults.thinking = "low"
	local gz_cfg, gerr, gz_raw = bots.read_json_for_profile("嘎子", "think-p")
	assert(gerr == nil and gz_cfg.thinking == "low")
	local gz_route = bots.resolve_route(gz_cfg, gz_raw, nil, false, "think-p")
	assert(gz_route.thinking == "low")
	local cmd_gz, _, _, _, th_gz =
		bots.build_command("嘎子", nil, "hi", nil, 1, nil, nil, nil, nil, nil, gz_cfg, gz_route)
	assert(th_gz == "low" and string.find(cmd_gz, " --thinking 'low'", 1, true) ~= nil)

	-- 铁柱 gets overrides.thinking = "high", overridden by task.thinking = "max"
	local tz_cfg, terr, tz_raw = bots.read_json_for_profile("铁柱", "think-p")
	assert(terr == nil and tz_cfg.thinking == "high")
	local tz_route_def = bots.resolve_route(tz_cfg, tz_raw, nil, false, "think-p")
	assert(tz_route_def.thinking == "high")
	local tz_route_task = bots.resolve_route(tz_cfg, tz_raw, { thinking = "max" }, false, "think-p")
	assert(tz_route_task.thinking == "max")
	local cmd_tz, _, _, _, th_tz =
		bots.build_command("铁柱", nil, "hi", nil, 1, nil, nil, nil, nil, nil, tz_cfg, tz_route_task, "max")
	assert(th_tz == "max" and string.find(cmd_tz, " --thinking 'max'", 1, true) ~= nil)

	-- write_json routes thinking to active profile without mutating bot.json
	bots.write_json("铁柱", { thinking = "xhigh" })
	assert(bots.read_json("铁柱").thinking == "xhigh")
	assert(bots.read_raw_json("铁柱").thinking == nil)

	-- Invalid thinking in profiles.json is rejected
	for _, bad in { "", "   ", "bogus", 42 } do
		mock.files[PROFILES_FILE] = mock.encode({
			version = 1,
			active = "bad-th",
			order = { "bad-th" },
			profiles = {
				["bad-th"] = {
					name = "坏思考",
					defaults = { agent = "omp", thinking = bad },
				},
			},
		})
		local _, perr = bots.profiles_store()
		assert(perr ~= nil, "expected profile validation error for thinking=" .. tostring(bad))
	end
end)

print(string.format("profiles_test: %d passed", passed))
