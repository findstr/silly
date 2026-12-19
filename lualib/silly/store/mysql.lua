-- protocol detail: https://mariadb.com/kb/en/clientserver-protocol/

local silly = require "silly"
local task = require "silly.task"
local time = require "silly.time"
local queue = require "silly.adt.queue"
local hash = require "silly.crypto.hash"
local tcp = require "silly.net.tcp"
local c = require "silly.store.mysql.c"
local logger = require "silly.logger"

local sub = string.sub
local strbyte = string.byte
local strchar = string.char
local strrep = string.rep
local strunpack = string.unpack
local strpack = string.pack
local setmetatable = setmetatable
local tremove = table.remove
local tconcat = table.concat
local isyieldable = coroutine.isyieldable
local timenow = time.monotonic
local pcall = silly.pcall
local qnew = queue.new
local qpush = queue.push
local qpop = queue.pop
local qsize = queue.size

local digest = hash.digest
local sha1 = hash.new("sha1")
local sha256 = hash.new("sha256")
local pkey = require "silly.crypto.pkey"
local xor = require "silly.crypto.utils".xor

local P

local pool_mt
local conn_mt

--- @class stmt
--- @field prepare_id number
--- @field warning_count number
--- @field param_count number
--- @field field_count number

--- @class conn #Only the coroutine that got the connection may use or return it.
--- @field pool pool
--- @field sock silly.net.tcp.conn?		#TCP connection
--- @field auth_plugin_name string		#auth plugin name
--- @field connection_id number			#connection id
--- @field packet_no number			#packet number
--- @field created_at number			#connection created time
--- @field returned_at number			#last return time when idle timeout is enabled
--- @field protocol_version number		#protocol version
--- @field server_version string		#server version
--- @field server_capabilities number		#server capabilities
--- @field server_collation number		#server collation
--- @field server_status number			#server status
--- @field stmt_cache table<string, stmt>	#statement cache
--- @field is_broken boolean			#connection is broken
--- @field is_autocommit boolean		#connection is autocommit

--- @class pool #Any coroutine can use or close the pool.
--- @field addr string
--- @field connect_opts silly.net.tcp.connect.opts?
--- @field database string
--- @field user string
--- @field password string
--- @field charset string
--- @field max_packet_size integer
--- @field max_open_conns number
--- @field max_idle_conns number
--- @field max_idle_time integer #milliseconds
--- @field max_lifetime integer #milliseconds
--- @field conns_idle conn[]
--- @field connecting table<conn, boolean> #sessions waiting for MySQL authentication
--- @field open_count number
--- @field waiting_for_conn silly.adt.queue<thread>
--- @field is_closed boolean
--- @field timer integer?

--- @class tx #Only the coroutine that called begin() may use or close the transaction.
--- @field package conn conn?
--- @field connection_id number			#server connection id
--- @field server_version string		#server version
--- @field close fun(self: tx)
--- @field ping fun(self: tx): ok_packet?, err_packet?
--- @field query fun(self: tx, sql: string, ...): ok_packet|row[]|nil, err_packet?
--- @field commit fun(self: tx): ok_packet?, err_packet?
--- @field rollback fun(self: tx): ok_packet?, err_packet?

--- @class open_opts
--- @field addr string  #host:port
--- @field connect_timeout integer? #TCP connection timeout in milliseconds
--- @field user string
--- @field password string
--- @field max_open_conns number? #default 0
--- @field max_idle_conns number? #default 0
--- @field max_idle_time integer? #milliseconds, default 0 (unlimited)
--- @field max_lifetime integer? #milliseconds, default 0 (unlimited)
--- @field database string? #default ""
--- @field charset string? #default _default
--- @field max_packet_size integer? #maximum incoming logical packet in bytes, default 64 MiB
--- @field compact_arrays boolean? #default false

--- @class eof_packet {
---	@field type string
---	@field warning_count number
---	@field status_flags number
--- }

--- @class err_packet {
---	@field type string
---	@field errno number?		#int<2>
---	@field sqlstate string?
---	@field message string
--- }

--- @class local_infile_packet {
---	@field type string
---	@field filename string
--- }

--- @class ok_packet {
---	@field type string
---	@field affected_rows number
---	@field last_insert_id number
---	@field server_status number
---	@field warning_count number
---	@field message string?
--- }

--- @class column_def {
---     @field [1] string  # name
---     @field [2] integer # field type
---     @field [3] integer # field flags
--- }

--- @class row {
---	@field [string] string|number
--- }

-- constants
local COM_QUIT<const> = "\x01"
local COM_QUERY<const> = "\x03"
local COM_PING<const> = "\x0e"
local COM_STMT_PREPARE<const> = "\x16"
local COM_STMT_EXECUTE<const> = "\x17"
local COM_STMT_CLOSE<const> = "\x19"
local COM_STMT_RESET<const> = "\x1a"
local COM_BEGIN<const> = COM_QUERY .. "BEGIN"
local COM_COMMIT<const> = COM_QUERY .. "COMMIT"
local COM_ROLLBACK<const> = COM_QUERY .. "ROLLBACK"

local CURSOR_TYPE_NO_CURSOR<const> = 0x00
local SERVER_MORE_RESULTS_EXISTS<const> = 8

local OK<const> = 0x00
local EOF<const> = 0xfe
local ERR<const> = 0xff

local CLIENT_LONG_PASSWORD<const> = 1
local CLIENT_FOUND_ROWS<const> = 2
local CLIENT_LONG_FLAG<const> = 4
local CLIENT_CONNECT_WITH_DB<const> = 8
local CLIENT_NO_SCHEMA<const> = 16
local CLIENT_IGNORE_SPACE<const> = 256
local CLIENT_PROTOCOL_41<const> = 512
local CLIENT_TRANSACTIONS<const> = 8192
local CLIENT_SECURE_CONNECTION<const> = 32768
local CLIENT_MULTI_STATEMENTS<const> = 65536
local CLIENT_MULTI_RESULTS<const> = 131072

local CLIENT_PLUGIN_AUTH<const> = 0x00080000
local CLIENT_PLUGIN_AUTH_LENENC_CLIENT_DATA<const> = 0x00200000
local DEFAULT_AUTH_PLUGIN<const> = "mysql_native_password"

local AUTH_SWITCH<const> = 0xfe
local AUTH_MORE<const> = 0x01

-- caching_sha2_password replies include the AuthMoreData tag.
local CACHE_SHA2_FAST_AUTH_SUCCESS<const> = "\x01\x03"
local CACHE_SHA2_FULL_AUTH_REQUEST<const> = "\x01\x04"
local CACHE_SHA2_REQUEST_PUBLIC_KEY<const> = "\x02"

-- the following charset map is generated from the following mysql query:
--   SELECT CHARACTER_SET_NAME, ID
--   FROM information_schema.collations
--   WHERE IS_DEFAULT = 'Yes' ORDER BY id;
local CHARSET_MAP = {
	_default  = 0,
	big5	  = 1,
	dec8	  = 3,
	cp850	 = 4,
	hp8	   = 6,
	koi8r	 = 7,
	latin1	= 8,
	latin2	= 9,
	swe7	  = 10,
	ascii	 = 11,
	ujis	  = 12,
	sjis	  = 13,
	hebrew	= 16,
	tis620	= 18,
	euckr	 = 19,
	koi8u	 = 22,
	gb2312	= 24,
	greek	 = 25,
	cp1250	= 26,
	gbk	   = 28,
	latin5	= 30,
	armscii8  = 32,
	utf8	  = 33,
	ucs2	  = 35,
	cp866	 = 36,
	keybcs2   = 37,
	macce	 = 38,
	macroman  = 39,
	cp852	 = 40,
	latin7	= 41,
	utf8mb4   = 45,
	cp1251	= 51,
	utf16	 = 54,
	utf16le   = 56,
	cp1256	= 57,
	cp1257	= 59,
	utf32	 = 60,
	binary	= 63,
	geostd8   = 92,
	cp932	 = 95,
	eucjpms   = 97,
	gb18030   = 248
}

local MAX_PAYLOAD<const> = 0xffffff
local ping_packet = strpack("<I3Bc1", 1, 0, COM_PING)
local quit_packet = strpack("<I3Bc1", 1, 0, COM_QUIT)
local begin_packet = strpack("<I3Bc6", 6, 0, COM_BEGIN)
local commit_packet = strpack("<I3Bc7", 7, 0, COM_COMMIT)
local rollback_packet = strpack("<I3Bc9", 9, 0, COM_ROLLBACK)

--- @overload fun(data:string, pos:integer?): integer?, integer?, string?
local parse_lenenc = c.parse_lenenc
--- @overload fun(packet:string): ok_packet?, string?
local parse_ok_packet = c.parse_ok_packet
--- @overload fun(packet:string): eof_packet?, string?
local parse_eof_packet = c.parse_eof_packet
--- @overload fun(packet:string): err_packet?, string?
local parse_err_packet = c.parse_err_packet
--- @overload fun(packet:string): column_def?, string?
local parse_column_def = c.parse_column_def
--- @overload fun(data:string, cols:column_def[]): row?, string?
local parse_row_data_binary = c.parse_row_data_binary
--- @overload fun(prepare_id: number, param_count: number, cursor_type: number, params...): string
local compose_stmt_execute = c.compose_stmt_execute

local function protocol_error(conn, message)
	conn.is_broken = true
	return {type = "ERR", message = message}
end

local function parse_err(conn, data)
	local pkt, err = parse_err_packet(data)
	return pkt or protocol_error(conn, err)
end

local function parse_ok(conn, data)
	local pkt, err = parse_ok_packet(data)
	if not pkt then
		return nil, protocol_error(conn, err)
	end
	return pkt, nil
end

--- @param conn conn
--- @param req string
--- @return string|string[]
local function compose_packet(conn, req)
	local packet_no = (conn.packet_no + 1) % 256
	local size = #req
	if size < MAX_PAYLOAD then
		conn.packet_no = packet_no
		return strpack("<I3B", size, packet_no) .. req
	end
	local chunks = {}
	local pos = 1
	while size - pos + 1 >= MAX_PAYLOAD do
		chunks[#chunks + 1] = strpack("<I3B", MAX_PAYLOAD, packet_no)
		chunks[#chunks + 1] = sub(req, pos, pos + MAX_PAYLOAD - 1)
		pos = pos + MAX_PAYLOAD
		packet_no = (packet_no + 1) % 256
	end
	chunks[#chunks + 1] = strpack("<I3B", size - pos + 1, packet_no)
	chunks[#chunks + 1] = sub(req, pos)
	conn.packet_no = packet_no
	return chunks
end

--- @param conn conn
--- @return string?, string? error
local function read_packet(conn)
	local sock = conn.sock
	local remaining = conn.pool.max_packet_size
	local chunks
	while true do
		local data, err = sock:read(4)
		if not data then
			conn.is_broken = true
			return nil, "Failed to receive packet header: " .. err
		end
		local len, packet_no = strunpack("<I3B", data)
		if packet_no ~= (conn.packet_no + 1) % 256 then
			conn.is_broken = true
			return nil, "Invalid packet sequence"
		end
		conn.packet_no = packet_no
		if len > remaining then
			conn.is_broken = true
			return nil, "Packet exceeds max_packet_size"
		end
		remaining = remaining - len
		if len > 0 then
			data, err = sock:read(len)
			if not data then
				conn.is_broken = true
				return nil, "Failed to read packet content: " .. err
			end
			if not chunks then
				if len < MAX_PAYLOAD then
					return data, nil
				end
				chunks = {}
			end
			chunks[#chunks + 1] = data
		elseif not chunks then
			conn.is_broken = true
			return nil, "Empty packet"
		end
		if len < MAX_PAYLOAD then
			return tconcat(chunks), nil
		end
	end
end

-- A plugin produces a response and can install a handler for the next
-- AuthMoreData packet. Each handler is consumed once. A nil response
-- waits for the next packet, while "" sends an empty packet.
--- @class mysql_auth
--- @field plugin string
--- @field password string
--- @field scramble string
--- @field more? fun(auth: mysql_auth, data: string): string?, string?

--- @param auth mysql_auth
local function mysql_native_password(auth)
	local password = auth.password
	if password == "" then
		return ""
	end

	local stage1 = digest(sha1, password)
	local stage2 = digest(sha1, stage1)
	local stage3 = digest(sha1, auth.scramble .. stage2)
	return xor(stage3, stage1)
end

--- @param auth mysql_auth
--- @param data string
local function encrypt_password(auth, data)
	-- sha256_password also accepts a bare PEM key without the AuthMoreData tag.
	if strbyte(data) == AUTH_MORE then
		data = sub(data, 2)
	elseif auth.plugin ~= "sha256_password" or sub(data, 1, 11) ~= "-----BEGIN " then
		return nil, "expected server public key"
	end
	local public_key, err = pkey.new(data)
	if not public_key then
		return nil, "failed to load server public key: " .. err
	end

	-- XOR the NUL-terminated password with the current challenge before RSA.
	local password = xor(auth.scramble, auth.password .. "\0")
	local encrypted, err = public_key:encrypt(password, pkey.RSA_PKCS1_OAEP, "sha1")
	if not encrypted then
		return nil, "failed to encrypt password: " .. err
	end
	return encrypted
end

--- @param auth mysql_auth
local function sha256_password(auth)
	if auth.password == "" then
		return "\0"
	end
	auth.more = encrypt_password
	return "\x01" -- Request the server's public key.
end

--- @param auth mysql_auth
--- @param data string
local function caching_sha2_more(auth, data)
	if data == CACHE_SHA2_FAST_AUTH_SUCCESS then
		-- Fast authentication still ends with a separate OK or ERR.
		return nil
	end
	if data == CACHE_SHA2_FULL_AUTH_REQUEST then
		auth.more = encrypt_password
		return CACHE_SHA2_REQUEST_PUBLIC_KEY
	end
	return nil, "unexpected caching_sha2_password data"
end

--- @param auth mysql_auth
local function caching_sha2_password(auth)
	auth.more = caching_sha2_more
	local password = auth.password
	if password == "" then
		return ""
	end

	-- XOR(SHA256(password), SHA256(SHA256(SHA256(password)) || scramble))
	auth.scramble = sub(auth.scramble, 1, 20)
	local stage1 = digest(sha256, password)
	local stage2 = digest(sha256, stage1)
	local stage3 = digest(sha256, stage2 .. auth.scramble)
	return xor(stage3, stage1)
end

-- AuthSwitchRequest carries opaque plugin data. These password plugins
-- expect a NUL-terminated challenge in place of the handshake scramble.
local function password_plugin(start)
	return function(auth, data)
		if data then
			if #data <= 1 then
				return nil, "empty auth switch data"
			end
			if strbyte(data, -1) ~= 0 then
				return nil, "unterminated auth switch data"
			end
			auth.scramble = sub(data, 1, -2)
		end
		return start(auth)
	end
end

local auth_plugins = {
	mysql_native_password = password_plugin(mysql_native_password),
	sha256_password = password_plugin(sha256_password),
	caching_sha2_password = password_plugin(caching_sha2_password),
}

--- @param auth mysql_auth
--- @param switch? string
local function start_auth(auth, switch)
	local data
	if switch then
		local plugin, pos = strunpack("<z", switch, 2)
		auth.plugin = plugin
		auth.more = nil
		data = sub(switch, pos)
	end
	local start = auth_plugins[auth.plugin]
	if not start then
		return nil, "unsupported auth plugin: " .. auth.plugin
	end
	return start(auth, data)
end

local handshake_fmt<const> = "<zI4c8I1I2I1I2I2I1" .. strrep("x", 10) -- reserved bytes

--- @param conn conn
--- @param packet string
--- @return mysql_auth?, err_packet?
local function parse_handshake(conn, packet)
	local protocol_ver = strbyte(packet)
	if protocol_ver == ERR then
		return nil, parse_err(conn, packet)
	end
	if protocol_ver ~= 10 then
		return nil, protocol_error(conn, "unsupported protocol version: " .. protocol_ver)
	end
	local server_ver,			--string<NUL>
		connection_id,			--int<4>
		auth_plugin_data_part1,		--string<8>
		filler, 			--int<1>
		server_cap,			--int<2>
		server_collation,		--int<1>
		server_status,			--int<2>
		server_cap2, 			--int<2>
		auth_plugin_data_len,		--int<1>
		pos = strunpack(handshake_fmt, packet, 2)
	server_cap = server_cap | server_cap2 << 16
	local scramble = auth_plugin_data_part1
	if server_cap & CLIENT_SECURE_CONNECTION ~= 0 then
		local len = math.max(13, auth_plugin_data_len - 8)
		if #packet - pos + 1 < len then
			return nil, protocol_error(conn, "truncated auth data")
		end
		scramble = scramble .. sub(packet, pos, pos + len - 2)
		pos = pos + len
	end
	local plugin = DEFAULT_AUTH_PLUGIN
	if server_cap & CLIENT_PLUGIN_AUTH ~= 0 then
		plugin = strunpack("<z", packet, pos)
	end
	conn.protocol_version = protocol_ver
	conn.server_version = server_ver
	conn.connection_id = connection_id
	conn.server_capabilities = server_cap
	conn.server_collation = server_collation
	conn.server_status = server_status
	return {
		plugin = plugin,
		password = conn.pool.password,
		scramble = scramble,
	}
end

local client_flags<const> = CLIENT_LONG_PASSWORD | CLIENT_FOUND_ROWS |
	CLIENT_LONG_FLAG | CLIENT_CONNECT_WITH_DB | CLIENT_NO_SCHEMA |
	CLIENT_IGNORE_SPACE | CLIENT_PROTOCOL_41 | CLIENT_TRANSACTIONS |
	CLIENT_SECURE_CONNECTION | CLIENT_MULTI_STATEMENTS | CLIENT_MULTI_RESULTS

-- Flags, maximum packet size, charset, 23 reserved bytes, user, token and database.
-- For the supported plugins the token is shorter than 251 bytes, so s1 also
-- encodes the length correctly with CLIENT_PLUGIN_AUTH_LENENC_CLIENT_DATA.
local response_fmt<const> = "<I4I4c1" .. strrep("x", 23) .. "zs1z"
local plugin_response_fmt<const> = response_fmt .. "z"

local function compose_handshake(conn, plugin, token)
	local pool = conn.pool
	local flags = client_flags | (conn.server_capabilities &
		(CLIENT_PLUGIN_AUTH | CLIENT_PLUGIN_AUTH_LENENC_CLIENT_DATA))
	local fmt = response_fmt
	if flags & CLIENT_PLUGIN_AUTH ~= 0 then
		fmt = plugin_response_fmt
	end
	return strpack(fmt, flags, pool.max_packet_size, pool.charset,
		pool.user, token, pool.database, plugin)
end

--- @param conn conn
--- @return boolean, err_packet|nil
local function conn_login(conn)
	local sock = conn.sock
	local packet, err = read_packet(conn)
	if not packet then
		return false, {type = "ERR", message = err}
	end
	local auth, err = parse_handshake(conn, packet)
	if not auth then
		return false, err
	end
	local response, err = start_auth(auth)
	if not response then
		return false, protocol_error(conn, err)
	end
	response = compose_handshake(conn, auth.plugin, response)

	-- Only the first reply to the handshake can switch plugins.
	local can_switch = true
	while true do
		if response then
			local ok, err = sock:write(compose_packet(conn, response))
			if not ok then
				return false, {
					type = "ERR",
					message = "failed to write auth packet: " .. err
				}
			end
		end
		packet, err = read_packet(conn)
		if not packet then
			return false, {type = "ERR", message = err}
		end
		local tag = strbyte(packet)
		if tag == ERR then
			return false, parse_err(conn, packet)
		elseif tag == OK then
			local ok, err = parse_ok(conn, packet)
			if not ok then
				return false, err
			end
			conn.auth_plugin_name = auth.plugin
			conn.is_broken = false
			return true, nil
		elseif tag == AUTH_SWITCH then
			if not can_switch then
				return false, protocol_error(conn, "unexpected auth switch")
			end
			response, err = start_auth(auth, packet)
		elseif auth.more then
			local more = auth.more
			auth.more = nil
			response, err = more(auth, packet)
		else
			return false, protocol_error(conn, "unexpected authentication packet")
		end
		if err then
			return false, protocol_error(conn, err)
		end
		can_switch = false
	end
end

--- @param conn conn
--- @param count integer
--- @param cols? column_def[] Omit to discard the parsed definitions.
--- @return boolean, err_packet? error
local function recv_col_def_packet(conn, count, cols)
	for i = 1, count do
		local data, err = read_packet(conn)
		if not data then
			return false, {type = "ERR", message = err}
		end
		if strbyte(data) == ERR then
			return false, parse_err(conn, data)
		end
		local col, perr = parse_column_def(data)
		if not col then
			return false, protocol_error(conn, perr)
		end
		if cols then
			cols[i] = col
		end
	end
	local data, err = read_packet(conn)
	if not data then
		return false, {type = "ERR", message = err}
	end
	if strbyte(data) == ERR then
		return false, parse_err(conn, data)
	end
	local eof, perr = parse_eof_packet(data)
	if not eof then
		return false, protocol_error(conn, "Invalid column definition EOF: " .. perr)
	end
	return true, nil
end

--- @param conn conn
--- @param sql string
--- @return stmt? stmt, err_packet? error
local function prepare(conn, sql)
	local ok, data, err
	conn.packet_no = -1
	ok, err = conn.sock:write(compose_packet(conn, COM_STMT_PREPARE .. sql))
	if not ok then
		return nil, protocol_error(conn, "failed to write prepare packet: " .. err)
	end
	data, err = read_packet(conn)
	if not data then
		return nil, {
			type = "ERR",
			message = err,
		}
	end
	local typ = strbyte(data, 1)
	if typ == ERR then
		return nil, parse_err(conn, data)
	end
	if typ ~= OK then
		return nil, protocol_error(conn, "unexpected prepare packet type: " .. typ)
	end
	if #data < 12 then
		return nil, protocol_error(conn, "truncated prepare ok packet")
	end
	local prepare_id, field_count, param_count, warning_count = strunpack("<I4I2I2xI2", data, 2)
	if param_count > 0 then
		ok, err = recv_col_def_packet(conn, param_count)
		if not ok then
			return nil, err
		end
	end
	if field_count > 0 then
		ok, err = recv_col_def_packet(conn, field_count)
		if not ok then
			return nil, err
		end
	end
	return {
		type = "STMT",
		prepare_id = prepare_id,
		field_count = field_count or 0,
		param_count = param_count or 0,
		warning_count = warning_count or 0,
	}, nil
end

-----------------------------connection--------------------------

-- PING and transaction commands expect a single OK or ERR response.
local function command(packet, ends_transaction)
	return function(conn)
		if ends_transaction and conn.is_autocommit then
			return nil, {type = "ERR", message = "not in transaction"}
		end
		conn.packet_no = 0
		local ok, err = conn.sock:write(packet)
		if not ok then
			return nil, protocol_error(conn, "failed to write packet: " .. err)
		end
		local data, err = read_packet(conn)
		if not data then
			return nil, {type = "ERR", message = err}
		end
		if strbyte(data) == ERR then
			return nil, parse_err(conn, data)
		end
		local result, err = parse_ok(conn, data)
		if result and ends_transaction then
			conn.is_autocommit = true
		end
		return result, err
	end
end

local conn_ping = command(ping_packet)
local conn_begin = command(begin_packet)
local conn_commit = command(commit_packet, true)
local conn_rollback = command(rollback_packet, true)

--- @param conn conn
--- @param sql string
--- @vararg any
--- @return ok_packet|row[]|nil result, err_packet? error
local function conn_query(conn, sql, ...)
	local cache = conn.stmt_cache
	local stmt = cache[sql]
	if not stmt then
		local err
		stmt, err = prepare(conn, sql)
		if not stmt then
			return nil, err
		end
		cache[sql] = stmt
	end
	conn.packet_no = -1
	local stmt_packet = compose_stmt_execute(stmt.prepare_id, stmt.param_count, CURSOR_TYPE_NO_CURSOR, ...)
	local querypacket = compose_packet(conn, stmt_packet)
	local ok, werr = conn.sock:write(querypacket)
	if not ok then
		return nil, protocol_error(conn, "failed to write execute packet: " .. werr)
	end
	local rows, result
	while true do
		local data, errstr = read_packet(conn)
		if not data then
			return nil, {
				type = "ERR",
				message = errstr,
			}
		end
		local first = strbyte(data)
		if first == ERR then
			return nil, parse_err(conn, data)
		end
		local status
		if first == OK then
			local err
			result, err = parse_ok(conn, data)
			if not result then
				return nil, err
			end
			status = result.server_status
		else
			local field_count, pos, perr = parse_lenenc(data, 1)
			if not field_count or pos ~= #data + 1 or
				field_count < 1 or field_count > 0xffff then
				return nil, protocol_error(conn, perr or "invalid field count")
			end
			local cols = {}
			local ok, cerr = recv_col_def_packet(conn, field_count, cols)
			if not ok then
				return nil, cerr
			end
			rows = rows or {}
			while true do
				data, errstr = read_packet(conn)
				if not data then
					return nil, {type = "ERR", message = errstr}
				end
				first = strbyte(data)
				if first == ERR then
					return nil, parse_err(conn, data)
				end
				if first == EOF and #data < 9 then
					local eof, eerr = parse_eof_packet(data)
					if not eof then
						return nil, protocol_error(conn, eerr)
					end
					status = eof.status_flags
					break
				end
				local row, rerr = parse_row_data_binary(data, cols)
				if not row then
					return nil, protocol_error(conn, rerr)
				end
				rows[#rows + 1] = row
			end
		end
		if status & SERVER_MORE_RESULTS_EXISTS == 0 then
			return rows or result, nil
		end
	end
end

local function wake_waiter(pool)
	local co = qpop(pool.waiting_for_conn)
	if co then
		task.wakeup(co)
	end
end

local function conn_destroy(conn)
	local sock = conn.sock
	if not sock then
		return
	end
	local pool = conn.pool
	conn.sock = nil
	pool.open_count = pool.open_count - 1
	if not conn.is_broken and sock:isalive() then
		sock:write(quit_packet)
	end
	sock:close()
	wake_waiter(pool)
end

--- @param conn conn
local function conn_release(conn, err)
	if not conn.sock then
		return
	end
	local in_tx = not conn.is_autocommit
	-- coroutine.close cannot wait for a ROLLBACK response.
	if err ~= nil or (in_tx and not isyieldable()) then
		conn.is_broken = true
	end
	local pool = conn.pool
	if in_tx and not conn.is_broken then
		if not conn_rollback(conn) then
			conn.is_broken = true
		end
	end
	if pool.is_closed or conn.is_broken then
		return conn_destroy(conn)
	end
	local conns_idle = pool.conns_idle
	if #conns_idle >= pool.max_idle_conns and qsize(pool.waiting_for_conn) == 0 then
		return conn_destroy(conn)
	end
	if pool.max_idle_time > 0 then
		conn.returned_at = timenow()
	end
	conns_idle[#conns_idle + 1] = conn
	wake_waiter(pool)
end

--- @param pool pool
--- @return conn? conn, err_packet? error
local function conn_new(pool)
	local now
	while true do
		if pool.is_closed then
			return nil, {type = "ERR", message = "pool is closed"}
		end
		local lifetime = pool.max_lifetime
		local idle_time = pool.max_idle_time
		now = (lifetime > 0 or idle_time > 0) and timenow()
		local conns_idle = pool.conns_idle
		while #conns_idle > 0 do
			local conn = tremove(conns_idle)
			local sock = not conn.is_broken and conn.sock
			if sock and sock:isalive() then
				local expired = lifetime > 0 and now - conn.created_at >= lifetime or
					idle_time > 0 and now - conn.returned_at >= idle_time
				if not expired then
					return conn
				end
			end
			conn_destroy(conn)
		end
		local max_open = pool.max_open_conns
		if max_open <= 0 or pool.open_count < max_open then
			break
		end
		qpush(pool.waiting_for_conn, task.running())
		task.wait()
	end
	now = now or timenow()
	pool.open_count = pool.open_count + 1
	local sock, err = tcp.connect(pool.addr, pool.connect_opts)
	if not sock then
		pool.open_count = pool.open_count - 1
		wake_waiter(pool)
		return nil, {
			type = "ERR",
			message = "connect to " .. pool.addr .. " failed: " .. err
		}
	end
	local conn = setmetatable({
		pool = pool,
		sock = sock,
		packet_no = -1,
		server_capabilities = 0,
		server_collation = 0,
		server_status = 0,
		server_version = "",
		protocol_version = 0,
		created_at = now,
		returned_at = now,
		stmt_cache = {},
		is_broken = true,
		connection_id = 0,
		auth_plugin_name = "",
		is_autocommit = true,
	}, conn_mt)
	if pool.is_closed then
		conn_destroy(conn)
		return nil, {type = "ERR", message = "pool is closed"}
	end
	pool.connecting[conn] = true
	-- Packing, unpacking and computing the login token can raise.
	local ok, result, err = pcall(conn_login, conn)
	pool.connecting[conn] = nil
	if pool.is_closed then
		-- pool_close already destroyed the connection during login.
		return nil, {type = "ERR", message = "pool is closed"}
	end
	if ok and result then
		return conn, nil
	end
	conn_destroy(conn)
	if not ok then
		return nil, {type = "ERR", message = result}
	end
	return nil, err
end

--------------------------connection pool--------------------------
--- @param pool pool
local function pool_clear(pool)
	pool.timer = nil
	local now = timenow()
	local lifetime = pool.max_lifetime
	local idle_time = pool.max_idle_time
	local conns_idle = pool.conns_idle
	local wi = 1
	for i = 1, #conns_idle do
		local conn = conns_idle[i]
		if lifetime > 0 and now - conn.created_at >= lifetime or
			idle_time > 0 and now - conn.returned_at >= idle_time then
			conn_destroy(conn)
		else
			conns_idle[wi] = conn
			wi = wi + 1
		end
	end
	for i = wi, #conns_idle do -- clear old conn
		conns_idle[i] = nil
	end
	pool.timer = time.after(1000, pool_clear, pool)
end

--- @param self pool
local function pool_close(self)
	if self.is_closed then
		return
	end
	self.is_closed = true
	if self.timer then
		time.cancel(self.timer)
		self.timer = nil
	end
	-- Drain the waiters before conn_destroy tries to wake one.
	local waiting_for_conn = self.waiting_for_conn
	while true do
		local co = qpop(waiting_for_conn)
		if not co then
			break
		end
		task.wakeup(co)
	end
	for conn in pairs(self.connecting) do
		self.connecting[conn] = nil
		conn_destroy(conn)
	end
	local conns_idle = self.conns_idle
	for i = 1, #conns_idle do
		local conn = conns_idle[i]
		conns_idle[i] = nil
		conn_destroy(conn)
	end
end

--- @param opts open_opts
--- @return pool
local function pool_open(opts)
	local timeout = opts.connect_timeout
	local pool = setmetatable({
		addr = opts.addr or "127.0.0.1:3306",
		connect_opts = timeout and {timeout = timeout},
		database = opts.database or "",
		user = opts.user or "",
		password = opts.password or "",
		charset = strchar(CHARSET_MAP[opts.charset or "_default"]),
		max_packet_size = opts.max_packet_size or (64 * 1024 * 1024),
		max_open_conns = opts.max_open_conns or 0,
		max_idle_conns = opts.max_idle_conns or 0,
		max_idle_time = opts.max_idle_time or 0,
		max_lifetime = opts.max_lifetime or 0,
		open_count = 0,
		conns_idle = {},
		connecting = {},
		waiting_for_conn = qnew(),
		is_closed = false,
		timer = nil,
	}, pool_mt)
	if pool.max_idle_time > 0 or pool.max_lifetime > 0 then
		pool.timer = time.after(1000, pool_clear, pool)
	end
	return pool
end

--- @param self pool
--- @return ok_packet? result, err_packet? error
local function pool_ping(self)
	local conn<close>, err = conn_new(self)
	if not conn then
		return nil, err
	end
	return conn_ping(conn)
end

--- @param self pool
--- @param sql string
--- @vararg any
--- @return ok_packet|row[]|nil result, err_packet? error
local function pool_query(self, sql, ...)
	local conn<close>, err = conn_new(self)
	if not conn then
		return nil, err
	end
	return conn_query(conn, sql, ...)
end

----------export

local function tx_close(self, err)
	local conn = self.conn
	if conn then
		self.conn = nil
		conn_release(conn, err)
	end
end

local function tx_method(fn)
	return function(self, ...)
		local conn = self.conn
		if not conn or not conn.sock then
			return nil, {type = "ERR", message = "connection is closed"}
		end
		if conn.is_broken then
			return nil, {type = "ERR", message = "connection is broken"}
		end
		return fn(conn, ...)
	end
end

--- @class tx
local tx = {
	close = tx_close,
	ping = tx_method(conn_ping),
	query = tx_method(conn_query),
	commit = tx_method(conn_commit),
	rollback = tx_method(conn_rollback),
}

local tx_mt = {
	__index = tx,
	__close = tx_close,
}

--- @param self pool
--- @return tx? conn, err_packet? error
local function pool_begin(self)
	local conn, err = conn_new(self)
	if not conn then
		return nil, err
	end
	local ok, err = conn_begin(conn)
	if not ok then
		conn_release(conn)
		return nil, err
	end
	conn.is_autocommit = false
	return setmetatable({
		conn = conn,
		connection_id = conn.connection_id,
		server_version = conn.server_version,
	}, tx_mt), nil
end

conn_mt = {
	__close = conn_release,
	__gc = function(conn)
		local sock = conn.sock
		if not sock then
			return
		end
		logger.error("[silly.store.mysql] connection leaked", sock)
		conn_destroy(conn)
	end,
}


--- @class pool
P = {
	_VERSION = "0.14",
	open = pool_open,
	close = pool_close,
	ping = pool_ping,
	query = pool_query,
	begin = pool_begin,
}

pool_mt = {
	__index = P,
	__gc = P.close,
}

return P
