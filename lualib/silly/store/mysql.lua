-- protocol detail: https://mariadb.com/kb/en/clientserver-protocol/

local silly = require "silly"
local task = require "silly.task"
local time = require "silly.time"
local queue = require "silly.adt.queue"
local list = require "silly.adt.list"
local hash = require "silly.crypto.hash"
local tcp = require "silly.net.tcp"
local c = require "silly.store.mysql.c"
local pkey = require "silly.crypto.pkey"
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
local mathtype = math.type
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
local xor = require "silly.crypto.utils".xor

--- @class stmt
--- @field prepare_id integer
--- @field param_count integer
--- @field sql string
--- @field session session? #only for uncached statements

--- @class session #Only one coroutine may use a session at a time.
--- @field db db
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
--- @field stmt_lru silly.adt.list?		#least recently used first
--- @field is_broken boolean			#connection is broken
--- @field in_transaction boolean		#transaction started with begin()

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
--- @field max_stmts integer? #per session, default 128, 0 disables caching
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

local function protocol_error(session, message)
	session.is_broken = true
	return {type = "ERR", message = message}
end

local function parse_err(session, data)
	local pkt, err = parse_err_packet(data)
	return pkt or protocol_error(session, err)
end

local function parse_ok(session, data)
	local pkt, err = parse_ok_packet(data)
	if not pkt then
		return nil, protocol_error(session, err)
	end
	return pkt, nil
end

--- @param session session
--- @param req string
--- @return string|string[]
local function compose_packet(session, req)
	local packet_no = (session.packet_no + 1) % 256
	local size = #req
	if size < MAX_PAYLOAD then
		session.packet_no = packet_no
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
	session.packet_no = packet_no
	return chunks
end

--- @param session session
--- @return string?, string? error
local function read_packet(session)
	local sock = session.sock
	local remaining = session.db.max_packet_size
	local chunks
	while true do
		local data, err = sock:read(4)
		if not data then
			session.is_broken = true
			return nil, "Failed to receive packet header: " .. err
		end
		local len, packet_no = strunpack("<I3B", data)
		if packet_no ~= (session.packet_no + 1) % 256 then
			session.is_broken = true
			return nil, "Invalid packet sequence"
		end
		session.packet_no = packet_no
		if len > remaining then
			session.is_broken = true
			return nil, "Packet exceeds max_packet_size"
		end
		remaining = remaining - len
		if len > 0 then
			data, err = sock:read(len)
			if not data then
				session.is_broken = true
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
			session.is_broken = true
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

--- @param session session
--- @param packet string
--- @return mysql_auth?, err_packet?
local function parse_handshake(session, packet)
	local protocol_ver = strbyte(packet)
	if protocol_ver == ERR then
		return nil, parse_err(session, packet)
	end
	if protocol_ver ~= 10 then
		return nil, protocol_error(session, "unsupported protocol version: " .. protocol_ver)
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
			return nil, protocol_error(session, "truncated auth data")
		end
		scramble = scramble .. sub(packet, pos, pos + len - 2)
		pos = pos + len
	end
	local plugin = DEFAULT_AUTH_PLUGIN
	if server_cap & CLIENT_PLUGIN_AUTH ~= 0 then
		plugin = strunpack("<z", packet, pos)
	end
	session.protocol_version = protocol_ver
	session.server_version = server_ver
	session.connection_id = connection_id
	session.server_capabilities = server_cap
	session.server_collation = server_collation
	session.server_status = server_status
	return {
		plugin = plugin,
		password = session.db.password,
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

local function compose_handshake(session, plugin, token)
	local db = session.db
	local flags = client_flags | (session.server_capabilities &
		(CLIENT_PLUGIN_AUTH | CLIENT_PLUGIN_AUTH_LENENC_CLIENT_DATA))
	local fmt = response_fmt
	if flags & CLIENT_PLUGIN_AUTH ~= 0 then
		fmt = plugin_response_fmt
	end
	return strpack(fmt, flags, db.max_packet_size, db.charset,
		db.user, token, db.database, plugin)
end

--- @param session session
--- @return boolean, err_packet|nil
local function session_login(session)
	local sock = session.sock
	local packet, err = read_packet(session)
	if not packet then
		return false, {type = "ERR", message = err}
	end
	local auth, err = parse_handshake(session, packet)
	if not auth then
		return false, err
	end
	local response, err = start_auth(auth)
	if not response then
		return false, protocol_error(session, err)
	end
	response = compose_handshake(session, auth.plugin, response)

	-- Only the first reply to the handshake can switch plugins.
	local can_switch = true
	while true do
		if response then
			local ok, err = sock:write(compose_packet(session, response))
			if not ok then
				return false, {
					type = "ERR",
					message = "failed to write auth packet: " .. err
				}
			end
		end
		packet, err = read_packet(session)
		if not packet then
			return false, {type = "ERR", message = err}
		end
		local tag = strbyte(packet)
		if tag == ERR then
			return false, parse_err(session, packet)
		elseif tag == OK then
			local ok, err = parse_ok(session, packet)
			if not ok then
				return false, err
			end
			session.auth_plugin_name = auth.plugin
			session.is_broken = false
			return true, nil
		elseif tag == AUTH_SWITCH then
			if not can_switch then
				return false, protocol_error(session, "unexpected auth switch")
			end
			response, err = start_auth(auth, packet)
		elseif auth.more then
			local more = auth.more
			auth.more = nil
			response, err = more(auth, packet)
		else
			return false, protocol_error(session, "unexpected authentication packet")
		end
		if err then
			return false, protocol_error(session, err)
		end
		can_switch = false
	end
end

--- @param session session
--- @param count integer
--- @param cols? column_def[] Omit to discard the parsed definitions.
--- @return boolean, err_packet? error
local function recv_col_def_packet(session, count, cols)
	for i = 1, count do
		local data, err = read_packet(session)
		if not data then
			return false, {type = "ERR", message = err}
		end
		if strbyte(data) == ERR then
			return false, parse_err(session, data)
		end
		local col, perr = parse_column_def(data)
		if not col then
			return false, protocol_error(session, perr)
		end
		if cols then
			cols[i] = col
		end
	end
	local data, err = read_packet(session)
	if not data then
		return false, {type = "ERR", message = err}
	end
	if strbyte(data) == ERR then
		return false, parse_err(session, data)
	end
	local eof, perr = parse_eof_packet(data)
	if not eof then
		return false, protocol_error(session, "Invalid column definition EOF: " .. perr)
	end
	return true, nil
end

--- @param session session
--- @param sql string
--- @return stmt? stmt, err_packet? error
local function prepare(session, sql)
	local ok, data, err
	session.packet_no = -1
	ok, err = session.sock:write(compose_packet(session, COM_STMT_PREPARE .. sql))
	if not ok then
		return nil, protocol_error(session, "failed to write prepare packet: " .. err)
	end
	data, err = read_packet(session)
	if not data then
		return nil, {
			type = "ERR",
			message = err,
		}
	end
	local typ = strbyte(data, 1)
	if typ == ERR then
		return nil, parse_err(session, data)
	end
	if typ ~= OK then
		return nil, protocol_error(session, "unexpected prepare packet type: " .. typ)
	end
	if #data < 12 then
		return nil, protocol_error(session, "truncated prepare ok packet")
	end
	local prepare_id, field_count, param_count = strunpack("<I4I2I2", data, 2)
	-- We normally keep the session after a valid ERR packet.
	-- But the server has already created the statement. If we return
	-- early, we lose its ID and can't close it later. So we mark the
	-- session as broken and let the pool close it.
	if param_count > 0 then
		ok, err = recv_col_def_packet(session, param_count)
		if not ok then
			session.is_broken = true
			return nil, err
		end
	end
	if field_count > 0 then
		ok, err = recv_col_def_packet(session, field_count)
		if not ok then
			session.is_broken = true
			return nil, err
		end
	end
	return {
		prepare_id = prepare_id,
		param_count = param_count,
		sql = sql,
	}, nil
end

-- COM_STMT_CLOSE has no response.
local function close_stmt(session, stmt)
	local packet = strpack("<I3Bc1I4", 5, 0, COM_STMT_CLOSE, stmt.prepare_id)
	local ok, err = session.sock:write(packet)
	if not ok then
		return false, protocol_error(session, "failed to close statement: " .. err)
	end
	return true, nil
end

local stmt_mt = {
	__close = function(stmt)
		local session = stmt.session
		if session.sock and not session.is_broken then
			-- A failed close retires the session but preserves the execution result.
			close_stmt(session, stmt)
		end
	end,
}

-------------------------------session----------------------------

-- PING and transaction commands expect a single OK or ERR response.
-- The optional flag is the transaction state after a successful command.
local function command(packet, in_transaction)
	return function(session)
		if in_transaction ~= nil and session.in_transaction == in_transaction then
			local msg = in_transaction and "already in transaction" or "not in transaction"
			return nil, {type = "ERR", message = msg}
		end
		session.packet_no = 0
		local ok, err = session.sock:write(packet)
		if not ok then
			return nil, protocol_error(session, "failed to write packet: " .. err)
		end
		local data, err = read_packet(session)
		if not data then
			return nil, {type = "ERR", message = err}
		end
		if strbyte(data) == ERR then
			return nil, parse_err(session, data)
		end
		local result, err = parse_ok(session, data)
		if result and in_transaction ~= nil then
			session.in_transaction = in_transaction
		end
		return result, err
	end
end

local session_ping = command(ping_packet)
local session_begin = command(begin_packet, true)
local session_commit = command(commit_packet, false)
local session_rollback = command(rollback_packet, false)

--- @param session session
--- @param stmt stmt
--- @vararg any
--- @return ok_packet|row[]|nil result, err_packet? error
local function execute(session, stmt, ...)
	session.packet_no = -1
	local stmt_packet = compose_stmt_execute(stmt.prepare_id, stmt.param_count, CURSOR_TYPE_NO_CURSOR, ...)
	local querypacket = compose_packet(session, stmt_packet)
	local ok, werr = session.sock:write(querypacket)
	if not ok then
		return nil, protocol_error(session, "failed to write execute packet: " .. werr)
	end
	local rows, result
	while true do
		local data, errstr = read_packet(session)
		if not data then
			return nil, {
				type = "ERR",
				message = errstr,
			}
		end
		local first = strbyte(data)
		if first == ERR then
			return nil, parse_err(session, data)
		end
		local status
		if first == OK then
			local err
			result, err = parse_ok(session, data)
			if not result then
				return nil, err
			end
			status = result.server_status
		else
			local field_count, pos, perr = parse_lenenc(data, 1)
			if not field_count or pos ~= #data + 1 or
				field_count < 1 or field_count > 0xffff then
				return nil, protocol_error(session, perr or "invalid field count")
			end
			local cols = {}
			local ok, cerr = recv_col_def_packet(session, field_count, cols)
			if not ok then
				return nil, cerr
			end
			rows = rows or {}
			while true do
				data, errstr = read_packet(session)
				if not data then
					return nil, {type = "ERR", message = errstr}
				end
				first = strbyte(data)
				if first == ERR then
					return nil, parse_err(session, data)
				end
				if first == EOF and #data < 9 then
					local eof, eerr = parse_eof_packet(data)
					if not eof then
						return nil, protocol_error(session, eerr)
					end
					status = eof.status_flags
					break
				end
				local row, rerr = parse_row_data_binary(data, cols)
				if not row then
					return nil, protocol_error(session, rerr)
				end
				rows[#rows + 1] = row
			end
		end
		if status & SERVER_MORE_RESULTS_EXISTS == 0 then
			return rows or result, nil
		end
	end
end

--- @param session session
--- @param sql string
--- @vararg any
--- @return ok_packet|row[]|nil result, err_packet? error
local function session_query(session, sql, ...)
	local lru = session.stmt_lru
	local cache = session.stmt_cache
	if lru then
		local stmt = cache[sql]
		if stmt then
			lru:moveback(stmt)
			return execute(session, stmt, ...)
		end
		if lru:size() >= session.db.max_stmts then
			-- Free a server slot before PREPARE, even if the new SQL is invalid.
			local old = lru:popfront()
			cache[old.sql] = nil
			local ok, err = close_stmt(session, old)
			if not ok then
				return nil, err
			end
		end
	end
	local stmt, err = prepare(session, sql)
	if not stmt then
		return nil, err
	end
	if not lru then
		-- Argument encoding can raise before EXECUTE is sent.
		stmt.session = session
		local stmt<close> = setmetatable(stmt, stmt_mt)
		return execute(session, stmt, ...)
	end
	cache[sql] = stmt
	lru:pushback(stmt)
	return execute(session, stmt, ...)
end

local function wake_waiter(db)
	local co = qpop(db.waiting_for_conn)
	if co then
		task.wakeup(co)
	end
end

local function session_destroy(session)
	local sock = session.sock
	if not sock then
		return
	end
	local db = session.db
	session.sock = nil
	db.open_count = db.open_count - 1
	if not session.is_broken and sock:isalive() then
		sock:write(quit_packet)
	end
	sock:close()
	wake_waiter(db)
end

--- @param session session
local function session_release(session, err)
	if not session.sock then
		return
	end
	local in_tx = session.in_transaction
	-- coroutine.close cannot wait for a ROLLBACK response.
	if err ~= nil or (in_tx and not isyieldable()) then
		session.is_broken = true
	end
	local db = session.db
	if in_tx and not session.is_broken then
		if not session_rollback(session) then
			session.is_broken = true
		end
	end
	if db.is_closed or session.is_broken then
		return session_destroy(session)
	end
	local idle_sessions = db.idle_sessions
	if #idle_sessions >= db.max_idle_conns and qsize(db.waiting_for_conn) == 0 then
		return session_destroy(session)
	end
	if db.max_idle_time > 0 then
		session.returned_at = timenow()
	end
	idle_sessions[#idle_sessions + 1] = session
	wake_waiter(db)
end

local session_mt = {
	__close = session_release,
	__gc = function(session)
		local sock = session.sock
		if not sock then
			return
		end
		logger.error("[silly.store.mysql] connection leaked", sock)
		session_destroy(session)
	end,
}

--- @param db db
--- @return session? session, err_packet? error
local function session_acquire(db)
	local now
	while true do
		if db.is_closed then
			return nil, {type = "ERR", message = "pool is closed"}
		end
		local lifetime = db.max_lifetime
		local idle_time = db.max_idle_time
		now = (lifetime > 0 or idle_time > 0) and timenow()
		local idle_sessions = db.idle_sessions
		while #idle_sessions > 0 do
			local session = tremove(idle_sessions)
			local sock = not session.is_broken and session.sock
			if sock and sock:isalive() then
				local expired = lifetime > 0 and now - session.created_at >= lifetime or
					idle_time > 0 and now - session.returned_at >= idle_time
				if not expired then
					return session
				end
			end
			session_destroy(session)
		end
		local max_open = db.max_open_conns
		if max_open <= 0 or db.open_count < max_open then
			break
		end
		qpush(db.waiting_for_conn, task.running())
		task.wait()
	end
	now = now or timenow()
	db.open_count = db.open_count + 1
	local sock, err = tcp.connect(db.addr, db.connect_opts)
	if not sock then
		db.open_count = db.open_count - 1
		wake_waiter(db)
		return nil, {
			type = "ERR",
			message = "connect to " .. db.addr .. " failed: " .. err
		}
	end
	local session = setmetatable({
		db = db,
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
		stmt_lru = db.max_stmts > 0 and list.new() or nil,
		is_broken = true,
		connection_id = 0,
		auth_plugin_name = "",
		in_transaction = false,
	}, session_mt)
	if db.is_closed then
		session_destroy(session)
		return nil, {type = "ERR", message = "pool is closed"}
	end
	db.connecting[session] = true
	-- Packing, unpacking and computing the login token can raise.
	local ok, result, err = pcall(session_login, session)
	db.connecting[session] = nil
	if db.is_closed then
		-- db:close() destroyed the session during login.
		return nil, {type = "ERR", message = "pool is closed"}
	end
	if ok and result then
		return session, nil
	end
	session_destroy(session)
	if not ok then
		return nil, {type = "ERR", message = result}
	end
	return nil, err
end

-------------------------------connection-------------------------
local function conn_close(self, err)
	local session = self.session
	if not session then
		return
	end
	self.session = nil
	session_release(session, err)
end

local function conn_method(fn)
	return function(self, ...)
		local session = self.session
		if not session or not session.sock then
			return nil, {type = "ERR", message = "connection is closed"}
		end
		if session.is_broken then
			return nil, {type = "ERR", message = "connection is broken"}
		end
		return fn(session, ...)
	end
end

--- @class conn #Only the coroutine that acquired this connection may use or close it.
--- @field package session session?
--- @field connection_id number			#server connection id
--- @field server_version string		#server version
--- @field close fun(self: conn)
--- @field ping fun(self: conn): ok_packet?, err_packet?
--- @field query fun(self: conn, sql: string, ...): ok_packet|row[]|nil, err_packet?
--- @field begin fun(self: conn): ok_packet?, err_packet?
--- @field commit fun(self: conn): ok_packet?, err_packet?
--- @field rollback fun(self: conn): ok_packet?, err_packet?
local conn = {
	close = conn_close,
	ping = conn_method(session_ping),
	query = conn_method(session_query),
	begin = conn_method(session_begin),
	commit = conn_method(session_commit),
	rollback = conn_method(session_rollback),
}

local conn_mt = {
	__index = conn,
	__close = conn_close,
}

-------------------------------database---------------------------
--- @param db db
local function clear_idle(db)
	db.timer = nil
	local now = timenow()
	local lifetime = db.max_lifetime
	local idle_time = db.max_idle_time
	local idle_sessions = db.idle_sessions
	local wi = 1
	for i = 1, #idle_sessions do
		local session = idle_sessions[i]
		if lifetime > 0 and now - session.created_at >= lifetime or
			idle_time > 0 and now - session.returned_at >= idle_time then
			session_destroy(session)
		else
			idle_sessions[wi] = session
			wi = wi + 1
		end
	end
	for i = wi, #idle_sessions do -- clear old session
		idle_sessions[i] = nil
	end
	db.timer = time.after(1000, clear_idle, db)
end

--- @class db #Any coroutine can use or close the database.
--- @field addr string
--- @field connect_opts silly.net.tcp.connect.opts?
--- @field database string
--- @field user string
--- @field password string
--- @field charset string
--- @field max_packet_size integer
--- @field max_stmts integer
--- @field max_open_conns number
--- @field max_idle_conns number
--- @field max_idle_time integer #milliseconds
--- @field max_lifetime integer #milliseconds
--- @field idle_sessions session[]
--- @field connecting table<session, boolean> #sessions waiting for MySQL authentication
--- @field open_count number
--- @field waiting_for_conn silly.adt.queue<thread>
--- @field is_closed boolean
--- @field timer integer?
local db = {}

function db:close()
	if self.is_closed then
		return
	end
	self.is_closed = true
	if self.timer then
		time.cancel(self.timer)
		self.timer = nil
	end
	-- Drain the waiters before session_destroy tries to wake one.
	local waiting_for_conn = self.waiting_for_conn
	while true do
		local co = qpop(waiting_for_conn)
		if not co then
			break
		end
		task.wakeup(co)
	end
	for session in pairs(self.connecting) do
		self.connecting[session] = nil
		session_destroy(session)
	end
	local idle_sessions = self.idle_sessions
	for i = 1, #idle_sessions do
		local session = idle_sessions[i]
		idle_sessions[i] = nil
		session_destroy(session)
	end
end

--- @return ok_packet? result, err_packet? error
function db:ping()
	local session<close>, err = session_acquire(self)
	if not session then
		return nil, err
	end
	return session_ping(session)
end

--- @param sql string
--- @vararg any
--- @return ok_packet|row[]|nil result, err_packet? error
function db:query(sql, ...)
	local session<close>, err = session_acquire(self)
	if not session then
		return nil, err
	end
	return session_query(session, sql, ...)
end

--- @return conn? conn, err_packet? error
function db:acquire()
	local session, err = session_acquire(self)
	if not session then
		return nil, err
	end
	return setmetatable({
		session = session,
		connection_id = session.connection_id,
		server_version = session.server_version,
	}, conn_mt), nil
end

local db_mt = {
	__index = db,
	__gc = db.close,
}

local mysql = {
	_VERSION = "0.14",
}

--- @param opts open_opts
--- @return db
function mysql.open(opts)
	local timeout = opts.connect_timeout
	local max_stmts = opts.max_stmts
	if max_stmts == nil then
		max_stmts = 128
	elseif mathtype(max_stmts) ~= "integer" or max_stmts < 0 then
		error("max_stmts must be a non-negative integer", 2)
	end
	local self = setmetatable({
		addr = opts.addr or "127.0.0.1:3306",
		connect_opts = timeout and {timeout = timeout},
		database = opts.database or "",
		user = opts.user or "",
		password = opts.password or "",
		charset = strchar(CHARSET_MAP[opts.charset or "_default"]),
		max_packet_size = opts.max_packet_size or (64 * 1024 * 1024),
		max_stmts = max_stmts,
		max_open_conns = opts.max_open_conns or 0,
		max_idle_conns = opts.max_idle_conns or 0,
		max_idle_time = opts.max_idle_time or 0,
		max_lifetime = opts.max_lifetime or 0,
		open_count = 0,
		idle_sessions = {},
		connecting = {},
		waiting_for_conn = qnew(),
		is_closed = false,
		timer = nil,
	}, db_mt)
	if self.max_idle_time > 0 or self.max_lifetime > 0 then
		self.timer = time.after(1000, clear_idle, self)
	end
	return self
end

return mysql
