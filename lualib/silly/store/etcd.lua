local silly = require "silly"
local task = require "silly.task"
local time = require "silly.time"
local logger = require "silly.logger"
local grpc = require "silly.net.grpc"
local code = require "silly.net.grpc.code"
local v3proto = require "silly.store.etcd.v3.proto"
local queue = require "silly.adt.queue"
local channel = require "silly.sync.channel"
local pb = require "pb"

local DEFAULT_TTL<const> = 5000
local RETRY_CONN_WAIT<const> = 500

---@class silly.store.etcd.keepalive
---@field deadline integer
---@field nextkeepalive integer

---@class silly.store.etcd.watcher
---@field watchid integer
---@field client silly.store.etcd.client?
---@field created boolean -- The server has confirmed this watch at least once.
---@field err string?
---@field createreq silly.store.etcd.WatchCreateRequest
---@field outch silly.sync.channel<silly.store.etcd.WatchResponse>
local watcher = {}
local watcher_mt = { __index = watcher }

---@class silly.store.etcd.client
---@field closed boolean
---@field dialtimeout integer
---@field conn silly.net.grpc.client.conn
---@field retry integer
---@field retry_sleep integer
---@field keepalives table<integer, silly.store.etcd.keepalive>
---@field keepalivetimeout integer
---@field keepaliveco thread?
---@field keepstream silly.net.grpc.client.bstream?
---@field watchidx integer
---@field watchers table<integer, silly.store.etcd.watcher>
---@field watchreqc silly.sync.channel<silly.store.etcd.WatchRequest|true>
---@field watchco thread?
---@field watchstream silly.net.grpc.client.bstream?
---@field kv silly.net.grpc.client.service
---@field lease silly.net.grpc.client.service
---@field watch_ silly.net.grpc.client.service
local M = {}

local type = type
local pairs = pairs
local next = next
local assert = assert
local error = error
local sub = string.sub
local char = string.char
local sleep = time.sleep
local setmetatable = setmetatable

local no_prefix_end = "\0"

local sort_order_num <const> = {
	NONE = pb.enum(".etcdserverpb.RangeRequest.SortOrder", "NONE"),
	ASCEND = pb.enum(".etcdserverpb.RangeRequest.SortOrder", "ASCEND"),
	DESCEND = pb.enum(".etcdserverpb.RangeRequest.SortOrder", "DESCEND"),
}

local sort_target_num <const> = {
	KEY = pb.enum(".etcdserverpb.RangeRequest.SortTarget", "KEY"),
	VERSION = pb.enum(".etcdserverpb.RangeRequest.SortTarget", "VERSION"),
	CREATE = pb.enum(".etcdserverpb.RangeRequest.SortTarget", "CREATE"),
	MOD = pb.enum(".etcdserverpb.RangeRequest.SortTarget", "MOD"),
	VALUE = pb.enum(".etcdserverpb.RangeRequest.SortTarget", "VALUE"),
}

---@alias silly.store.etcd.WatchFilterType 0|1
local NOPUT<const> = pb.enum(".etcdserverpb.WatchCreateRequest.FilterType", "NOPUT")
local NODELETE<const> = pb.enum(".etcdserverpb.WatchCreateRequest.FilterType", "NODELETE")

local watch_retry_status <const> = {
	[code.OK] = true,
	-- A disconnect without gRPC trailers also reports UNKNOWN.
	[code.UNKNOWN] = true,
	[code.UNAVAILABLE] = true,
	[code.INTERNAL] = true,
}

---@param key string
---@return string
local function prefix_end(key)
	for i = #key, 1, -1 do
		local n = key:byte(i)
		if n < 0xff then
			return sub(key, 1, i - 1) .. char(n + 1)
		end
	end
	return no_prefix_end
end

---@param options table
---@return table
local function range_request(options)
	-- A computed range_end must not affect the next use of the caller's table.
	local req = {}
	for k, v in pairs(options) do
		req[k] = v
	end
	local prefix, fromkey = req.prefix, req.fromkey
	if prefix or fromkey then
		if req.range_end ~= nil or (prefix and fromkey) then
			error("use at most one of prefix, fromkey and range_end", 3)
		end
		local key = req.key
		req.range_end = prefix and prefix_end(key) or no_prefix_end
		if key == "" then
			-- etcd matches all keys when both key and range_end are "\0".
			req.key = no_prefix_end
		end
		req.prefix = nil
		req.fromkey = nil
	end
	return req
end

---@param c silly.store.etcd.client
---@param resp silly.store.etcd.LeaseKeepAliveResponse
local function lease_recv_keepalive(c, resp)
	local keepalives = c.keepalives
	local ka = keepalives[resp.ID]
	if not ka then
		return
	end
	if resp.TTL <= 0 then
		keepalives[resp.ID] = nil
		return
	end
	local ttl = resp.TTL
	local now = time.now()
	ka.deadline = now + ttl
	ka.nextkeepalive = now + ttl // 3
end

---@param args {c:silly.store.etcd.client, stream:silly.net.grpc.client.bstream}
local function lease_send_task(args)
	local c = args.c
	local stream = args.stream
	local keepalives = c.keepalives
	while c.keepstream == stream do
		local tosend = {}
		local now = time.now()
		for id, ka in pairs(keepalives) do
			if ka.nextkeepalive <= now then
				tosend[#tosend + 1] = id
			end
		end
		for i = 1, #tosend do
			local id = tosend[i]
			local ok, err = stream:write {
				ID = id,
			}
			if not ok then
				logger.warn("[etcd] lease keepalive id:", id, "send error:", err)
				return
			end
		end
		time.sleep(RETRY_CONN_WAIT)
	end
end

---@param c silly.store.etcd.client
local function lease_recv_task(c)
	while not c.closed do
		local stream, err = c.lease:LeaseKeepAlive()
		-- close() cannot release a stream that LeaseKeepAlive() has not returned yet.
		if c.closed then
			if stream then
				stream:close()
			end
			break
		end
		if not stream then
			logger.warn("[etcd] lease keepalive stream error:", err)
		else
			c.keepstream = stream
			task.fork(lease_send_task, {c = c, stream = stream})
			while true do
				local res = stream:read()
				if not res or c.closed then
					break
				end
				---@cast res silly.store.etcd.LeaseKeepAliveResponse
				lease_recv_keepalive(c, res)
			end
			if c.closed then
				break
			end
			c.keepstream = nil
			stream:close()
			logger.warn("[etcd] lease keepalive read error:", stream.message)
		end
		time.sleep(RETRY_CONN_WAIT)
	end
	c.keepaliveco = nil
end

---@param w silly.store.etcd.watcher
---@param err string
---@return silly.store.etcd.client?
local function watch_close(w, err)
	local c = w.client
	if not c then
		return nil
	end
	c.watchers[w.watchid] = nil
	w.client = nil
	w.err = err
	w.outch:close()
	return c
end

---@param watchers table<integer, silly.store.etcd.watcher>
---@param err string
local function watch_closeall(watchers, err)
	for _, w in pairs(watchers) do
		watch_close(w, err)
	end
end

---@param args {
---    c:silly.store.etcd.client,
---    stream:silly.net.grpc.client.bstream,
---    pending:silly.adt.queue<integer>,
---}
local function watch_recv_task(args)
	local c = args.c
	local stream = args.stream
	local pending = args.pending
	local watchers = c.watchers
	while true do
		local res = stream:read()
		-- While read() waits, the client may close or watch_request_task may reconnect.
		-- Don't deliver stale events or let an old read error clear the new stream.
		if stream ~= c.watchstream then
			return
		end
		if not res then
			local status = stream.status or code.UNKNOWN
			if watch_retry_status[status] then
				logger.warn("[etcd] watch stream read error:", stream.message)
			else
				-- A gRPC error ends the shared stream, so it affects every watch.
				local err = stream.message
				if not err or err == "" then
					err = code[status] or "watch stream error"
				end
				watch_closeall(watchers, err)
			end
			c.watchstream = nil
			-- watch_request_task may be blocked in write() or pop(), so we need both wakeups.
			stream:close()
			c.watchreqc:push(true)
			return
		end
		---@cast res silly.store.etcd.WatchResponse
		-- etcd replies in order but uses ID -1 when it rejects a watch.
		local watchid = res.created and pending:pop() or res.watch_id
		local w = watchers[watchid]
		if not w then
			goto continue
		end
		if res.canceled then
			local reason = res.cancel_reason
			if res.compact_revision > 0 then
				reason = "watch compacted at revision " .. res.compact_revision
			elseif not reason or reason == "" or reason == "nil" then
				-- protoc can set the default for this field to the string "nil".
				reason = "watch canceled"
			end
			watch_close(w, reason)
			goto continue
		end
		if res.created then
			-- Only the first reply belongs to watch(). Hide later replies from read().
			if w.created then
				goto continue
			end
			w.created = true
			local req = w.createreq
			if (req.start_revision or 0) == 0 then
				-- Starting from zero again would skip changes made while offline.
				req.start_revision = res.header.revision
			end
		else
			local events = res.events
			local n = #events
			if n > 0 then
				w.createreq.start_revision = events[n].kv.mod_revision + 1
			elseif res.header.revision > 0 then
				-- A progress reply covers all changes through this revision.
				w.createreq.start_revision = res.header.revision + 1
			end
		end
		w.outch:push(res)
		::continue::
	end
end

---@param c silly.store.etcd.client
---@return silly.net.grpc.client.bstream?
local function watch_connect(c)
	-- A permanent stream error removes all watches. Only a new watch needs a new stream.
	while not c.closed and next(c.watchers) do
		local stream, err = c.watch_:Watch()
		if stream then
			---@cast stream silly.net.grpc.client.bstream
			return stream
		end
		if c.closed then
			return nil
		end
		logger.warn("[etcd] watch stream error:", err)
		sleep(RETRY_CONN_WAIT)
	end
end

---@param c silly.store.etcd.client
local function watch_request_task(c)
	local watchers = c.watchers
	local watchreqc = c.watchreqc
	while true do
		-- Cancels and wakeups belong to the old stream. If we add requests we cannot
		-- rebuild, save them before clearing the queue.
		-- During watch_connect(), c.watchstream is nil, so watch() and cancel()
		-- update watchers without queuing requests. Once we set c.watchstream, we
		-- rebuild the queue without yielding, so each active watch gets one CREATE.
		watchreqc:clear()
		local stream = watch_connect(c)
		if not stream then
			break
		end
		-- client:close() cannot close a stream that Watch() has not returned yet.
		if c.closed then
			stream:close()
			break
		end
		c.watchstream = stream
		local pending = queue.new()
		task.fork(watch_recv_task, {c = c, stream = stream, pending = pending})

		-- Send requests after the loop. Calling stream:write() inside the loop can
		-- yield and let another coroutine change the watchers table.
		for _, w in pairs(watchers) do
			watchreqc:push({create_request = w.createreq})
		end

		while true do
			local req = watchreqc:pop()
			-- The reader may have closed the stream after this request woke us.
			if not req or stream ~= c.watchstream then
				break
			end
			---@cast req silly.store.etcd.WatchRequest
			local create = req.create_request
			if create then
				local id = create.watch_id
				if not watchers[id] then
					-- Canceled while another request was waiting for the send window.
					goto continue
				end
				-- A cancel during write() must leave this ID in pending for the late reply.
				pending:push(id)
			end
			local ok, err = stream:write(req)
			if not ok then
				if c.watchstream == stream then
					c.watchstream = nil
					stream:close()
					logger.warn("[etcd] watch stream write error:", err)
				end
				break
			end
			::continue::
		end
	end
	c.watchco = nil
end

---Read events or a progress notification. A compaction error includes the revision.
---@param self silly.store.etcd.watcher
---@return silly.store.etcd.WatchResponse?, string? error
function watcher:read()
	-- Deliver queued events before reporting why the watch ended.
	local res, err = self.outch:pop()
	if res then
		return res, nil
	end
	return nil, self.err or err
end

---Stop locally, even while disconnected. read() still returns queued events.
---@param self silly.store.etcd.watcher
function watcher:cancel()
	local c = watch_close(self, "watch canceled")
	if c and c.watchstream then
		-- During reconnect, etcd ignores CANCEL if we skipped this watch's CREATE.
		c.watchreqc:push {cancel_request = {watch_id = self.watchid}}
	end
end

local mt = { __index = M }
---@param opts {
---	endpoints:string[],	--etcd server address
---	retry:integer|nil,	--retry times
---	retry_sleep:integer|nil,--retry sleep time(ms)
---	dialtimeout:number|nil, --timeout
---}
---@return silly.store.etcd.client?, string? error
function M.newclient(opts)
	local conn, err = grpc.newclient {
		targets = opts.endpoints
	}
	if not conn then
		return nil, err
	end
	local dialtimeout = opts.dialtimeout or 0
	local keepalivetimeout = dialtimeout == 0 and DEFAULT_TTL or (dialtimeout + 1000)
	local proto = v3proto.loaded["etcdv3.proto"]
	---@type silly.store.etcd.client
	local c = {
		closed = false,
		conn = conn,
		retry = opts.retry or 5,
		retry_sleep = opts.retry_sleep or 1000,
		dialtimeout = dialtimeout,
		keepalives = {},
		keepaliveco = nil,
		keepalivetimeout = keepalivetimeout,
		keepstream = nil,
		watchidx = 1,
		watchers = {},
		watchstream = nil,
		watchreqc = channel.new(),
		kv = assert(grpc.newservice(conn, proto, "KV")),
		lease = assert(grpc.newservice(conn, proto, "Lease")),
		watch_ = assert(grpc.newservice(conn, proto, "Watch")),
	}
	setmetatable(c, mt)
	return c
end

---@param req {
---    key:string,                --The key to store (required)
---    value:string,              --The value to store (required)
---    lease:integer|nil,         --Optional lease ID for the key-value pair
---    prev_kv:boolean|nil,       --If true, returns the previous key-value pair
---    ignore_value:boolean|nil,  --If true, etcd updates the key using its current value.
---    ignore_lease:boolean|nil,  --If true, etcd updates the key using its current lease.
---}
---@return {
---    header:silly.store.etcd.ResponseHeader, -- The response header
---    prev_kv:silly.store.etcd.KeyValue,    -- If `prev_kv` was set, returns the previous key-value pair
---}|nil
--- @return string|nil
function M.put(self, req)
	local res, err
	for i = 1, self.retry do
		res, err = self.kv:Put(req)
		if res then
			break
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

---Read a key or range. Use at most one of prefix, fromkey and range_end.
---@param options {
---	key:string,	--The key to get (required)
---	prefix:boolean|nil,	--If true, returns all keys with the prefix
---	fromkey:boolean|nil,	--If true, read from this key onward.
---	range_end:string|nil,	--Exclusive upper bound. "\0" means no upper bound.
---	limit:number|nil,	--Limits the number of keys to return
---	revision:number|nil,	--The point-in-time of the key-value store to use for the range.
---	sort_order:'NONE'|'ASCEND'|'DESCEND'|nil, --The order for returned sorted results.
---	sort_target:'KEY'|'VERSION'|'CREATE'|'MOD'|'VALUE'|nil, --The key-value field to use for sorting.
---	serializable:boolean|nil, --Sets the range request to use serializable member-local reads.
---	keys_only:boolean|nil, --If true, returns only the keys and not the values.
---	count_only:boolean|nil, --If true, returns only the count of the keys.
---	min_mod_revision:number|nil, --The lower bound for returned key mod revisions.
---	max_mod_revision:number|nil, --The upper bound for returned key mod revisions.
---	min_create_revision:number|nil, --The lower bound for returned key create revisions
---	max_create_revision:number|nil, --The upper bound for returned key create revisions
---}
---@return {
---	header:silly.store.etcd.ResponseHeader, -- The response header
---	kvs:silly.store.etcd.KeyValue[],      -- The key-value pairs
---	more:boolean,                -- Indicates whether there are more keys to return
---	count:number,                -- The number of keys
--- }|nil
--- @return string|nil
function M.get(self, options)
	local res, err
	local req = range_request(options)
	local target = req.sort_target
	if target then
		local order = req.sort_order
		if target == "KEY" and order == "ASCEND" then
			order = "NONE"
		end
		req.sort_order = sort_order_num[order]
		req.sort_target = sort_target_num[target]
	end
	for i = 1, self.retry do
		res, err = self.kv:Range(req)
		if res then
			break
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

---Delete a key or range. A missing key or conflicting range options raise an error.
---Use at most one of prefix, fromkey and range_end.
---@param options {
---     key:string,           -- The key to delete (required)
--- 	prefix:boolean|nil,   -- If true, deletes all keys with the prefix
---	fromkey:boolean|nil,  -- If true, deletes from key onward. An empty key deletes all keys.
---	range_end:string|nil, -- Exclusive upper bound. "\0" means no upper bound.
---	prev_kv:boolean|nil,  -- If true, returns the previous key-value pair
---}
---@return {
---	header:silly.store.etcd.ResponseHeader, -- The response header
---     deleted:integer,            -- Number of keys deleted
---     prev_kvs:silly.store.etcd.KeyValue[], -- If `prev_kv` was set, the previous key-value pairs will be returned.
---}|nil
---@return string|nil
function M.delete(self, options)
	if type(options.key) ~= "string" then
		error("delete requires a string key", 2)
	end
	local res, err
	local req = range_request(options)
	for i = 1, self.retry do
		res, err = self.kv:DeleteRange(req)
		if res then
			return res, err
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

--- @param req {
---     revision:integer,      -- The revision to compact (required)
---     physical:boolean|nil,  -- If true, forces a physical compaction
--- }
--- @return {
---	header:silly.store.etcd.ResponseHeader, -- The response header
--- }|nil
--- @return string|nil
function M.compact(self, req)
	local res, err
	for i = 1, self.retry do
		res, err = self.kv:Compact(req)
		if res then
			break
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

--- @param req {
---     TTL:integer,    -- The TTL (time-to-live) for the lease (required)
--- 	ID:integer,     -- The lease ID to grant (optional)
--- }
--- @return {
--- 	header:silly.store.etcd.ResponseHeader, -- The response header
---     ID:integer,     -- The lease ID granted
---     TTL:integer,    -- The TTL (time-to-live) for the lease
---     error:string,
--- }|nil
--- @return string|nil
function M.grant(self, req)
	local res, err
	for i = 1, self.retry do
		res, err = self.lease:LeaseGrant(req)
		if res then
			break
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

--- @param req {
---     ID:integer,  -- The lease ID to revoke (required)
--- }
--- @return {
--- 	header:silly.store.etcd.ResponseHeader, -- The response header
--- }|nil
--- @return string|nil
function M.revoke(self, req)
	local res, err
	for i = 1, self.retry do
		res, err = self.lease:LeaseRevoke(req)
		if res then
			break
		end
		sleep(self.retry_sleep)
	end
	return res, err
end

---@param req {
---	ID:integer,  -- The lease ID to query (required)
---	keys:boolean, -- If true, queries all keys attached to the lease
---}
---@return {
---	header:silly.store.etcd.ResponseHeader, -- The response header
---	ID:integer,  -- The lease ID from the keep alive request
---	TTL:integer, -- The remaining TTL in seconds for the lease; the lease will expire in under TTL+1 seconds
---	grantedTTL:integer, -- The initial granted time in seconds upon lease creation/renewal
---	keys:string[], -- The list of keys attached to this lease
---}
---@return string|nil
function M.ttl(self, req)
	return self.lease:LeaseTimeToLive(req)
end

---@return {
---	leases:{
---		ID:integer,  -- The lease ID
---	}[],                 -- The list of leases
---}
function M.leases(self)
	return self.lease:LeaseLeases()
end

---@param id integer
function M.keepalive(self, id)
	local keepalives = self.keepalives
	if self.closed or keepalives[id] then
		return
	end
	local now = time.now()
	keepalives[id] = {
		nextkeepalive = now,
		deadline = now + self.keepalivetimeout,
	}
	if not self.keepaliveco then
		self.keepaliveco = task.fork(lease_recv_task, self)
	end
end

---Wait for the server to confirm the watch. A permanent gRPC error ends all watches on the stream.
---Watch a key or range. Use at most one of prefix, fromkey and range_end.
--- @param options {
---     key:string,                        -- The key to watch (required)
---     start_revision:integer|nil,        -- First revision to include. Zero or nil watches new changes.
---     prefix:boolean|nil,                -- If true, watches a prefix of keys (optional)
---     range_end:string|nil,              -- Exclusive upper bound. "\0" means no upper bound.
---     fromkey:boolean|nil,               -- Watch from this key onward.
---     filter_put:boolean|nil,            -- Skip put events.
---     filter_delete:boolean|nil,         -- Skip delete events.
---     prev_kv:boolean|nil,               -- Include the previous value.
---     progress_notify:boolean|nil,       -- If true, sends a progress notification for the watch (optional)
--- }
--- @return silly.store.etcd.watcher?, string? error
function M.watch(self, options)
	if self.closed then
		return nil, "client closed"
	end
	-- Each watch updates its own start revision when the stream reconnects.
	local req = range_request(options)
	local filters
	if req.filter_put then
		filters = {NOPUT}
	end
	if req.filter_delete then
		filters = filters or {}
		filters[#filters + 1] = NODELETE
	end
	req.filter_put = nil
	req.filter_delete = nil
	req.filters = filters
	local id = self.watchidx
	self.watchidx = self.watchidx + 1
	---@cast req silly.store.etcd.WatchCreateRequest
	req.watch_id = id
	---@type silly.store.etcd.watcher
	local w = {
		watchid = id,
		client = self,
		created = false,
		outch = channel.new(),
		createreq = req,
	}
	setmetatable(w, watcher_mt)
	self.watchers[id] = w
	-- We only need to push if the stream is already open. When watch_request_task
	-- opens a stream, it rebuilds watchreqc from self.watchers, including this watch.
	if self.watchstream then
		self.watchreqc:push({create_request = req})
	elseif not self.watchco then
		self.watchco = task.fork(watch_request_task, self)
	end
	local res, err = w:read()
	if not res then
		return nil, err
	end
	return w, nil
end

---@param self silly.store.etcd.client
function M.close(self)
	if self.closed then
		return
	end
	self.closed = true
	local watchstream = self.watchstream
	if watchstream then
		self.watchstream = nil
		watchstream:close()
	end
	local keepstream = self.keepstream
	if keepstream then
		self.keepstream = nil
		keepstream:close()
	end
	self.conn:close()
	self.watchreqc:close()
	watch_closeall(self.watchers, "client closed")
end

return M
