--!strict
-- Read-only task-center presentation. Page mounting, timers and window actions stay with the host.
local tf = require("../lib/textfield")
local view = require("../lib/task_view")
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

local function stats_and_facets(d: any): (any, any)
	local counts = view.facet_counts(d)
	local function stat_chip(label: string, n: number, tone: string?): any
		return ui.el("span", { class = "tb-stat" .. (if tone and n > 0 then " " .. tone else "") }, {
			ui.el("span", { text = label }),
			ui.el("span", { class = "tb-stat-n", text = tostring(n) }),
		})
	end
	local stats = ui.el("div", { key = "task-stats", class = "tb-stats" }, {
		stat_chip("运行中", counts.working, "live"),
		stat_chip("失败", counts.failed, "err"),
		stat_chip("超时失联", counts.abnormal, "warn"),
		stat_chip("总数", counts.all, nil),
	})
	local function facet(label: string, value: string, count: number): any
		local active = d.filters.state == value
		return ui.el("button", {
			key = "facet:" .. value,
			class = "tb-facet" .. (if active then " on" else ""),
			title = "快捷筛选：" .. label,
			actions = { click = "task-filter-state=" .. value },
		}, { ui.el("span", { text = label .. " " .. tostring(count) }) })
	end
	local facet_kids: { any } = {
		facet("全部", "all", counts.all),
		facet("运行中", "working", counts.working),
		if counts.waiting_input > 0 or d.filters.state == "waiting_input"
			then facet("待确认", "waiting_input", counts.waiting_input)
			else nil,
		facet("失败", "failed", counts.failed),
		facet("超时", "timeout", counts.timeout),
		facet("失联", "lost", counts.lost),
	}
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
	local facets = ui.el("div", { key = "task-facets", class = "tb-facets" }, facet_kids)
	return stats, facets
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

local function task_row(row: any, checked: any): any
	local state = view.state_label(row.state)
	local project = view.project(row)
	local summary = row.bot
		.. " · "
		.. state
		.. " · "
		.. (if project then project:match("([^/]+)/?$") or project else "项目未知")
	local meta = view.stamp(row.started_at)
		.. " · "
		.. view.duration(row.started_at, if row.done then row.updated_at else os.time())
		.. " · "
		.. (if row.actual_model then "实际 " .. row.actual_model else "配置 " .. row.model)
		.. " · "
		.. row.job_id
		.. " ("
		.. row.job.completed
		.. "/"
		.. #row.job.rows
		.. ")"
	local text = if row.error and row.error ~= "" then row.error else (row.reply or "尚无回复")
	if #text > 160 then
		local cut = utf8.offset(text, 0, 161)
		text = text:sub(1, (cut or 161) - 1) .. "…"
	end
	local title = summary .. "\n" .. meta .. "\n" .. text
	local selected = checked and checked[row.key]
	local selectable = checked and row.eligible
	local action = if selectable then "task-check=" .. row.key elseif not checked then "task-detail=" .. row.key else nil
	local hint = if not checked
		then "查看任务详情"
		elseif not selectable then "不可归档"
		elseif selected then "取消勾选"
		else "勾选"
	return ui.el("div", { key = row.key, class = "tb-list-item" }, {
		ui.el("div", {
			class = "tb-task-card" .. (if selected then " checked" elseif not action then " unavailable" else ""),
			title = if checked then hint .. "：" .. title else title,
			aria = row.bot .. "，" .. state .. "，" .. hint,
			actions = if action then { click = action } else nil,
		}, {
			ui.el("div", { class = "tb-wrap" }, {
				ui.el("span", {
					text = (
						if not checked then "" elseif not selectable then "— " elseif selected then "☑ " else "☐ "
					) .. summary,
				}),
				ui.el("span", {
					class = "tb-note",
					text = " #" .. tostring(row.index) .. (if row.archived then " · 已归档" else ""),
				}),
			}),
			ui.el("div", { class = "tb-note tb-wrap", text = meta }),
			ui.el("div", { class = "tb-note tb-wrap", text = text }),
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

local function details(d: any): any
	local row = view.selected(d)
	if not row then
		return ui.el("div", { key = "empty-detail", class = "tb-empty" }, {
			note(
				"选择一个任务查看详情。所有变更和产物均从记录中的路径打开；缺失信息保留为未知。"
			),
		})
	end
	local contents = {
		ui.el("div", { class = "tb-toolbar" }, {
			ui.el("span", { class = "tb-label tb-grow", text = row.bot .. " · " .. view.state_label(row.state) }),
			btn("", "task-close-detail", { icon = "x", variant = "ghost", title = "关闭任务详情" }),
		}),
		note("任务 #" .. tostring(row.index) .. " · Job " .. row.job_id),
		note(
			"项目："
				.. (row.cwd or "未知")
				.. "\n派单人："
				.. row.job.dispatcher
				.. "\nAgent："
				.. row.agent
				.. "\n模型："
				.. row.model
				.. (if row.actual_model then "\n实际模型：" .. row.actual_model else "\n实际模型：未知")
				.. (if row.fallback_model then "\n备用模型（仅手动重试）：" .. row.fallback_model else "")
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
				.. (if row.retry_of then "\n重试自：" .. row.retry_of else "")
				.. (if row.archived then "\n已逻辑归档；交付物仍保留。" else "")
		),
		ui.el("span", { class = "tb-label", text = "错误" }),
		note(row.error or "无记录"),
		ui.el("span", { class = "tb-label", text = "回复" }),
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
			btn("查看变更", "task-open-diff", {
				icon = "git",
				disabled = not row.cwd,
				title = if row.cwd then "打开项目 Git Diff：" .. row.cwd else "旧记录未包含项目路径",
			}),
		}),
		note(
			"产物："
				.. (row.output_file or "未知")
				.. "\n状态："
				.. (if row.artifact_exists then "记录为存在" else "不存在或无法确认")
		),
	}
	if d.retry_target then
		return ui.node(
			"scroll",
			{ key = "task-retry", role = "tern-bots.tasks.retry", gap = "sm", grow = 1 },
			{ contents[1], contents[2], retry_editor(d) }
		)
	end
	return ui.node("scroll", { key = "task-detail", role = "tern-bots.tasks.detail", gap = "sm", grow = 1 }, contents)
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
	local children = {}
	local function add(child: any)
		if child ~= nil then table.insert(children, child) end
	end
	add(ui.el("div", { key = "tools", class = "tb-toolbar" }, {
		ui.el("span", { class = "tb-label tb-grow", text = "任务" }),
		btn("", "task-refresh", { icon = "refresh", variant = "ghost", title = "刷新任务记录" }),
		btn(
			"",
			"task-settings",
			{ icon = "settings", variant = "ghost", title = "归档设置", selected = d.settings }
		),
	}))
	if not view.selected(d) then
		local stats, facets = stats_and_facets(d)
		add(stats)
		add(facets)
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
		add(details(d))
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
	if d and d.open_filter and k.name == "escape" then
		d.open_filter = nil
		return true
	end
	if not d or not s.focus then return false end
	local id = "." .. s.focus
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
