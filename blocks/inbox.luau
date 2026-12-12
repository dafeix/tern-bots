--!strict
-- Main-area inbox page for the personal Feishu delegate: rows left, original and draft right.
local ui = tern.ui
local tf = require("../lib/textfield")
local delegate = require("./delegate")

local function pane_alive(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then return true end
	end
	return false
end

local function btn(label: string, act: string, variant: string?): any
	return ui.el("button", {
		class = "tb-btn sm" .. (if variant == "danger" then " danger" else ""),
		title = label,
		actions = { click = act },
	}, { ui.el("span", { class = "tb-btn-label", text = label }) })
end

local function confirm_layer(c: any): any
	return ui.col({
		ui.node("overlay", {
			key = "confirm",
			head = c.title,
			icon = "warn",
			size = "sm",
			modal = true,
			foot = "layer.confirm.foot",
		}, {
			ui.node("scroll", { key = "detail", role = "tern-bots.confirm", gap = "none" }, {
				ui.el("div", { class = "tb-note tb-wrap", text = c.detail }),
			}),
			ui.el("div", { key = "foot", class = "tb-foot" }, {
				ui.el("div", { class = "tb-grow" }),
				btn("取消", "confirm-cancel"),
				btn(c.label, "confirm-accept", "danger"),
			}),
		}),
	})
end

local function confirm_action(s: any, title: string, detail: string, label: string, run: () -> ())
	s.confirm = { title = title, detail = detail, label = label, run = run }
end

local inbox: BlockDef<any> = {
	features = { "edit" },

	init = function(cx, _args, _saved)
		local s: any = { cx = cx, cols = cx.cols, rows = cx.rows, delegate = delegate.init(), alive = true }
		delegate.open(s, nil, false)
		local function tick()
			tern.timer(2500, function()
				if not s.alive or not pane_alive(s.cx.pane) then
					s.alive = false
					return
				end
				if not s.confirm then delegate.tick(s) end
				tick()
			end)
		end
		tick()
		return s
	end,

	resize = function(s, cols, rows, _cx)
		s.cols, s.rows = cols, rows
	end,

	title = function(_s) return "大飞分身 · 回复建议" end,

	view = function(s, _cx)
		return {
			main = delegate.view(s, s.cols),
			layer = if s.confirm then confirm_layer(s.confirm) else nil,
		}
	end,

	key = function(s, k, _cx)
		if s.confirm then
			if k.name == "escape" then s.confirm = nil end
			return true
		end
		if delegate.shortcut(s, k, confirm_action) then
			s.cx:render()
			return true
		end
		local field, multiline = delegate.field(s.dialog, s.focus)
		if not field then return false end
		if k.name == "enter" and multiline then return tf.insert(field, "\n") end
		return tf.key(field, k, multiline)
	end,

	event = function(s, ev, cx)
		if s.confirm then
			if ev.ev == "action" and (ev.act == "confirm-accept" or ev.act == "confirm-cancel") then
				local c = s.confirm
				s.confirm = nil
				if ev.act == "confirm-accept" then c.run() end
				cx:render()
			end
			return
		end
		if ev.ev == "focus" and ev.id then
			s.focus = ev.id
			cx:frame({ { "focus", ev.id } })
			cx:render()
			return
		end
		if ev.ev == "edit" then
			local field, multiline = delegate.field(s.dialog, ev.id)
			if field and type(ev.text) == "string" then
				local from_u = tonumber(ev.from) or 0
				local to_u = tonumber(ev.to) or from_u
				tf.apply_edit(field, from_u, to_u, ev.text, tonumber(ev.cursor), multiline)
				cx:render()
			end
			return
		end
		if ev.ev ~= "action" then return end
		local act = ev.act or ""
		local val = if type(ev.value) == "string" then ev.value else nil
		if val == nil then
			local menu_act, menu_val = string.match(act, "^([^=]+)=(.+)$")
			if menu_act then
				act, val = menu_act, menu_val
			end
		end
		if act == "delegate-open" then
			-- Deep link from a receipt: reopen on that row.
			delegate.open(s, val, true)
		elseif not delegate.event(s, act, val, confirm_action) then
			return
		end
		cx:render()
	end,
}

return inbox
