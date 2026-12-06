local task = require "silly.task"
local queue = require "silly.adt.queue"
local tcp = require "silly.net.tcp"
local mutex = require "silly.sync.mutex"
local type = type
local pairs = pairs
local assert = assert
local tostring = tostring
local tonumber = tonumber
local sub = string.sub
local errno = require "silly.errno"
local ECLOSED<const> = errno.CLOSED
local upper = string.upper
local format = string.format
local qnew = queue.new
local qpush = queue.push
local qpop = queue.pop

---@class silly.store.redis.session
---@field sock silly.net.tcp.conn
---@field readco thread|false
---@field waitq silly.adt.queue

---@class silly.store.redis
---@field addr string
---@field auth string
---@field db integer
---@field package session silly.store.redis.session|false
---@field package connecting silly.net.tcp.conn|false
---@field package closed boolean
---@field [string] fun(self:silly.store.redis, ...):boolean, string|number|table|nil
local redis = {}
local redis_mt = { __index = redis }
local header = "+-:*$"
local response_header = {}
response_header[header:byte(1)] = function (sock, res)        --'+'
	return true, true, res
end
response_header[header:byte(2)] = function (sock, res)        --'-'
	return true, false, res
end
response_header[header:byte(3)] = function (sock, res)        --':'
	return true, true, tonumber(res)
end
response_header[header:byte(5)] = function (sock, res)        --'$'
	local nr = tonumber(res)
	if not nr then
		return false, "invalid bulk length", nil
	end
	if nr < 0 then
		return true, true, nil
	end
	local param, err = sock:read(nr + 2)
	if not param then
		return false, err, nil
	end
	return true, true, sub(param, 1, -3)
end
local function read_response(sock)
	local data, err = sock:read("\n")
	if not data then
		return false, err, nil
	end
	---@cast data string
	local head = data:byte(1)
	local func = response_header[head]
	if not func then
		return false, "unsupported response header", nil
	end
	return func(sock, sub(data, 2, -3))
end

response_header[header:byte(4)] = function (sock, res)        --'*'
	local nr = tonumber(res)
	if not nr then
		return false, "invalid array length", nil
	end
	if nr < 0 then
		return true, true, nil
	end
	local cmd_success = true
	local cmd_res = {}
	for i = 1, nr do
		local ok, success, data = read_response(sock)
		if not ok then
			return false, success, nil
		end
		cmd_success = cmd_success and success
		cmd_res[i] = data
	end
	return true, cmd_success, cmd_res
end

local function cache_(func)
	return setmetatable({}, { __mode = "kv", __index = func })
end

local cache_head = cache_(function (self, key)
	local s = format("*%d", key)
	self[key] = s
	return s
end)

local cache_count = cache_(function (self, key)
	local s = format("\r\n$%d\r\n", key)
	self[key] = s
	return s
end)

local function compose(cmd, param)
	assert(type(param) == "table")
	local count = #param
	local lines = {
		cache_head[count + 1],
		cache_count[#cmd],
		cmd,
	}
	local idx = 4
	for i = 1, count do
		local v = tostring(param[i])
		lines[idx] = cache_count[#v]
		idx = idx + 1
		lines[idx] = v
		idx = idx + 1
	end
	lines[idx] = "\r\n"
	return lines
end

local function composetable(cmd, out)
	local len = #cmd
	local oi = #out + 1
	out[oi] = cache_head[len]
	oi = oi + 1
	for i = 1, len do
		local v = tostring(cmd[i])
		out[oi] = cache_count[#v]
		oi = oi + 1
		out[oi] = v
		oi = oi + 1
	end
	out[oi] = "\r\n"
end

local function handshake(sock, cmd, p1)
	local data = compose(cmd, {p1})
	local ok, err = sock:write(data)
	if not ok then
		return false, err
	end
	local ok, success, err = read_response(sock)
	if not ok then
		return false, success
	end
	return success, err
end

---@class silly.store.redis.connect.opts
---@field addr string
---@field auth string?
---@field db integer?

---@param config silly.store.redis.connect.opts
---@return silly.store.redis
function redis.new(config)
	local obj = {
		session = false,
		connecting = false,
		addr = config.addr,
		auth = config.auth or "",
		db = config.db or 0,
		closed = false,
	}
	return setmetatable(obj, redis_mt)
end

function redis:select()
	assert(not "please specify the db when redis.new")
end

local connect_lock = mutex.new()
---@param redis silly.store.redis
local function connect_to_redis(redis)
	local ok
	local l<close> = connect_lock:lock(redis)
	if redis.closed then
		return nil, ECLOSED
	end
	local session = redis.session
	if session then
		return session, nil
	end
	local sock, err = tcp.connect(redis.addr)
	if not sock then
		return nil, err
	end
	if redis.closed then
		sock:close()
		return nil, ECLOSED
	end
	redis.connecting = sock
	ok = true
	local auth = redis.auth
	local db = redis.db
	if auth ~= "" then
		ok, err = handshake(sock, "AUTH", auth)
	end
	if ok and db ~= 0 then
		ok, err = handshake(sock, "SELECT", db)
	end
	redis.connecting = false
	if not ok then
		sock:close()
		return nil, err
	end
	if redis.closed then
		sock:close()
		return nil, ECLOSED
	end
	session = {
		sock = sock,
		readco = false,
		waitq = qnew(),
	}
	redis.session = session
	return session, nil
end

---@param redis silly.store.redis
---@param session silly.store.redis.session
---@param err string?
local function close_socket(redis, session, err)
	-- Only close_socket detaches redis.session, so a mismatch means this
	-- session is already closed and its waitq drained. Leave session.readco
	-- intact so a handed-off reader resumes and fails cleanly on sock:read().
	if redis.session ~= session then
		return
	end
	err = err or "unknown error"
	redis.session = false
	session.sock:close()
	local waitq = session.waitq
	while true do
		local wco = qpop(waitq)
		if not wco then
			break
		end
		task.wakeup(wco, err)
	end
end

function redis:close()
	self.closed = true
	local connecting = self.connecting
	if connecting then
		self.connecting = false
		connecting:close()
	end
	local session = self.session
	if session then
		close_socket(self, session, ECLOSED)
	end
end

---@param session silly.store.redis.session
local function wait_for_read(session)
	local co = task.running()
	if session.readco then -- already exist readco, enqueue for wait
		qpush(session.waitq, co)
		local err = task.wait()
		if err then
			-- The socket is not closed here.
			-- because the waker handles errors and closes socket.
			return false, err
		end
		assert(session.readco == co)
	else
		session.readco = co
	end
	return true, nil
end

---@param session silly.store.redis.session
local function wakeup_next_reader(session)
	local co = qpop(session.waitq)
	if co then
		session.readco = co
		task.wakeup(co)
	else
		session.readco = false
	end
end

setmetatable(redis, {__index = function(self, k)
	local cmd = upper(k)
	local f = function (self, p1, ...)
		local ok, err
		local session = self.session
		if not session then
			session, err = connect_to_redis(self)
			if not session then
				return false, err
			end
		end
		local str
		if type(p1) == "table" then
			str = compose(cmd, p1)
		else
			str = compose(cmd, {p1, ...})
		end
		local sock = session.sock
		ok, err = sock:write(str)
		if not ok then
			close_socket(self, session, err)
			return false, err
		end
		ok, err = wait_for_read(session)
		if not ok then
			return false, err
		end
		local ok, success, res = read_response(sock)
		if not ok then
			close_socket(self, session, success)
			return false, success
		end
		wakeup_next_reader(session)
		return success, res
	end
	self[k] = f
	return f
end
})

function redis:call(cmd, p1, ...)
	return self[cmd](self, p1, ...)
end

---@param req table[]
---@return table?, string?
function redis:pipeline(req)
	if self.closed then
		return nil, ECLOSED
	end
	local cmd_len = #req
	if cmd_len == 0 then
		return {}, nil
	end
	local ok, err
	local session = self.session
	if not session then
		session, err = connect_to_redis(self)
		if not session then
			return nil, err
		end
	end
	local out = {}
	for i = 1, cmd_len do
		composetable(req[i], out)
	end
	local sock = session.sock
	ok, err = sock:write(out)
	if not ok then
		close_socket(self, session, err)
		return nil, err
	end
	ok, err = wait_for_read(session)
	if not ok then
		return nil, err
	end
	local results = {}
	local j = 1
	for i = 1, cmd_len do
		local ok, success, res = read_response(sock)
		if not ok then
			close_socket(self, session, success)
			return nil, success
		end
		results[j] = success
		results[j + 1] = res
		j = j + 2
	end
	wakeup_next_reader(session)
	return results, nil
end

return redis
