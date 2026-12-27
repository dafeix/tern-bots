--!strict
-- Pure Luau state & protocol helpers for same-tab Bot intercom (peers / say / ask).
-- No Tern globals so lune tests and luau-analyze can exercise everything directly.

local M = {}

M.MAX_HOPS = 8
M.ACTIVITY_TTL_MS = 18000
M.WAIT_TTL_MS = 120000
M.PREVIEW_MAX_BYTES = 72
M.THREAD_TTL_MS = 600000

export type Activity = {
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
	hops: number,
	updated_at: number,
}

export type PeerCandidate = {
	pane: number,
	tab: number?,
	bot: string,
	state: string?,
	parked: boolean?,
	cwd: string?,
	model: string?,
	agent: string?,
}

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
	expect_reply: boolean?
): string
	local who = if from_pane then (from_label .. " (pane " .. tostring(from_pane) .. ")") else from_label
	local header = string.format("[对讲 · 来自 %s · #%s · %d/%d]", who, thread_id, hop, max_hops)
	if expect_reply or not from_pane then return header .. "\n" .. text end
	local hint =
		string.format('（如需回话，执行：botctl.sh say %d "回复内容" --thread %s）', from_pane, thread_id)
	return header .. "\n" .. text .. "\n" .. hint
end

function M.new_thread_id(now_ms: number, seq: number): string
	local t = math.floor(now_ms) % 0xFFFF
	local s = seq % 0xFF
	return string.format("ic%04x%02x", t, s)
end

function M.pick_target(
	peers: { PeerCandidate },
	target: string,
	anchor_pane: number?,
	anchor_tab: number?
): (PeerCandidate?, string?)
	local trimmed = string.gsub(string.gsub(target, "^%s+", ""), "%s+$", "")
	if trimmed == "" then return nil, "目标不能为空（请传 Bot 名或分块编号）" end
	local as_num = tonumber(trimmed)
	if as_num and math.floor(as_num) == as_num then
		if anchor_pane and as_num == anchor_pane then return nil, "不能给自己发对讲消息" end
		for _, p in peers do
			if p.pane == as_num then
				if p.parked then return nil, "目标分块正在后台停靠，无法对讲" end
				return p, nil
			end
		end
		return nil, "当前窗口找不到可对讲的 Bot 分块 #" .. trimmed
	end
	local same_tab: { PeerCandidate } = {}
	local other_tab: { PeerCandidate } = {}
	for _, p in peers do
		if p.bot == trimmed and not p.parked and p.pane ~= anchor_pane then
			if anchor_tab ~= nil and p.tab == anchor_tab then
				table.insert(same_tab, p)
			else
				table.insert(other_tab, p)
			end
		end
	end
	local pool = if #same_tab > 0 then same_tab else other_tab
	if #pool == 0 then
		return nil, "找不到在线的 " .. trimmed .. " 分块（请先打开该 Bot 或改用 botctl.sh dispatch）"
	end
	if #same_tab == 0 and anchor_tab ~= nil then
		return nil,
			"当前标签页没有在线的 "
				.. trimmed
				.. " 分块；可先分屏打开，或直接用分块编号指定"
	end
	-- Prefer idle peers over working peers, then avoid waiting_input, then lowest pane ID.
	local function rank(st: string?): number
		if st == "idle" then return 1 end
		if st == "working" then return 2 end
		if st == "waiting_input" then return 3 end
		return 4
	end
	table.sort(pool, function(a: PeerCandidate, b: PeerCandidate)
		local ra, rb = rank(a.state), rank(b.state)
		if ra ~= rb then return ra < rb end
		return a.pane < b.pane
	end)
	return pool[1], nil
end

function M.new_store()
	local activity: { [string]: Activity } = {}
	local threads: { [string]: ThreadState } = {}
	local seq = 0

	local function prune(now_ms: number): boolean
		local changed = false
		for bot, item in activity do
			if item.expires_at <= now_ms then
				activity[bot] = nil
				changed = true
			end
		end
		for tid, th in threads do
			if th.updated_at + M.THREAD_TTL_MS <= now_ms then threads[tid] = nil end
		end
		return changed
	end

	local function check_hop(
		thread_id: string?,
		_sender_key: string,
		_target_key: string,
		now_ms: number
	): (boolean, string?, number?, string?)
		prune(now_ms)
		local tid = if thread_id and thread_id ~= "" then thread_id else nil
		if tid then
			local th = threads[tid]
			if th then
				local next_hop = th.hops + 1
				if next_hop > M.MAX_HOPS then
					return false,
						nil,
						nil,
						"已达到对讲跳数上限（"
							.. tostring(M.MAX_HOPS)
							.. " 跳），请人工介入或新开话题"
				end
				return true, tid, next_hop, nil
			end
		else
			seq += 1
			tid = M.new_thread_id(now_ms, seq)
		end
		-- New thread starts at hop 1.
		return true, tid, 1, nil
	end

	local function is_reply(thread_id: string?, sender_key: string, target_key: string, now_ms: number): boolean
		prune(now_ms)
		if not thread_id or thread_id == "" then return false end
		local th = threads[thread_id]
		if not th then return false end
		return th.participants[sender_key] == true and th.participants[target_key] == true
	end

	local function record(opts: {
		from_bot: string?,
		from_pane: number?,
		to_bot: string,
		to_pane: number,
		thread_id: string,
		hop: number,
		text: string,
		now_ms: number,
		ttl_ms: number?,
	})
		local ttl = opts.ttl_ms or M.ACTIVITY_TTL_MS
		local snippet = M.preview(opts.text)
		local th = threads[opts.thread_id]
		if not th then
			th = { participants = {}, hops = 0, updated_at = opts.now_ms }
			threads[opts.thread_id] = th
		end
		if opts.from_bot then th.participants[opts.from_bot] = true end
		th.participants[opts.to_bot] = true
		if opts.hop > th.hops then th.hops = opts.hop end
		th.updated_at = opts.now_ms
		local exp = opts.now_ms + ttl
		if opts.from_bot and opts.from_pane then
			activity[opts.from_bot] = {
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
		activity[opts.to_bot] = {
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
	end

	local function clear_thread(thread_id: string)
		for bot, item in activity do
			if item.thread == thread_id then activity[bot] = nil end
		end
	end

	local function snapshot(now_ms: number): { [string]: Activity }
		prune(now_ms)
		local out: { [string]: Activity } = {}
		for bot, item in activity do
			out[bot] = {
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
		return out
	end

	return {
		prune = prune,
		check_hop = check_hop,
		is_reply = is_reply,
		record = record,
		clear_thread = clear_thread,
		snapshot = snapshot,
	}
end

return M
