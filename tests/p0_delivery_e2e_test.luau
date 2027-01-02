--!nonstrict
-- Reproducible isolated end-to-end P0 acceptance flow through the REAL modules:
--   bots -> team_policy -> delivery -> team-jobs -> job_store.py -> task_view
-- No pre-filled fake model chains and no CLI self-attested delivery receipts!
-- Uses an isolated temporary HOME via Lune's process/fs and cleans up on exit.

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local mock: any = require("./mock_tern")

local repo_dir = process.cwd
local tmp_res = process.exec("mktemp", { "-d" })
assert(tmp_res.ok, "mktemp failed")
local tmp_home = string.gsub(tmp_res.stdout, "%s+$", "")
local bots_root = tmp_home .. "/bots"
local jobs_root = bots_root .. "/.jobs"
local repo_fixture = tmp_home .. "/repo"

local function cleanup()
	pcall(function() fs.removeDir(tmp_home) end)
end

local function write_file(path: string, content: string)
	local parent = string.match(path, "^(.*)/[^/]+$")
	if parent and not fs.isDir(parent) then fs.writeDir(parent) end
	fs.writeFile(path, content)
end

local function setup_fixture()
	fs.writeDir(bots_root)
	fs.writeDir(jobs_root)
	fs.writeDir(repo_fixture)
	local function add_bot(name: string, cfg: { [string]: any })
		local dir = bots_root .. "/" .. name
		fs.writeDir(dir)
		write_file(dir .. "/SOUL.md", "# " .. name .. "\n测试角色\n")
		write_file(dir .. "/MEMORY.md", "# Memory\n")
		cfg.name = name
		write_file(dir .. "/bot.json", serde.encode("json", cfg) .. "\n")
	end
	add_bot("实现Bot", {
		role = "实现",
		agent = "omp",
		model = "envision/gpt-6.2-sol",
		fallbackAuto = false,
	})
	add_bot("审查Bot", {
		role = "代码审查",
		agent = "omp",
		model = "envision_xbpm/gpt-6.2-sol",
		readOnly = true,
		mcps = {},
		fallbackAuto = false,
	})
	write_file(bots_root .. "/profiles.json", serde.encode("json", {
		version = 1,
		active = "conflict",
		order = { "conflict", "qualified" },
		profiles = {
			conflict = {
				name = "撞模预设",
				overrides = {
					["实现Bot"] = { agent = "omp", model = "envision/gpt-6.2-sol", fallbackAuto = false },
					["审查Bot"] = { agent = "omp", model = "envision_xbpm/gpt-6.2-sol", fallbackAuto = false },
				},
			},
			qualified = {
				name = "合格路线",
				overrides = {
					["实现Bot"] = { agent = "omp", model = "envision/gpt-6.2-sol", fallbackAuto = false },
					["审查Bot"] = { agent = "omp", model = "envision/glm-5.3", fallbackAuto = false },
				},
			},
		},
	}) .. "\n")
end

setup_fixture()

local ok_all, err_all = pcall(function()
	mock.reset()
	local live_agents: { [number]: any } = {}
	local pane_seq = 100
	local saved_panes: { [number]: boolean } = {}
	local toasts: { { kind: string, title: string, detail: string? } } = {}
	local launched_prompts: { [number]: string } = {}
	local launched_configs: { [number]: any } = {}

	local cfg_dir = tmp_home .. "/tern-cfg"
	write_file(
		cfg_dir .. "/settings.json",
		serde.encode("json", {
			agents = {
				custom = {
					{ id = "synth-acp", name = "Registry Adapter Display Name", command = "python3" },
				},
			},
		})
	)
	mock.api.getenv = function(key: string): string?
		if key == "HOME" then return tmp_home end
		if key == "TERN_CONFIG_DIR" then return cfg_dir end
		return nil
	end
	mock.api.plugin = { dir = repo_dir, data = tmp_home .. "/data" }
	local fs_read_hook: ((path: string) -> ())? = nil
	local json_decode_hook: ((s: string) -> ())? = nil
	mock.api.fs = {
		exists = function(path: string): boolean
			local ok_f, is_f = pcall(fs.isFile, path)
			if ok_f and is_f then return true end
			local ok_d, is_d = pcall(fs.isDir, path)
			return ok_d and is_d
		end,
		list = function(path: string): { string } return fs.readDir(path) end,
		read = function(path: string, max: number?): string
			if fs_read_hook then fs_read_hook(path) end
			local data = fs.readFile(path)
			if max and #data > max then return string.sub(data, 1, max) end
			return data
		end,
		write = function(path: string, text: string) write_file(path, text) end,
		mkdir = function(path: string)
			if not fs.isDir(path) then fs.writeDir(path) end
		end,
		remove = function(path: string)
			if fs.isFile(path) then
				fs.removeFile(path)
			elseif fs.isDir(path) then
				fs.removeDir(path)
			end
		end,
	}
	local ARRAY_MT = {}
	local function mark_array(t: any?): any
		local arr = if type(t) == "table" then t else {}
		setmetatable(arr, ARRAY_MT)
		return arr
	end
	local function encode_json(v: any): string
		local tv = type(v)
		if tv == "table" then
			local is_arr = getmetatable(v) == ARRAY_MT
			if not is_arr then
				local n = 0
				local all_num = true
				for k in v do
					if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
						all_num = false
						break
					end
					n += 1
				end
				if all_num and n > 0 and n == #v then is_arr = true end
			end
			if is_arr then
				local parts = {}
				for i = 1, #v do
					table.insert(parts, encode_json(v[i]))
				end
				return "[" .. table.concat(parts, ",") .. "]"
			end
			local parts = {}
			for k, val in v do
				if val ~= nil then table.insert(parts, serde.encode("json", tostring(k)) .. ":" .. encode_json(val)) end
			end
			return "{" .. table.concat(parts, ",") .. "}"
		end
		return serde.encode("json", v)
	end
	mock.api.json = {
		encode = encode_json,
		decode = function(s: string): any
			if json_decode_hook then json_decode_hook(s) end
			return serde.decode("json", s)
		end,
		array = mark_array,
		null = nil,
	}
	local timers: { { ms: number, cb: (any?) -> () } } = {}
	local fail_next_delivery = 0
	local function make_cx(win_key: string?)
		local wk = win_key or "win-1"
		return {
			window_key = function() return wk end,
			toast = function(_self, kind, title, detail)
				table.insert(toasts, { kind = kind, title = title, detail = detail })
			end,
			agents = {
				list = function()
					local out = {}
					for _, a in live_agents do
						table.insert(out, a)
					end
					return out
				end,
				transcript = function(_self, pane)
					local a = live_agents[pane]
					if a and a.last_message then return { { role = "assistant", text = a.last_message } } end
					return {}
				end,
			},
		}
	end
	mock.api.process = {
		run = function(argv: { string }, opts: any)
			local cmd = argv[1]
			local args = {}
			for i = 2, #argv do
				table.insert(args, argv[i])
			end
			local cx = make_cx("win-1")
			if args[#args] == "delivery" and fail_next_delivery > 0 then
				fail_next_delivery -= 1
				return {
					next = function(_self, cb)
						cb(
							{ status = 1, stdout = '{"error":"synthetic transient write failure"}', stderr = "" },
							nil,
							cx
						)
					end,
				}
			end
			local res = process.exec(cmd, args, {
				env = { HOME = tmp_home },
				stdio = if opts and opts.stdin then { stdin = opts.stdin } else nil,
			})
			return {
				next = function(_self, cb) cb({ status = res.code, stdout = res.stdout, stderr = res.stderr }, nil, cx) end,
			}
		end,
	}
	local timer_hook: (() -> any)? = nil
	mock.api.timer = function(ms, cb)
		if timer_hook then return timer_hook() end
		table.insert(timers, { ms = ms, cb = cb })
		return { cancel = function() end }
	end
	mock.api.now = function() return os.time() * 1000 end
	mock.api.kv = {
		get = function() return nil end,
		set = function() return true end,
	}

	-- selene: allow(incorrect_standard_library_use)
	tern = mock.api

	local jobs = require("../blocks/team-jobs")
	local task_view = require("../lib/task_view")
	local profiles_before = fs.readFile(bots_root .. "/profiles.json")

	local fake_cx = {
		window_key = function() return "win-1" end,
		toast = function(_self, kind, title, detail)
			table.insert(toasts, { kind = kind, title = title, detail = detail })
		end,
		agents = {
			list = function()
				local out = {}
				for _, a in live_agents do
					table.insert(out, a)
				end
				return out
			end,
			transcript = function(_self, pane)
				local a = live_agents[pane]
				if a and a.last_message then return { { role = "assistant", text = a.last_message } } end
				return {}
			end,
		},
	}

	local start_hook: ((start_cx: any, t: any, pane: number) -> ())? = nil
	local sync_hook: ((sync_cx: any) -> ())? = nil
	jobs.init({
		session = function() return 1 end,
		sync = function(sync_cx)
			if sync_hook then sync_hook(sync_cx) end
		end,
		anchor = function() return true end,
		matches = function() return true end,
		saved = function(pane: number, saved: boolean) saved_panes[pane] = saved end,
		start = function(start_cx, t, prompt, _anchor, tr, launch_cfg)
			pane_seq += 1
			local pane = pane_seq
			tr.attempted = true
			tr.pane = pane
			launched_prompts[pane] = prompt
			launched_configs[pane] = launch_cfg
			live_agents[pane] = {
				pane = pane,
				state = "working",
				model = if launch_cfg and launch_cfg.route then launch_cfg.route.model else t.model,
				last_message = nil,
			}
			if start_hook then start_hook(start_cx, t, pane) end
			return "sid-" .. tostring(pane)
		end,
	})

	local function launch_sync(req: any): (any, any)
		local got, got_cx = nil, nil
		jobs.launch(
			fake_cx,
			req,
			"本机用户",
			"tok-" .. req.job_id,
			function() return true end,
			function(res, ack_cx)
				got = res
				got_cx = ack_cx
				return true
			end
		)
		local steps = 0
		while got == nil and #timers > 0 do
			steps += 1
			assert(steps <= 200, "launch_sync exceeded timer pump bound")
			local entry = table.remove(timers, 1)
			entry.cb(make_cx("win-1"))
		end
		return got, got_cx
	end

	-- 1. Implementation v1 launches and finishes via real host path.
	local impl1_res = launch_sync({
		job_id = "impl-v1",
		tasks = {
			{
				bot = "实现Bot",
				cwd = repo_fixture,
				prompt = "实现功能 v1",
				task_type = "implement",
				version = "v1",
			},
		},
	})
	assert(impl1_res and impl1_res.error == nil, "impl-v1 launch failed: " .. tostring(impl1_res and impl1_res.error))
	local impl1_pane = impl1_res.results[1].pane
	live_agents[impl1_pane].last_message = "已完成 v1 实现"
	live_agents[impl1_pane].state = "idle"
	jobs.event(fake_cx, impl1_pane, "done")

	-- 2. Independent review on conflicting profile MUST be blocked with ZERO pane started!
	local panes_before_block = pane_seq
	local blk_launch = launch_sync({
		job_id = "rev-v1-blocked",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "请代码审查 v1 变更",
				task_type = "review",
				version = "v1",
				require_hard_readonly = true,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(blk_launch and blk_launch.ok == false and blk_launch.code == "REVIEW_MODEL_CONFLICT")
	assert(pane_seq == panes_before_block, "blocked review must NOT launch a pane!")

	-- 3. Qualified one-off route succeeds WITHOUT modifying profiles.json, enforces forbid-write contract,
	--    injects tern-delivery/v1 receipt contract, and emits a structured envelope with 2 medium blockers!
	local rev1_res, rev1_ack_cx = launch_sync({
		job_id = "rev-v1",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "请代码审查 v1 变更",
				task_type = "review",
				version = "v1",
				require_hard_readonly = true,
				review_of = { job_id = "impl-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(rev1_res and rev1_res.error == nil)
	assert(
		rev1_ack_cx ~= nil and rev1_ack_cx ~= fake_cx,
		"launch respond must receive fresh await cx, not stale create cx"
	)
	assert(fs.readFile(bots_root .. "/profiles.json") == profiles_before, "one-off route must NOT mutate profiles.json")
	local rev1_pane = rev1_res.results[1].pane
	assert(
		string.find(launched_prompts[rev1_pane], "【只读派单契约】禁止创建、修改、删除", 1, true)
			~= nil
	)
	assert(
		string.find(launched_prompts[rev1_pane], "【交付回执契约】", 1, true) ~= nil
			and string.find(launched_prompts[rev1_pane], "tern-delivery/v1", 1, true) ~= nil
			and string.find(launched_prompts[rev1_pane], '"job_id":"rev-v1"', 1, true) ~= nil
			and string.find(launched_prompts[rev1_pane], "impl-v1 #1", 1, true) ~= nil,
		"review prompt must inject tern-delivery/v1 contract bound to this round and review_of"
	)
	assert(
		string.find(launched_prompts[rev1_pane], "既有开放阻塞", 1, true) == nil,
		"first review with no prior open blockers must NOT include open-blockers section"
	)
	live_agents[rev1_pane].last_message = table.concat({
		"静态审查完成，发现两项中风险。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-v1",
			index = 1,
			version = "v1",
			status = "review_blocked",
			check_type = "static_review",
			blockers = {
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "open" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "open" },
			},
			next_owner = "实现Bot",
		}),
		"```",
	}, "\n")
	live_agents[rev1_pane].state = "idle"
	jobs.event(fake_cx, rev1_pane, "done")

	local st_rev1 = process.exec("python3", { "-B", repo_dir .. "/lib/job_store.py", "status", "rev-v1" }, {
		env = { HOME = tmp_home },
	})
	assert(st_rev1.ok)
	local rev1_json = serde.decode("json", st_rev1.stdout)
	assert(rev1_json.tasks[1].state == "succeeded")
	assert(rev1_json.tasks[1].execution_label == "执行已返回")
	assert(
		rev1_json.tasks[1].delivery_status == "review_blocked",
		"got delivery_status="
			.. tostring(rev1_json.tasks[1].delivery_status)
			.. " err="
			.. tostring(rev1_json.tasks[1].delivery_error)
			.. " raw="
			.. serde.encode("json", rev1_json.tasks[1].delivery or {})
			.. " toasts="
			.. serde.encode("json", toasts)
	)
	assert(rev1_json.tasks[1].delivery.source.role == "review")
	assert(rev1_json.tasks[1].delivery.model_check.status == "unverified")

	-- 4. Rework v2 links rework_of to blocked review v1 (distinct version v2!) and provides authoritative runner_chain.
	local rwk_res = launch_sync({
		job_id = "rework-v2",
		tasks = {
			{
				bot = "实现Bot",
				cwd = repo_fixture,
				prompt = "修复 b1 与 b2",
				task_type = "implement",
				version = "v2",
				rework_of = { job_id = "rev-v1", index = 1, version = "v1" },
			},
		},
	})
	assert(rwk_res and rwk_res.error == nil)
	local rwk_pane = rwk_res.results[1].pane
	live_agents[rwk_pane].model_chain = { "envision/gpt-6.2-sol" }
	live_agents[rwk_pane].model_chain_complete = true
	live_agents[rwk_pane].last_message = "已修复 b1、b2"
	live_agents[rwk_pane].state = "idle"
	jobs.event(fake_cx, rwk_pane, "done")

	-- 5. New-version re-review v2 with authoritative runner_chain returns static review passed omitting requires_runtime_test ->
	--    task-level solidified requires_runtime_test=true STILL forces pending_verification (待实测)!
	local rev2_res = launch_sync({
		job_id = "rev-v2",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "复审 v2 变更",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	assert(rev2_res and rev2_res.error == nil)
	local rev2_pane = rev2_res.results[1].pane
	-- L1: rework re-review prompt MUST list prior open blocker IDs (b1, b2) and short titles!
	assert(
		string.find(launched_prompts[rev2_pane], "既有开放阻塞", 1, true) ~= nil
			and string.find(launched_prompts[rev2_pane], "b1", 1, true) ~= nil
			and string.find(launched_prompts[rev2_pane], "b2", 1, true) ~= nil
			and string.find(launched_prompts[rev2_pane], "空值未校验", 1, true) ~= nil
			and string.find(launched_prompts[rev2_pane], "错误未透传", 1, true) ~= nil
			and string.find(launched_prompts[rev2_pane], "resolved", 1, true) ~= nil,
		"re-review prompt must include prior open blocker IDs and disposition instructions"
	)
	live_agents[rev2_pane].model_chain = { "envision/glm-5.3" }
	live_agents[rev2_pane].model_chain_complete = true
	live_agents[rev2_pane].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		encode_json({
			schema = "tern-delivery/v1",
			job_id = "rev-v2",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "runtime_test",
			runtime_test_done = true,
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[rev2_pane].state = "idle"
	jobs.event(fake_cx, rev2_pane, "done")

	local st_rev2 = process.exec("python3", { "-B", repo_dir .. "/lib/job_store.py", "status", "rev-v2" }, {
		env = { HOME = tmp_home },
	})
	assert(st_rev2.ok)
	local rev2_json = serde.decode("json", st_rev2.stdout)
	assert(
		rev2_json.tasks[1].delivery_status == "pending_verification",
		"got " .. tostring(rev2_json.tasks[1].delivery_status)
	)
	assert(rev2_json.tasks[1].delivery.check_type == "static_review")
	assert(rev2_json.tasks[1].delivery.runtime_test_done == false)
	assert(rev2_json.tasks[1].delivery.model_check.status == "ok")

	-- 6. Verify task_view marks rev-v1 superseded and excludes it from active board summary!
	local s = {}
	task_view.init(s)
	assert(task_view.refresh(s))
	local r1 = task_view.locate(s, "rev-v1", 1)
	assert(r1 and r1.superseded == true and r1.superseded_by == "rev-v2:1")
	local sum = task_view.board_summary(s, nil)
	assert(sum.blocker_count == 0, "superseded blocker must not remain in active board summary")
	assert(sum.pending_accept == 1, "expected only rev-v2 pending verification, got " .. tostring(sum.pending_accept))

	-- 7. Ordinary chat dispatch without task_type defaults to chat / not_required.
	local chat_res = launch_sync({
		job_id = "chat-1",
		tasks = {
			{ bot = "实现Bot", cwd = repo_fixture, prompt = "普通问答：你好" },
		},
	})
	assert(chat_res and chat_res.error == nil)
	local chat_st = process.exec("python3", { "-B", repo_dir .. "/lib/job_store.py", "status", "chat-1" }, {
		env = { HOME = tmp_home },
	})
	assert(chat_st.ok)
	local chat_json = serde.decode("json", chat_st.stdout)
	assert(chat_json.tasks[1].task_type == "chat" and chat_json.tasks[1].delivery_status == "not_required")

	-- Verify completion toasts never conflate execution return with delivery pass.
	local saw_receipt_toast = false
	for _, t in toasts do
		if string.find(t.title, "交付回执已保存", 1, true) then saw_receipt_toast = true end
	end
	assert(saw_receipt_toast, "expected host receipt toast to fire after durable delivery save")

	-- 8. Host snapshot vs pre-session ACP registry title & boundary regressions.
	local function status_of(jid: string): any
		local r = process.exec("python3", { "-B", repo_dir .. "/lib/job_store.py", "status", jid }, {
			env = { HOME = tmp_home },
		})
		assert(r.ok, r.stderr)
		return serde.decode("json", r.stdout)
	end

	-- 8a. Pre-session `settings.agents.custom[id].name` echo before session/new declares real model -> OK (source separated).
	local r_title = launch_sync({
		job_id = "rev-init-title",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 初始化标题先于模型",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	assert(r_title and r_title.error == nil)
	local p_title = r_title.results[1].pane
	live_agents[p_title].command = "env SYNTH=1 tern acp synth-acp --prompt x"
	live_agents[p_title].title = "Registry Adapter Display Name"
	live_agents[p_title].model = "Registry Adapter Display Name"
	live_agents[p_title].last_message = nil
	live_agents[p_title].state = "working"
	jobs.reconcile(fake_cx)
	-- Now session/new declares real model and finishes.
	live_agents[p_title].model = "envision/glm-5.3"
	live_agents[p_title].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-init-title",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_title].state = "idle"
	jobs.event(fake_cx, p_title, "done")
	local j_title = status_of("rev-init-title").tasks[1]
	assert(j_title.model_evidence_source == "host_snapshot", tostring(j_title.model_evidence_source))
	assert(j_title.host_init_model == "Registry Adapter Display Name", tostring(j_title.host_init_model))
	assert(j_title.fallback_used == false, "init registry echo must not trip fallback_used")
	assert(j_title.model_evidence_complete == false, "single-point host_snapshot cannot prove chain completeness")
	assert(type(j_title.model_evidence_gap) == "string" and j_title.model_evidence_gap ~= "")
	assert(j_title.delivery_status == "unverified", tostring(j_title.delivery_status))
	assert(#j_title.host_observed_models == 2, "raw observed snapshots must be preserved for audit")

	-- 8b. Adapter title NEVER replaced by a declared model -> unverified (never pass on title!).
	local r_never = launch_sync({
		job_id = "rev-title-only",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 未声明模型仅标题",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_never = r_never.results[1].pane
	live_agents[p_never].command = "tern acp synth-acp --prompt x"
	live_agents[p_never].title = "Registry Adapter Display Name"
	live_agents[p_never].model = "Registry Adapter Display Name"
	live_agents[p_never].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-title-only",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_never].state = "idle"
	jobs.event(fake_cx, p_never, "done")
	local j_never = status_of("rev-title-only").tasks[1]
	assert(j_never.actual_model == nil and j_never.model_evidence_complete == false)
	assert(j_never.delivery_status == "unverified", tostring(j_never.delivery_status))

	-- 8c. True mid-run switch to colliding model -> blocked (REVIEW_RUNTIME_MODEL_CONFLICT)!
	local r_col = launch_sync({
		job_id = "rev-mid-collide",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 途中撞模",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_col = r_col.results[1].pane
	live_agents[p_col].command = "tern acp synth-acp --prompt x"
	live_agents[p_col].title = "Registry Adapter Display Name"
	live_agents[p_col].model = "envision_xbpm/gpt-6.2-sol" -- real colliding model before output!
	live_agents[p_col].last_message = nil
	live_agents[p_col].state = "working"
	jobs.reconcile(fake_cx)
	live_agents[p_col].model = "envision/glm-5.3"
	live_agents[p_col].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-mid-collide",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_col].state = "idle"
	jobs.event(fake_cx, p_col, "done")
	local j_col = status_of("rev-mid-collide").tasks[1]
	assert(j_col.fallback_used == true and j_col.model_evidence_complete == false)
	assert(j_col.delivery_status == "review_blocked", tostring(j_col.delivery_status))
	assert(j_col.delivery.model_check.code == "REVIEW_RUNTIME_MODEL_CONFLICT")

	-- 8d. True mid-run switch to unknown model -> unverified!
	local r_unk = launch_sync({
		job_id = "rev-mid-unknown",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 途中未知模型",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_unk = r_unk.results[1].pane
	live_agents[p_unk].command = "tern acp synth-acp --prompt x"
	live_agents[p_unk].model = "auto"
	live_agents[p_unk].last_message = nil
	jobs.reconcile(fake_cx)
	live_agents[p_unk].model = "envision/glm-5.3"
	live_agents[p_unk].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-mid-unknown",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_unk].state = "idle"
	jobs.event(fake_cx, p_unk, "done")
	local j_unk = status_of("rev-mid-unknown").tasks[1]
	assert(j_unk.fallback_used == true and j_unk.model_evidence_complete == false)
	assert(j_unk.delivery_status == "unverified", tostring(j_unk.delivery_status))

	-- 8e. Manual hot switch during snapshot-only task -> unverified!
	local r_man = launch_sync({
		job_id = "rev-manual-switch",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 热手切",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_man = r_man.results[1].pane
	jobs.mark_manual_switch(p_man)
	live_agents[p_man].model = "envision/glm-5.3"
	live_agents[p_man].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-manual-switch",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_man].state = "idle"
	jobs.event(fake_cx, p_man, "done")
	local j_man = status_of("rev-manual-switch").tasks[1]
	assert(j_man.manual_model_switch == true and j_man.model_evidence_complete == false)
	assert(j_man.delivery_status == "unverified", tostring(j_man.delivery_status))

	-- 8f. runner_chain does NOT shadow a colliding non-init host_observed_models entry!
	local r_shd = launch_sync({
		job_id = "rev-shadow-col",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 runner_chain 与宿主观测撞模",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_shd = r_shd.results[1].pane
	live_agents[p_shd].command = "tern acp synth-acp --prompt x"
	live_agents[p_shd].title = "Registry Adapter Display Name"
	live_agents[p_shd].model = "envision_xbpm/gpt-6.2-sol"
	live_agents[p_shd].last_message = nil
	jobs.reconcile(fake_cx)
	live_agents[p_shd].model = "envision/glm-5.3"
	live_agents[p_shd].model_chain = { "envision/glm-5.3" }
	live_agents[p_shd].model_chain_complete = true
	live_agents[p_shd].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-shadow-col",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_shd].state = "idle"
	jobs.event(fake_cx, p_shd, "done")
	local j_shd = status_of("rev-shadow-col").tasks[1]
	assert(j_shd.delivery_status == "review_blocked", tostring(j_shd.delivery_status))
	assert(j_shd.delivery.model_check.code == "REVIEW_RUNTIME_MODEL_CONFLICT")

	-- 8g. runner_partial / model_evidence_gap stays unverified!
	local r_part = launch_sync({
		job_id = "rev-runner-gap",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 runner 部分证据",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_part = r_part.results[1].pane
	live_agents[p_part].model = "envision/glm-5.3"
	live_agents[p_part].model_chain = { "envision/glm-5.3" }
	live_agents[p_part].model_chain_complete = false
	live_agents[p_part].model_evidence_gap = "Pi 本轮有 1/2 条助手消息缺少 model 字段"
	live_agents[p_part].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-runner-gap",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_part].state = "idle"
	jobs.event(fake_cx, p_part, "done")
	local j_part = status_of("rev-runner-gap").tasks[1]
	assert(j_part.model_evidence_complete == false)
	assert(j_part.model_evidence_gap == "Pi 本轮有 1/2 条助手消息缺少 model 字段")
	assert(j_part.delivery_status == "unverified", tostring(j_part.delivery_status))

	-- 9. Receipt transient write failure retries via flush_receipt EVEN AFTER terminal task state cleared tr.pending,
	--    keeps the pane unsaved until saved, then releases pane and distinguishes stale_recorded toast wording!
	local r_rcpt = launch_sync({
		job_id = "rev-rcpt-retry",
		route_profile = "qualified",
		tasks = {
			{
				bot = "审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 回执暂态失败重试",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	local p_rcpt = r_rcpt.results[1].pane
	timers = {}
	fail_next_delivery = 1
	live_agents[p_rcpt].model = "envision/glm-5.3"
	live_agents[p_rcpt].model_chain = { "envision/glm-5.3" }
	live_agents[p_rcpt].model_chain_complete = true
	live_agents[p_rcpt].last_message = table.concat({
		"静态审查通过。",
		"```tern-delivery",
		serde.encode("json", {
			schema = "tern-delivery/v1",
			job_id = "rev-rcpt-retry",
			index = 1,
			version = "v2",
			status = "passed",
			check_type = "static_review",
			blockers = mark_array({
				{ id = "b1", severity = "medium", summary = "空值未校验", status = "resolved" },
				{ id = "b2", severity = "medium", summary = "错误未透传", status = "resolved" },
			}),
		}),
		"```",
	}, "\n")
	live_agents[p_rcpt].state = "idle"
	jobs.event(fake_cx, p_rcpt, "done")
	assert(saved_panes[p_rcpt] == false, "pane must stay unsaved while receipt write failed")
	assert(#timers == 1, "expected backoff retry timer for flush_receipt")
	-- Advance revision out-of-band before the retry fires so the retried receipt becomes stale_recorded!
	local stale_adv = process.exec("python3", { "-B", repo_dir .. "/lib/job_store.py", "delivery" }, {
		env = { HOME = tmp_home },
		stdio = {
			stdin = serde.encode("json", {
				job_id = "rev-rcpt-retry",
				index = 1,
				token = "tok-rev-rcpt-retry",
				expected_revision = 0,
				delivery = {
					status = "review_blocked",
					check_type = "static_review",
					version = "v2",
					receipt_id = "rcpt-advance-1",
					blockers = { { id = "b1", severity = "medium", summary = "并发阻塞", status = "open" } },
				},
			}),
		},
	})
	assert(stale_adv.ok, stale_adv.stderr)
	local toasts_before_retry = #toasts
	timers[1].cb()
	assert(saved_panes[p_rcpt] == true, "pane must be released after retried receipt is durably archived")
	local saw_stale_toast = false
	for ti = toasts_before_retry + 1, #toasts do
		if string.find(toasts[ti].title, "已归档（过期，未覆盖当前结论）", 1, true) then
			saw_stale_toast = true
		end
	end
	assert(saw_stale_toast, "expected stale_recorded toast to distinguish archive vs active")
	local j_rcpt = status_of("rev-rcpt-retry").tasks[1]
	assert(j_rcpt.delivery_status == "review_blocked", "stale retry must NOT overwrite newer blocked verdict")
	assert(j_rcpt.delivery_rev == 1)
	assert(#j_rcpt.delivery_history == 1 and j_rcpt.delivery_history[1].stale == true)

	-- 10. Pi branch observation reply_file NEVER marks model_chain complete (even if forged true).
	local pi_bot_dir = bots_root .. "/Pi审查Bot"
	fs.writeDir(pi_bot_dir)
	write_file(pi_bot_dir .. "/SOUL.md", "# Pi审查Bot\n")
	write_file(pi_bot_dir .. "/MEMORY.md", "# Memory\n")
	write_file(pi_bot_dir .. "/bot.json", serde.encode("json", {
		name = "Pi审查Bot",
		role = "代码审查",
		agent = "pi",
		model = "envision/glm-5.3",
		readOnly = true,
		mcps = {},
		fallbackAuto = false,
	}) .. "\n")
	local r_pi = launch_sync({
		job_id = "rev-pi-obs",
		tasks = {
			{
				bot = "Pi审查Bot",
				cwd = repo_fixture,
				prompt = "审查 v2 Pi 分支观测不得设完整",
				task_type = "review",
				version = "v2",
				require_hard_readonly = true,
				review_of = { job_id = "rework-v2", index = 1, version = "v2" },
			},
		},
	})
	assert(r_pi and r_pi.error == nil, tostring(r_pi and r_pi.error))
	local p_pi = r_pi.results[1].pane
	local pi_reply_path = jobs_root .. "/rev-pi-obs-pi-1.json"
	write_file(
		pi_reply_path,
		encode_json({
			reply = table.concat({
				"静态审查通过。",
				"```tern-delivery",
				encode_json({
					schema = "tern-delivery/v1",
					job_id = "rev-pi-obs",
					index = 1,
					version = "v2",
					status = "passed",
					check_type = "static_review",
					blockers = mark_array({}),
				}),
				"```",
			}, "\n"),
			model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_chain_complete = true,
			fallback_used = false,
		})
	)
	live_agents[p_pi].model = "envision/glm-5.3"
	live_agents[p_pi].state = "idle"
	jobs.event(fake_cx, p_pi, "done")
	local j_pi = status_of("rev-pi-obs").tasks[1]
	assert(j_pi.model_evidence_source == "pi_branch_observation", tostring(j_pi.model_evidence_source))
	assert(j_pi.model_evidence_complete == false, "Pi reply_file must never mark model evidence complete")
	assert(j_pi.delivery_status == "unverified", tostring(j_pi.delivery_status))

	-- 11. Cross-language parity (Python job_store.py vs Luau task_view.luau) on the EXACT SAME synthetic
	--     same-second dual-review + linked-verify JSON records on disk.
	local ts_tie = 1798700000
	local function put_job(jid: string, created_at: number, tasks_list: { any })
		write_file(
			jobs_root .. "/" .. jid .. ".json",
			encode_json({
				job_id = jid,
				token = "tok-" .. jid,
				window = "",
				dispatcher = "飞哥",
				created_at = created_at,
				updated_at = created_at,
				done = true,
				tasks = tasks_list,
			})
		)
	end
	put_job("impl-tie", ts_tie - 10, {
		{
			bot = "impl-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v1",
			updated_at = ts_tie - 10,
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	put_job("rev-tie-100", ts_tie, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_tie,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-tie", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 2,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v1",
				revision = 2,
				requires_runtime_test = true,
				runtime_test_done = false,
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-tie-100", index = 1 },
				blockers = mark_array({}),
				evidence = mark_array({}),
				recorded_at = ts_tie,
				receipt_id = "rcpt-e2e-tie-100",
			},
		},
	})
	put_job("rev-tie-200", ts_tie, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_tie,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-tie", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-tie-200", index = 1 },
				blockers = mark_array({}),
				evidence = mark_array({}),
				recorded_at = ts_tie,
				receipt_id = "rcpt-e2e-tie-200",
			},
		},
	})
	put_job("verify-tie-100", ts_tie, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_tie,
			read_only_intent = true,
			review_of = { job_id = "impl-tie", index = 1, version = "v1" },
			verify_of = { job_id = "rev-tie-100", index = 1, version = "v1", attempt = 2 },
			model = "envision/deepseek-v4",
			actual_model = "envision/deepseek-v4",
			model_chain = mark_array({ "envision/deepseek-v4" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "passed",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				requires_runtime_test = false,
				runtime_test_done = true,
				runtime_test_result = "passed",
				source = { kind = "bot", name = "qa-bot", role = "verify", job_id = "verify-tie-100", index = 1 },
				blockers = mark_array({}),
				evidence = mark_array({
					{ label = "旧轮次实测", ref = "verify-tie-100#1", path = "tests/v1.log" },
				}),
				recorded_at = ts_tie,
				receipt_id = "rcpt-e2e-ver-100",
			},
		},
	})
	put_job("verify-tie-200", ts_tie, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_tie,
			read_only_intent = true,
			review_of = { job_id = "impl-tie", index = 1, version = "v1" },
			verify_of = { job_id = "rev-tie-200", index = 1, version = "v1", attempt = 1 },
			model = "envision/deepseek-v4",
			actual_model = "envision/deepseek-v4",
			model_chain = mark_array({ "envision/deepseek-v4" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "passed",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				requires_runtime_test = false,
				runtime_test_done = true,
				runtime_test_result = "passed",
				source = { kind = "bot", name = "qa-bot", role = "verify", job_id = "verify-tie-200", index = 1 },
				blockers = mark_array({}),
				evidence = mark_array({
					{ label = "新轮次实测", ref = "verify-tie-200#1", path = "tests/v1-b.log" },
				}),
				recorded_at = ts_tie,
				receipt_id = "rcpt-e2e-ver-200",
			},
		},
	})

	local s_par = {}
	task_view.init(s_par)
	assert(task_view.refresh(s_par))
	for _, jid in { "rev-tie-100", "rev-tie-200", "verify-tie-100", "verify-tie-200" } do
		local py = status_of(jid).tasks[1]
		local lu = assert(task_view.locate(s_par, jid, 1))
		assert(
			(py.superseded == true) == (lu.superseded == true),
			jid .. " superseded mismatch: py=" .. tostring(py.superseded) .. " lu=" .. tostring(lu.superseded)
		)
		assert(
			py.superseded_by == lu.superseded_by,
			jid .. " superseded_by mismatch: py=" .. tostring(py.superseded_by) .. " lu=" .. tostring(lu.superseded_by)
		)
		assert(
			py.delivery_status == lu.delivery_status,
			jid
				.. " delivery_status mismatch: py="
				.. tostring(py.delivery_status)
				.. " lu="
				.. tostring(lu.delivery_status)
		)
	end
	assert(task_view.locate(s_par, "rev-tie-100", 1).superseded_by == "rev-tie-200:1")
	assert(task_view.locate(s_par, "verify-tie-100", 1).superseded_by == "rev-tie-200:1")
	assert(task_view.locate(s_par, "verify-tie-100", 1).delivery_status == "unverified")
	assert(task_view.locate(s_par, "verify-tie-200", 1).delivery_status == "passed")
	local tie_sum = task_view.board_summary(s_par, nil)
	for _, todo in tie_sum.todos do
		assert(
			todo.key ~= "rev-tie-100:1" and todo.key ~= "verify-tie-100:1" and todo.key ~= "verify-tie-200:1",
			"unexpected todo entry: " .. tostring(todo.key)
		)
	end

	-- 12. B1 cross-language parity on the exact same disk records:
	--     Case 1 (same-version re-review) keeps failed verify active; Case 2 (rework v2) propagates superseded!
	local ts_b1 = 1798701000
	put_job("impl-b1", ts_b1 - 20, {
		{
			bot = "impl-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v1",
			updated_at = ts_b1 - 20,
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	put_job("rev-b1-r1", ts_b1 - 10, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_b1 - 10,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-b1", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-b1-r1", index = 1 },
				blockers = mark_array({ { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "open" } }),
				evidence = mark_array({}),
				recorded_at = ts_b1 - 10,
				receipt_id = "rcpt-e2e-b1-r1",
			},
		},
	})
	put_job("verify-b1-fail", ts_b1 - 5, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_b1 - 5,
			read_only_intent = true,
			review_of = { job_id = "impl-b1", index = 1, version = "v1" },
			verify_of = { job_id = "rev-b1-r1", index = 1, version = "v1", attempt = 1 },
			model = "envision/deepseek-v4",
			actual_model = "envision/deepseek-v4",
			model_chain = mark_array({ "envision/deepseek-v4" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				requires_runtime_test = false,
				runtime_test_done = true,
				runtime_test_result = "failed",
				source = { kind = "bot", name = "qa-bot", role = "verify", job_id = "verify-b1-fail", index = 1 },
				blockers = mark_array({
					{ id = "vb1", severity = "medium", summary = "实测失败", status = "open" },
				}),
				evidence = mark_array({ { label = "失败日志", ref = "verify-b1-fail#1" } }),
				recorded_at = ts_b1 - 5,
				receipt_id = "rcpt-e2e-b1-vf",
			},
		},
	})
	put_job("rev-b1-r2", ts_b1, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_b1,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-b1", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-b1-r2", index = 1 },
				blockers = mark_array({
					{ id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_b1,
				receipt_id = "rcpt-e2e-b1-r2",
			},
		},
	})
	local s_b1 = {}
	task_view.init(s_b1)
	assert(task_view.refresh(s_b1))
	local py_vf1 = status_of("verify-b1-fail").tasks[1]
	local lu_vf1 = assert(task_view.locate(s_b1, "verify-b1-fail", 1))
	assert(
		py_vf1.superseded ~= true and lu_vf1.superseded ~= true,
		"Case 1 must keep failed verify active on both sides"
	)
	assert(py_vf1.delivery_status == "review_blocked" and lu_vf1.delivery_status == "review_blocked")
	local saw_vf1_todo = false
	for _, todo in task_view.board_summary(s_b1, nil).todos do
		if todo.key == "verify-b1-fail:1" then saw_vf1_todo = true end
	end
	assert(saw_vf1_todo, "Case 1 failed verify must stay in active board todos")

	-- Case 2: cross-version rework v2 + trusted review v2 propagates superseded on both sides!
	put_job("impl-b1-v2", ts_b1 + 10, {
		{
			bot = "impl-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v2",
			updated_at = ts_b1 + 10,
			rework_of = { job_id = "rev-b1-r1", index = 1, version = "v1" },
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	put_job("rev-b1-v2", ts_b1 + 20, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v2",
			updated_at = ts_b1 + 20,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-b1-v2", index = 1, version = "v2" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v2",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-b1-v2", index = 1 },
				blockers = mark_array({
					{ id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_b1 + 20,
				receipt_id = "rcpt-e2e-b1-v2",
			},
		},
	})
	assert(task_view.refresh(s_b1))
	local py_vf2 = status_of("verify-b1-fail").tasks[1]
	local lu_vf2 = assert(task_view.locate(s_b1, "verify-b1-fail", 1))
	assert(py_vf2.superseded == true and lu_vf2.superseded == true, "Case 2 must propagate superseded on both sides")
	assert(py_vf2.superseded_by == "rev-b1-v2:1" and lu_vf2.superseded_by == "rev-b1-v2:1")
	assert(py_vf2.delivery_status == "review_blocked" and lu_vf2.delivery_status == "review_blocked")
	for _, todo in task_view.board_summary(s_b1, nil).todos do
		assert(todo.key ~= "verify-b1-fail:1", "Case 2 superseded verify must leave active board todos")
	end

	-- 13. L-a / L-b / L-c: blocker ID sanitization, UTF-8 safe summary truncation,
	--     verify blocker propagation into review prompts, and cross-language direct-verify-rework parity.
	-- L-b: emoji (4-byte UTF-8), Chinese (3-byte UTF-8), and invalid UTF-8 byte boundary safety.
	local s_emoji = jobs._sanitize_blocker_summary(string.rep("😀", 40)) -- 40 chars, 160 bytes (> 144)
	assert(utf8.len(s_emoji) ~= nil, "emoji truncation must produce valid UTF-8")
	assert(#s_emoji <= 144, "emoji truncation must respect 144-byte cap, got " .. tostring(#s_emoji))
	assert(string.sub(s_emoji, -3) == "…", "truncated emoji summary must end with ellipsis")

	local zh48 = string.rep("中", 48) -- 48 chars, 144 bytes
	assert(jobs._sanitize_blocker_summary(zh48) == zh48, "exact 48 Chinese chars (144 bytes) must stay intact")

	local s_zh50 = jobs._sanitize_blocker_summary(string.rep("中", 50))
	assert(
		utf8.len(s_zh50) == 48 and string.sub(s_zh50, -3) == "…",
		"50 Chinese chars must truncate to 47 + ellipsis"
	)

	local s_mix = jobs._sanitize_blocker_summary(string.rep("中", 47) .. "😀") -- 48 chars, 145 bytes (> 144)
	assert(utf8.len(s_mix) == 48 and #s_mix == 144 and string.sub(s_mix, -3) == "…")

	local s_bad_utf8 = jobs._sanitize_blocker_summary(string.rep("a", 20) .. "\255" .. string.rep("b", 20))
	assert(utf8.len(s_bad_utf8) ~= nil, "invalid UTF-8 input must still produce valid UTF-8 output")

	local s_ctrl = jobs._sanitize_blocker_summary("  第一行\n\t第二行  ")
	assert(s_ctrl == "第一行 第二行", "control chars should collapse to space and trim, got: " .. s_ctrl)

	-- L-a + L-c on the exact same disk records:
	local ts_lc = 1798703000
	put_job("impl-lc", ts_lc - 20, {
		{
			bot = "impl-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v1",
			updated_at = ts_lc - 20,
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	put_job("rev-lc-r1", ts_lc - 10, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_lc - 10,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-lc", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				model_check = { status = "ok" },
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-lc-r1", index = 1 },
				blockers = mark_array({ { id = "r1b1", severity = "medium", summary = "旧阻塞", status = "open" } }),
				evidence = mark_array({}),
				recorded_at = ts_lc - 10,
				receipt_id = "rcpt-e2e-lc-r1",
			},
		},
	})
	put_job("verify-lc-fail", ts_lc - 5, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_lc - 5,
			read_only_intent = true,
			review_of = { job_id = "impl-lc", index = 1, version = "v1" },
			verify_of = { job_id = "rev-lc-r1", index = 1, version = "v1", attempt = 1 },
			model = "envision/deepseek-v4",
			actual_model = "envision/deepseek-v4",
			model_chain = mark_array({ "envision/deepseek-v4" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				requires_runtime_test = false,
				runtime_test_done = true,
				runtime_test_result = "failed",
				model_check = { status = "ok" },
				source = { kind = "bot", name = "qa-bot", role = "verify", job_id = "verify-lc-fail", index = 1 },
				blockers = mark_array({
					{ id = "vb1", severity = "medium", summary = "实测失败", status = "open" },
				}),
				evidence = mark_array({ { label = "失败日志", ref = "verify-lc-fail#1" } }),
				recorded_at = ts_lc - 5,
				receipt_id = "rcpt-e2e-lc-vf",
			},
		},
	})
	-- Legacy corrupt record with newline-injected blocker ID (must be skipped cleanly without crashing).
	put_job("verify-lc-badid", ts_lc - 4, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_lc - 4,
			read_only_intent = true,
			review_of = { job_id = "impl-lc", index = 1, version = "v1" },
			verify_of = { job_id = "rev-lc-r1", index = 1, version = "v1", attempt = 1 },
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				runtime_test_done = true,
				runtime_test_result = "failed",
				source = { kind = "bot", name = "qa-bot", role = "verify", job_id = "verify-lc-badid", index = 1 },
				blockers = mark_array({
					{ id = "bad\ninjected", severity = "high", summary = "注入尝试", status = "open" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_lc - 4,
			},
		},
	})
	-- Same-version Case 1 review resolves r1b1; verify-lc-fail's vb1 MUST remain in open blockers!
	put_job("rev-lc-r2", ts_lc, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_lc,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-lc", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				model_check = { status = "ok" },
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-lc-r2", index = 1 },
				blockers = mark_array({
					{ id = "r1b1", severity = "medium", summary = "旧阻塞", status = "resolved" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_lc,
				receipt_id = "rcpt-e2e-lc-r2",
			},
		},
	})
	-- A verify task attempting to mark vb1 resolved MUST NOT clear vb1 in prompt hints.
	put_job("verify-lc-try-resolve", ts_lc + 2, {
		{
			bot = "qa-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "verify",
			version = "v1",
			updated_at = ts_lc + 2,
			read_only_intent = true,
			review_of = { job_id = "impl-lc", index = 1, version = "v1" },
			verify_of = { job_id = "rev-lc-r2", index = 1, version = "v1", attempt = 1 },
			model = "envision/deepseek-v4",
			actual_model = "envision/deepseek-v4",
			model_chain = mark_array({ "envision/deepseek-v4" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "passed",
				check_type = "runtime_test",
				version = "v1",
				revision = 1,
				runtime_test_done = true,
				runtime_test_result = "passed",
				model_check = { status = "ok" },
				source = {
					kind = "bot",
					name = "qa-bot",
					role = "verify",
					job_id = "verify-lc-try-resolve",
					index = 1,
				},
				blockers = mark_array({
					{ id = "vb1", severity = "medium", summary = "实测失败", status = "resolved" },
				}),
				evidence = mark_array({ { label = "ok", ref = "verify-lc-try-resolve#1" } }),
				recorded_at = ts_lc + 2,
				receipt_id = "rcpt-e2e-lc-vtr",
			},
		},
	})

	local note_c1 = jobs._format_open_blockers_note({
		task_type = "review",
		cwd = repo_fixture,
		review_of = { job_id = "impl-lc", index = 1, version = "v1" },
	}, "rev-lc-next")
	assert(string.find(note_c1, "vb1", 1, true) ~= nil, "Case 1 review prompt must include failed verify blocker vb1")
	assert(string.find(note_c1, "r1b1", 1, true) == nil, "resolved r1b1 must not remain in prompt")
	assert(
		string.find(note_c1, "bad\ninjected", 1, true) == nil and string.find(note_c1, "注入尝试", 1, true) == nil
	)

	-- Direct rework targeting verify-lc-fail itself!
	put_job("impl-lc-v2", ts_lc + 10, {
		{
			bot = "impl-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v2",
			updated_at = ts_lc + 10,
			rework_of = { job_id = "verify-lc-fail", index = 1, version = "v1" },
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	local note_c2 = jobs._format_open_blockers_note({
		task_type = "review",
		cwd = repo_fixture,
		review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
	}, "rev-lc-v2")
	assert(string.find(note_c2, "vb1", 1, true) ~= nil, "Case 2 rework review prompt must include verify blocker vb1")
	assert(string.find(note_c2, "实测失败", 1, true) ~= nil)

	-- Untrusted re-review MUST NOT clear vb1 in prompt OR supersede verify-lc-fail on either side!
	put_job("rev-lc-unv", ts_lc + 12, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v2",
			updated_at = ts_lc + 12,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_evidence_source = "host_snapshot",
			model_evidence_complete = false,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v2",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				model_check = { status = "unverified" },
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-lc-unv", index = 1 },
				blockers = mark_array({
					{ id = "vb1", severity = "medium", summary = "实测失败", status = "resolved" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_lc + 12,
				receipt_id = "rcpt-e2e-lc-unv",
			},
		},
	})
	local s_lc = {}
	task_view.init(s_lc)
	assert(task_view.refresh(s_lc))
	local py_lc_unv = status_of("verify-lc-fail").tasks[1]
	local lu_lc_unv = assert(task_view.locate(s_lc, "verify-lc-fail", 1))
	assert(py_lc_unv.superseded ~= true and lu_lc_unv.superseded ~= true)
	assert(py_lc_unv.delivery_status == "review_blocked" and lu_lc_unv.delivery_status == "review_blocked")
	local note_after_unv = jobs._format_open_blockers_note({
		task_type = "review",
		cwd = repo_fixture,
		review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
	}, "rev-lc-v2")
	assert(string.find(note_after_unv, "vb1", 1, true) ~= nil, "untrusted review must not resolve vb1 in prompt")
	-- Legacy bad-id record does not crash Python status CLI.
	local py_badid = status_of("verify-lc-badid").tasks[1]
	assert(py_badid.delivery_status == "review_blocked")

	-- Trusted re-review resolving vb1 supersedes verify-lc-fail on BOTH Python and Luau!
	put_job("rev-lc-v2", ts_lc + 20, {
		{
			bot = "rev-bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v2",
			updated_at = ts_lc + 20,
			read_only_intent = true,
			requires_runtime_test = true,
			review_of = { job_id = "impl-lc-v2", index = 1, version = "v2" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "pending_verification",
				check_type = "static_review",
				version = "v2",
				revision = 1,
				requires_runtime_test = true,
				runtime_test_done = false,
				model_check = { status = "ok" },
				source = { kind = "bot", name = "rev-bot", role = "review", job_id = "rev-lc-v2", index = 1 },
				blockers = mark_array({
					{ id = "vb1", severity = "medium", summary = "实测失败", status = "resolved" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_lc + 20,
				receipt_id = "rcpt-e2e-lc-v2",
			},
		},
	})
	assert(task_view.refresh(s_lc))
	local py_lc_ok = status_of("verify-lc-fail").tasks[1]
	local lu_lc_ok = assert(task_view.locate(s_lc, "verify-lc-fail", 1))
	assert(py_lc_ok.superseded == true and lu_lc_ok.superseded == true)
	assert(py_lc_ok.superseded_by == "rev-lc-v2:1" and lu_lc_ok.superseded_by == "rev-lc-v2:1")
	assert(py_lc_ok.delivery_status == "review_blocked" and lu_lc_ok.delivery_status == "review_blocked")
	assert(py_lc_ok.delivery.verify_check.code == "VERIFY_REVIEW_SUPERSEDED")
	for _, todo in task_view.board_summary(s_lc, nil).todos do
		assert(todo.key ~= "verify-lc-fail:1", "superseded verify-lc-fail must leave active board todos")
	end

	-- 14. Regression: raw text pre-filter + async tern.timer batch slicing for review dispatch.
	--     Proves: (a) 150 unrelated job JSONs skip json.decode; (b) async scan batches stay <= 10 files,
	--     pass fresh timer cx to start/sync/ack, collect Case 1 + Case 2 open blockers, and do not delay
	--     non-review tasks in the same batch; (c) mid-scan window/alive/nil-cx/error invalidation fails
	--     safely without stalling queued or starting a pane (even if a timer fires twice).
	local ts_s14 = 1798705000
	-- Case 2 source review (blocked) referenced by impl-s14-v2.rework_of
	put_job("rev-s14-old", ts_s14 - 30, {
		{
			bot = "审查Bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v1",
			updated_at = ts_s14 - 30,
			read_only_intent = true,
			review_of = { job_id = "impl-s14-v1", index = 1, version = "v1" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "static_review",
				version = "v1",
				revision = 1,
				model_check = { status = "ok" },
				source = { kind = "bot", name = "审查Bot", role = "review", job_id = "rev-s14-old", index = 1 },
				blockers = mark_array({
					{ id = "s14c2", severity = "high", summary = "Case2旧阻塞", status = "open" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_s14 - 30,
				receipt_id = "rcpt-s14-old",
			},
		},
	})
	-- Target impl job that reworks rev-s14-old
	put_job("impl-s14-v2", ts_s14 - 20, {
		{
			bot = "实现Bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "implement",
			version = "v2",
			updated_at = ts_s14 - 20,
			rework_of = { job_id = "rev-s14-old", index = 1, version = "v1" },
			model = "envision/gpt-6.2-sol",
			actual_model = "envision/gpt-6.2-sol",
			model_chain = mark_array({ "envision/gpt-6.2-sol" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 0,
		},
	})
	-- Case 1 review of impl-s14-v2 (blocked)
	put_job("rev-s14-c1", ts_s14 - 10, {
		{
			bot = "审查Bot",
			agent = "omp",
			cwd = repo_fixture,
			state = "succeeded",
			done = true,
			task_type = "review",
			version = "v2",
			updated_at = ts_s14 - 10,
			read_only_intent = true,
			review_of = { job_id = "impl-s14-v2", index = 1, version = "v2" },
			model = "envision/glm-5.3",
			actual_model = "envision/glm-5.3",
			model_chain = mark_array({ "envision/glm-5.3" }),
			model_evidence_source = "runner_chain",
			model_evidence_complete = true,
			delivery_rev = 1,
			delivery = {
				status = "review_blocked",
				check_type = "static_review",
				version = "v2",
				revision = 1,
				model_check = { status = "ok" },
				source = { kind = "bot", name = "审查Bot", role = "review", job_id = "rev-s14-c1", index = 1 },
				blockers = mark_array({
					{ id = "s14c1", severity = "medium", summary = "Case1阻塞", status = "open" },
				}),
				evidence = mark_array({}),
				recorded_at = ts_s14 - 10,
				receipt_id = "rcpt-s14-c1",
			},
		},
	})
	-- Seed 150 unrelated job JSONs (including unicode/escape-heavy unrelated payloads).
	for u = 1, 150 do
		local ujid = string.format("unrelated-s14-%03d", u)
		put_job(ujid, ts_s14 - 1000 + u, {
			{
				bot = "实现Bot",
				agent = "omp",
				cwd = repo_fixture,
				state = "succeeded",
				done = true,
				task_type = "chat",
				version = "v1",
				updated_at = ts_s14 - 1000 + u,
				summary = '无关任务 \\n "quoted" 中文 😀 ' .. tostring(u),
			},
		})
	end

	-- 14a. Sync pre-filter skips all 150 unrelated JSONs while preserving Case 1 + Case 2 results.
	local sync_reads = 0
	local sync_decodes = 0
	local sync_unrelated_decodes = 0
	fs_read_hook = function(path)
		if string.find(path, jobs_root .. "/", 1, true) == 1 then
			sync_reads += 1
		end
	end
	json_decode_hook = function(raw_json)
		sync_decodes += 1
		if string.find(raw_json, '"job_id":"unrelated-s14-', 1, true) ~= nil then
			sync_unrelated_decodes += 1
		end
	end
	local note_s14 = jobs._format_open_blockers_note({
		task_type = "review",
		cwd = repo_fixture,
		review_of = { job_id = "impl-s14-v2", index = 1, version = "v2" },
	}, "rev-s14-sync")
	fs_read_hook = nil
	json_decode_hook = nil
	assert(sync_reads >= 150, "expected scan to inspect 150+ job files, got " .. tostring(sync_reads))
	assert(
		sync_unrelated_decodes == 0,
		"pre-filter must skip ALL unrelated JSON decodes; got " .. tostring(sync_unrelated_decodes)
	)
	assert(
		sync_decodes <= 5,
		"pre-filter must skip unrelated JSON decodes; got decode_count=" .. tostring(sync_decodes)
	)
	assert(string.find(note_s14, "s14c1", 1, true) ~= nil, "pre-filter must retain Case 1 blocker s14c1")
	assert(string.find(note_s14, "s14c2", 1, true) ~= nil, "pre-filter must retain Case 2 blocker s14c2")

	-- Non-[%w_-] job_id safety fallback still decodes without silently dropping (never panics).
	local fallback_decodes = 0
	json_decode_hook = function(_s)
		fallback_decodes += 1
	end
	jobs._collect_open_blockers_for_review({
		task_type = "review",
		cwd = repo_fixture,
		review_of = { job_id = "weird\\id", index = 1, version = "v1" },
	}, "rev-s14-weird")
	json_decode_hook = nil
	assert(fallback_decodes >= 150, "non-[%w_-] job_id must safely fall back to decoding")

	-- 14b. Async batch slicing in jobs.launch: <= 10 eligible JSON reads per batch, fresh timer cx used,
	--      Case 1 + Case 2 injected into review prompt, and non-review sibling starts with zero timer delay.
	timers = {}
	local batch_reads = 0
	local max_batch_reads = 0
	local batch_unrelated_decodes = 0
	local timer_batches = 0
	local last_timer_cx: any = nil
	local rev_start_cx: any = nil
	local rev_start_pane: number? = nil
	local impl_started_before_timer = false
	local synced_cxs: { any } = {}
	fs_read_hook = function(path)
		if
			string.find(path, jobs_root .. "/", 1, true) == 1
			and string.match(path, "%.json$") ~= nil
			and string.match(path, "%-pi%-%d+%.json$") == nil
		then
			batch_reads += 1
		end
	end
	json_decode_hook = function(raw_json)
		if string.find(raw_json, '"job_id":"unrelated-s14-', 1, true) ~= nil then
			batch_unrelated_decodes += 1
		end
	end
	start_hook = function(start_cx, task_item, pane)
		if task_item.task_type == "review" then
			rev_start_cx = start_cx
			rev_start_pane = pane
		elseif task_item.task_type == "implement" then
			impl_started_before_timer = (timer_batches == 0)
		end
	end
	sync_hook = function(sync_cx) table.insert(synced_cxs, sync_cx) end

	local got_s14: any = nil
	local got_s14_cx: any = nil
	jobs.launch(
		fake_cx,
		{
			job_id = "rev-s14-async",
			route_profile = "qualified",
			tasks = {
				{
					bot = "审查Bot",
					cwd = repo_fixture,
					prompt = "分批异步审查 impl-s14-v2",
					task_type = "review",
					version = "v2",
					require_hard_readonly = true,
					review_of = { job_id = "impl-s14-v2", index = 1, version = "v2" },
				},
				{
					bot = "实现Bot",
					cwd = repo_fixture,
					prompt = "同批无需扫描的非审查任务",
					task_type = "implement",
					version = "v1",
				},
			},
		},
		"本机用户",
		"tok-rev-s14-async",
		function() return true end,
		function(res, ack_cx)
			got_s14 = res
			got_s14_cx = ack_cx
			return true
		end
	)
	-- Note: batch 1 runs inside store('create'), which also performs jobs.lookup x2 (<= 1 + 1 + 10 reads).
	assert(batch_reads <= 13, "batch 1 inside store('create') must stay bounded, got " .. tostring(batch_reads))
	assert(impl_started_before_timer, "non-review sibling must start immediately without waiting for scan timers")
	assert(#timers == 1, "large .jobs/ dir must schedule async tern.timer continuation")
	assert(got_s14 == nil, "review task must not respond before async scan finishes")
	while got_s14 == nil and #timers > 0 do
		batch_reads = 0
		timer_batches += 1
		assert(timer_batches <= 40, "async scan exceeded expected batch count")
		local entry = table.remove(timers, 1)
		local fresh_tcx = make_cx("win-1")
		last_timer_cx = fresh_tcx
		entry.cb(fresh_tcx)
		if batch_reads > max_batch_reads then max_batch_reads = batch_reads end
		if got_s14 == nil then
			-- Every intermediate timer batch must read strictly <= 10 eligible job JSON files.
			assert(batch_reads <= 10, "intermediate timer batch exceeded 10-file cap: " .. tostring(batch_reads))
		end
	end
	fs_read_hook = nil
	json_decode_hook = nil
	start_hook = nil
	sync_hook = nil

	assert(got_s14 and got_s14.error == nil, "async review batch failed: " .. tostring(got_s14 and got_s14.error))
	assert(timer_batches >= 10, "expected >= 10 timer batches for 150+ files, got " .. tostring(timer_batches))
	assert(max_batch_reads <= 13, "max timer batch reads exceeded bound: " .. tostring(max_batch_reads))
	assert(
		batch_unrelated_decodes == 0,
		"async scan must skip ALL unrelated JSON decodes; got " .. tostring(batch_unrelated_decodes)
	)
	assert(rev_start_cx == last_timer_cx, "ctx.start must receive the latest fresh timer cx, never stale create cx")
	assert(rev_start_cx ~= fake_cx, "ctx.start must not receive stale launch cx")
	assert(got_s14_cx ~= nil and got_s14_cx ~= fake_cx, "respond must receive fresh await cx")
	assert(synced_cxs[#synced_cxs] == last_timer_cx, "ctx.sync after timer finish must use latest fresh timer cx")
	assert(rev_start_pane ~= nil)
	assert(string.find(launched_prompts[rev_start_pane], "s14c1", 1, true) ~= nil)
	assert(string.find(launched_prompts[rev_start_pane], "s14c2", 1, true) ~= nil)
	local s14_status = status_of("rev-s14-async")
	assert(s14_status.tasks[1].state == "working" and s14_status.tasks[2].state == "working")

	-- 14c. Mid-scan invalidation cases: window change, alive()=false, nil timer cx, and read exception.
	--      Every case must NOT start a pane, must NOT stay queued, must ack, and ignore duplicate timer fires.
	local invalidation_cases = {
		{ name = "win_change", next_cx = function() return make_cx("win-other") end, alive_after = true },
		{ name = "alive_false", next_cx = function() return make_cx("win-1") end, alive_after = false },
		{ name = "nil_cx", next_cx = function() return nil end, alive_after = true },
	}
	for _, case in invalidation_cases do
		timers = {}
		local panes_before = pane_seq
		local alive_flag = true
		local got_inv: any = nil
		local inv_jid = "rev-s14-" .. string.gsub(case.name, "_", "-")
		jobs.launch(
			fake_cx,
			{
				job_id = inv_jid,
				route_profile = "qualified",
				tasks = {
					{
						bot = "审查Bot",
						cwd = repo_fixture,
						prompt = "中途失效测试 " .. case.name,
						task_type = "review",
						version = "v2",
						require_hard_readonly = true,
						review_of = { job_id = "impl-s14-v2", index = 1, version = "v2" },
					},
				},
			},
			"本机用户",
			"tok-" .. inv_jid,
			function() return alive_flag end,
			function(res)
				got_inv = res
				return true
			end
		)
		assert(#timers == 1, case.name .. " should schedule timer continuation")
		local saved_cb = table.remove(timers, 1).cb
		alive_flag = case.alive_after
		saved_cb(case.next_cx())
		-- Fire the same timer callback a second time to verify idempotency.
		saved_cb(make_cx("win-1"))
		assert(pane_seq == panes_before, case.name .. " must NOT start any pane")
		assert(got_inv ~= nil, case.name .. " must ack and not hang")
		local st_inv = status_of(inv_jid).tasks[1]
		assert(st_inv.state == "failed", case.name .. " must not stay queued, got " .. tostring(st_inv.state))
		assert(st_inv.done == true and st_inv.can_retry == true and st_inv.pane == nil)
	end

	-- Exception during timer scheduling cleanly closes out instead of leaving queued.
	do
		timers = {}
		local panes_before = pane_seq
		timer_hook = function() error("synthetic timer failure") end
		local got_err: any = nil
		jobs.launch(
			fake_cx,
			{
				job_id = "rev-s14-timer-err",
				route_profile = "qualified",
				tasks = {
					{
						bot = "审查Bot",
						cwd = repo_fixture,
						prompt = "调度异常测试",
						task_type = "review",
						version = "v2",
						require_hard_readonly = true,
						review_of = { job_id = "impl-s14-v2", index = 1, version = "v2" },
					},
				},
			},
			"本机用户",
			"tok-rev-s14-timer-err",
			function() return true end,
			function(res)
				got_err = res
				return true
			end
		)
		timer_hook = nil
		assert(pane_seq == panes_before, "timer failure must NOT start any pane")
		assert(got_err ~= nil, "timer failure must ack")
		local st_err = status_of("rev-s14-timer-err").tasks[1]
		assert(st_err.state == "failed" and st_err.done == true and st_err.can_retry == true and st_err.pane == nil)
	end
end)

cleanup()
assert(ok_all, tostring(err_all))
print(
	"PASS p0_delivery_e2e_test: block -> one-off route -> 2 blockers -> rework v2 -> re-review pending_verification -> superseded"
)
