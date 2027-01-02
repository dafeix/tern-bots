--!strict
-- Pure Luau state & protocol helpers for same-tab Bot intercom (peers / say / ask).
-- No Tern globals so lune tests and luau-analyze can exercise everything directly.

local M = {}

M.MAX_HOPS = 8
M.PAIR_WINDOW_MS = 60000
M.PAIR_MAX_MSGS = 12
M.ACTIVITY_TTL_MS = 18000
M.WAIT_TTL_MS = 120000
M.PREVIEW_MAX_BYTES = 72
M.THREAD_TTL_MS = 600000

export type Activity = {
	req_id: string,
	session: number?,
	tab: number?,
	bot: string,
	dir: "out" | "in",
	peer: string,
	pane: number,
	peer_pane: number,
	thread: string,
	hop: number,
	max_hops: number,
	text: string,
	at: number,
	expires_at: number,
}

export type ThreadState = {
	participants: { [string]: boolean },
	participant_panes: { [number]: boolean },
	hops: number,
	updated_at: number,
}

export type PeerCandidate = {
	pane: number,
	tab: number?,
	parent: number?,
	bot: string,
	state: string?,
	parked: boolean?,
	dispatch: boolean?,
	busy: boolean?,
	cwd: string?,
	model: string?,
	agent: string?,
}

function M.is_valid_thread_id(id: string?): boolean
	if type(id) ~= "string" or #id == 0 or #id > 32 then return false end
	return string.match(id, "^[A-Za-z0-9_-]+$") ~= nil
end

-- Trim UTF-8 string cleanly to at most max_bytes without splitting a multi-byte character.
function M.preview(text: string, max_bytes: number?): string
	local limit = max_bytes or M.PREVIEW_MAX_BYTES
	local clean = string.gsub(text, "%s+", " ")
	clean = string.gsub(clean, "^%s+", "")
	clean = string.gsub(clean, "%s+$", "")
	if #clean <= limit then return clean end
	local cut = limit
	-- Back up past UTF-8 continuation bytes (0x80..0xBF) so we never emit broken bytes.
	while cut > 0 do
		local b = string.byte(clean, cut + 1)
		if not b or b < 0x80 or b >= 0xC0 then break end
		cut -= 1
	end
	if cut <= 0 then return "" end
	return string.sub(clean, 1, cut) .. "…"
end

function M.format_message(
	from_label: string,
	from_pane: number?,
	thread_id: string,
	hop: number,
	max_hops: number,
	text: string,
	expect_reply: boolean?,
	cross_tab: boolean?
): string
	local who = if from_pane then (from_label .. " (pane " .. tostring(from_pane) .. ")") else from_label
	local header = string.format("[对讲 · 来自 %s · #%s · %d/%d]", who, thread_id, hop, max_hops)
	if expect_reply or not from_pane then return header .. "\n" .. text end
	local extra = if cross_tab then " --cross-tab" else ""
	local hint = string.format(
		'（如需回话，执行：botctl.sh say %d "回复内容" --thread %s%s）',
		from_pane,
		thread_id,
		extra
	)
	return header .. "\n" .. text .. "\n" .. hint
end

function M.new_thread_id(now_ms: number, seq: number): string
	local t = math.floor(now_ms) % 0xFFFFFFFF
	local s = seq % 0xFFFF
	return string.format("ic%08x%04x", t, s)
end

function M.is_family(anchor_pane: number?, anchor_parent: number?, p: PeerCandidate): boolean
	if anchor_pane == nil then return false end
	if p.parent == anchor_pane then return true end
	if anchor_parent ~= nil and p.pane == anchor_parent then return true end
	if anchor_parent ~= nil and p.parent == anchor_parent then return true end
	return false
end

function M.pick_target(
	peers: { PeerCandidate },
	target: string,
	anchor_pane: number?,
	anchor_tab: number?,
	allow_cross_tab: boolean?,
	anchor_parent: number?
): (PeerCandidate?, string?)
	local trimmed = string.gsub(string.gsub(target, "^%s+", ""), "%s+$", "")
	if trimmed == "" then return nil, "目标不能为空（请传 Bot 名或分块编号）" end
	local cross_tab = allow_cross_tab == true
	local as_num = tonumber(trimmed)
	if as_num and math.floor(as_num) == as_num then
		if anchor_pane and as_num == anchor_pane then return nil, "不能给自己发对讲消息" end
		for _, p in peers do
			if p.pane == as_num then
				local same_family = M.is_family(anchor_pane, anchor_parent, p)
				if (p.parked or p.dispatch) and not same_family and not cross_tab then
					return nil,
						"目标分块属于其他后台派单任务；如需跨组对讲请显式加 --cross-tab"
				end
				if not cross_tab and not same_family and (anchor_tab == nil or p.tab ~= anchor_tab) then
					return nil,
						"目标分块不在当前标签页或缺少源标签页信息；跨标签请显式加 --cross-tab"
				end
				return p, nil
			end
		end
		return nil, "当前窗口找不到可对讲的 Bot 分块 #" .. trimmed
	end
	if anchor_tab == nil and anchor_parent == nil and not cross_tab then
		return nil,
			"缺少发起分块的标签页信息，无法按名字定位同标签目标（请用 --cross-tab 或在 Tern 分块内执行）"
	end
	local same_group: { PeerCandidate } = {}
	local other_tab: { PeerCandidate } = {}
	for _, p in peers do
		if p.bot == trimmed and p.pane ~= anchor_pane then
			local same_family = M.is_family(anchor_pane, anchor_parent, p)
			local same_tab = anchor_tab ~= nil and p.tab == anchor_tab and not p.parked and not p.dispatch
			if same_family or same_tab then
				table.insert(same_group, p)
			elseif cross_tab then
				table.insert(other_tab, p)
			end
		end
	end
	local pool = if #same_group > 0 then same_group else other_tab
	if #pool == 0 then
		if anchor_tab ~= nil and not cross_tab then
			return nil,
				"当前标签页或同组派单里没有在线的 "
					.. trimmed
					.. " 分块；可先拉起或显式加 --cross-tab"
		end
		return nil, "找不到在线的 " .. trimmed .. " 分块（请先打开该 Bot 或改用 botctl.sh dispatch）"
	end
	-- Prefer idle non-busy peers over working peers, then lowest pane ID.
	local function rank(p: PeerCandidate): number
		if p.state == "idle" and not p.busy then return 1 end
		if p.state == "idle" then return 2 end
		if p.state == "working" then return 3 end
		if p.state == "waiting_input" then return 4 end
		return 5
	end
	table.sort(pool, function(a: PeerCandidate, b: PeerCandidate)
		local ra, rb = rank(a), rank(b)
		if ra ~= rb then return ra < rb end
		return a.pane < b.pane
	end)
	return pool[1], nil
end

export type InterruptPlan = {
	action: "reject" | "direct" | "interrupt",
	error: string?,
	state: string?,
}

function M.plan_say_delivery(
	is_ask: boolean,
	want_interrupt: boolean,
	target_state: string?,
	target_busy: boolean,
	is_steering: boolean,
	target_bot: string,
	target_pane: number
): InterruptPlan
	if is_ask and want_interrupt then
		return {
			action = "reject",
			error = "ask 不支持 --interrupt；实时纠偏请用 say --interrupt",
			state = target_state,
		}
	end
	if target_state == "waiting_input" then
		return {
			action = "reject",
			error = "目标分块 "
				.. target_bot
				.. " (#"
				.. tostring(target_pane)
				.. ") 正在等待人工确认，未强行打断",
			state = "waiting_input",
		}
	end
	if target_busy then
		return {
			action = "reject",
			error = if want_interrupt
				then "目标分块 "
					.. target_bot
					.. " (#"
					.. tostring(target_pane)
					.. ") 正处于同步 ask/dispatch 占用中，为避免截断回复已拒绝 --interrupt"
				else "目标分块 "
					.. target_bot
					.. " (#"
					.. tostring(target_pane)
					.. ") 正被其他请求占用，请稍后再试",
			state = "busy",
		}
	end
	local target_running = target_state == "working"
	if want_interrupt and target_running and is_steering then
		return {
			action = "reject",
			error = "目标分块 "
				.. target_bot
				.. " (#"
				.. tostring(target_pane)
				.. ") 正在执行实时纠偏，请勿并发中断",
			state = target_state,
		}
	end
	if is_ask and target_state ~= "idle" then
		return {
			action = "reject",
			error = "目标分块 "
				.. target_bot
				.. " (#"
				.. tostring(target_pane)
				.. ") 当前非空闲（"
				.. tostring(target_state)
				.. "）；ask 仅发送给空闲分块，避免回复串台",
			state = target_state,
		}
	end
	if not is_ask and want_interrupt and target_running then return { action = "interrupt", state = target_state } end
	return { action = "direct", state = target_state }
end

function M.new_store()
	-- Keyed by "<session>:<pane>" so sessions and same-name panes never overwrite each other.
	local activity: { [string]: Activity } = {}
	local threads: { [string]: ThreadState } = {}
	local pair_times: { [string]: { number } } = {}
	local seq = 0

	local function pair_key(from_pane: number?, to_pane: number): string
		return tostring(from_pane or 0) .. "->" .. tostring(to_pane)
	end

	local function act_key(session_id: number?, pane: number): string
		return (if session_id ~= nil then tostring(session_id) else "g") .. ":" .. tostring(pane)
	end

	local function prune(now_ms: number): boolean
		local changed = false
		for key, item in activity do
			if item.expires_at <= now_ms then
				activity[key] = nil
				changed = true
			end
		end
		for tid, th in threads do
			if th.updated_at + M.THREAD_TTL_MS <= now_ms then threads[tid] = nil end
		end
		for key, list in pair_times do
			local kept: { number } = {}
			for _, ts in list do
				if now_ms - ts < M.PAIR_WINDOW_MS then table.insert(kept, ts) end
			end
			pair_times[key] = if #kept > 0 then kept else nil
		end
		return changed
	end

	local function check_hop(
		thread_id: string?,
		sender_key: string,
		target_key: string,
		from_pane: number?,
		to_pane: number,
		now_ms: number
	): (boolean, string?, number?, string?)
		prune(now_ms)
		-- Independent per-pair sliding-window limiter stops spamming by rotating/omitting thread IDs.
		local pk = pair_key(from_pane, to_pane)
		local recent = pair_times[pk]
		if recent and #recent >= M.PAIR_MAX_MSGS then
			return false,
				nil,
				nil,
				"对讲过于频繁（60 秒内已达 "
					.. tostring(M.PAIR_MAX_MSGS)
					.. " 条），请稍候或人工介入"
		end
		if thread_id ~= nil and thread_id ~= "" then
			if not M.is_valid_thread_id(thread_id) then
				return false, nil, nil, "thread ID 仅允许字母、数字、_ 或 -（最长 32 位）"
			end
			local th = threads[thread_id]
			if not th then
				return false,
					nil,
					nil,
					"话题 #" .. thread_id .. " 不存在或已过期；请省略 --thread 发起新话题"
			end
			local sender_ok = th.participants[sender_key] == true
				and (from_pane == nil or th.participant_panes[from_pane] == true)
			local target_ok = th.participants[target_key] == true and th.participant_panes[to_pane] == true
			if not sender_ok or not target_ok then
				return false, nil, nil, "分块不属于话题 #" .. thread_id .. " 的参与双方，已拒绝续话"
			end
			local next_hop = th.hops + 1
			if next_hop > M.MAX_HOPS then
				return false,
					nil,
					nil,
					"已达到对讲跳数上限（"
						.. tostring(M.MAX_HOPS)
						.. " 跳），请人工介入或新开话题"
			end
			return true, thread_id, next_hop, nil
		end
		local candidate = ""
		repeat
			seq += 1
			candidate = M.new_thread_id(now_ms, seq)
		until not threads[candidate]
		return true, candidate, 1, nil
	end

	local function next_req_id(): string
		seq += 1
		return "req" .. tostring(seq)
	end

	local function record(opts: {
		req_id: string?,
		session: number?,
		tab: number?,
		from_bot: string?,
		from_pane: number?,
		to_bot: string,
		to_pane: number,
		thread_id: string,
		hop: number,
		text: string,
		now_ms: number,
		ttl_ms: number?,
	}): string
		local req_id = opts.req_id or next_req_id()
		local ttl = opts.ttl_ms or M.ACTIVITY_TTL_MS
		local snippet = M.preview(opts.text)
		local th = threads[opts.thread_id]
		if not th then
			th = { participants = {}, participant_panes = {}, hops = 0, updated_at = opts.now_ms }
			threads[opts.thread_id] = th
		end
		if opts.from_bot then th.participants[opts.from_bot] = true end
		th.participants[opts.to_bot] = true
		if opts.from_pane then th.participant_panes[opts.from_pane] = true end
		th.participant_panes[opts.to_pane] = true
		if opts.hop > th.hops then th.hops = opts.hop end
		th.updated_at = opts.now_ms
		local pk = pair_key(opts.from_pane, opts.to_pane)
		local list = pair_times[pk]
		if not list then
			list = {}
			pair_times[pk] = list
		end
		table.insert(list, opts.now_ms)
		local exp = opts.now_ms + ttl
		if opts.from_bot and opts.from_pane then
			activity[act_key(opts.session, opts.from_pane)] = {
				req_id = req_id,
				session = opts.session,
				tab = opts.tab,
				bot = opts.from_bot,
				dir = "out",
				peer = opts.to_bot,
				pane = opts.from_pane,
				peer_pane = opts.to_pane,
				thread = opts.thread_id,
				hop = opts.hop,
				max_hops = M.MAX_HOPS,
				text = snippet,
				at = opts.now_ms,
				expires_at = exp,
			}
		end
		activity[act_key(opts.session, opts.to_pane)] = {
			req_id = req_id,
			session = opts.session,
			tab = opts.tab,
			bot = opts.to_bot,
			dir = "in",
			peer = opts.from_bot or "终端",
			pane = opts.to_pane,
			peer_pane = opts.from_pane or 0,
			thread = opts.thread_id,
			hop = opts.hop,
			max_hops = M.MAX_HOPS,
			text = snippet,
			at = opts.now_ms,
			expires_at = exp,
		}
		return req_id
	end

	local function clear_request(req_id: string): boolean
		local changed = false
		for key, item in activity do
			if item.req_id == req_id then
				activity[key] = nil
				changed = true
			end
		end
		return changed
	end

	local function next_expiry(now_ms: number): number?
		local soonest: number? = nil
		for _, item in activity do
			if item.expires_at > now_ms then
				if soonest == nil or item.expires_at < soonest then soonest = item.expires_at end
			end
		end
		return soonest
	end

	-- Returns map keyed by tostring(pane) scoped to session_id.
	local function snapshot(now_ms: number, session_id: number?): { [string]: Activity }
		prune(now_ms)
		local out: { [string]: Activity } = {}
		for _, item in activity do
			if session_id == nil or item.session == nil or item.session == session_id then
				out[tostring(item.pane)] = {
					req_id = item.req_id,
					session = item.session,
					tab = item.tab,
					bot = item.bot,
					dir = item.dir,
					peer = item.peer,
					pane = item.pane,
					peer_pane = item.peer_pane,
					thread = item.thread,
					hop = item.hop,
					max_hops = item.max_hops,
					text = item.text,
					at = item.at,
					expires_at = item.expires_at,
				}
			end
		end
		return out
	end

	return {
		prune = prune,
		check_hop = check_hop,
		next_req_id = next_req_id,
		record = record,
		clear_request = clear_request,
		next_expiry = next_expiry,
		snapshot = snapshot,
	}
end

return M
