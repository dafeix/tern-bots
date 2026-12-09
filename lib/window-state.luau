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

return state
