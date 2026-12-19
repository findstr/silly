local mysql = require "silly.store.mysql"
local mysqlc = require "silly.store.mysql.c"
local testaux = require "test.testaux"
local silly = require "silly"
local time = require "silly.time"
local channel = require "silly.sync.channel"
local pcall = silly.pcall
local forkresult = testaux.forkresult
local awaitresult = testaux.awaitresult

local function assert_error(fn, reason, label)
	local ok, err = pcall(fn)
	testaux.asserteq(ok, false, label)
	testaux.assertcontains(err, reason, label .. ": reason")
end

local function assert_parse_error(res, err, reason, label)
	testaux.asserteq(res, nil, label)
	testaux.assertcontains(err, reason, label .. ": reason")
end

--------mysql.c test
-- Test 1: Length-encoded integer boundary values
testaux.case("Test 1: Length-encoded integer boundary values", function()
	local test_cases = {
		{input = 0, expected = "\0"},
		{input = 250, expected = "\xFA"},
		{input = 251, expected = "\xFC\xFB\x00"}, -- 0x00FB=251
		{input = 0xFFFFFF, expected = "\xFD\xFF\xFF\xFF"},
		{input = 0xFFFFFFFFFFFFFFFF, expected = "\xFE"..string.rep("\xFF",8)}
	}

	for i, tc in ipairs(test_cases) do
		local val, pos = mysqlc.parse_lenenc(tc.expected, 1)
		testaux.asserteq(val, tc.input, "Test 1."..i..": parse_lenenc for "..tc.input)
	end
end)

-- Test 2: Parse OK packet with basic fields
testaux.case("Test 2: Parse OK packet with basic fields", function()
	local data_without_message = string.char(
		0x00,           -- OK header
		0x03,           -- affected_rows (3)
		0x05,           -- last_insert_id (5)
		0x02, 0x01,     -- server_status (0x0102)
		0x04, 0x03      -- warning_count (0x0304)
	)
	local message = string.char(
		0x05           	-- message length (5)
	) .. 'hello'         	-- message
	local t = assert(mysqlc.parse_ok_packet(data_without_message))
	testaux.asserteq(t.affected_rows, 3, "Test 2.1: OK packet affected_rows")
	testaux.asserteq(t.last_insert_id, 5, "Test 2.2: OK packet last_insert_id")
	testaux.asserteq(t.server_status, 0x0102, "Test 2.3: OK packet server_status")
	testaux.asserteq(t.warning_count, 0x0304, "Test 2.4: OK packet warning_count")
	testaux.asserteq(t.message, nil, "Test 2.5: OK packet message")

	local t = assert(mysqlc.parse_ok_packet(data_without_message .. message))
	testaux.asserteq(t.affected_rows, 3, "Test 2.6: OK packet affected_rows")
	testaux.asserteq(t.last_insert_id, 5, "Test 2.7: OK packet last_insert_id")
	testaux.asserteq(t.server_status, 0x0102, "Test 2.8: OK packet server_status")
	testaux.asserteq(t.warning_count, 0x0304, "Test 2.9: OK packet warning_count")
	testaux.asserteq(t.message, 'hello', "Test 2.10: OK packet message")
end)

-- Test 3: Parse EOF packet with status flags
testaux.case("Test 3: Parse EOF packet with status flags", function()
	local data = string.char(
		0xFE,           -- EOF header
		0x02, 0x01,     -- warning_count (0x0102) little endian
		0x04, 0x03      -- status_flags (0x0304) little endian
	)
	local t = assert(mysqlc.parse_eof_packet(data))
	testaux.asserteq(t.warning_count, 0x0102, "Test 3.1: EOF packet warning_count")
	testaux.asserteq(t.status_flags, 0x0304, "Test 3.2: EOF packet status_flags")
end)

-- Test 4: Parse standard error packet with SQLSTATE
testaux.case("Test 4: Parse standard error packet with SQLSTATE", function()
	local data = string.char(
		0xFF,           -- ERR header
		0x27, 0x10,    -- error code (0x1027=4135) little endian
		0x23,          -- marker '#'
		0x48,0x59,0x30,0x30,0x30, -- SQLSTATE 'HY000'
		0x64,0x75,0x70,0x6C,0x69,0x63,0x61,0x74,0x65 -- message "duplicate"
	)
	local t = assert(mysqlc.parse_err_packet(data))
	testaux.asserteq(t.errno, 0x1027, "Test 4.1: ERR packet error code")
	testaux.asserteq(t.sqlstate, "HY000", "Test 4.2: ERR packet SQLSTATE")
	testaux.asserteq(t.message, "duplicate", "Test 4.3: ERR packet message")
end)

-- Test 5: Column definition parsing (lparse_column_def)
testaux.case("Test 5: Column definition parsing (lparse_column_def)", function()
	local test_cases = {
		-- column definition
		{
			input = string.char(
				0x03, 0x64,0x65,0x66,   	-- catalog "def" (len=3)
				0x03, 0x73,0x63,0x68,         	-- schema "sch" (len=3)
				0x03, 0x74,0x62,0x6C,         	-- table "tbl" (len=3)
				0x03, 0x61,0x78,0x78,         	-- table alias "txx" (len=3)
				0x03, 0x63,0x6F,0x6C,         	-- column alias "col" (len=3)
				0x03, 0x63,0x78,0x78,         	-- column "cxx" (len=3)
				0x0c,                         	-- fixed field length
				0x01, 0x00,                   	-- charset (0x0001)
				0xFF,0xFF,0xFF,0xFF,           	-- max_column_size (0xFFFFFFFF)
				0x01,                         	-- field_type (MYSQL_TYPE_TINY)
				0x20, 0x00,                    	-- flags (UNSIGNED)
				0, 0, 0                         -- decimals and filler
			),
			expected = {name = "col", type = 0x01, flags = 0x0020}
		},
		-- max length column name (255 bytes)
		{
			input = string.char(
				0x03, 0x64, 0x65, 0x66, -- catalog "def" (len=3)
				0x03, 0x73, 0x63, 0x68, -- schema "sch" (len=3)
				0x03, 0x74, 0x62, 0x6C, -- table "tbl" (len=3)
				0x03, 0x61, 0x78, 0x78  -- table alias "txx" (len=3)
			) ..
				string.char(0xFC,0xFF,0x00)..string.rep("a",255) .. -- column alias "a" (len=255)
				string.char(0xFC,0xFF,0x00)..string.rep("b",255) .. -- column name "b" (len=255)
			string.char(
				0x0c, -- fixed field length
				0x01, 0x00, -- charset (0x0001)
				0xFF, 0xFF, 0xFF, 0xFF, -- max_column_size (0xFFFFFFFF)
				0x0f, -- field_type (MYSQL_TYPE_VARCHAR)
				0x20, 0x00, -- flags (UNSIGNED)
				0, 0, 0 -- decimals and filler
			),
			expected = {name = string.rep("a",255), type = 0x0F, flags = 0x20}
		}
	}

	for i, tc in ipairs(test_cases) do
		local col = assert(mysqlc.parse_column_def(tc.input))
		testaux.asserteq(col[1], tc.expected.name, "Test 5."..i..": column name")
		testaux.asserteq(col[2], tc.expected.type, "Test 5."..i..": field type")
		testaux.asserteq(col[3], tc.expected.flags, "Test 5."..i..": field flags")
	end
end)

-- Test 6: Binary row data parsing (lparse_row_data_binary)
testaux.case("Test 6: Binary row data parsing (lparse_row_data_binary)", function()
	local cols = {
		{ "null",  1,   0x00 }, -- signed TINYINT (0x01=1)
		{ "col1",  1,   0x00 }, -- signed TINYINT
		{ "col2",  1,   0x20 }, -- unsigned TINYINT
		{ "col3",  2,   0x00 }, -- signed SMALLINT (0x02=2)
		{ "col4",  2,   0x20 }, -- unsigned SMALLINT
		{ "col5",  3,   0x00 }, -- signed INT (0x03=3)
		{ "col6",  3,   0x20 }, -- unsigned INT
		{ "col7",  4,   0x00 }, -- FLOAT (0x04=4)
		{ "col8",  5,   0x00 }, -- double (0x05=5)
		{ "col9",  8,   0x00 }, -- signed BIGINT (0x08=8)
		{ "col10", 8,   0x20 }, -- unsigned BIGINT
		{ "col11", 9,   0x00 }, -- signed INT24 (0x09=9)
		{ "col12", 9,   0x20 }, -- unsigned INT24
		{ "col13", 10,  0x00 }, -- DATE (0x0A=10)
		{ "col14", 11,  0x00 }, -- TIME (0x0B=11)
		{ "col15", 11,  0x00 }, -- TIME (0x0B=11)
		{ "col16", 12,  0x00 }, -- DATETIME (0x0C=12)
		{ "col17", 7,   0x00 }, -- TIMESTAMP (0x07=7)
		{ "col18", 13,  0x00 }, -- YEAR (0x0D=13)
		{ "col19", 15,  0x00 }, -- VARCHAR (0x0F=15)
		{ "col20", 16,  0x00 }, -- BIT (0x10=16)
		{ "col21", 245, 0x00 }, -- JSON (0xF5=245)
		{ "col22", 246, 0x00 }, -- DECIMAL (0xF6=246)
		{ "col23", 247, 0x00 }, -- ENUM (0xF7=247)
		{ "col24", 248, 0x00 }, -- SET (0xF8=248)
		{ "col25", 249, 0x00 }, -- TINY_BLOB (0xF9=249)
		{ "col26", 250, 0x00 }, -- MEDIUM_BLOB (0xFA=250)
		{ "col27", 251, 0x00 }, -- LONG_BLOB (0xFB=251)
		{ "col28", 252, 0x00 }, -- BLOB (0xFC=252)
		{ "col29", 253, 0x00 }, -- VAR_STRING (0xFD=253)
		{ "col30", 254, 0x00 }, -- STRING (0xFE=254)
		{ "col31", 255, 0x00 }, -- GEOMETRY (0xFF=255)
	}
	local data_min = string.char(
		0x00,	--header
	-- NULL bitmap (5 bytes, 33 bits: 2 reserved bits + 31 fields)
	-- 0x04, 0x00, 0x00, 0x00, 0x00 means only the first field is NULL
		0x04, 0x00, 0x00, 0x00, 0x00,
		-- col1: TINYINT signed (-128)
		0x80,
		-- col2: TINYINT unsigned (0)
		0x00,
		-- col3: SMALLINT signed (-32768)
		0x00, 0x80,
		-- col4: SMALLINT unsigned (0)
		0x00, 0x00,
		-- col5: INT signed (-2147483648)
		0x00, 0x00, 0x00, 0x80,
		-- col6: INT unsigned (0)
		0x00, 0x00, 0x00, 0x00,
		-- col7: FLOAT (minimum normalized value ~1.18e-38)
		0x00, 0x00, 0x80, 0x00,
		-- col8: DOUBLE (minimum normalized value ~2.23e-308)
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
		-- col9: BIGINT signed (-9223372036854775808)
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
		-- col10: BIGINT unsigned (0)
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		-- col11: INT24 signed (-8388608)
		0x00, 0x00, 0x80, 0xFF,
		-- col12: INT24 unsigned (0)
		0x00, 0x00, 0x00, 0x00,
		-- col13: DATE (0000-00-00)
		0x00,
		-- col14: TIME (00:00:00)
		0x00,     -- length (0 bytes)
		-- col15: TIME (-838:59:59)
		0x08,     -- length (8 bytes, no fractional seconds)
		0x01,     -- is_negative (1 = negative)
		0x22, 0x00, 0x00, 0x00, -- days (34 days = 0x00000022) little endian
		0x16,     -- hours (22 = 0x16)
		0x3B,     -- minutes (59 = 0x3B)
		0x3B,     -- seconds (59 = 0x3B)
		-- col16: DATETIME (0000-00-00 00:00:00) 64 byte
		0x00,
		-- col17: TIMESTAMP (0000-00-00 00:00:00)
		0x00,
		-- col18: YEAR (-32768)
		0x00, 0x80,
		-- col19: VARCHAR (empty string)
		0x00,
		-- col20: BIT(1) (0)
		0x01, 0x00,
		-- col21: JSON ("null")
		0x04, 0x6E, 0x75, 0x6C, 0x6C,
		-- col22: DECIMAL ("0")
		0x01, 0x30,
		-- col23: ENUM (first enum value)
		0x00,
		-- col24: SET (empty set)
		0x00,
		-- col25-31: BLOB/STRING types (empty)
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
	)
	local expect_min = {
		[cols[1][1]] = nil,       -- null (TINYINT)
		[cols[2][1]] = -128,      -- TINYINT signed
		[cols[3][1]] = 0,         -- TINYINT unsigned
		[cols[4][1]] = -32768,    -- SMALLINT signed
		[cols[5][1]] = 0,         -- SMALLINT unsigned
		[cols[6][1]] = -2147483648, -- INT signed
		[cols[7][1]] = 0,         -- INT unsigned
		[cols[8][1]] = 1.17549435e-38, -- FLOAT
		[cols[9][1]] = 2.2250738585072014e-308, -- DOUBLE
		[cols[10][1]] = -9223372036854775808, -- BIGINT signed
		[cols[11][1]] = 0,        -- BIGINT unsigned
		[cols[12][1]] = -8388608, -- INT24 signed
		[cols[13][1]] = 0,        -- INT24 unsigned
		[cols[14][1]] = "0000-00-00", -- DATE
		[cols[15][1]] = "00:00:00", -- TIME
		[cols[16][1]] = "-838:59:59", -- TIME
		[cols[17][1]] = "0000-00-00 00:00:00", -- DATETIME
		[cols[18][1]] = "0000-00-00 00:00:00", -- TIMESTAMP
		[cols[19][1]] = -32768,   -- YEAR
		[cols[20][1]] = "",       -- VARCHAR
		[cols[21][1]] = "\0",     -- BIT
		[cols[22][1]] = "null",   -- JSON
		[cols[23][1]] = "0",      -- DECIMAL
		[cols[24][1]] = "",       -- ENUM
		[cols[25][1]] = "",       -- SET
		[cols[26][1]] = "",       -- TINY_BLOB
		[cols[27][1]] = "",       -- MEDIUM_BLOB
		[cols[28][1]] = "",       -- LONG_BLOB
		[cols[29][1]] = "",       -- BLOB
		[cols[30][1]] = "",       -- VAR_STRING
		[cols[31][1]] = "",       -- STRING
		[cols[32][1]] = ""        -- GEOMETRY
	}
	local data_max = string.char(
		0x00, --header
	-- NULL bitmap (5 bytes, 33 bits: 2 reserved bits + 31 fields)
	-- 0x04, 0x00, 0x00, 0x00, 0x00 means only the first field is NULL
		0x04, 0x00, 0x00, 0x00, 0x00,
		-- col1: TINYINT signed (127)
		0x7F,
		-- col2: TINYINT unsigned (255)
		0xFF,
		-- col3: SMALLINT signed (32767)
		0xFF, 0x7F,
		-- col4: SMALLINT unsigned (65535)
		0xFF, 0xFF,
		-- col5: INT signed (2147483647)
		0xFF, 0xFF, 0xFF, 0x7F,
		-- col6: INT unsigned (4294967295)
		0xFF, 0xFF, 0xFF, 0xFF,
		-- col7: FLOAT (maximum value ~3.40e+38)
		0xFF, 0xFF, 0x7F, 0x7F,
		-- col8: DOUBLE (maximum value ~1.79e+308)
		0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xEF, 0x7F,
		-- col9: BIGINT signed (9223372036854775807)
		0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F,
		-- col10: BIGINT unsigned (18446744073709551615)
		0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
		-- col11: INT24 signed (8388607)
		0xFF, 0xFF, 0x7F, 0x00,
		-- col12: INT24 unsigned (16777215)
		0xFF, 0xFF, 0xFF, 0x00,
		-- col13: DATE (9999-12-31)
		0x04, 0x0F, 0x27, 12, 31,
		-- col14: TIME (838:59:59.009999)
		0x0c,     -- length (12 bytes)
		0x00,     -- is_negative (0 = positive)
		0x22, 0x00, 0x00, 0x00, -- days (34 days = 0x00000022) little endian
		0x16,     -- hours (22 = 0x16)
		0x3B,     -- minutes (59 = 0x3B)
		0x3B,     -- seconds (59 = 0x3B)
		0x0F, 0x27, 0x00, 0x00, -- microseconds (9999 = 0x0000270F)
		-- col15: TIME (838:59:59)
		0x08,     -- length (8 bytes, no fractional seconds)
		0x00,     -- is_negative (0 = positive)
		0x22, 0x00, 0x00, 0x00, -- days (34 days = 0x00000022) little endian
		0x16,     -- hours (22 = 0x16)
		0x3B,     -- minutes (59 = 0x3B)
		0x3B,     -- seconds (59 = 0x3B)
		-- col16: DATETIME (2025-01-02 03:04:05)
		0x07, 0xE9, 0x07, 0x01, 0x02, 0x03, 0x04, 0x05,
		-- col17: TIMESTAMP (2025-01-02 03:04:05.99999999)
		11, 0xE9, 0x07, 0x01, 0x02, 0x03, 0x04, 0x05,
		0x3F, 0x42, 0x0F, 0x00,
		-- col18: YEAR (2155)
		0x6B, 0x08,
		-- col19: VARCHAR (maximum length string)
		0xFD, 0xFF, 0xFF, 0x01) .. string.rep("A", 0x1FFFF) .. string.char(
		-- col20: BIT(64) (all ones)
		0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
		-- col21: JSON (complex object)
		0x0F, 0x7B, 0x22, 0x6B, 0x65, 0x79, 0x22, 0x3A, 0x22, 0x76, 0x61, 0x6C, 0x75, 0x65, 0x22, 0x7D,
		-- col22: DECIMAL (9999.99)
		0x07, 0x39, 0x39, 0x39, 0x39, 0x2E, 0x39, 0x39,
		-- col23: ENUM (last enum value)
		0x02, 97, 97,
		-- col24: SET (all selected)
		0x03, 65, 76, 76) ..
		-- col25-31: BLOB/STRING types (maximum length data)
		string.char(0xFC, 0xFF, 0x00) .. string.rep("\xFF", 255) .. -- repeated for each BLOB type
		string.char(0xFC, 0xFF, 0xFF) .. string.rep("\xFF", 65535) .. -- repeated for each BLOB type
		string.char(0xFd, 0xFF, 0xFF, 0x01) .. string.rep("\xFF", 0x1ffff) .. -- repeated for each BLOB type
		string.char(0xFd, 0xFF, 0xFF, 0x01) .. string.rep("\xFF", 0x1ffff) .. -- repeated for each BLOB type
		string.char(0xFd, 0xFF, 0xFF, 0x01) .. string.rep("\xFF", 0x1ffff) .. -- repeated for each BLOB type
		string.char(0xFd, 0xFF, 0xFF, 0x01) .. string.rep("\xFF", 0x1ffff) .. -- repeated for each BLOB type
		string.char(0xFd, 0xFF, 0xFF, 0x01) .. string.rep("\xFF", 0x1ffff)    -- repeated for each BLOB type

	local expect_max = {
		[cols[1][1]] = nil,          -- null (TINYINT)
		[cols[2][1]] = 127,          -- TINYINT signed
		[cols[3][1]] = 255,          -- TINYINT unsigned
		[cols[4][1]] = 32767,        -- SMALLINT signed
		[cols[5][1]] = 65535,        -- SMALLINT unsigned
		[cols[6][1]] = 2147483647,   -- INT signed
		[cols[7][1]] = 4294967295,   -- INT unsigned
		[cols[8][1]] = 3.4028234663852886e+38, -- FLOAT
		[cols[9][1]] = 1.7976931348623157e+308, -- DOUBLE
		[cols[10][1]] = 9223372036854775807, -- BIGINT signed
		[cols[11][1]] = -1, 		     -- BIGINT unsigned, because lua can't has 64bit unsigned
		[cols[12][1]] = 8388607,     -- INT24 signed
		[cols[13][1]] = 16777215,    -- INT24 unsigned
		[cols[14][1]] = "9999-12-31", -- DATE
		[cols[15][1]] = "838:59:59.009999", -- TIME
		[cols[16][1]] = "838:59:59", -- TIME
		[cols[17][1]] = "2025-01-02 03:04:05", -- DATETIME
		[cols[18][1]] = "2025-01-02 03:04:05.999999", -- TIMESTAMP
		[cols[19][1]] = 2155,        -- YEAR
		[cols[20][1]] = string.rep("A", 0x1FFFF), -- VARCHAR
		[cols[21][1]] = string.rep("\xFF", 8), -- BIT
		[cols[22][1]] = '{"key":"value"}', -- JSON
		[cols[23][1]] = "9999.99",   -- DECIMAL
		[cols[24][1]] = "aa",       -- ENUM
		[cols[25][1]] = "ALL",       -- SET
		[cols[26][1]] = string.rep("\xFF", 255), -- TINY_BLOB
		[cols[27][1]] = string.rep("\xFF", 65535), -- MEDIUM_BLOB
		[cols[28][1]] = string.rep("\xFF", 0x1ffff), -- LONG_BLOB
		[cols[29][1]] = string.rep("\xFF", 0x1ffff), -- BLOB
		[cols[30][1]] = string.rep("\xFF", 0x1ffff), -- VAR_STRING
		[cols[31][1]] = string.rep("\xFF", 0x1ffff), -- STRING
		[cols[32][1]] = string.rep("\xFF", 0x1ffff) -- GEOMETRY
	}
	local result = mysqlc.parse_row_data_binary(data_min, cols)
	testaux.asserteq(result, expect_min, "Test 6.1: Binary row data parsing (min)")

	local result = mysqlc.parse_row_data_binary(data_max, cols)
	testaux.asserteq(result, expect_max, "Test 6.2: Binary row data parsing (max)")

	-- test invalid cols
	local invalid_cols = {{"invalid", 0x14, 0}}
	local res, err = mysqlc.parse_row_data_binary("\x00\x00", invalid_cols)
	assert_parse_error(res, err, "invalid field type", "Test 6.3: invalid cols")

	-- test short data
	local short_data = "\x00\x00\x01\x02\x03" -- INT needs four value bytes
	res, err = mysqlc.parse_row_data_binary(short_data, {{"value", 0x03, 0}})
	assert_parse_error(res, err, "read_uint32le pos out of range", "Test 6.4: short data")

	-- test null bitmap overflow
	local columns = {}
	for i = 1, 7 do
		columns[i] = {"null" .. i, 0x06, 0}
	end
	res, err = mysqlc.parse_row_data_binary("\x00\xfc", columns)
	assert_parse_error(res, err, "NULL bitmap", "Test 6.5: truncated NULL bitmap")
end)

-- Test 7: Prepared statement encoding (lcompose_stmt_execute)
testaux.case("Test 7: Prepared statement encoding (lcompose_stmt_execute)", function()
	local params = {0xFFFFFFFFFF, nil, 3.14, "hello", true}
	local expected = string.char(
		0x17,                   -- COM_STMT_EXECUTE
		0x01,0x00,0x00,0x00,    -- stmt_id
		0x00,                   -- flags
		0x01,0x00,0x00,0x00,    -- iteration_count
		0x02,                   -- NULL bitmap (00000010)
		0x01,                   -- new_params_bound_flag
		-- 参数类型:
		0x08,0x00,  -- LONGLONG
		0x06,0x00,  -- NULL
		0x05,0x00,  -- DOUBLE
		0x0F,0x00,  -- VARCHAR
		0x01,0x00,  -- TINY
		-- 参数值:
		0xFF,0xFF,0xFF,0xFF,0xFF,0x00,0x00,0x00, --
		0x1F,0x85,0xEB,0x51,0xB8,0x1E,0x09,0x40, -- 3.14
		0x05,0x68,0x65,0x6C,0x6C,0x6F,          -- "hello"
		0x01                                    -- 1
	)
	local stmt = mysqlc.compose_stmt_execute(1, 5, 0, table.unpack(params, 1, 5))
	testaux.asserteq(stmt, expected, "Test 7: compose_stmt_execute")
end)

-- The live cases moved to test/integration/testmysql.lua.
-- Tests 8-10 are now 1-3, 12-14 are 4-6, 16-39 are 7-30, and 41 is 31.
-- Local cases keep their numbers. Tests that need a peer follow the packet tests.
testaux.case("Test 17: Read a 1024-byte field with a two-byte length", function()
	local data = string.rep("a\0", 512)
	local packet = "\0\0\xfc" .. string.pack("<I2", #data) .. data .. "\x2a"
	local row = assert(mysqlc.parse_row_data_binary(packet, {{"data", 253, 0}, {"tail", 1, 0}}))
	testaux.asserteq(row.data, data, "Test 17.1: Keep embedded zeros")
	testaux.asserteq(row.tail, 42, "Test 17.2: Read the next field")
end)

testaux.case("Test 18: Send a 65536-byte parameter with a three-byte length", function()
	local data = string.rep("F", 65536)
	local packet = mysqlc.compose_stmt_execute(1, 1, 0, data)
	testaux.asserteq(packet:sub(-#data - 4, -#data - 1), "\xfd\0\0\1", "Test 18.1: Length prefix")
	testaux.asserteq(packet:sub(-#data) == data, true, "Test 18.2: Keep the full parameter")
end)

-- Test 42.1: Parameter metadata survives payload buffer growth
testaux.case("Test 42.1: Parameter metadata survives payload buffer growth", function()
	local first = string.rep("a", 20000)
	local second = string.rep("b", 100000)
	local packet = mysqlc.compose_stmt_execute(0x12345678, 12, 0,
		first, nil, -2, 1.5, true, second, false, "", 7, nil, "tail", nil)
	-- The first payload moves the initial buffer; the second forces another growth.
	-- NULL parameters 2, 10 and 12 set bits 1, 9 and 11 respectively.
	local expected = "\x17\x78\x56\x34\x12\x00\x01\x00\x00\x00" ..
		"\x02\x0a\x01" ..
		"\x0f\x00\x06\x00\x08\x00\x05\x00\x01\x00\x0f\x00" ..
		"\x01\x00\x0f\x00\x08\x00\x06\x00\x0f\x00\x06\x00" ..
		"\xfc\x20\x4e" .. first ..
		"\xfe\xff\xff\xff\xff\xff\xff\xff" ..
		"\x00\x00\x00\x00\x00\x00\xf8\x3f\x01" ..
		"\xfd\xa0\x86\x01" .. second ..
		"\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x04tail"
	testaux.asserteq(packet, expected, "Test 42.1: Complete mixed-parameter wire packet")
end)

-- Test 42.2: The parameter type array can itself grow the buffer
testaux.case("Test 42.2: NULL bitmap survives parameter metadata growth", function()
	local params = {}
	-- 5000 parameters are valid for COM_STMT_EXECUTE. Their 10000-byte type
	-- array moves the buffer after its 625-byte NULL bitmap was reserved.
	local packet = mysqlc.compose_stmt_execute(1, 5000, 0, table.unpack(params, 1, 5000))
	local expected = "\x17\x01\x00\x00\x00\x00\x01\x00\x00\x00" ..
		string.rep("\xff", 625) .. "\x01" .. string.rep("\x06\x00", 5000)
	testaux.asserteq(packet, expected, "Test 42.2: Complete all-NULL wire packet")
end)

-- Test 43: INT24 binary rows use four-byte wire integers
testaux.case("Test 43: INT24 binary rows preserve following columns", function()
	local cases = {
		{flags = 0, packet = "\x00\x00\x00\x00\x80\xff\x2a", value = -8388608},
		{flags = 0, packet = "\x00\x00\xff\xff\x7f\x00\x2a", value = 8388607},
		{flags = 0x20, packet = "\x00\x00\xff\xff\xff\x00\x2a", value = 16777215},
	}
	for i, case in ipairs(cases) do
		local columns = {{"medium", 9, case.flags}, {"following", 1, 0}}
		local row = mysqlc.parse_row_data_binary(case.packet, columns)
		testaux.asserteq(row, {medium = case.value, following = 42},
			"Test 43." .. i .. ": INT24 value and following TINYINT")
	end
end)

-- Test 44: Compact DATETIME and TIMESTAMP rows retain the midnight component
testaux.case("Test 44: Compact temporal values retain midnight", function()
	local columns = {
		{"date", 10, 0}, {"datetime", 12, 0}, {"timestamp", 7, 0}, {"following", 1, 0},
	}
	local packet = "\x00\x00" ..
		"\x04\xe8\x07\x02\x1d\x04\xe8\x07\x02\x1d\x04\xe8\x07\x02\x1d\x2a"
	local row = mysqlc.parse_row_data_binary(packet, columns)
	testaux.asserteq(row, {
		date = "2024-02-29",
		datetime = "2024-02-29 00:00:00",
		timestamp = "2024-02-29 00:00:00",
		following = 42,
	}, "Test 44: DATE format and DATETIME/TIMESTAMP midnight")
end)

do
	local tcp = require "silly.net.tcp"
	local hash = require "silly.crypto.hash"
	local pkey = require "silly.crypto.pkey"
	local MAX_PAYLOAD = 0xffffff
	local OK_PACKET = "\0\0\0\2\0\0\0"
	local EOF_PACKET = "\xfe\0\0\2\0"
	local SCRAMBLE = "abcdefghijklmnopqrst"
	local PUBLIC_KEY = [[-----BEGIN PUBLIC KEY-----
MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEApmUl+7J8zeWdOH6aiNwR
SOcFePTxuAyYsAEewVtBCAEvLVGxQtrsVvd6UosEd0aO/Qz3hvV32wYzI0ZzjGGf
y0lCCx9YB05SyYY+KpDwe/osMf4RtBS/jN1dVX7TiRQ3KsngMFSXp2aC6IpI5ngF
0PS/o2qbwkU19FCELE6G5WnAfniUaf7XEwrhAkMAczJovqOu4BAhBColr7cQK7CQ
K6VNEhQBzM/N/hGmIniPbC7kTjqyohWoLGPT+xQAe8WB39zbIHl+xEDoGAYaaI8I
7TlcQWwCOIxdm+w67CQmC/FyGTX5fPoK96drushzwvAKphQrpQwT5MxTDvoE9xgb
hQIDAQAB
-----END PUBLIC KEY-----
]]
	local function opendb(opts, driver)
		opts = opts or {}
		opts.addr = opts.addr or "127.0.0.1:0" -- Cases without a peer must never connect.
		opts.user = opts.user or "root"
		opts.password = opts.password or "root"
		opts.max_open_conns = opts.max_open_conns or 1
		opts.max_idle_conns = opts.max_idle_conns or 1
		return (driver or mysql).open(opts)
	end
	local function readframe(sock)
		local header = assert(sock:read(4, 3000))
		local len, seq = string.unpack("<I3B", header)
		local data = ""
		if len > 0 then
			data = assert(sock:read(len, 3000))
		end
		return data, seq
	end
	local function readmessage(sock)
		local chunks = {}
		local data, seq = readframe(sock)
		local first_seq = seq
		while #data == MAX_PAYLOAD do
			chunks[#chunks + 1] = data
			local next_seq
			data, next_seq = readframe(sock)
			assert(next_seq == (seq + 1) % 256, "fragment sequence")
			seq = next_seq
		end
		chunks[#chunks + 1] = data
		return table.concat(chunks), first_seq, seq
	end
	local function sendmessage(sock, data, seq)
		local pos = 1
		while #data - pos + 1 >= MAX_PAYLOAD do
			assert(sock:write({string.pack("<I3B", MAX_PAYLOAD, seq),
				data:sub(pos, pos + MAX_PAYLOAD - 1)}))
			pos = pos + MAX_PAYLOAD
			seq = (seq + 1) % 256
		end
		local tail = data:sub(pos)
		assert(sock:write({string.pack("<I3B", #tail, seq), tail}))
		return (seq + 1) % 256
	end
	local function greetingpacket(caps, plugin)
		caps = caps or 0x00288201
		plugin = plugin or "mysql_native_password"
		return "\x0a" .. string.pack("<zI4c8BI2BI2I2Bc10", "8.0.0", 1,
			SCRAMBLE:sub(1, 8), 0, caps & 0xffff, 45, 2, caps >> 16, 21, "") ..
			SCRAMBLE:sub(9) .. "\0" .. plugin .. "\0"
	end
	local function greeting(sock, caps, plugin)
		sendmessage(sock, greetingpacket(caps, plugin), 0)
		return readmessage(sock)
	end
	local function login(sock)
		greeting(sock)
		sendmessage(sock, OK_PACKET, 2)
	end
	local function checkpassword(sock, challenge)
		local encrypted = readmessage(sock)
		local private_key = assert(pkey.new(testaux.KEY_A))
		local scrambled = assert(private_key:decrypt(encrypted, pkey.RSA_PKCS1_OAEP, "sha1"))
		local password = {}
		for i = 1, #scrambled do
			password[i] = string.char(scrambled:byte(i) ~ challenge:byte((i - 1) % #challenge + 1))
		end
		assert(table.concat(password) == "root\0", "RSA password uses the active challenge")
	end
	local function column(name, typ)
		return "\3def\0\0\0" .. string.char(#name) .. name .. "\0\12" ..
			string.pack("<I2I4BI2Bxx", 45, 0xffffff, typ or 3, 0, 0)
	end
	local function prepare_only(sock, fields, params, id)
		local cmd, seq = readmessage(sock)
		assert(seq == 0 and cmd:byte() == 0x16, "COM_STMT_PREPARE")
		seq = sendmessage(sock, string.pack("<BI4I2I2BI2", 0, id or 1,
			#fields, params or 0, 0, 0), 1)
		for _ = 1, params or 0 do
			seq = sendmessage(sock, column("?", 253), seq)
		end
		if params and params > 0 then
			seq = sendmessage(sock, EOF_PACKET, seq)
		end
		for _, col in ipairs(fields) do
			seq = sendmessage(sock, col, seq)
		end
		if #fields > 0 then
			sendmessage(sock, EOF_PACKET, seq)
		end
		return cmd
	end
	local function preparepeer(sock, fields, params, id)
		prepare_only(sock, fields, params, id)
		local cmd, seq = readmessage(sock)
		assert(seq == 0 and cmd:byte() == 0x17, "COM_STMT_EXECUTE")
		return cmd
	end
	local function resulthead(sock, cols, seq)
		seq = sendmessage(sock, string.char(#cols), seq)
		for _, col in ipairs(cols) do
			seq = sendmessage(sock, col, seq)
		end
		return sendmessage(sock, EOF_PACKET, seq)
	end
	local function withpeer(port, opts, handler, body, driver)
		local finished = channel.new()
		local sockets = {}
		local listener = assert(tcp.listen {
			addr = "127.0.0.1:" .. port,
			accept = function(sock)
				sockets[#sockets + 1] = sock
				local ok, err = pcall(handler, sock)
				sock:close()
				finished:push({ok = ok, err = err})
			end,
		})
		opts = opts or {}
		opts.addr = "127.0.0.1:" .. port
		local db = opendb(opts, driver)
		local ok, err = pcall(body, db)
		db:close()
		listener:close()
		for _, sock in ipairs(sockets) do
			sock:close()
		end
		for _ = 1, #sockets do
			local result = testaux.await(finished, "MySQL peer finished")
			if not result.ok then
				if ok then
					err = result.err
				else
					err = err .. "\nMySQL peer: " .. result.err
				end
				ok = false
			end
		end
		assert(ok, err)
	end

	testaux.case("Test 9: Reuse the session after a missing table error", function()
		withpeer(33109, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x16SELECT * FROM missing")
			sendmessage(sock, "\xff" .. string.pack("<I2", 1146) .. "#42S02Table not found", 1)
			local cols = {column("result")}
			preparepeer(sock, cols)
			local seq = resulthead(sock, cols, 1)
			seq = sendmessage(sock, "\0\0" .. string.pack("<i4", 2), seq)
			sendmessage(sock, EOF_PACKET, seq)
		end, function(db)
			local rows, err = db:query("SELECT * FROM missing")
			testaux.asserteq(rows, nil, "Test 9.1: Reject the query")
			testaux.asserteq(err.sqlstate, "42S02", "Test 9.2: Preserve SQLSTATE")
			rows = assert(db:query("SELECT 1+1 AS result"))
			testaux.asserteq(rows, {{result = 2}}, "Test 9.3: Read the next result")
		end)
	end)

	testaux.case("Test 10: Login rejected after the client handshake", function()
		withpeer(33110, nil, function(sock)
			greeting(sock)
			sendmessage(sock, "\xff" .. string.pack("<I2", 1045) .. "#28000Access denied", 2)
		end, function(db)
			local ok, err = db:ping()
			testaux.asserteq(ok, nil, "Test 10.1: Login fails")
			testaux.asserteq(err.errno, 1045, "Test 10.2: Preserve the server error")
			testaux.asserteq(err.sqlstate, "28000", "Test 10.3: Preserve SQLSTATE")
			testaux.asserteq(db.open_count, 0, "Test 10.4: Release the connection slot")
		end)
	end)

	testaux.case("Test 11: Connection timeout", function()
		local errno = require "silly.errno"
		local db = opendb {connect_timeout = 123}
		local connect = tcp.connect
		tcp.connect = function(_, opts)
			assert(opts.timeout == 123, "pass the timeout to TCP")
			return nil, errno.TIMEDOUT
		end
		local called, result, err = pcall(db.ping, db)
		tcp.connect = connect
		assert(called, result)
		testaux.asserteq(result, nil, "Test 11.1: Connection failed")
		testaux.assertcontains(err.message, errno.TIMEDOUT, "Test 11.2: Report the timeout")
		testaux.asserteq(db.open_count, 0, "Test 11.3: Return the connection slot")
		db:close()
	end)

	testaux.case("Test 15: A queued request resumes when capacity is returned", function()
		withpeer(33115, {max_idle_conns = 0}, function(sock)
			login(sock)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock) == "\3COMMIT")
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:begin())
			local done = forkresult(function()
				return db:ping()
			end)
			testaux.asserteq(db.waiting_for_conn:size(), 1, "Test 15.1: Wait for the only session")
			assert(conn:commit())
			conn:close()
			assert(awaitresult(done, "queued request"))
			testaux.asserteq(db.open_count, 0, "Test 15.2: Final release frees the slot")
		end)
	end)

	testaux.case("Test 25: Send the requested charset in the handshake", function()
		withpeer(33125, {charset = "utf8mb4"}, function(sock)
			local packet = greeting(sock)
			assert(packet:byte(9) == 45, "utf8mb4 collation")
			sendmessage(sock, OK_PACKET, 2)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:ping())
		end)
	end)

	testaux.case("Test 28: A zero connection limit allows a second session", function()
		withpeer(33128, {max_open_conns = 0, max_idle_conns = 0}, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			local done = forkresult(function()
				return db:ping()
			end)
			assert(awaitresult(done, "ping while a connection is on loan"))
			testaux.asserteq(db.open_count, 1, "Test 28.1: Only the borrowed session remains")
			assert(conn:ping())
			conn:close()
			testaux.asserteq(db.open_count, 0, "Test 28.2: Keep no idle sessions")
		end)
	end)

	testaux.case("Test 30: PING returns the server status and warning count", function()
		withpeer(33130, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, "\0\0\0\2\0\1\0", 1)
		end, function(db)
			local res = assert(db:ping())
			testaux.asserteq(res.type, "OK", "Test 30.1: Decode the PING reply")
			testaux.asserteq(res.server_status, 2, "Test 30.2: Server status")
			testaux.asserteq(res.warning_count, 1, "Test 30.3: Warning count")
		end)
	end)

	testaux.case("Test 40: Replace an idle connection after server EOF", function()
		local errno = require "silly.errno"
		local release = channel.new()
		local attempts = 0
		withpeer(33140, nil, function(sock)
			attempts = attempts + 1
			login(sock)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
			if attempts == 1 then
				testaux.await(release, "connection returned to the idle pool")
			end
		end, function(db)
			assert(db:ping())
			local idle = db.idle_sessions[1].sock
			release:push(true)
			local data, err = idle:read(1, 3000)
			assert(not data and err == errno.EOF, "idle socket received server EOF")
			local ok, perr = db:ping()
			assert(ok, perr and perr.message)
			testaux.asserteq(attempts, 2, "Test 40.1: First request after EOF uses a new session")
			testaux.asserteq(db.open_count, 1, "Test 40.2: Retire the previous session once")
		end)
	end)

	testaux.case("Test 41: Returning a connection rolls back an open transaction", function()
		withpeer(33141, nil, function(sock)
			login(sock)
			for _, cmd in ipairs({"\3BEGIN", "\3ROLLBACK", "\x0e"}) do
				assert(readmessage(sock) == cmd, "rollback before reuse")
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:begin())
			conn:close()
			assert(db:ping())
		end)
	end)

	-- The real server versions of Tests 45.1, 45.2, 46, 47, 49 and 62
	-- are Tests 32-37 in test/integration/testmysql.lua.
	local function check_expiry(port, opts, expire)
		local closed = channel.new()
		local attempts = 0
		withpeer(port, opts, function(sock)
			attempts = attempts + 1
			local first = attempts == 1
			login(sock)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
			if first then
				assert(readmessage(sock) == "\x01", "expired connection should receive COM_QUIT")
				closed:push(true)
			end
		end, function(db)
			assert(db:ping())
			expire(db, closed)
			testaux.asserteq(attempts, 2, "Replace the expired connection")
			testaux.asserteq(db.open_count, 1, "Count only the new connection")
		end)
	end

	testaux.case("Test 45.1: Idle expiration releases pool capacity", function()
		check_expiry(33142, {max_idle_time = 1000}, function(db, closed)
			testaux.await(closed, "idle connection expired")
			testaux.asserteq(db.open_count, 0, "Test 45.1: Expired connection is not counted")
			assert(db:ping())
		end)
	end)

	testaux.case("Test 45.2: Lifetime expiration uses creation time", function()
		check_expiry(33143, {max_lifetime = 60000}, function(db, closed)
			local old = db.idle_sessions[1]
			old.created_at = old.created_at - 60000
			assert(db:ping())
			testaux.await(closed, "connection reached its lifetime")
		end)
	end)

	testaux.case("Test 45.3: Idle time and lifetime use millisecond boundaries", function()
		local now = 990
		local monotonic = time.monotonic
		time.monotonic = function()
			return now
		end
		local ok, driver = pcall(dofile, "lualib/silly/store/mysql.lua")
		time.monotonic = monotonic
		assert(ok, driver)
		local attempts = 0
		withpeer(33145, {max_idle_time = 25, max_lifetime = 40}, function(sock)
			attempts = attempts + 1
			local session = attempts
			login(sock)
			local pings = session == 1 and 2 or 1
			for _ = 1, pings do
				assert(readmessage(sock) == "\x0e")
				sendmessage(sock, OK_PACKET, 1)
			end
			if session < 3 then
				assert(readmessage(sock) == "\x01", "expired session should receive COM_QUIT")
			end
		end, function(db)
			assert(db:ping())
			now = 1010
			assert(db:ping())
			testaux.asserteq(attempts, 1, "Test 45.3: Reuse a 20 ms old connection")
			now = 1030
			assert(db:ping())
			testaux.asserteq(attempts, 2, "Test 45.3: Expire at 40 ms with only 20 ms idle")
			now = 1055
			assert(db:ping())
			testaux.asserteq(attempts, 3, "Test 45.3: Expire after 25 ms idle")
		end, driver)
	end)

	testaux.case("Test 46: Broken connection releases a waiting request", function()
		local errno = require "silly.errno"
		local attempts = 0
		withpeer(33144, nil, function(sock)
			attempts = attempts + 1
			local first = attempts == 1
			login(sock)
			if first then
				local data, err = sock:read(1, 3000)
				assert(not data and err == errno.EOF, "broken connection closed")
				return
			end
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			local done = forkresult(function()
				return db:ping()
			end)
			conn.session.sock:close()
			local ok = conn:ping()
			assert(not ok)
			conn:close()
			local ok, err = awaitresult(done, "waiter after broken connection")
			assert(ok, err and err.message)
		end)
	end)

	testaux.case("Test 46.1: Failed login releases capacity to the next waiter", function()
		local authenticating, release = channel.new(), channel.new()
		local attempts = 0
		withpeer(33146, nil, function(sock)
			attempts = attempts + 1
			if attempts == 1 then
				greeting(sock)
				authenticating:push(true)
				testaux.await(release, "release failed login")
				sendmessage(sock, "\xff" .. string.pack("<I2", 1045) .. "#28000Access denied", 2)
			else
				login(sock)
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local first = forkresult(function()
				return db:acquire()
			end)
			testaux.await(authenticating, "first login is in flight")
			local second = forkresult(function()
				return db:ping()
			end)
			release:push(true)
			local result, err = awaitresult(first, "failed login returns")
			testaux.asserteq(result, nil, "Test 46.1: Failed login is rejected")
			testaux.asserteq(err.errno, 1045, "Test 46.2: Preserve login error")
			assert(awaitresult(second, "waiter after failed login"))
			testaux.asserteq(attempts, 2, "Test 46.3: Waiter creates a replacement connection")
		end)
	end)

	testaux.case("Test 47: Pool close rejects waiting and subsequent requests", function()
		withpeer(33147, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			local done = forkresult(function()
				return db:query("SELECT 1")
			end)
			db:close()
			local result, err = awaitresult(done, "waiter after pool close")
			testaux.asserteq(result, nil, "Test 47.1: Waiting query cannot execute after close")
			testaux.asserteq(err.message, "pool is closed", "Test 47.2: Waiting query reports pool closure")
			for _, method in ipairs({"ping", "acquire", "query"}) do
				local result, err = db[method](db, "SELECT 1")
				testaux.asserteq(result, nil, "Test 47.3: Closed pool rejects " .. method)
				testaux.asserteq(err.message, "pool is closed", "Test 47.4: Closed pool error")
			end
			assert(conn:ping())
			conn:close()
			testaux.asserteq(db.open_count, 0, "Test 47.5: Close the borrowed session on return")
		end)
	end)

	testaux.case("Test 48: Pool close wins an in-flight handshake", function()
		local errno = require "silly.errno"
		local authenticating, closed = channel.new(), channel.new()
		withpeer(33148, nil, function(sock)
			greeting(sock)
			authenticating:push(true)
			-- Withhold the login response until the client closes the socket.
			local data, err = sock:read(1)
			closed:push({data, err})
		end, function(db)
			local done = forkresult(function()
				return db:ping()
			end)
			testaux.await(authenticating, "peer received the handshake response")
			local waiters = {}
			for i = 1, 2 do
				waiters[i] = forkresult(function()
					return db:ping()
				end)
			end
			testaux.asserteq(db.waiting_for_conn:size(), 2, "Test 48.6: Queue behind the handshake")
			db:close()
			testaux.asserteq(db.waiting_for_conn:size(), 0, "Test 48.7: Drain all waiters on close")
			for _, waiter in ipairs(waiters) do
				local result, err = awaitresult(waiter, "queued ping after pool close")
				testaux.asserteq(result, nil, "Test 48.8: Reject queued ping")
				testaux.asserteq(err.message, "pool is closed", "Test 48.9: Notify each waiter")
			end
			local result, err = awaitresult(done, "handshake after pool close")
			testaux.asserteq(result, nil, "Test 48.1: Closing pool cancels acquisition")
			testaux.asserteq(err.message, "pool is closed", "Test 48.2: Handshake reports pool closure")
			testaux.asserteq(db.open_count, 0, "Test 48.3: Release the handshake slot once")
			local peer = testaux.await(closed, "peer saw the handshake socket close")
			testaux.asserteq(peer[1], nil, "Test 48.4: No command during authentication")
			testaux.asserteq(peer[2], errno.EOF, "Test 48.5: Client closed the socket")
		end)
	end)

	testaux.case("Test 49: Repeated close cannot affect a later transaction", function()
		withpeer(33149, {max_idle_conns = 2}, function(sock)
			login(sock)
			for _, cmd in ipairs({"\3BEGIN", "\3COMMIT", "\3BEGIN", "\x0e", "\3ROLLBACK"}) do
				assert(readmessage(sock) == cmd, "stale handle must not send a command")
				local packet = cmd == "\x0e" and "\0\0\0\3\0\0\0" or OK_PACKET
				sendmessage(sock, packet, 1)
			end
		end, function(db)
			local old = assert(db:acquire())
			assert(old:begin())
			assert(old:commit())
			old:close()
			old:close()
			local current = assert(db:acquire())
			assert(current:begin())
			testaux.assertneq(old, current, "Test 49.1: Each checkout has its own connection handle")
			testaux.asserteq(old.connection_id, current.connection_id, "Test 49.1b: Reuse the same session")
			old:close()
			local status = assert(current:ping()).server_status
			testaux.asserteq(status & 1, 1, "Test 49.2: Old handle cannot clear SERVER_STATUS_IN_TRANS")
			local result, err = old:query("SELECT 1")
			testaux.asserteq(result, nil, "Test 49.3: Closed handle cannot issue a query")
			testaux.assertneq(err, nil, "Test 49.4: Closed handle reports an error")
			result, err = old:begin()
			testaux.asserteq(result, nil, "Test 49.4a: Closed handle cannot start a transaction")
			testaux.asserteq(err.message, "connection is closed", "Test 49.4b: Report a closed handle")
			assert(current:rollback())
			current:close()
			db:close()
			testaux.asserteq(db.open_count, 0, "Test 49.5: Connection is destroyed once")
		end)
	end)

	testaux.case("Test 50: Native authentication without lenenc capability", function()
		withpeer(33150, nil, function(sock)
			local response = greeting(sock, 0x00088201)
			local user, token, database, plugin = string.unpack("<zs1zz", response, 33)
			local sha = hash.new("sha1")
			local stage1 = hash.digest(sha, "root")
			local stage3 = hash.digest(sha, SCRAMBLE .. hash.digest(sha, stage1))
			local expected = {}
			for i = 1, #stage1 do
				expected[i] = string.char(stage1:byte(i) ~ stage3:byte(i))
			end
			assert(user == "root" and database == "" and plugin == "mysql_native_password",
				"native plugin name in handshake response")
			assert(token == table.concat(expected), "native token uses complete scramble")
			sendmessage(sock, OK_PACKET, 2)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local ok, err = db:ping()
			assert(ok, err and err.message)
		end)
	end)

	testaux.case("Test 51: Full authentication uses the auth-switch challenge", function()
		local challenge = "ABCDEFGHIJKLMNOPQRST"
		withpeer(33151, nil, function(sock)
			greeting(sock)
			sendmessage(sock, "\xfecaching_sha2_password\0" .. challenge .. "\0", 2)
			local token, seq = readmessage(sock)
			assert(#token == 32 and seq == 3, "caching_sha2 token")
			sendmessage(sock, "\1\4", 4)
			local request = readmessage(sock)
			assert(request == "\2", "public key requested")
			sendmessage(sock, "\1" .. PUBLIC_KEY, 6)
			checkpassword(sock, challenge)
			sendmessage(sock, OK_PACKET, 8)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local ok, err = db:ping()
			assert(ok, err and err.message)
		end)
	end)

	testaux.case("Test 52: Query errors during row transmission terminate the result", function()
		withpeer(33152, nil, function(sock)
			login(sock)
			local cols = {column("value", 3)}
			preparepeer(sock, cols)
			local seq = resulthead(sock, cols, 1)
			seq = sendmessage(sock, "\0\0" .. string.pack("<i4", 7), seq)
			sendmessage(sock, "\xff" .. string.pack("<I2", 1317) ..
				"#70100Query execution was interrupted", seq)
			local cmd = readmessage(sock)
			assert(cmd:byte() == 0x0e, "connection reusable after result ERR")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local rows, err = awaitresult(forkresult(function()
				return db:query("SELECT value")
			end), "result ERR returns without another read")
			testaux.asserteq(rows, nil, "Test 52.1: Interrupted result is not returned")
			testaux.asserteq(err.errno, 1317, "Test 52.2: Preserve server error code")
			assert(db:ping())
		end)
	end)

	testaux.case("Test 53: Multiple resultsets use their own column definitions", function()
		withpeer(33153, nil, function(sock)
			login(sock)
			preparepeer(sock, {})
			local seq = resulthead(sock, {column("first", 3)}, 1)
			seq = sendmessage(sock, "\0\0" .. string.pack("<i4", 7), seq)
			seq = sendmessage(sock, "\xfe\0\0\x0a\0", seq)
			seq = resulthead(sock, {column("second", 253)}, seq)
			seq = sendmessage(sock, "\0\0\3two", seq)
			seq = sendmessage(sock, "\xfe\0\0\x0a\0", seq)
			sendmessage(sock, OK_PACKET, seq)
			assert(readmessage(sock):byte() == 0x0e, "all resultsets drained before ping")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local rows, err = db:query("CALL multi()")
			assert(rows, err and err.message)
			testaux.asserteq(rows, {{first = 7}, {second = "two"}}, "Test 53.1: Decode each resultset")
			assert(db:ping())
		end)
	end)

	for i, size in ipairs({MAX_PAYLOAD - 1, MAX_PAYLOAD, MAX_PAYLOAD + 1}) do
		testaux.case("Test 54." .. i .. ": Outgoing packet boundary " .. size, function()
			withpeer(33160 + i, {max_packet_size = 64 * 1024 * 1024}, function(sock)
				login(sock)
				local data, first, last = readmessage(sock)
				assert(#data == size and data:sub(1, 5) == "\x16DO '", "complete prepare payload")
				assert(first == 0 and last == (size >= MAX_PAYLOAD and 1 or 0), "command fragments")
				sendmessage(sock, string.pack("<BI4I2I2BI2", 0, 1, 0, 0, 0, 0), (last + 1) % 256)
				assert(readmessage(sock):byte() == 0x17)
				sendmessage(sock, OK_PACKET, 1)
			end, function(db)
				local sql = "DO '" .. string.rep("x", size - 6) .. "'"
				local result, err = db:query(sql)
				assert(result, err and err.message)
			end)
			collectgarbage("collect")
		end)
	end
	for i, size in ipairs({MAX_PAYLOAD - 1, MAX_PAYLOAD, MAX_PAYLOAD + 1}) do
		testaux.case("Test 54." .. (i + 3) .. ": Incoming packet boundary " .. size, function()
			withpeer(33170 + i, nil, function(sock)
				login(sock)
				local cols = {column("payload", 253)}
				preparepeer(sock, cols)
				local seq = resulthead(sock, cols, 1)
				local n = size - 6
				local row = "\0\0\xfd" .. string.pack("<I3", n) .. string.rep("x", n - 1) .. "z"
				seq = sendmessage(sock, row, seq)
				sendmessage(sock, EOF_PACKET, seq)
			end, function(db)
				local rows, err = db:query("SELECT payload")
				assert(rows, err and err.message)
				testaux.asserteq(#rows[1].payload, size - 6, "Test 54: Complete logical row length")
				testaux.asserteq(rows[1].payload:sub(-1), "z", "Test 54: Final fragment preserved")
			end)
			collectgarbage("collect")
		end)
	end

	testaux.case("Test 54.7: Multiple full fragments wrap packet sequence", function()
		local size = 2 * MAX_PAYLOAD
		withpeer(33177, {max_packet_size = size}, function(sock)
			login(sock)
			local cols = {column("payload", 253)}
			preparepeer(sock, cols)
			local seq = resulthead(sock, cols, 1)
			for _ = 1, 251 do
				seq = sendmessage(sock, "\0\0\1s", seq)
			end
			assert(seq == 255, "large row begins at sequence 255")
			local n = size - 11
			local row = "\0\0\xfe" .. string.pack("<I8", n) .. string.rep("x", n - 1) .. "z"
			seq = sendmessage(sock, row, seq)
			assert(seq == 2, "two full fragments and empty terminator wrap through zero")
			sendmessage(sock, EOF_PACKET, seq)
		end, function(db)
			local rows, err = db:query("SELECT payload")
			assert(rows, err and err.message)
			testaux.asserteq(#rows, 252, "Test 54.7: All rows preserved across sequence wrap")
			testaux.asserteq(rows[1].payload, "s", "Test 54.8: Preceding row preserved")
			testaux.asserteq(#rows[252].payload, size - 11, "Test 54.9: Full-size fragments reassembled")
			testaux.asserteq(rows[252].payload:sub(-1), "z", "Test 54.10: Final data byte preserved")
		end)
		collectgarbage("collect")
	end)

	testaux.case("Test 54.8: Reject an oversized packet before reading its payload", function()
		withpeer(33178, {max_packet_size = 128}, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x0e")
			assert(sock:write(string.pack("<I3B", 129, 1)))
		end, function(db)
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Test 54.8: Reject oversized response")
			testaux.assertcontains(err.message, "max_packet_size", "Test 54.8: Reject at the header")
			testaux.asserteq(db.open_count, 0, "Test 54.8: Discard the session with unread data")
		end)
	end)

	testaux.case("Test 54.11: Reject a fragmented packet one byte over the default limit", function()
		withpeer(33179, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\x0e")
			local chunk = string.rep("x", MAX_PAYLOAD)
			for seq = 1, 4 do
				assert(sock:write({string.pack("<I3B", MAX_PAYLOAD, seq), chunk}))
			end
			-- Four full fragments leave four bytes below the 64 MiB limit.
			assert(sock:write(string.pack("<I3B", 5, 5)))
		end, function(db)
			testaux.asserteq(db.max_packet_size, 64 * 1024 * 1024, "Test 54.11: Default packet limit")
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Test 54.11: Reject the oversized logical packet")
			testaux.assertcontains(err.message, "max_packet_size", "Test 54.11: Reject at fifth header")
			testaux.asserteq(db.open_count, 0, "Test 54.11: Discard the connection")
		end)
	end)

	testaux.case("Test 55: Statement cache releases evicted server statements", function()
		withpeer(33155, {max_stmts = 2}, function(sock)
			login(sock)
			for id = 1, 2 do
				preparepeer(sock, {}, 0, id)
				sendmessage(sock, OK_PACKET, 1)
			end
			for id = 2, 3 do
				local cmd, seq = readmessage(sock)
				assert(seq == 0 and cmd:byte() == 0x17 and string.unpack("<I4", cmd, 2) == 1,
					"reuse statement 1 and keep it most recently used")
				sendmessage(sock, OK_PACKET, 1)
				cmd, seq = readmessage(sock)
				assert(seq == 0 and cmd == string.pack("<BI4", 0x19, id), "evict LRU before prepare")
				cmd = preparepeer(sock, {}, 0, id + 1)
				assert(string.unpack("<I4", cmd, 2) == id + 1, "execute the new statement")
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			assert(db:query("DO 1"))
			do
				local conn<close> = assert(db:acquire())
				assert(conn:query("DO 2"))
				assert(conn:query("DO 1"))
			end
			assert(db:query("DO 3"))
			assert(db:query("DO 1"))
			assert(db:query("DO 2")) -- Prepare the evicted SQL again.
		end)
	end)

	testaux.case("Test 55.1: Zero statement capacity disables caching", function()
		local closed = channel.new()
		withpeer(33156, {max_stmts = 0}, function(sock)
			login(sock)
			for id = 1, 2 do
				preparepeer(sock, {}, 0, id)
				sendmessage(sock, OK_PACKET, 1)
				local cmd, seq = readmessage(sock)
				assert(seq == 0 and cmd == string.pack("<BI4", 0x19, id),
					"uncached statement is closed after execution")
			end
			closed:push(true)
		end, function(db)
			assert(db:query("DO 1"))
			assert(db:query("DO 1"))
			testaux.await(closed, "uncached statements released")
		end)
	end)

	testaux.case("Test 55.2: Closed sessions do not retain SQL packets globally", function()
		withpeer(33157, {max_idle_conns = 0}, function(sock)
			login(sock)
			preparepeer(sock, {})
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			collectgarbage("collect")
			collectgarbage("collect")
			local before = collectgarbage("count")
			for i = 1, 24 do
				local sql = "DO '" .. string.rep("x", 65536) .. i .. "'"
				assert(db:query(sql))
			end
			collectgarbage("collect")
			collectgarbage("collect")
			local retained = collectgarbage("count") - before
			testaux.assertlt(retained, 512, "Test 55.2: 1.5MB of one-shot SQL is collectible")
		end)
	end)

	testaux.case("Test 55.3: Failed prepare does not corrupt cache eviction state", function()
		withpeer(33158, {max_stmts = 1}, function(sock)
			login(sock)
			preparepeer(sock, {}, 0, 1)
			sendmessage(sock, OK_PACKET, 1)
			local closed = readmessage(sock)
			assert(closed:byte() == 0x19 and string.unpack("<I4", closed, 2) == 1,
				"old statement evicted")
			assert(readmessage(sock):byte() == 0x16)
			sendmessage(sock, "\xff" .. string.pack("<I2", 1064) .. "#42000Syntax error", 1)
			preparepeer(sock, {}, 0, 2)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:query("DO 1"))
			local result, err = db:query("invalid SQL")
			testaux.asserteq(result, nil, "Test 55.3: Failed prepare returns no result")
			testaux.asserteq(err.errno, 1064, "Test 55.4: Preserve prepare error")
			assert(db:query("DO 2"))
		end)
	end)

	testaux.case("Test 55.4: Uncached statements are closed after an execution error", function()
		withpeer(33159, {max_stmts = 0}, function(sock)
			login(sock)
			preparepeer(sock, {}, 0, 7)
			sendmessage(sock, "\xff" .. string.pack("<I2", 1062) .. "#23000Duplicate entry", 1)
			assert(readmessage(sock) == string.pack("<BI4", 0x19, 7), "close after ERR")
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local result, err = db:query("INSERT INTO t VALUES (1)")
			testaux.asserteq(result, nil, "Test 55.4: Execution failed")
			testaux.asserteq(err.errno, 1062, "Test 55.4: Preserve the execution error")
			assert(db:ping())
		end)
	end)

	testaux.case("Test 55.5: Statement cache capacity defaults to 128 and rejects invalid values", function()
		local db = opendb()
		testaux.asserteq(db.max_stmts, 128, "Test 55.5: Default statement limit")
		db:close()
		for _, limit in ipairs({-1, 1.5, false}) do
			assert_error(function()
				opendb {max_stmts = limit}
			end, "max_stmts", "Test 55.5: Reject invalid statement limit")
		end
	end)

	testaux.case("Test 56: Initial ERR packets preserve messages without SQLSTATE", function()
		local packet = "\xff" .. string.pack("<I2", 1040) .. "Too many connections"
		local err = mysqlc.parse_err_packet(packet)
		testaux.asserteq(err, {type = "ERR", errno = 1040, message = "Too many connections"},
			"Test 56.1: Error without SQLSTATE preserves the first character")
		local empty = assert(mysqlc.parse_err_packet("\xff" .. string.pack("<I2", 1040)))
		testaux.asserteq(empty.message, "", "Test 56.2: Empty error message is valid")
		withpeer(33180, nil, function(sock)
			sendmessage(sock, packet, 0)
		end, function(db)
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Test 56.3: Reject the connection")
			testaux.asserteq(err.message, "Too many connections", "Test 56.4: Preserve initial server error")
			testaux.asserteq(db.open_count, 0, "Test 56.5: Rejected connection releases capacity")
		end)
	end)

	testaux.case("Test 57.1: Invalid DATETIME wire lengths are rejected", function()
		for _, length in ipairs({1, 2, 3, 5, 6, 8, 9, 10, 12, 255}) do
			local res, err = mysqlc.parse_row_data_binary("\0\0" .. string.char(length) ..
				"\xe8\7\2\29\12\30\45\0\0\0\0", {{"value", 12, 0}})
			assert_parse_error(res, err, "invalid timestamp length", "Test 57.1: Reject length " .. length)
		end
	end)

	testaux.case("Test 57.2: Invalid TIME wire lengths are rejected", function()
		for _, length in ipairs({1, 4, 7, 9, 11, 13, 255}) do
			local res, err = mysqlc.parse_row_data_binary("\0\0" .. string.char(length) ..
				string.rep("\0", 12), {{"value", 11, 0}})
			assert_parse_error(res, err, "invalid time length", "Test 57.2: Reject length " .. length)
		end
	end)

	testaux.case("Test 57.3: Oversized decoded timestamps are rejected", function()
		local res, err = mysqlc.parse_row_data_binary("\0\0\11" ..
			string.pack("<I2BBBBBI4", 65535, 255, 255, 255, 255, 255, 0xffffffff),
			{{"value", 12, 0}})
		assert_parse_error(res, err, "timestamp is too long", "Test 57.3: Formatting cannot read past its output buffer")
	end)

	testaux.case("Test 57.4: Malformed binary row returns ERR and retires session", function()
		local attempts = 0
		withpeer(33190, nil, function(sock)
			attempts = attempts + 1
			login(sock)
			if attempts == 1 then
				local cols = {column("value", 12)}
				preparepeer(sock, cols)
				local seq = resulthead(sock, cols, 1)
				sendmessage(sock, "\0\0\x05\xe8\7\2\29\0", seq)
			else
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local res, err = db:query("SELECT value")
			testaux.asserteq(res, nil, "Test 57.4: Malformed row returns nil instead of throwing")
			testaux.assertcontains(err.message, "invalid timestamp length", "Test 57.5: Preserve decode error")
			testaux.asserteq(db.open_count, 0, "Test 57.6: Broken session is retired")
			assert(db:ping())
			testaux.asserteq(attempts, 2, "Test 57.7: Next request uses fresh session")
		end)
	end)

	testaux.case("Test 58: Large bound parameters use eight-byte length encoding", function()
		local size = 0x1000000
		withpeer(33181, {max_packet_size = 64 * 1024 * 1024}, function(sock)
			login(sock)
			local packet = preparepeer(sock, {}, 2)
			assert(#packet == size + 25, "complete execute payload")
			assert(packet:sub(11, 17) == "\2\1\15\0\6\0\xfe", "parameter metadata and length marker")
			assert(string.unpack("<I8", packet, 18) == size, "eight-byte length")
			assert(packet:sub(26, 26) == "x" and packet:sub(-1) == "z", "complete parameter bytes")
			sendmessage(sock, OK_PACKET, 2)
		end, function(db)
			local result, err = db:query("DO ?, ?", string.rep("x", size - 1) .. "z", nil)
			assert(result, err and err.message)
		end)
		collectgarbage("collect")
	end)

	testaux.case("Test 59: Length-encoded integers distinguish NULL and truncation", function()
		local value, pos, lerr = mysqlc.parse_lenenc("\xfb", 1)
		testaux.asserteq(value, nil, "Test 59.1: NULL marker is not integer zero")
		testaux.asserteq(pos, 2, "Test 59.2: NULL marker advances one byte")
		testaux.asserteq(lerr, nil, "Test 59.2b: NULL marker has no error")
		for _, case in ipairs({
			{"", "read_lenenc"}, {"\xfc\1", "read_uint16le"},
			{"\xfd\1\2", "read_uint24le"}, {"\xfe" .. string.rep("\0", 7), "read_uint64le"},
			{"\xff", "invalid lenenc"},
		}) do
			local v, p, err = mysqlc.parse_lenenc(case[1], 1)
			testaux.asserteq(v, nil, "Test 59.3: Reject malformed length encoding value")
			assert_parse_error(p, err, case[2], "Test 59.3: Reject malformed length encoding")
		end
		local res, err = mysqlc.parse_row_data_binary("\0\0\xfb", {{"value", 253, 0}})
		assert_parse_error(res, err, "read_lenenc is null", "Test 59.4: Non-NULL binary string cannot use NULL length")
		res, err = mysqlc.parse_row_data_binary("\0\0\5ab", {{"value", 253, 0}})
		assert_parse_error(res, err, "lenenc_string pos out of range", "Test 59.5: Truncated string value is rejected")
		local err_packet, err = mysqlc.parse_err_packet("\xff\x28\4#HY")
		assert_parse_error(err_packet, err, "sqlstate pos out of range", "Test 59.6: Truncated SQLSTATE is rejected")
		local ok_packet, err = mysqlc.parse_ok_packet(OK_PACKET .. "\5ab")
		assert_parse_error(ok_packet, err, "lenenc_string", "Test 59.7: Truncated OK info is rejected")
		res, err = mysqlc.parse_row_data_binary("\0", {{"value", 3, 0}})
		assert_parse_error(res, err, "NULL bitmap", "Test 59.8: Row header cannot replace the NULL bitmap")
		res, err = mysqlc.parse_row_data_binary("\0\0", {{"value", 1, 0}})
		assert_parse_error(res, err, "read_uint8 pos out of range", "Test 59.9: Non-NULL TINYINT requires a value byte")
	end)

	for i, plugin in ipairs({"mysql_native_password", "caching_sha2_password"}) do
		testaux.case("Test 60." .. i .. ": Empty password with " .. plugin, function()
			withpeer(33182 + i, {password = ""}, function(sock)
				local response = greeting(sock, nil, plugin)
				local _, token = string.unpack("<zs1", response, 33)
				assert(token == "", "empty password has no challenge token")
				sendmessage(sock, OK_PACKET, 2)
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end, function(db)
				assert(db:ping())
			end)
		end)
	end

	testaux.case("Test 60.3: Fast SHA2 authentication consumes the final OK", function()
		withpeer(33185, nil, function(sock)
			greeting(sock, nil, "caching_sha2_password")
			sendmessage(sock, "\1\3", 2)
			sendmessage(sock, OK_PACKET, 3)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, "\xff" .. string.pack("<I2", 1053) .. "#08S01Server shutdown", 1)
		end, function(db)
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Test 60.3: PING error is not confused with login OK")
			testaux.asserteq(err.errno, 1053, "Test 60.4: Preserve PING server error")
		end)
	end)

	testaux.case("Test 60.4: SHA256 authentication switch completes RSA exchange", function()
		local challenge = "ABCDEFGHIJKLMNOPQRST"
		withpeer(33187, nil, function(sock)
			greeting(sock)
			sendmessage(sock, "\xfesha256_password\0" .. challenge .. "\0", 2)
			assert(readmessage(sock) == "\1", "SHA256 public key request")
			sendmessage(sock, PUBLIC_KEY, 4) -- Bare PEM without the AuthMoreData tag.
			checkpassword(sock, challenge)
			sendmessage(sock, OK_PACKET, 6)
			for _ = 1, 2 do
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			assert(db:ping())
			assert(db:ping())
		end)
	end)

	testaux.case("Test 60.5: Early SHA256 login OK leaves a usable session", function()
		withpeer(33192, nil, function(sock)
			greeting(sock)
			sendmessage(sock, "\xfesha256_password\0" .. SCRAMBLE .. "\0", 2)
			assert(readmessage(sock) == "\1")
			sendmessage(sock, OK_PACKET, 4)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock) == "\3ROLLBACK")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn<close> = assert(db:acquire())
			assert(conn:begin())
			local result, err = conn:rollback()
			assert(result, err and err.message)
		end)
	end)

	testaux.case("Test 60.6: Initial SHA256 authentication requests the public key", function()
		withpeer(33205, nil, function(sock)
			local response = greeting(sock, nil, "sha256_password")
			local _, token, _, plugin = string.unpack("<zs1zz", response, 33)
			assert(plugin == "sha256_password" and token == "\1",
				"initial SHA256 public key request")
			sendmessage(sock, "\1" .. PUBLIC_KEY, 2)
			checkpassword(sock, SCRAMBLE)
			sendmessage(sock, OK_PACKET, 4)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:ping())
		end)
	end)

	testaux.case("Test 60.7: Empty SHA256 password needs no public key", function()
		withpeer(33206, {password = ""}, function(sock)
			local response = greeting(sock, nil, "sha256_password")
			local _, token = string.unpack("<zs1", response, 33)
			assert(token == "\0", "empty SHA256 password is NUL terminated")
			sendmessage(sock, OK_PACKET, 2)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:ping())
		end)
	end)

	testaux.case("Test 60.8: Preserve server errors during key exchange", function()
		withpeer(33207, nil, function(sock)
			greeting(sock, nil, "caching_sha2_password")
			sendmessage(sock, "\1\4", 2)
			assert(readmessage(sock) == "\2")
			sendmessage(sock, "\xff" .. string.pack("<I2", 1045) .. "#28000Access denied", 4)
		end, function(db)
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Reject failed authentication")
			testaux.asserteq(err.errno, 1045, "Keep the server error number")
			testaux.asserteq(db.open_count, 0, "Release failed session")
		end)
	end)

	testaux.case("Test 60.9: Reject unexpected authentication packets", function()
		local switch = "\xfemysql_native_password\0" .. SCRAMBLE .. "\0"
		local cases = {
			{data = "\1\2", err = "unexpected caching_sha2_password data"},
			{data = "\1\3extra", err = "unexpected caching_sha2_password data"},
			{data = "\1\3", next = "\1\4", err = "unexpected authentication packet"},
			{data = switch, next = "\1\4", err = "unexpected authentication packet"},
			{data = switch, next = switch, err = "unexpected auth switch"},
		}
		local attempt = 0
		withpeer(33208, nil, function(sock)
			attempt = attempt + 1
			local case = cases[attempt]
			greeting(sock, nil, "caching_sha2_password")
			local seq = sendmessage(sock, case.data, 2)
			if case.data == switch then
				assert(#readmessage(sock) == 20, "switched to native authentication")
				seq = seq + 1
			end
			if case.next then
				sendmessage(sock, case.next, seq)
			end
		end, function(db)
			for _, case in ipairs(cases) do
				local result, err = db:ping()
				testaux.asserteq(result, nil, "Reject unexpected packet")
				testaux.assertcontains(err.message, case.err, "Report auth error")
				testaux.asserteq(db.open_count, 0, "Release failed session")
			end
		end)
	end)

	testaux.case("Test 60.10: Send an empty response after an auth switch", function()
		withpeer(33209, {password = ""}, function(sock)
			greeting(sock, nil, "sha256_password")
			sendmessage(sock, "\xfemysql_native_password\0" .. SCRAMBLE .. "\0", 2)
			local token, seq = readmessage(sock)
			assert(token == "" and seq == 3, "send an empty native response")
			sendmessage(sock, OK_PACKET, 4)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:ping())
		end)
	end)

	testaux.case("Test 60.11: A server without plugin negotiation uses native auth", function()
		withpeer(33210, nil, function(sock)
			local packet = greetingpacket(0x8201, ""):sub(1, -2)
			sendmessage(sock, packet, 0)
			local response = readmessage(sock)
			local flags = string.unpack("<I4", response)
			local _, token, _, pos = string.unpack("<zs1z", response, 33)
			assert(flags & 0x00080000 == 0 and pos == #response + 1, "omit plugin name")
			assert(#token == 20, "default to native authentication")
			sendmessage(sock, OK_PACKET, 2)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(db:ping())
		end)
	end)

	testaux.case("Test 61: Failed COMMIT still rolls back on close", function()
		withpeer(33186, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			assert(readmessage(sock) == "\3COMMIT")
			sendmessage(sock, "\xff" .. string.pack("<I2", 1180) .. "#HY000Commit failed", 1)
			assert(readmessage(sock) == "\3ROLLBACK", "failed COMMIT cannot suppress rollback")
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:begin())
			local result, err = conn:commit()
			testaux.asserteq(result, nil, "Test 61.1: COMMIT failure is reported")
			testaux.asserteq(err.errno, 1180, "Test 61.2: Preserve commit error")
			conn:close()
			assert(db:ping())
		end)
	end)

	testaux.case("Test 62: Invalid parameters retire their acquired session", function()
		local errno = require "silly.errno"
		local attempts = 0
		withpeer(33162, nil, function(sock)
			attempts = attempts + 1
			local n = attempts
			login(sock)
			if n == 3 then
				assert(readmessage(sock) == "\x0e")
				sendmessage(sock, OK_PACKET, 1)
				return
			end
			assert(prepare_only(sock, {}, 1) == "\x16SELECT ?")
			local data, err = sock:read(1, 3000)
			assert(not data and err == errno.EOF, "invalid arguments must not send EXECUTE")
		end, function(db)
			assert_error(function()
				db:query("SELECT ?", {})
			end, "invalid parameter type", "Test 62.1: Reject unsupported parameter type")
			testaux.asserteq(db.open_count, 0, "Test 62.2: Error does not leak a pool slot")
			assert_error(function()
				db:query("SELECT ?", 1, 2)
			end, "require param_count", "Test 62.3: Reject incorrect parameter count")
			testaux.asserteq(db.open_count, 0, "Test 62.4: Argument mismatch does not leak a pool slot")
			assert(db:ping())
		end)
	end)

	testaux.case("Test 63: EOF during result metadata retires the session", function()
		local attempts = 0
		withpeer(33188, nil, function(sock)
			attempts = attempts + 1
			login(sock)
			if attempts == 1 then
				preparepeer(sock, {column("value", 3)})
				sendmessage(sock, "\1", 1)
			else
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local errno = require "silly.errno"
			local result, err = db:query("SELECT value")
			testaux.asserteq(result, nil, "Test 63.1: Truncated metadata returns no rows")
			testaux.assertcontains(err.message, errno.EOF, "Test 63.2: Preserve transport closure")
			testaux.asserteq(db.open_count, 0, "Test 63.3: Failed reader releases its slot")
			assert(db:ping())
			testaux.asserteq(attempts, 2, "Test 63.4: Subsequent request uses a fresh session")
		end)
	end)

	testaux.case("Test 64: Failed automatic rollback wakes a waiting request", function()
		local attempts = 0
		withpeer(33189, nil, function(sock)
			attempts = attempts + 1
			login(sock)
			if attempts == 1 then
				assert(readmessage(sock) == "\3BEGIN")
				sendmessage(sock, "\0\0\0\3\0\0\0", 1)
				assert(readmessage(sock) == "\3ROLLBACK")
				sendmessage(sock, "\xff" .. string.pack("<I2", 1317) .. "#70100Rollback interrupted", 1)
			else
				assert(readmessage(sock):byte() == 0x0e)
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:begin())
			local done = forkresult(function()
				return db:ping()
			end)
			conn:close()
			assert(awaitresult(done, "waiter after failed rollback"))
			testaux.asserteq(attempts, 2, "Test 64.1: Failed rollback session is not reused")
			testaux.asserteq(db.open_count, 1, "Test 64.2: Replacement owns the single pool slot")
		end)
	end)

	testaux.case("Test 65: Failed statement release preserves the executed result", function()
		local errno = require "silly.errno"
		local attempts = 0
		withpeer(33191, {max_stmts = 0}, function(sock)
			attempts = attempts + 1
			login(sock)
			if attempts == 1 then
				preparepeer(sock, {}, 0, 1)
				sendmessage(sock, "\0\1\7\2\0\0\0", 1)
			else
				assert(readmessage(sock) == "\x0e")
				sendmessage(sock, OK_PACKET, 1)
			end
		end, function(db)
			local conn = assert(db:acquire())
			local sock = conn.session.sock
			local write = sock.write
			function sock:write(data)
				if type(data) == "string" and data:byte(5) == 0x19 then
					return false, errno.CLOSED
				end
				return write(self, data)
			end
			local result, err = conn:query("INSERT INTO t VALUES (1)")
			assert(result, err and err.message)
			testaux.asserteq(result.affected_rows, 1, "Test 65.1: Acknowledged write is reported")
			testaux.asserteq(result.last_insert_id, 7, "Test 65.2: OK packet is preserved")
			conn:close()
			testaux.asserteq(db.open_count, 0, "Test 65.3: Retire the failed session")
			assert(db:ping())
			testaux.asserteq(attempts, 2, "Test 65.4: Next request uses a fresh session")
		end)
	end)

	testaux.case("Test 66: Negative max_open_conns keeps the pool unlimited", function()
		withpeer(33195, {max_open_conns = -1}, function(sock)
			login(sock)
			assert(readmessage(sock):byte() == 0x0e)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			assert(awaitresult(forkresult(function()
				return db:ping()
			end), "ping with negative limit"))
		end)
	end)

	testaux.case("Test 67: Connection handles expose session identity", function()
		withpeer(33196, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			assert(readmessage(sock) == "\3ROLLBACK")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:begin())
			testaux.asserteq(conn.connection_id, 1, "Test 67.1: Connection id")
			testaux.asserteq(conn.server_version, "8.0.0", "Test 67.2: Server version")
			conn:close()
			testaux.asserteq(conn.connection_id, 1, "Test 67.3: Connection id persists after close")
			testaux.asserteq(conn.server_version, "8.0.0", "Test 67.4: Server version persists after close")
		end)
	end)

	testaux.case("Test 68: Decode errors report the first failure without packet contents", function()
		for _, start in ipairs({0, -1, math.mininteger}) do
			assert_error(function()
				mysqlc.parse_lenenc("\1", start)
			end, "bad argument #2", "Test 68.1: Reject non-positive starting position")
		end
		local _, pos, err = mysqlc.parse_lenenc("\1", 2)
		assert_parse_error(pos, err, "read_lenenc", "Test 68.1b: No data at starting position")
		local data = "\0\0\xfc\0\4" .. string.rep("a", 1024) .. "\xfc\1"
		local row, err = mysqlc.parse_row_data_binary(data, {{"a", 253, 0}, {"b", 253, 0}})
		assert_parse_error(row, err, "read_uint16le", "Test 68.2: Preserve the first read error")
		testaux.assertcontains(err, "parse_row_data_binary", "Test 68.3: Identify the parser")
		testaux.asserteq(#err < 160, true, "Test 68.4: Diagnostic size is independent of row size")
		local pkt, err = mysqlc.parse_err_packet("\xff\xff\xff\1\1\2\0\0\0\3abc")
		assert_parse_error(pkt, err, "progress", "Test 68.5: Unnegotiated progress is not a final ERR")
	end)

	testaux.case("Test 69: Reject malformed column definitions and binary rows", function()
		local col, err = mysqlc.parse_column_def(column("v"):sub(1, -2))
		assert_parse_error(col, err, "column", "Test 69.1: Truncated fixed fields")
		local cols = {{"v", 1, 0}}
		col, err = mysqlc.parse_column_def(column("v"):sub(1, -14) .. "\11" .. column("v"):sub(-12))
		assert_parse_error(col, err, "column", "Test 69.1b: Invalid fixed field length")
		local eof, eerr = mysqlc.parse_eof_packet(EOF_PACKET .. "\0")
		assert_parse_error(eof, eerr, "EOF", "Test 69.1c: Reject extra bytes after status")
		local row, err = mysqlc.parse_row_data_binary("\1\0\2", cols)
		assert_parse_error(row, err, "header", "Test 69.2: Wrong row header")
		row, err = mysqlc.parse_row_data_binary("\0\0\2\3", cols)
		assert_parse_error(row, err, "trailing", "Test 69.3: Extra row data")
	end)

	testaux.case("Test 70: Invalid result metadata retires the connection", function()
		local cases = {
			{"field count", "\xfe" .. string.rep("\xff", 8)},
			{"field count", "\xfc\0\0"},
			{"field count", "\1\0"},
			{"EOF", "\1", "\xfe"},
			{"EOF", "\1", EOF_PACKET .. "\0"},
		}
		local attempt = 0
		withpeer(33197, nil, function(sock)
			attempt = attempt + 1
			login(sock)
			local col = column("v")
			preparepeer(sock, {col})
			local case = cases[attempt]
			sendmessage(sock, case[2], 1)
			if case[3] then
				sendmessage(sock, col, 2)
				sendmessage(sock, case[3], 3)
			end
		end, function(db)
			for _, case in ipairs(cases) do
				local reason = case[1]
				local rows, err = db:query("SELECT v")
				testaux.asserteq(rows, nil, "Test 70.1: Invalid metadata returns no rows")
				testaux.assertcontains(err.message, reason, "Test 70.2: Report invalid " .. reason)
				testaux.asserteq(db.open_count, 0, "Test 70.3: Release failed session")
			end
		end)
	end)

	testaux.case("Test 71: Login and commands require complete OK packets", function()
		local attempt = 0
		withpeer(33198, nil, function(sock)
			attempt = attempt + 1
			if attempt == 1 then
				greeting(sock)
				sendmessage(sock, "\0", 2)
				return
			end
			login(sock)
			if attempt == 2 then
				assert(readmessage(sock) == "\3BEGIN")
				sendmessage(sock, "\0", 1)
			else
				assert(readmessage(sock) == "\x0e")
				sendmessage(sock, "\1" .. OK_PACKET:sub(2), 1)
			end
		end, function(db)
			for _, method in ipairs({"ping", "begin", "ping"}) do
				local conn, err = db:acquire()
				local result
				if conn then
					result, err = conn[method](conn)
					conn:close()
				end
				testaux.asserteq(result, nil, "Test 71.1: Reject malformed OK")
				testaux.assertcontains(err.message, "parse_ok_packet", "Test 71.2: Report OK decode error")
				testaux.asserteq(db.open_count, 0, "Test 71.3: Release failed session")
			end
		end)
	end)

	testaux.case("Test 73: Exceptional transaction cleanup releases the session without waiting", function()
		local errno = require "silly.errno"
		local closed = channel.new()
		withpeer(33199, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			local data, err = sock:read(1, 3000)
			closed:push({data, err})
		end, function(db)
			local ok, err = pcall(function()
				local conn<close> = assert(db:acquire())
				assert(conn:begin())
				error("abort transaction")
			end)
			assert(not ok and type(err) == "string" and err:find("abort transaction", 1, true), err)
			testaux.asserteq(db.open_count, 0, "Test 73.1: Release the slot during unwinding")
			local peer = testaux.await(closed, "transaction socket closed")
			assert(not peer[1] and peer[2] == errno.EOF, "no command during error cleanup")
		end)
	end)

	testaux.case("Test 74: Cached statements use execution metadata", function()
		local sql = "SELECT ? AS v"
		withpeer(33200, nil, function(sock)
			login(sock)
			preparepeer(sock, {column("v", 253)}, 1)
			for i = 1, 2 do
				if i == 2 then
					assert(readmessage(sock):byte() == 0x17)
				end
				local seq = resulthead(sock, {column("v", 3)}, 1)
				seq = sendmessage(sock, "\0\0" .. string.pack("<i4", i), seq)
				sendmessage(sock, EOF_PACKET, seq)
			end
		end, function(db)
			for i = 1, 2 do
				local rows = assert(db:query(sql, i))
				testaux.asserteq(rows, {{v = i}}, "Test 74.1: Decode using execution type")
			end
			local stmt = assert(db.idle_sessions[1].stmt_cache[sql])
			testaux.asserteq(stmt.params, nil, "Test 74.2: Release parameter definitions")
			testaux.asserteq(stmt.fields, nil, "Test 74.3: Release field definitions")
		end)
	end)

	testaux.case("Test 75: Prepare validates discarded metadata", function()
		local interrupted = "\xff" .. string.pack("<I2", 1317) .. "#70100Interrupted"
		local cases = {
			{params = 1, fields = 0, data = interrupted, err = "Interrupted"},
			{params = 0, fields = 1, data = column("v"), eof = interrupted, err = "Interrupted"},
			{params = 1, fields = 0, data = column("?"):sub(1, -2), err = "parse_column_def"},
			{params = 0, fields = 1, data = column("v"):sub(1, -2), err = "parse_column_def"},
			{params = 0, fields = 1, data = column("v"), eof = EOF_PACKET .. "\0",
				err = "trailing EOF packet data"},
		}
		local attempt = 0
		withpeer(33201, nil, function(sock)
			attempt = attempt + 1
			local case = cases[attempt]
			login(sock)
			assert(readmessage(sock):byte() == 0x16)
			local header = string.pack("<BI4I2I2BI2", 0, 1, case.fields, case.params, 0, 0)
			local seq = sendmessage(sock, header, 1)
			seq = sendmessage(sock, case.data, seq)
			if case.eof then
				sendmessage(sock, case.eof, seq)
			end
		end, function(db)
			for _, case in ipairs(cases) do
				local rows, err = db:query("SELECT v")
				testaux.asserteq(rows, nil, "Test 75.1: Reject malformed prepare metadata")
				testaux.assertcontains(err.message, case.err, "Test 75.2: Preserve decode failure")
				testaux.asserteq(db.open_count, 0, "Test 75.3: Retire failed connection")
			end
		end)
	end)

	testaux.case("Test 76: TCP failure during pool close preserves the connect error", function()
		local errno = require "silly.errno"
		local db = opendb()
		local connect = tcp.connect
		tcp.connect = function()
			db:close()
			return nil, errno.TIMEDOUT
		end
		local called, result, err = pcall(db.ping, db)
		tcp.connect = connect
		assert(called, result)
		testaux.asserteq(result, nil, "Test 76.1: Connection failed")
		testaux.asserteq(db.open_count, 0, "Test 76.2: Release the connection slot")
		testaux.assertcontains(err.message, errno.TIMEDOUT, "Test 76.3: Preserve the TCP error")
	end)

	testaux.case("Test 77: Malformed handshakes release the login slot", function()
		local cases = {
			{packet = "\x0a8.0.0", err = "unfinished string"},
			{packet = "\x0a8\0" .. string.rep("\0", 20), err = "data string too short"},
			{packet = "\x0a8\0" .. string.rep("\0", 30), err = "data string too short"},
			{packet = greetingpacket(nil, ""):sub(1, -4), err = "truncated auth data"},
			{packet = greetingpacket():sub(1, -2), err = "unfinished string"},
			{packet = greetingpacket(nil, "unknown"), err = "unsupported auth plugin: unknown"},
			{switch = "\xfeunknown\0" .. SCRAMBLE .. "\0", err = "unsupported auth plugin: unknown"},
			{switch = "\xfemysql_native_password", err = "unfinished string"},
			{switch = "\xfesha256_password\0\0", err = "empty auth switch data"},
			{switch = "\xfesha256_password\0" .. SCRAMBLE, err = "unterminated auth switch data"},
		}
		local attempt = 0
		withpeer(33202, nil, function(sock)
			attempt = attempt + 1
			local case = cases[attempt]
			if case.switch then
				greeting(sock)
				sendmessage(sock, case.switch, 2)
			else
				sendmessage(sock, case.packet, 0)
			end
		end, function(db)
			for _, case in ipairs(cases) do
				local result, err = db:ping()
				testaux.asserteq(result, nil, "Test 77.1: Reject malformed login")
				testaux.assertcontains(err.message, case.err, "Test 77.2: Report handshake error")
				testaux.asserteq(next(db.connecting), nil, "Test 77.3: Detach failed login")
				testaux.asserteq(db.open_count, 0, "Test 77.4: Release failed session")
			end
		end)
	end)

	testaux.case("Test 78: Login reports public key and encryption errors", function()
		local attempt = 0
		withpeer(33203, {password = string.rep("a", 300)}, function(sock)
			attempt = attempt + 1
			if attempt == 1 then
				greeting(sock, nil, "caching_sha2_password")
				sendmessage(sock, "\1\4", 2)
				assert(readmessage(sock) == "\2")
				sendmessage(sock, "\1invalid public key", 4)
			else
				greeting(sock)
				sendmessage(sock, "\xfesha256_password\0" .. SCRAMBLE .. "\0", 2)
				assert(readmessage(sock) == "\1")
				sendmessage(sock, "\1" .. PUBLIC_KEY, 4)
			end
		end, function(db)
			local errors = {"failed to load server public key", "failed to encrypt password"}
			for _, reason in ipairs(errors) do
				local result, err = db:ping()
				testaux.asserteq(result, nil, "Test 78.1: Reject failed key exchange")
				testaux.assertcontains(err.message, reason, "Test 78.2: Report key exchange error")
				testaux.asserteq(db.open_count, 0, "Test 78.3: Release failed session")
			end
		end)
	end)

	testaux.case("Test 79: Login exceptions release the connection", function()
		-- A NUL in the username makes string.pack raise during login.
		withpeer(33204, {user = "test\0user"}, function(sock)
			sendmessage(sock, greetingpacket(), 0)
		end, function(db)
			local result, err = db:ping()
			testaux.asserteq(result, nil, "Test 79.1: Reject invalid login")
			testaux.asserteq(err.type, "ERR", "Test 79.2: Return a login error")
			testaux.asserteq(next(db.connecting), nil, "Test 79.3: Detach failed login")
			testaux.asserteq(db.open_count, 0, "Test 79.4: Release failed session")
		end)
	end)

	-- Tests 80-87 run as Tests 38-45 in test/integration/testmysql.lua.
	testaux.case("Test 88: One connection can run queries before and after a transaction", function()
		withpeer(33211, nil, function(sock)
			login(sock)
			local execute = string.pack("<BI4", 0x17, 42)
			preparepeer(sock, {}, 1, 42)
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			assert(readmessage(sock):sub(1, 5) == execute)
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			assert(readmessage(sock) == "\3COMMIT")
			sendmessage(sock, OK_PACKET, 1)
			assert(readmessage(sock):sub(1, 5) == execute)
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn<close> = assert(db:acquire())
			local sql = "UPDATE t SET n = ?"
			assert(conn:query(sql, 1))
			assert(conn:begin())
			local result, err = conn:begin()
			testaux.asserteq(result, nil, "Test 88.1: Reject a nested transaction locally")
			testaux.asserteq(err.message, "already in transaction", "Test 88.2: Report active transaction")
			assert(conn:query(sql, 2))
			assert(conn:commit())
			assert(conn:query(sql, 3))
			testaux.asserteq(#db.idle_sessions, 0, "Test 88.3: Commit keeps the connection checked out")
		end)
	end)

	testaux.case("Test 89: Failed BEGIN leaves the connection available for retry", function()
		withpeer(33212, nil, function(sock)
			login(sock)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\xff" .. string.pack("<I2", 1317) .. "#70100Begin interrupted", 1)
			assert(readmessage(sock) == "\3BEGIN")
			sendmessage(sock, "\0\0\0\3\0\0\0", 1)
			assert(readmessage(sock) == "\3ROLLBACK")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn<close> = assert(db:acquire())
			local result, err = conn:begin()
			testaux.asserteq(result, nil, "Test 89.1: BEGIN failed")
			testaux.asserteq(err.errno, 1317, "Test 89.2: Preserve the server error")
			result, err = conn:rollback()
			testaux.asserteq(result, nil, "Test 89.3: Failed BEGIN needs no rollback")
			testaux.asserteq(err.message, "not in transaction", "Test 89.4: No active transaction")
			assert(conn:begin())
			assert(conn:rollback())
		end)
	end)

	testaux.case("Test 89.1: Only a database can acquire connections", function()
		local db = opendb()
		db:close()
		for _, method in ipairs({"ping", "query", "acquire", "close"}) do
			testaux.asserteq(mysql[method], nil, "Test 89.1: Keep " .. method .. " off the module")
		end
		testaux.asserteq(db.open, nil, "Test 89.1: Only the module opens databases")
		testaux.asserteq(db.begin, nil, "Test 89.1: Only a connection starts transactions")

		local conn<close>, err = db:acquire()
		testaux.asserteq(conn, nil, "Test 89.1: A closed database returns no connection")
		testaux.asserteq(err.type, "ERR", "Test 89.1: Return a structured error")
		testaux.asserteq(err.message, "pool is closed", "Test 89.1: Preserve the close error")
	end)

	testaux.case("Test 90: Uncached statements close on argument errors", function()
		withpeer(33213, {max_stmts = 0}, function(sock)
			login(sock)
			assert(prepare_only(sock, {}, 1, 42) == "\x16SELECT ?")
			assert(readmessage(sock) == string.pack("<BI4", 0x19, 42), "release after encoding error")
			assert(readmessage(sock) == "\x0e")
			sendmessage(sock, OK_PACKET, 1)
		end, function(db)
			local conn<close> = assert(db:acquire())
			assert_error(function()
				conn:query("SELECT ?", {})
			end, "invalid parameter type", "Test 90.1: Fail before EXECUTE")
			assert(conn:ping())
		end)
	end)

	testaux.case("Test 91: Failed eviction prevents the replacement PREPARE", function()
		local errno = require "silly.errno"
		local closed = channel.new()
		withpeer(33214, {max_stmts = 1}, function(sock)
			login(sock)
			preparepeer(sock, {}, 0, 1)
			sendmessage(sock, OK_PACKET, 1)
			local data, err = sock:read(1, 3000)
			closed:push({data, err})
		end, function(db)
			local conn = assert(db:acquire())
			assert(conn:query("DO 1"))
			local sock = conn.session.sock
			function sock:write(data)
				assert(data == string.pack("<I3BBI4", 5, 0, 0x19, 1), "release before prepare")
				return false, errno.CLOSED
			end
			local result, err = conn:query("DO 2")
			testaux.asserteq(result, nil, "Test 91.1: Cannot free the slot")
			testaux.assertcontains(err.message, "failed to close statement",
				"Test 91.2: Report close error")
			conn:close()
			testaux.asserteq(db.open_count, 0, "Test 91.3: Destroy the failed session")
			local peer = testaux.await(closed, "peer saw the failed session close")
			assert(not peer[1] and peer[2] == errno.EOF, "no replacement command")
		end)
	end)
end
