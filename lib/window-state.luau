--!strict
-- The host panel has one view per block, even when two windows show that block.
-- Its snapshot source can change on a window-tagged UI event; the data never does.
local state = {}

function state.key(window: string): string return "window_state:" .. window end

function state.failure_key(window: string, sid: number?): string
	return "last_failure:" .. window .. ":" .. (if sid then tostring(sid) else "default")
end

function state.read(window: string): any
	local ok, value = pcall(tern.kv.get, state.key(window))
	return if ok and type(value) == "table" then value else nil
end

-- JSON-shaped values: order matters for lists but not for object fields.
function state.equal(a: any, b: any): boolean
	if a == b then return true end
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	for k, v in a do
		if not state.equal(v, b[k]) then return false end
	end
	for k in b do
		if a[k] == nil then return false end
	end
	return true
end

-- Tern has no KV enumeration API. Use the persisted snapshot only to discover
-- candidate keys; check the current value through tern.kv before deleting one.
function state.stored_keys(): { string }
	local ok, value = pcall(
		function() return tern.json.decode(tern.fs.read(tern.plugin.data .. "/kv.json", 4 * 1024 * 1024)) end
	)
	local keys: { string } = {}
	if ok and type(value) == "table" then
		for k in value do
			if type(k) == "string" then table.insert(keys, k) end
		end
	end
	table.sort(keys)
	return keys
end

local LAUNCH_TTL = 5 * 60

function state.launch_is_recent(nonce: string): boolean
	local at = tonumber(string.match(nonce, "^(%d+)%-"))
	return at ~= nil and os.time() - at < LAUNCH_TTL
end

export type WidgetBucket = {
	session: number?,
	live: { any },
	fail: { [string]: any }?,
	watcher: string?,
}

export type WidgetCache = {
	active_session: number?,
	buckets: { [string]: WidgetBucket },
	published_view: any?,
}

local function session_key(tsid: number?): string return if tsid ~= nil then tostring(tsid) else "default" end

function state.clone_entry(entry: any): any
	if type(entry) ~= "table" then return entry end
	local copy = table.clone(entry)
	if type(entry.git) == "table" then copy.git = table.clone(entry.git) end
	return copy
end

function state.clone_entries(entries: { any }?): { any }
	local out: { any } = {}
	if type(entries) ~= "table" then return out end
	for _, entry in entries do
		table.insert(out, state.clone_entry(entry))
	end
	return out
end

function state.new_widget_cache(): WidgetCache return { active_session = nil, buckets = {}, published_view = nil } end

local function ensure_bucket(cache: WidgetCache, tsid: number?): WidgetBucket
	local k = session_key(tsid)
	local b = cache.buckets[k]
	if not b then
		local nb: WidgetBucket = { session = tsid, live = {}, fail = nil, watcher = nil }
		cache.buckets[k] = nb
		return nb
	end
	return b
end

local function live_widget_view(live: { any }): { any }
	local view: { any } = {}
	for _, e in live do
		table.insert(view, {
			pane = e.pane,
			bot = e.bot,
			cwd = e.cwd,
			state = e.state,
			unread = e.unread,
		})
	end
	return view
end

local function compute_widget_view(
	cache: WidgetCache,
	pane_session: number?,
	is_recent_failure: ((any) -> boolean)?
): any
	local tsid = if type(pane_session) == "number" then pane_session else cache.active_session
	local bucket = if tsid ~= nil then cache.buckets[session_key(tsid)] else cache.buckets["default"]
	if not bucket or bucket.session ~= tsid then return { session = tsid, live = {}, fail = nil, watcher = nil } end
	local valid_fail = if bucket.fail ~= nil and (not is_recent_failure or is_recent_failure(bucket.fail))
		then bucket.fail
		else nil
	return {
		session = tsid,
		live = live_widget_view(bucket.live),
		fail = if valid_fail
			then {
				pane = valid_fail.pane,
				line = valid_fail.line,
				status = valid_fail.status,
				at = valid_fail.at,
			}
			else nil,
		watcher = if valid_fail then bucket.watcher else nil,
	}
end

local function publish_widget_change(cache: WidgetCache, is_recent_failure: ((any) -> boolean)?): boolean
	local prev = cache.published_view
	local next_view = compute_widget_view(cache, nil, is_recent_failure)
	cache.published_view = next_view
	return not state.equal(prev, next_view)
end

function state.widget_view(cache: WidgetCache, pane_session: number?, is_recent_failure: ((any) -> boolean)?): any
	local view = compute_widget_view(cache, pane_session, is_recent_failure)
	if pane_session == nil then cache.published_view = view end
	return view
end

function state.widget_set_live(
	cache: WidgetCache,
	tsid: number?,
	live: { any },
	is_active: boolean,
	is_recent_failure: ((any) -> boolean)?
): boolean
	local bucket = ensure_bucket(cache, tsid)
	bucket.session = tsid
	bucket.live = state.clone_entries(live)
	if is_active then cache.active_session = tsid end
	return publish_widget_change(cache, is_recent_failure)
end

-- Never updates cache.active_session so background failures cannot hijack the displayed session.
function state.widget_set_failure(
	cache: WidgetCache,
	tsid: number?,
	fail: { [string]: any }?,
	watcher: string?,
	is_recent_failure: ((any) -> boolean)?
): boolean
	local bucket = ensure_bucket(cache, tsid)
	bucket.session = tsid
	bucket.fail = if type(fail) == "table" then table.clone(fail) else nil
	bucket.watcher = if bucket.fail ~= nil then watcher else nil
	return publish_widget_change(cache, is_recent_failure)
end

-- Immutable replacement: never mutates entries shared with snapshots.
function state.widget_patch_pane(
	cache: WidgetCache,
	pane: number,
	new_state: string?,
	unread: ("done" | "failed")?,
	clear_unread: boolean,
	is_recent_failure: ((any) -> boolean)?
): boolean
	local touched = false
	for k, bucket in cache.buckets do
		local replaced = false
		local next_live: { any } = {}
		for _, e in bucket.live do
			if e.pane == pane then
				local copy = state.clone_entry(e)
				if new_state ~= nil and copy.state ~= new_state then
					copy.state = new_state
					replaced = true
				end
				if clear_unread and copy.unread ~= nil then
					copy.unread = nil
					replaced = true
				elseif unread ~= nil and copy.unread ~= unread then
					copy.unread = unread
					replaced = true
				end
				table.insert(next_live, copy)
			else
				table.insert(next_live, e)
			end
		end
		if replaced then
			local next_bucket = table.clone(bucket)
			next_bucket.live = next_live
			cache.buckets[k] = next_bucket
			touched = true
		end
	end
	if not touched then return false end
	return publish_widget_change(cache, is_recent_failure)
end

function state.widget_evict_pane(cache: WidgetCache, pane: number, is_recent_failure: ((any) -> boolean)?): boolean
	local touched = false
	for k, bucket in cache.buckets do
		local next_live: { any } = {}
		local removed = false
		for _, e in bucket.live do
			if e.pane == pane then
				removed = true
			else
				table.insert(next_live, e)
			end
		end
		if removed then
			local next_bucket = table.clone(bucket)
			next_bucket.live = next_live
			cache.buckets[k] = next_bucket
			touched = true
		end
	end
	if not touched then return false end
	return publish_widget_change(cache, is_recent_failure)
end

function state.widget_evict_session(cache: WidgetCache, tsid: number?, is_recent_failure: ((any) -> boolean)?): boolean
	local k = session_key(tsid)
	local existed = cache.buckets[k] ~= nil
	cache.buckets[k] = nil
	if cache.active_session == tsid then cache.active_session = nil end
	if not existed and cache.active_session ~= nil then return false end
	return publish_widget_change(cache, is_recent_failure)
end

function state.attention_rank(entry: any): number?
	if type(entry) ~= "table" then return nil end
	if entry.state == "waiting_input" then return 1 end
	if entry.state == "exited" then return 2 end
	if entry.unread == "failed" then return 3 end
	if entry.unread == "done" then return 4 end
	return nil
end

--- Picks the highest-priority attention candidate preferring `pane ~= focused`.
--- Returns `(target, reason)` where `reason` is `"none"` or `"current"` when `target` is nil.
function state.pick_attention_target(list: { any }, focused: number?): (any?, string?)
	local candidates: { any } = {}
	local has_focused = false
	for _, e in list do
		local rank = state.attention_rank(e)
		if rank then
			if focused ~= nil and e.pane == focused then
				has_focused = true
			else
				table.insert(candidates, e)
			end
		end
	end
	if #candidates == 0 then return nil, if has_focused then "current" else "none" end
	table.sort(candidates, function(a, b)
		local ra, rb = state.attention_rank(a) or 99, state.attention_rank(b) or 99
		if ra ~= rb then return ra < rb end
		return (a.pane or 0) < (b.pane or 0)
	end)
	return candidates[1], nil
end

return state
