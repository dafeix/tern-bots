--!strict
-- Read-only task-center presentation. Page mounting, timers and window actions stay with the host.
local tf = require("../lib/textfield")
local view = require("../lib/task_view")
local matters = require("../lib/matters")
local ui_kit = require("../lib/ui_kit")
local ui = tern.ui

local M = {}

local function btn(label: string, action: string?, opts: any?): any
	opts = opts or {}
	local kids = {}
	if opts.icon then table.insert(kids, ui.node("icon", { name = opts.icon })) end
	if label ~= "" then table.insert(kids, ui.el("span", { class = "tb-btn-label", text = label })) end
	return ui.el("button", {
		key = opts.key,
		class = "tb-btn sm" .. (if opts.variant then " " .. opts.variant else "") .. (if opts.selected
			then " on"
			else ""),
		title = opts.title or label,
		aria = opts.aria or opts.title,
		actions = if opts.disabled then nil else { click = action, menu = opts.menu },
	}, kids)
end

local function note(text: string, class: string?): any
	return ui.el("div", { class = "tb-note tb-wrap" .. (if class then " " .. class else ""), text = text })
end

local filter_specs = {
	{ kind = "project", label = "项目", icon = "folder" },
	{ kind = "dispatcher", label = "派单人", icon = "person" },
	{ kind = "bot", label = "Bot", icon = "bot" },
	{
		kind = "state",
		label = "状态",
		icon = "filter",
		values = { "queued", "working", "waiting_input", "failed", "timeout", "lost", "succeeded", "unknown" },
	},
	{ kind = "time", label = "时间", icon = "clock", values = { "day", "week" } },
	{ kind = "archive", label = "记录", icon = "archive", values = { "active", "archived" } },
}
local labels: any = { day = "近一天", week = "近一周", active = "未归档", archived = "已归档" }

local function filter_label(kind: string, value: string): string
	if value == "all" then return "全部" end
	if kind == "state" then return view.state_label(value) end
	if kind == "time" or kind == "archive" then return labels[value] end
	return value
end

local function has_active_filters(d: any): boolean
	local f = d.filters
	return f.project ~= "all"
		or f.dispatcher ~= "all"
		or f.bot ~= "all"
		or f.state ~= "all"
		or f.time ~= "all"
		or f.archive ~= "active"
end

local function state_facets(d: any): any
	local counts = view.facet_counts(d)
	local function facet(label: string, value: string, count: number, tone: string?): any
		local active = d.filters.state == value
		local cls = "tb-facet"
			.. (if active then " on" else "")
			.. (if tone and count > 0 and not active then " " .. tone else "")
		return ui.el("button", {
			key = "facet:" .. value,
			class = cls,
			title = "快捷筛选：" .. label,
			actions = { click = "task-filter-state=" .. value },
		}, { ui.el("span", { text = label .. " " .. tostring(count) }) })
	end
	local facet_kids: { any } = {
		facet("全部", "all", counts.all, nil),
		facet("运行中", "working", counts.working, "live"),
	}
	if counts.waiting_input > 0 or d.filters.state == "waiting_input" then
		table.insert(facet_kids, facet("待确认", "waiting_input", counts.waiting_input, "warn"))
	end
	table.insert(facet_kids, facet("失败", "failed", counts.failed, "err"))
	table.insert(facet_kids, facet("超时", "timeout", counts.timeout, "warn"))
	table.insert(facet_kids, facet("失联", "lost", counts.lost, "warn"))
	if has_active_filters(d) then
		table.insert(
			facet_kids,
			ui.el("button", {
				key = "facet-clear",
				class = "tb-facet",
				title = "快捷清除筛选",
				actions = { click = "task-filter-clear" },
			}, { ui.el("span", { text = "清除筛选" }) })
		)
	end
	return ui.el("div", { key = "task-facets", class = "tb-facets" }, facet_kids)
end

local function filters(d: any): (any, any?)
	local children, picker = {}, nil
	for _, spec: any in filter_specs do
		local kind = spec.kind
		local current = d.filters[kind]
		local open = d.open_filter == kind
		local values = spec.values
		if not values then
			values = {}
			for value in d.options[kind] do
				table.insert(values, value)
			end
			table.sort(values)
		end
		local items = { { id = "task-filter-" .. kind .. "=all", label = "全部" } }
		for _, value in values do
			table.insert(items, { id = "task-filter-" .. kind .. "=" .. value, label = filter_label(kind, value) })
		end
		local shown = filter_label(kind, current)
		if kind == "project" then shown = shown:match("([^/]+)/?$") or shown end
		local toggle = "task-picker=" .. kind
		table.insert(
			children,
			btn(spec.label .. "：" .. shown .. " ▾", toggle, {
				icon = spec.icon,
				menu = items,
				key = kind,
				title = "按" .. spec.label .. "筛选",
				selected = open or current ~= (if kind == "archive" then "active" else "all"),
			})
		)
		if open then
			local choices = {}
			for _, item in items do
				local selected = item.id == "task-filter-" .. kind .. "=" .. current
				local text = item.label
				if kind == "project" then text = text:match("([^/]+)/?$") or text end
				table.insert(
					choices,
					btn(
						text,
						item.id,
						{ title = item.label, selected = selected, icon = if selected then "check" else nil }
					)
				)
			end
			picker = ui.node(
				"scroll",
				{ key = "pick-" .. kind, role = "tern-bots.tasks.filter", gap = "sm", grow = 1 },
				choices
			)
		end
	end
	table.insert(
		children,
		btn("清除筛选", "task-filter-clear", { title = "恢复默认：未归档的全部任务" })
	)
	return ui.el("div", { key = "filters", class = "tb-toolbar tb-wrap" }, children), picker
end

local function delivery_tone(status: string?): string
	if status == "review_blocked" then return "err" end
	if status == "passed" then return "ok" end
	if
		status == "pending_verification"
		or status == "pending_confirm"
		or status == "pending_review"
		or status == "unverified"
	then
		return "warn"
	end
	return "info"
end

local function state_dot_tone(state: string, d_tone: string): string
	if state == "working" then return "live" end
	if state == "failed" or d_tone == "err" then return "err" end
	if state == "waiting_input" or state == "timeout" or state == "lost" then return "warn" end
	if state == "succeeded" and (d_tone == "ok" or d_tone == "warn") then return d_tone end
	return "info"
end

local function task_row(row: any, checked: any): any
	local state = view.state_label(row.state)
	local d_label = row.delivery_label or view.delivery_label(row.delivery_status)
	local d_tone = delivery_tone(row.delivery_status)
	local dot_tone = state_dot_tone(row.state, d_tone)
	local project = view.project(row)
	local project_name = if project then project:match("([^/]+)/?$") or project else "项目未知"
	local bot_project = row.bot .. " · " .. project_name
	local summary = row.bot .. " · " .. state .. " · " .. project_name
	local duration = view.duration(row.started_at, if row.done then row.updated_at else os.time())
	local meta = view.stamp(row.started_at)
		.. " · "
		.. duration
		.. " · "
		.. (if row.actual_model then "实际 " .. row.actual_model else "配置 " .. row.model)
		.. (if row.version then " · v:" .. row.version else "")
		.. " · "
		.. row.job_id
		.. " ("
		.. row.job.completed
		.. "/"
		.. #row.job.rows
		.. ")"
	local raw_text = view.row_text(row)
	local title_text = raw_text
	if #title_text > 160 then
		local cut = utf8.offset(title_text, 0, 161)
		title_text = title_text:sub(1, (cut or 161) - 1) .. "…"
	end
	local title = summary .. " · " .. d_label .. "\n" .. meta .. "\n" .. title_text
	local line2 = duration .. " · " .. view.one_line(raw_text, 160)
	local selected = checked and checked[row.key]
	local selectable = checked and row.eligible
	local action = if selectable then "task-check=" .. row.key elseif not checked then "task-detail=" .. row.key else nil
	local hint = if not checked
		then "查看任务详情"
		elseif not selectable then "不可归档"
		elseif selected then "取消勾选"
		else "勾选"
	local head_kids: { any } = {}
	if checked then
		table.insert(
			head_kids,
			ui.el("span", {
				class = "tb-task-row-check",
				text = if not selectable then "—" elseif selected then "☑" else "☐",
			})
		)
	end
	table.insert(head_kids, ui.el("span", { class = "tb-task-dot " .. dot_tone }))
	table.insert(head_kids, ui.el("span", { class = "tb-task-row-title", text = bot_project }))
	table.insert(head_kids, ui.el("span", { class = "tb-badge tb-delivery-badge " .. d_tone, text = d_label }))
	table.insert(
		head_kids,
		ui.el("span", {
			class = "tb-note tb-task-row-seq",
			text = "#" .. tostring(row.index) .. (if row.archived then " · 已归档" else ""),
		})
	)
	return ui.el("div", { key = row.key, class = "tb-list-item" }, {
		ui.el("div", {
			class = "tb-task-card tb-task-row-compact"
				.. (if selected then " checked" elseif not action then " unavailable" else ""),
			title = if checked then hint .. "：" .. title else title,
			aria = row.bot .. "，" .. state .. "，" .. d_label .. "，" .. hint,
			actions = if action then { click = action } else nil,
		}, {
			ui.el("div", { class = "tb-task-row-top" }, head_kids),
			ui.el("div", { class = "tb-note tb-task-row-sub", text = line2 }),
		}),
	})
end

local function retry_editor(d: any): any
	if not d.retry_target then return nil end
	local fields = {
		ui.el("span", { class = "tb-label", text = "本次重试的新指令（必填）" }),
		note("不会读取或重发原指令。提交后将创建关联旧任务的新任务，不重复成功项。"),
		ui.node("editor", {
			key = "task-retry-prompt",
			text = d.retry_prompt.text,
			cursor = tf.utf16(d.retry_prompt),
			maxLines = 6,
			placeholder = "说明要修正的内容、范围和验收条件…",
		}),
		ui.el("div", { class = "tb-foot" }, {
			btn("取消重试", "task-retry-cancel"),
			btn("确认并提交新任务", "task-retry-submit", { icon = "send" }),
		}),
	}
	if d.fallback_model then
		table.insert(
			fields,
			3,
			btn(
				(if d.use_fallback then "已选备用：" else "改用备用：") .. d.fallback_model,
				"task-use-fallback",
				{ selected = d.use_fallback }
			)
		)
	end
	return ui.el("div", { key = "retry", class = "tb-field" }, fields)
end

local function matter_tone(status: string?): string
	if status == "blocked" then return "err" end
	if status == "passed" then return "ok" end
	if status == "pending" or status == "pending_verification" or status == "unverified" or status == "in_progress" then
		return "warn"
	end
	return "info"
end

local function matter_inline_forms(d: any, row: any?): any
	local ms = d.matters
	if not ms then return nil end
	if ms.creating_for and (not row or ms.creating_for.job_id == row.job_id and ms.creating_for.index == row.index) then
		local field = ms.create_title or tf.new("")
		local proj_label = ms.creating_for.project or "请先在项目筛选中选择绝对路径"
		return ui.el("div", { key = "matter-create-box", class = "tb-field tb-matter-box" }, {
			ui.el("span", { class = "tb-label", text = "新建事项" }),
			note("项目（完整路径）：" .. proj_label),
			ui.node("input", {
				key = "matter-create-title",
				text = field.text,
				cursor = tf.utf16(field),
				placeholder = "输入事项标题…",
			}),
			ui.el("div", { class = "tb-toolbar" }, {
				btn("取消", "matter-join-cancel"),
				btn("创建事项", "matter-create-submit", { icon = "check" }),
			}),
		})
	end
	if row and ms.picker_for == row.key then
		local row_proj = matters.norm_project(row.cwd)
		local choices: { any } = {}
		for _, m in (ms.items or {}) do
			if not m.corrupt and m.archived ~= true and m.project == row_proj then
				table.insert(
					choices,
					btn(m.title .. "（" .. m.id .. "）", "matter-join-pick=" .. m.id, {
						title = "将任务加入事项：" .. m.project,
					})
				)
			end
		end
		if #choices == 0 then
			table.insert(choices, note("当前项目暂无可加入的未归档事项，请先新建事项。"))
		end
		table.insert(choices, btn("取消", "matter-join-cancel"))
		return ui.el("div", { key = "matter-join-box", class = "tb-field tb-matter-box" }, {
			ui.el("span", { class = "tb-label", text = "加入同项目事项" }),
			ui.el("div", { class = "tb-toolbar tb-wrap" }, choices),
		})
	end
	return nil
end

local function matter_row(m: any, all_items: { any }): any
	local tone = matter_tone(m.status)
	local s_label = m.status_label or matters.status_label(m.status)
	local proj_disp = matters.project_display(m.project, all_items)
	local meta_parts: { string } = {
		proj_disp,
		m.id,
	}
	if m.current_round and m.current_round > 0 then
		table.insert(meta_parts, "第 " .. tostring(m.current_round) .. " 轮")
	end
	if m.current_version then table.insert(meta_parts, "v:" .. m.current_version) end
	if m.next_owner then table.insert(meta_parts, "下一责任人：" .. m.next_owner) end
	local b_count = if type(m.blockers) == "table" then #m.blockers else 0
	if b_count > 0 then table.insert(meta_parts, "阻塞 " .. tostring(b_count)) end
	if m.archived then table.insert(meta_parts, "已归档") end
	local extra_line = if m.corrupt
		then (m.error or "事项文件损坏，已标为未判定")
		elseif type(m.goals) == "table" and #m.goals > 0 then m.goals[1]
		else ("关联任务 " .. tostring(#(m.tasks or {})) .. " 项")
	return ui.el("div", { key = "matter:" .. m.id, class = "tb-list-item" }, {
		ui.el("div", {
			class = "tb-task-card tb-matter-card",
			title = m.title .. "\n" .. (m.project or "项目未知") .. "\n" .. extra_line,
			aria = m.title .. "，" .. s_label,
			actions = { click = "matter-select=" .. m.id },
		}, {
			ui.el("div", { class = "tb-wrap tb-task-head" }, {
				ui.el("span", { text = m.title }),
				ui.el("span", { class = "tb-badge tb-delivery-badge " .. tone, text = s_label }),
			}),
			ui.el("div", { class = "tb-note tb-wrap", text = table.concat(meta_parts, " · ") }),
			ui.el("div", { class = "tb-note tb-wrap", text = extra_line }),
		}),
	})
end

local function matter_details(d: any, m: any): (any, any)
	local tone = matter_tone(m.status)
	local s_label = m.status_label or matters.status_label(m.status)
	local head = ui.el("div", { key = "matter-detail-head", class = "tb-task-detail-head" }, {
		ui.el("span", {
			class = "tb-label tb-task-detail-title",
			text = m.title,
			title = m.title,
		}),
		ui.el("span", { class = "tb-badge tb-delivery-badge " .. tone, text = s_label }),
		btn("", "matter-close-detail", { icon = "x", variant = "ghost", title = "关闭事项详情" }),
	})
	local kids: { any } = {}
	if m.corrupt then
		table.insert(
			kids,
			ui_kit.banner(ui, "error", {
				key = "matter-corrupt",
				wrap = true,
				text = "该事项文件损坏，已标为未判定：" .. tostring(m.error or "未知错误"),
			})
		)
		return head,
			ui.node("scroll", { key = "matter-detail", role = "tern-bots.matters.detail", gap = "sm", grow = 1 }, kids)
	end
	if m.has_conflict then
		table.insert(
			kids,
			ui_kit.banner(ui, "error", {
				key = "matter-conflict",
				wrap = true,
				text = "存在任务归属冲突，该事项状态已置为未判定，请先核查并解除冲突。",
			})
		)
	end
	local meta_lines = {
		"ID：" .. m.id .. " · Schema v" .. tostring(m.version or 1),
		"项目（完整路径）：" .. tostring(m.project or "未知"),
		"负责人：" .. tostring(m.owner or "未指定"),
		"下一责任人：" .. tostring(m.next_owner or "未指定"),
		"当前轮次：" .. (if m.current_round and m.current_round > 0
			then "第 " .. tostring(m.current_round) .. " 轮"
			else "无") .. (if m.current_version then " · 版本 " .. m.current_version else ""),
		"状态：" .. s_label .. (if m.archived then " · 已归档（记录与交付物均保留）" else ""),
	}
	table.insert(kids, note(table.concat(meta_lines, "\n")))

	local actions: { any } = {
		btn("项目当前 Diff", "matter-open-diff=" .. m.id, {
			icon = "git",
			disabled = not m.project,
			title = "打开项目当前 Git Diff：" .. tostring(m.project or ""),
		}),
	}
	if m.archived then
		table.insert(actions, btn("恢复事项", "matter-restore=" .. m.id, { icon = "redo" }))
	else
		table.insert(actions, btn("归档事项", "matter-archive=" .. m.id, { icon = "archive" }))
	end
	table.insert(kids, ui.el("div", { class = "tb-toolbar tb-wrap" }, actions))

	table.insert(kids, ui.el("span", { class = "tb-label", text = "目标" }))
	if #(m.goals or {}) > 0 then
		for _, g in m.goals do
			table.insert(kids, note("• " .. g))
		end
	else
		table.insert(kids, note("未填写目标"))
	end

	table.insert(kids, ui.el("span", { class = "tb-label", text = "非目标" }))
	if #(m.non_goals or {}) > 0 then
		for _, g in m.non_goals do
			table.insert(kids, note("• " .. g))
		end
	else
		table.insert(kids, note("未填写非目标"))
	end

	table.insert(kids, ui.el("span", { class = "tb-label", text = "验收条目" }))
	if #(m.criteria_eval or {}) > 0 then
		for idx, c in m.criteria_eval do
			local c_line = "["
				.. tostring(c.status_label or matters.criterion_label(c.status))
				.. "] "
				.. c.text
				.. "\n来源："
				.. tostring(c.source_label or "未知")
				.. (if c.bound_version then " · 版本 " .. c.bound_version else "")
				.. (if c.artifact_path then "\n产物：" .. c.artifact_path else "")
			local c_cls = if c.status == "blocked" then "err" elseif c.status == "passed" then "ok" else "warn"
			table.insert(
				kids,
				ui.el("div", { key = "mc:" .. tostring(idx), class = "tb-blocker-row " .. c_cls, text = c_line })
			)
		end
	else
		table.insert(kids, note("暂无验收条目"))
	end

	table.insert(kids, ui.el("span", { class = "tb-label", text = "依赖" }))
	if #(m.dependencies_eval or {}) > 0 then
		for idx, dep in m.dependencies_eval do
			local d_cls = if dep.blocking then "warn" else "ok"
			local d_line = "["
				.. (if dep.blocking then "未完成/阻塞" else "已满足")
				.. "] "
				.. dep.id
				.. "（"
				.. dep.kind
				.. "）："
				.. tostring(dep.note or "")
			table.insert(
				kids,
				ui.el("div", { key = "mdep:" .. tostring(idx), class = "tb-blocker-row " .. d_cls, text = d_line })
			)
		end
	else
		table.insert(kids, note("无依赖"))
	end

	table.insert(kids, ui.el("span", { class = "tb-label", text = "当前阻塞" }))
	if #(m.blockers or {}) > 0 then
		for idx, b in m.blockers do
			local b_cls = if b.severity == "high" then "err" else "warn"
			local b_line = "["
				.. tostring(b.kind)
				.. "/"
				.. tostring(b.severity)
				.. "] "
				.. tostring(b.summary)
				.. (if b.version then " · v:" .. b.version else "")
			table.insert(
				kids,
				ui.el("div", { key = "mblk:" .. tostring(idx), class = "tb-blocker-row " .. b_cls, text = b_line })
			)
		end
	else
		table.insert(kids, note("当前无阻塞项"))
	end

	table.insert(kids, ui.el("span", { class = "tb-label", text = "轮次与任务" }))
	if #(m.rounds or {}) > 0 then
		for _, r in m.rounds do
			local r_title = "第 "
				.. tostring(r.round)
				.. " 轮 · "
				.. tostring(r.status_label or matters.round_label(r.status))
				.. (if #r.versions > 0 then " · v:" .. table.concat(r.versions, ",") else "")
				.. (
					if #r.rework_from > 0 then " · 返修自第 " .. table.concat(r.rework_from, ",") .. " 轮" else ""
				)
			local step_kids: { any } = { ui.el("span", { class = "tb-label", text = r_title }) }
			for _, st in r.steps do
				local flags: { string } = {}
				if st.superseded then
					table.insert(flags, "已被替代→" .. tostring(st.superseded_by or "新版"))
				end
				if st.is_replaced_retry then
					table.insert(flags, "已由重试替代→" .. tostring(st.replaced_by_retry or ""))
				end
				if st.replaces_retry then table.insert(flags, "重试替代 " .. st.replaces_retry) end
				if st.invalid_retry then table.insert(flags, st.invalid_retry) end
				local diff_lbl = if st.diff and st.diff.label then st.diff.label else "项目当前 Diff"
				local s_line = st.bot
					.. (if st.task_type then "（" .. st.task_type .. "）" else "")
					.. " · "
					.. view.state_label(st.state)
					.. " / "
					.. tostring(st.delivery_label)
					.. (if st.version then " · v:" .. st.version else "")
					.. " · "
					.. st.key
					.. "\nDiff："
					.. diff_lbl
					.. (if st.diff and st.diff.ref then "（" .. st.diff.ref .. "）" else "")
					.. (if st.output_file then "\n产物：" .. st.output_file else "")
					.. (if #flags > 0 then "\n" .. table.concat(flags, "；") else "")
				local s_btns: { any } = {
					btn("查看任务", "matter-open-task=" .. st.key, { icon = "arrow-right" }),
				}
				if st.output_file and st.artifact_exists then
					table.insert(
						s_btns,
						btn("打开产物", "matter-open-artifact=" .. st.output_file, { icon = "open" })
					)
				end
				table.insert(
					s_btns,
					btn("移出事项", "matter-unlink=" .. m.id .. "|" .. st.key, { variant = "ghost" })
				)
				table.insert(
					step_kids,
					ui.el("div", { key = "mstep:" .. st.key, class = "tb-matter-step" }, {
						note(s_line),
						ui.el("div", { class = "tb-toolbar tb-wrap" }, s_btns),
					})
				)
			end
			table.insert(
				kids,
				ui.el("div", { key = "mround:" .. tostring(r.round), class = "tb-delivery-card" }, step_kids)
			)
		end
	else
		table.insert(kids, note("暂未关联已加载的任务"))
	end
	if #(m.missing_tasks or {}) > 0 then
		table.insert(kids, ui.el("span", { class = "tb-label", text = "缺失引用" }))
		for _, mt in m.missing_tasks do
			table.insert(
				kids,
				note(mt.key .. (if mt.version then " · v:" .. mt.version else "") .. "（记录缺失或未加载）")
			)
		end
	end
	local _unused = d
	return head,
		ui.node("scroll", { key = "matter-detail", role = "tern-bots.matters.detail", gap = "sm", grow = 1 }, kids)
end

local function render_matters(d: any, header_bar: any): any
	local ms = d.matters or matters.init()
	local children: { any } = { header_bar }
	local selected = ms.selected and ms.by_id and ms.by_id[ms.selected]
	if selected then
		if ms.notice then table.insert(children, note(ms.notice)) end
		if d.error then
			table.insert(children, ui_kit.banner(ui, "error", { key = "task-err", wrap = true, text = d.error }))
		end
		local dh, db = matter_details(d, selected)
		table.insert(children, dh)
		table.insert(children, db)
		return ui.el("div", { class = "tb-tasks" }, children)
	end
	local proj_filter = if d.filters and d.filters.project then d.filters.project else "all"
	local items = matters.visible(ms, proj_filter)
	table.insert(
		children,
		ui.el("div", { key = "matter-tools", class = "tb-toolbar tb-wrap" }, {
			btn("新建事项", "matter-create-open", { icon = "plus", title = "新建事项" }),
			btn(
				if ms.show_archived then "隐藏已归档" else "显示已归档",
				"matter-toggle-archived",
				{ icon = "archive", selected = ms.show_archived }
			),
			note("共 " .. tostring(#items) .. " 项"),
		})
	)
	local create_box = matter_inline_forms(d, nil)
	if create_box then table.insert(children, create_box) end
	if ms.notice then table.insert(children, note(ms.notice)) end
	if ms.error then
		table.insert(children, ui_kit.banner(ui, "warn", { key = "matter-err", wrap = true, text = ms.error }))
	end
	if d.error then
		table.insert(children, ui_kit.banner(ui, "error", { key = "task-err", wrap = true, text = d.error }))
	end
	local rows: { any } = {}
	for _, m in items do
		table.insert(rows, matter_row(m, ms.items or {}))
	end
	if #rows == 0 then
		table.insert(
			rows,
			ui_kit.empty_state(ui, {
				key = "matter-empty",
				icon = "list",
				title = if ms.total == 0 then "暂无事项记录。" else "没有符合当前筛选的事项",
				description = "可点击「新建事项」或从任意任务详情加入事项；原 Job 列表仍完整保留。",
			})
		)
	end
	table.insert(
		children,
		ui.node("scroll", { key = "matter-list", role = "tern-bots.matters.list", gap = "sm", grow = 1 }, rows)
	)
	return ui.el("div", { class = "tb-tasks" }, children)
end

local function details(d: any): any
	local row = view.selected(d)
	if not row then
		return ui.el("div", { key = "empty-detail", class = "tb-empty" }, {
			note(
				"选择一个任务查看详情。所有变更和产物均从记录中的路径打开；缺失信息保留为未知。"
			),
		})
	end
	local rcpt = row.delivery_receipt
	local d_label = row.delivery_label or view.delivery_label(row.delivery_status)
	local d_tone = delivery_tone(row.delivery_status)
	local ro_desc = if row.read_only_enforcement == "tool_restricted"
		then "工具限制（非系统沙箱）"
		elseif
			row.read_only_enforcement == "soft_only"
		then "仅软只读（提示词约束，非工具限制或系统沙箱）"
		else "可写"
	local chain_text = if type(row.model_chain) == "table" and #row.model_chain > 0
		then table.concat(row.model_chain, " → ")
		elseif row.fallback_used then "发生切换但切换链缺失（待核实）"
		else "无回退记录"
	local link_lines: { string } = {}
	if row.review_of then
		table.insert(
			link_lines,
			"送审关联："
				.. row.review_of.job_id
				.. " #"
				.. tostring(row.review_of.index)
				.. (if row.review_of.version then " · 版本 " .. row.review_of.version else "")
		)
	end
	if row.rework_of then
		table.insert(
			link_lines,
			"返修来源："
				.. row.rework_of.job_id
				.. " #"
				.. tostring(row.rework_of.index)
				.. (if row.rework_of.version then " · 版本 " .. row.rework_of.version else "")
		)
	end
	if row.verify_of then
		table.insert(
			link_lines,
			"实测关联复审："
				.. row.verify_of.job_id
				.. " #"
				.. tostring(row.verify_of.index)
				.. (if row.verify_of.version then " · 版本 " .. row.verify_of.version else "")
				.. (if row.verify_of.attempt then " · attempt " .. tostring(row.verify_of.attempt) else "")
		)
	end
	if row.retry_of then table.insert(link_lines, "重试自：" .. row.retry_of) end

	local delivery_kids: { any } = {
		ui.el("div", { class = "tb-toolbar tb-wrap" }, {
			ui.el("span", { class = "tb-label", text = "交付结论" }),
			ui.el("span", { class = "tb-badge tb-delivery-badge " .. d_tone, text = d_label }),
		}),
	}
	if row.delivery_error then
		table.insert(
			delivery_kids,
			ui_kit.banner(ui, "warn", {
				key = "delivery-err",
				wrap = true,
				text = "结构化结论损坏："
					.. tostring(row.delivery_error)
					.. "（原回复仍可读，不会自动重派）",
			})
		)
	end
	local rcpt_meta: { string } = {
		"执行状态：" .. view.state_label(row.state),
		"交付结论：" .. d_label,
	}
	if rcpt then
		if rcpt.check_label then table.insert(rcpt_meta, "检查类型：" .. rcpt.check_label) end
		if rcpt.version then table.insert(rcpt_meta, "对应版本：" .. rcpt.version) end
		if rcpt.source_name then
			table.insert(
				rcpt_meta,
				"来源："
					.. tostring(rcpt.source_kind or "未知")
					.. " / "
					.. rcpt.source_name
					.. (if rcpt.source_role then "（" .. rcpt.source_role .. "）" else "")
			)
		end
		if rcpt.next_owner then table.insert(rcpt_meta, "下一责任人：" .. rcpt.next_owner) end
		if rcpt.model_check_status then
			table.insert(
				rcpt_meta,
				"模型核对："
					.. rcpt.model_check_status
					.. (
						if rcpt.model_check_reasons and #rcpt.model_check_reasons > 0
							then "（" .. table.concat(rcpt.model_check_reasons, "；") .. "）"
							else ""
					)
			)
		end
		if rcpt.verify_check_status then
			table.insert(
				rcpt_meta,
				"实测绑定核对："
					.. rcpt.verify_check_status
					.. (
						if rcpt.verify_check_reasons and #rcpt.verify_check_reasons > 0
							then "（" .. table.concat(rcpt.verify_check_reasons, "；") .. "）"
							else ""
					)
			)
		end
		if rcpt.runtime_test_result then table.insert(rcpt_meta, "实测结果：" .. rcpt.runtime_test_result) end
		if rcpt.check_type == "static_review" and rcpt.requires_runtime_test and not rcpt.runtime_test_done then
			table.insert(
				rcpt_meta,
				"实测状态：静态审查已返回，要求的实际操作尚未完成，不代签业务验收"
			)
		end
	end
	if type(row.model_evidence_gap) == "string" and row.model_evidence_gap ~= "" then
		table.insert(rcpt_meta, "模型证据缺口：" .. row.model_evidence_gap)
	end
	table.insert(delivery_kids, note(table.concat(rcpt_meta, "\n")))

	if rcpt and #rcpt.blockers > 0 then
		table.insert(delivery_kids, ui.el("span", { class = "tb-label", text = "阻塞与风险明细" }))
		for idx, b in rcpt.blockers do
			local bcls = if b.status == "resolved"
				then "ok"
				elseif b.severity == "high" or b.severity == "medium" then "err"
				else "warn"
			local btext = "["
				.. tostring(b.severity)
				.. "/"
				.. (if b.status == "resolved" then "已解除" else "未解除")
				.. "] "
				.. b.summary
				.. (if b.file then " · " .. b.file else "")
			table.insert(
				delivery_kids,
				ui.el("div", { key = "blk:" .. tostring(idx), class = "tb-blocker-row " .. bcls, text = btext })
			)
		end
	end

	if rcpt and #rcpt.evidence > 0 then
		table.insert(delivery_kids, ui.el("span", { class = "tb-label", text = "证据引用" }))
		for idx, ev in rcpt.evidence do
			local ev_text = ev.label
				.. (if ev.ref then " · " .. ev.ref else "")
				.. (if ev.path then " · " .. ev.path else "")
			table.insert(delivery_kids, note(ev_text, "tb-history-note"))
			if ev.path and ev.path_safe == true then
				table.insert(
					delivery_kids,
					btn("打开证据 #" .. tostring(idx), "task-open-artifact", {
						size = "sm",
						variant = "ghost",
						icon = "open",
						disabled = not row.artifact_exists,
						title = ev.path,
					})
				)
			end
		end
	end
	if row.superseded then
		table.insert(
			delivery_kids,
			note(
				"该轮次已被新版替代（"
					.. tostring(row.superseded_by or "新版")
					.. "），保留证据但不计入当前待办。"
			)
		)
	end
	if row.human_accepted then
		table.insert(
			delivery_kids,
			note("人工业务确认：已确认（独立性核验结果以 model_check 为准，不互相替代）")
		)
	end
	if type(row.delivery_history) == "table" and #row.delivery_history > 0 then
		table.insert(
			delivery_kids,
			ui.el("span", { class = "tb-label", text = "历史与迟到回执（可查证，不覆盖新版）" })
		)
		for _, h in row.delivery_history do
			local h_tag = if h.stale then "旧版/迟到证据 · 未覆盖新版" else "已被新版替换"
			local h_text = h_tag
				.. " · "
				.. tostring(view.delivery_label(h.status))
				.. (if h.version then " · v:" .. tostring(h.version) else "")
				.. (if h.stale_reason then " · 原因：" .. tostring(h.stale_reason) else "")
			table.insert(delivery_kids, note(h_text, "tb-history-note"))
		end
	end

	local delivery_actions: { any } = {}
	-- Ordinary chat (not_required) never shows acceptance, rework, or review actions.
	if row.delivery_status ~= "not_required" then
		if
			not row.superseded
			and (row.delivery_status == "review_blocked" or (rcpt and rcpt.open_blocking_count > 0))
		then
			table.insert(
				delivery_actions,
				btn("确认派返修…", "task-rework-open", {
					icon = "redo",
					variant = "danger",
					title = "明确确认后基于此阻塞项派发返修任务",
				})
			)
			table.insert(
				delivery_actions,
				btn("确认解除阻塞", "task-confirm-resolve-blockers", {
					icon = "check",
					disabled = true,
					title = "宿主未提供可证明的人工确认入口（不可凭请求布尔值授权）；验收与阻塞门槛保持不变",
				})
			)
		end
		table.insert(
			delivery_actions,
			btn("发起新版复审…", "task-rereview-open", {
				icon = "shield",
				title = "打开独立复审预检并显式选择合格的一次性路线",
			})
		)
		if row.delivery_status ~= "pending_verification" and row.delivery_status ~= "passed" then
			table.insert(
				delivery_actions,
				btn("标为待实测", "task-confirm-pending-verify", {
					icon = "clock",
					disabled = true,
					title = "宿主未提供可证明的人工确认入口；检查类型与实测门槛由任务记录派生",
				})
			)
		end
		if row.delivery_status ~= "passed" and row.delivery_status ~= "review_blocked" then
			table.insert(
				delivery_actions,
				btn("确认通过", "task-confirm-passed", {
					icon = "check",
					disabled = true,
					title = "宿主未提供可证明的人工确认入口；须通过同版独立 verify 任务写入实测证据",
				})
			)
		end
	end
	if #delivery_actions > 0 then
		table.insert(delivery_kids, ui.el("div", { class = "tb-toolbar tb-wrap" }, delivery_actions))
	end

	local head = ui.el("div", { key = "task-detail-head", class = "tb-task-detail-head" }, {
		ui.el("span", {
			class = "tb-label tb-task-detail-title",
			text = row.bot .. " · " .. view.state_label(row.state),
			title = row.bot .. " · " .. view.state_label(row.state),
		}),
		ui.el("span", { class = "tb-badge tb-delivery-badge " .. d_tone, text = d_label }),
		btn("", "task-close-detail", { icon = "x", variant = "ghost", title = "关闭任务详情" }),
	})
	local diff_info = row.diff or matters.diff_attribution(row)
	local owning_matter = view.matter_of_row(d, row)
	local matter_controls: { any } = {}
	if owning_matter then
		table.insert(
			matter_controls,
			btn("所属事项：" .. owning_matter.title, "matter-select=" .. owning_matter.id, {
				icon = "list",
				title = "打开所属事项详情（" .. owning_matter.id .. "）",
			})
		)
	else
		table.insert(
			matter_controls,
			btn("加入事项", "matter-join-open", {
				icon = "list",
				disabled = not row.cwd,
				title = "将当前任务加入同项目事项",
			})
		)
		table.insert(
			matter_controls,
			btn("新建事项", "matter-create-open", {
				icon = "plus",
				disabled = not row.cwd,
				title = "以当前任务为起点新建事项",
			})
		)
	end
	local inline_matter_box = matter_inline_forms(d, row)

	local contents = {
		note(
			"任务 #"
				.. tostring(row.index)
				.. " · Job "
				.. row.job_id
				.. (if row.task_type then " · 类型 " .. row.task_type else "")
		),
		ui.el("div", { key = "matter-link-bar", class = "tb-toolbar tb-wrap" }, matter_controls),
		ui.el("div", { key = "delivery-card", class = "tb-delivery-card" }, delivery_kids),
		note(
			"项目："
				.. (row.cwd or "未知")
				.. "\n派单人："
				.. row.job.dispatcher
				.. "\nAgent："
				.. row.agent
				.. "\n预设路线："
				.. (row.profile_id or "默认/未记录")
				.. "\n配置模型："
				.. row.model
				.. (if row.actual_model then "\n实际模型：" .. row.actual_model else "\n实际模型：未知")
				.. "\n回退链："
				.. chain_text
				.. (if row.fallback_model then "\n备用模型（仅手动重试）：" .. row.fallback_model else "")
				.. "\n只读意图："
				.. (if row.read_only_intent then "是" else "否")
				.. "\n权限限制："
				.. ro_desc
				.. "\n开始："
				.. view.stamp(row.started_at)
				.. "\n更新："
				.. view.stamp(row.updated_at)
				.. "\n耗时："
				.. view.duration(row.started_at, if row.done then row.updated_at else os.time())
				.. "\n分块："
				.. (if row.pane then tostring(row.pane) else "未知")
				.. "\n会话："
				.. (row.sid or row.job.session or "未知")
				.. (if #link_lines > 0 then "\n" .. table.concat(link_lines, "\n") else "")
				.. (if row.archived then "\n已逻辑归档；交付物仍保留。" else "")
		),
		ui.el("span", { class = "tb-label", text = "错误" }),
		note(row.error or "无记录"),
		ui.el("span", { class = "tb-label", text = "回复原文" }),
		note(row.reply or "尚无回复"),
		ui.el("div", { class = "tb-toolbar tb-wrap" }, {
			btn("跳转分块", "task-jump", {
				icon = "arrow-right",
				disabled = not row.pane or (row.state ~= "working" and row.state ~= "waiting_input"),
				title = if row.pane then "定位到任务分块" else "旧记录没有分块编号，无法跳转",
			}),
			btn("中断", "task-interrupt", {
				icon = "stop",
				variant = "danger",
				disabled = row.state ~= "working" and row.state ~= "waiting_input",
				title = "确认后中断运行中或待确认的任务",
			}),
			btn("恢复会话", "task-resume", {
				icon = "redo",
				disabled = not (row.sid or row.pane) or not row.done,
				title = if row.sid or row.pane
					then "确认后按记录中的能力恢复"
					else "旧记录没有会话编号",
			}),
			btn("重试并填写新指令", "task-retry", {
				icon = "refresh",
				disabled = not row.can_retry,
				title = if row.can_retry
					then "仅失败且可重试：确认后重新输入指令"
					else "只有失败且 can_retry=true 的任务可重试",
			}),
		}),
		ui.el("div", { class = "tb-toolbar tb-wrap" }, {
			btn("查看交付物", "task-open-artifact", {
				icon = "open",
				disabled = not row.output_file or not row.artifact_exists,
				title = if row.output_file then row.output_file else "旧记录未包含产物路径",
			}),
			btn(diff_info.label, "task-open-diff", {
				icon = "git",
				disabled = not row.cwd,
				title = if row.cwd
					then ("打开 " .. diff_info.label .. "：" .. row.cwd .. (if diff_info.ref
						then " · " .. diff_info.ref
						else ""))
					else "旧记录未包含项目路径",
			}),
			btn("交接…", "task-handoff-open", {
				icon = "send",
				disabled = not row.cwd,
				title = if row.cwd
					then "生成可预览、可删改的同项目会话交接包（不含私钥、记忆与历史授权）"
					else "旧记录未包含项目路径，无法核验同项目交接边界",
			}),
		}),
		note(
			"Diff 归属："
				.. diff_info.label
				.. (if diff_info.ref
					then "（" .. diff_info.ref .. "）"
					elseif diff_info.reason then "（" .. diff_info.reason .. "）"
					else "")
				.. "\n产物："
				.. (row.output_file or "未知")
				.. "\n状态："
				.. (if row.artifact_exists then "记录为存在" else "不存在或无法确认")
		),
	}
	if inline_matter_box then table.insert(contents, 3, inline_matter_box) end
	if d.retry_target then
		return head,
			ui.node(
				"scroll",
				{ key = "task-retry", role = "tern-bots.tasks.retry", gap = "sm", grow = 1 },
				{ contents[1], retry_editor(d) }
			)
	end
	return head,
		ui.node("scroll", { key = "task-detail", role = "tern-bots.tasks.detail", gap = "sm", grow = 1 }, contents)
end

local function settings(d: any): any
	if not d.settings then return nil end
	return ui.el("div", { key = "archive", class = "tb-settings tb-field" }, {
		ui.el("span", { class = "tb-label", text = "归档设置" }),
		note(
			"已完成且超过保留天数的记录从默认列表隐藏。0 天只关闭自动归档，不改变手动选择。"
		),
		ui.node("input", {
			key = "task-archive-days",
			text = d.archive_input.text,
			cursor = tf.utf16(d.archive_input),
			placeholder = "30",
		}),
		note("当前：" .. tostring(d.archive_days) .. " 天 · 输入 0–36500 的整数"),
	})
end

local function archive_bar(d: any): any
	local eligible, selected, active, archived = 0, 0, 0, 0
	for _, row in d.filtered do
		if not row.eligible then continue end
		eligible += 1
		if d.checked then
			if not d.checked[row.key] then continue end
		elseif not row.resolved then
			continue
		end
		if row.archived then
			archived += 1
		else
			active += 1
		end
	end
	selected = active + archived
	local controls =
		{ btn(if d.checked then "退出多选" else "多选", "task-multi", { selected = d.checked ~= nil }) }
	if d.checked then
		local full = selected > 0 and selected == eligible
		table.insert(
			controls,
			btn(if full then "取消全选" else "跨页全选", "task-select-all", {
				disabled = eligible == 0,
				title = if full then "取消全选" else "全选当前筛选结果中已结束的任务（跨页）",
			})
		)
		table.insert(controls, note("已选 " .. selected .. " / " .. eligible))
		if d.filters.archive ~= "archived" then
			table.insert(controls, btn("归档所选", "task-archive", { disabled = active == 0 }))
		end
		if d.filters.archive ~= "active" then
			table.insert(controls, btn("取消归档", "task-restore", { disabled = archived == 0 }))
		end
	elseif d.filters.archive ~= "archived" then
		table.insert(
			controls,
			btn(
				"归档已完成",
				"task-archive-all",
				{ disabled = active == 0, title = "归档已完成任务（当前筛选结果，含所有页）" }
			)
		)
	end
	return ui.el("div", { key = "batch", class = "tb-toolbar" }, controls)
end

function M.render(s: any, _btn: any?): any
	local d = s.tasks or s
	local page_rows = view.page_rows(d)
	local rows: { any } = {}
	for _, row in page_rows do
		table.insert(rows, task_row(row, d.checked))
	end
	if #rows == 0 then
		local empty_actions: { any } = {}
		if d.total > 0 and has_active_filters(d) then
			table.insert(empty_actions, btn("清除筛选", "task-filter-clear", { title = "快捷清除筛选" }))
		end
		table.insert(
			rows,
			ui_kit.empty_state(ui, {
				key = "task-empty",
				icon = if d.total == 0 then "list" else "search",
				title = if d.total == 0
					then (d.load_error or "暂无任务记录。")
					else "没有符合筛选条件的任务",
				description = if d.total == 0 then nil else "可清除筛选或查看已归档记录。",
				actions = empty_actions,
			})
		)
	end
	local pager: any = ui.el("div", { key = "pager", class = "tb-toolbar" }, {
		btn("上一页", "task-page-prev", { disabled = d.page <= 1 }),
		ui.el("span", {
			class = "tb-note tb-grow",
			text = tostring(d.page)
				.. " / "
				.. tostring(d.pages)
				.. " · "
				.. tostring(#d.filtered)
				.. " 条（共 "
				.. tostring(d.total)
				.. " 个 Job）",
		}),
		btn("下一页", "task-page-next", { disabled = d.page >= d.pages }),
	})
	if not d.checked then table.insert(rows, pager) end
	local ms = d.matters
	local matter_count = if ms and type(ms.total) == "number" then ms.total else 0
	local is_matters = d.view_mode == "matters"
	local header_bar = ui.el("div", { key = "tools", class = "tb-toolbar" }, {
		ui.el("span", { class = "tb-label tb-grow", text = "任务" }),
		btn("Job 列表", "task-view-mode=jobs", { selected = not is_matters, title = "查看原 Job 任务列表" }),
		btn(
			if matter_count > 0 then "事项 " .. tostring(matter_count) else "事项",
			"task-view-mode=matters",
			{ selected = is_matters, title = "查看事项视图" }
		),
		btn("", "task-refresh", { icon = "refresh", variant = "ghost", title = "刷新任务与事项记录" }),
		btn(
			"",
			"task-settings",
			{ icon = "settings", variant = "ghost", title = "归档设置", selected = d.settings }
		),
	})
	if is_matters then return render_matters(d, header_bar) end
	local children = {}
	local function add(child: any)
		if child ~= nil then table.insert(children, child) end
	end
	add(header_bar)
	if not view.selected(d) then
		add(state_facets(d))
		local toolbar, picker = filters(d)
		add(toolbar)
		if picker then
			add(picker)
			return ui.el("div", { class = "tb-tasks" }, children)
		end
		if not d.settings then add(archive_bar(d)) end
		if d.checked and d.pages > 1 then add(pager) end
		if d.notice then add(note(d.notice)) end
	end
	if d.settings then add(settings(d)) end
	if d.error then add(ui_kit.banner(ui, "error", { key = "task-err", wrap = true, text = d.error })) end
	if view.selected(d) then
		local detail_head, detail_body = details(d)
		add(detail_head)
		add(detail_body)
	else
		add(ui.node("scroll", { key = "task-list", role = "tern-bots.tasks.list", gap = "sm", grow = 1 }, rows))
	end
	return ui.el("div", { class = "tb-tasks" }, children)
end

local function save_archive(s: any, d: any)
	local n = tonumber(d.archive_input.text)
	if n and n >= 0 and n <= 36500 and n % 1 == 0 then
		view.event(s, { act = "task-archive-edit", value = n }, nil, nil)
	else
		d.error = "归档天数须为 0–36500 的整数；尚未保存。"
	end
end

function M.key(s: any, k: any): boolean
	local d = s.tasks
	if d and d.matters and (d.matters.picker_for or d.matters.creating_for) and k.name == "escape" then
		d.matters.picker_for = nil
		d.matters.creating_for = nil
		return true
	end
	if d and d.open_filter and k.name == "escape" then
		d.open_filter = nil
		return true
	end
	if not d or not s.focus then return false end
	local id = "." .. s.focus
	if d.matters and d.matters.creating_for and id:match("%.matter%-create%-title$") then
		d.matters.create_title = d.matters.create_title or tf.new("")
		if k.name == "enter" then return true end
		return tf.key(d.matters.create_title, k, false)
	end
	if d.retry_target and id:match("%.task%-retry%-prompt$") then
		if k.name == "enter" then return tf.insert(d.retry_prompt, "\n") end
		return tf.key(d.retry_prompt, k, true)
	end
	if d.settings and id:match("%.task%-archive%-days$") then
		local previous = d.archive_input.text
		local handled = tf.key(d.archive_input, k, false)
		if d.archive_input.text ~= previous then save_archive(s, d) end
		return handled
	end
	return false
end

function M.event(s: any, ev: any, dispatch_window: any, confirm_action: any): boolean
	local d = s.tasks or s
	if type(ev) == "table" and ev.ev == "edit" then
		local id = if type(ev.id) == "string" then ev.id else ""
		if id == "task-archive-days" or string.match(id, "%.task%-archive%-days$") then
			if not d.archive_input or type(ev.text) ~= "string" then return true end
			tf.apply_edit(
				d.archive_input,
				tonumber(ev.from) or 0,
				tonumber(ev.to) or tonumber(ev.from) or 0,
				ev.text,
				tonumber(ev.cursor),
				false
			)
			save_archive(s, d)
			return true
		end
	end
	if type(ev) == "table" and ev.act and ev.value == nil then
		local action, value = string.match(ev.act, "^([^=]+)=(.*)$")
		if action then ev = { ev = ev.ev, act = action, value = value } end
	end
	if ev.act == "task-picker" and d.filters[ev.value] then
		d.open_filter = if d.open_filter == ev.value then nil else ev.value
		d.settings = false
		return true
	end
	if ev.act == "task-settings" or (ev.act and ev.act:match("^task%-filter%-")) then d.open_filter = nil end
	return view.event(s, ev, dispatch_window, confirm_action)
end

function M.refresh(s: any): boolean
	if not (s.tasks or s).filters then view.init(s) end
	return view.refresh(s)
end

return M
