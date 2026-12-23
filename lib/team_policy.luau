--!strict
-- Selection is advisory. Window actions repeat the same predicates on fresh host data.
local policy = {}

function policy.reusable(entries: { any }, bot: string, cwd: string, reserved: { [number]: any }): any?
	for _, e in entries do
		if
			e.bot == bot
			and e.cwd == cwd
			and e.state == "idle"
			and e.reusable
			and not e.parked
			and not e.pinned
			and not reserved[e.pane]
		then
			return e
		end
	end
	return nil
end

function policy.batch(action: string, e: any, cwd: string?, keep: string?): boolean
	if not cwd or cwd == "" or cwd ~= e.cwd or e.pinned or not e.owned then return false end
	if action == "stop-all" then return e.state == "working" or e.state == "waiting_input" end
	if action == "clear-exited" then return e.state == "exited" end
	if e.state ~= "idle" or e.busy then return false end
	if action == "clean-jobs" then return e.parked and e.saved == true end
	return action == "close-others" and keep ~= nil and e.bot ~= keep and not e.dispatch
end

function policy.matches(expected: any, live: any): boolean
	return expected.pane == live.pane
		and expected.bot == live.bot
		and expected.cwd == live.cwd
		and expected.sid == live.sid
		and expected.identity ~= nil
		and expected.identity == live.identity
end

function policy.can_close(entry: any, live: any, now: number, focused: number?, kept: boolean): boolean
	return entry.finished == true
		and entry.saved == true
		and not kept
		and (not entry.deadline or now < entry.deadline)
		and live ~= nil
		and live.owned == true
		and live.parked == true
		and live.state == "idle"
		and not live.pinned
		and focused ~= live.pane
		and policy.matches(entry, live)
end

function policy.model(value: any): boolean
	return value == nil
		or (type(value) == "string" and #value <= 180 and string.match(value, "^[%w][%w_./:@+%-]*$") ~= nil)
end

return policy
