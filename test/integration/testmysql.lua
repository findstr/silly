local silly = require "silly"
local waitgroup = require "silly.sync.waitgroup"
local mysql = require "silly.store.mysql"
local testaux = require "test.testaux"
local pcall = silly.pcall
local forkresult = testaux.forkresult
local awaitresult = testaux.awaitresult

-- These tests drop the test database and create users. Only use an isolated server.
local addr = assert(os.getenv("SILLY_MYSQL_TEST_ADDR"), "Run sh test/integration/run.sh mysql or mariadb")

local function opendb(opts)
	opts = opts or {}
	opts.addr = addr
	opts.user = opts.user or "root"
	opts.password = opts.password or "root"
	return mysql.open(opts)
end

testaux.case("Test 1: create `test` database", function()
	local db = opendb()
	local res, err = db:query("DROP DATABASE IF EXISTS test")
	testaux.assertneq(res, nil, "Test 1.1: drop `test` database." .. (err and err.message or ""))
	local res, err = db:query("CREATE DATABASE IF NOT EXISTS test")
	testaux.assertneq(res, nil, "Test 1.2: create `test` database")
	db:close()
end)

testaux.case("Test 2: Basic connection tests", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 3,
		max_open_conns = 5
	}

	-- Test basic query
	local res, err = db:query("SELECT 1+1 as result")
	assert(res, err)
	testaux.asserteq(res[1].result, 2, "Test 2.1: Basic query should return 2")

	-- Test invalid SQL handling
	res, err = db:query("SELECT * FROM non_existent_table")
	assert(err)
	testaux.asserteq(err.message:find("doesn't exist") ~= nil, true, "Test 2.2: Should handle invalid table name")

	-- Test connection pool capacity
	local queries = {}
	local wg = waitgroup.new()
	for i = 1, 5 do
		wg:fork(function()
			local res, err = db:query("SELECT ? AS n", i)
			assert(res, err)
			queries[i] = res[1].n
		end)
	end
	wg:wait()
	testaux.asserteq(queries, {1, 2, 3, 4, 5}, "Test 2.3: Each caller gets its own result")
	db:close()
end)

testaux.case("Test 3: invalid authentication", function()
	local db = opendb {
		user = "invalid_user",
		password = "wrong_pass",
	}
	local res, err = db:ping()
	db:close()
	assert(err)
	testaux.asserteq(res, nil, "Test 3: Should handle invalid credentials")
	testaux.asserteq(err.message:find("Access denied") ~= nil, true, "Test 3: Should handle invalid credentials")
end)

testaux.case("Test 4: Replace idle and expired sessions", function()
	-- Check each limit on its own so the idle timer cannot hide a lifetime bug.
	for _, limit in ipairs({"max_idle_time", "max_lifetime"}) do
		local db = opendb {max_idle_conns = 1, [limit] = 1000}
		local sql = "SELECT CONNECTION_ID() AS id"
		local before = assert(db:query(sql))
		testaux.asserteq(#db.idle_sessions, 1, "Test 4.1: Return the session to the pool")
		testaux.elapse(2500)
		testaux.asserteq(#db.idle_sessions, 0, "Test 4.2: Remove the session after " .. limit)
		local after = assert(db:query(sql))
		testaux.assertneq(after[1].id, before[1].id, "Test 4.3: Replace the session after " .. limit)
		db:close()
	end
end)

testaux.case("Test 5: Queries wait when all connections are in use", function()
	local db = opendb {max_open_conns = 3, max_idle_conns = 3}
	local conns, waiting = {}, {}
	for i = 1, 3 do
		conns[i] = assert(db:acquire())
	end
	for i = 1, 2 do
		waiting[i] = forkresult(function()
			return db:query("SELECT ? AS n", i)
		end)
	end
	testaux.asserteq(db.open_count, 3, "Test 5.1: Respect max_open_conns")
	testaux.asserteq(db.waiting_for_conn:size(), 2, "Test 5.2: Queue both queries")
	-- Both queries can use the same slot, one after the other.
	conns[1]:close()
	for i, done in ipairs(waiting) do
		local rows, err = awaitresult(done, "queued query " .. i)
		assert(rows, err and err.message)
		testaux.asserteq(rows[1].n, i, "Test 5.3: Resume each query")
	end
	conns[2]:close()
	conns[3]:close()
	db:close()
end)

testaux.case("Test 6: Prepared statement tests", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,  -- ensure connection reuse
		max_open_conns = 1   -- force use single connection
	}

	-- Get connection
	local res, err = db:query("SELECT 1")
	testaux.assertneq(res, nil, "Test 6.1: Should get connection")

	-- Create temp table
	local res, err = db:query([[
		CREATE TEMPORARY TABLE test_users (
			id INT PRIMARY KEY,
			name VARCHAR(50)
		)
	]])
	testaux.asserteq(not err, true, "Test 6.2: Should create temp table")

	-- Parameterized query
	res, err = db:query("INSERT INTO test_users VALUES (?, ?)", 1, "Alice")
	assert(res, err)
	testaux.asserteq(res.affected_rows, 1, "Test 6.3: Should insert data with prepared statement")

	res, err = db:query("SELECT name FROM test_users WHERE id = ?", 1)
	assert(res, err)
	testaux.asserteq(res[1].name, "Alice", "Test 6.4: Should retrieve data with prepared statement")

	-- Explicitly clean up connection
	db:query("DROP TEMPORARY TABLE test_users")
	db:close()
end)

testaux.case("Test 7: test mysql query table field", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query("CREATE TEMPORARY TABLE IF NOT EXISTS test_users (id INT PRIMARY KEY, name VARCHAR(50))")
	testaux.assertneq(res, nil, "Test 7: Should create table")

	local res, err = db:query("INSERT INTO test_users VALUES (1, 'Alice')")
	assert(res, err)
	testaux.asserteq(res.affected_rows, 1, "Test 7: Should insert 1 row")

	local res, err = db:query("INSERT INTO test_users VALUES (2, 'Bob')")
	testaux.assertneq(res, nil, "Test 7: Should insert data")

	local res, err = db:query("SELECT * FROM test_users")
	testaux.assertneq(res, nil, "Test 7: Should return data")
	testaux.asserteq(#res, 2, "Test 7: Should return 1 row")
	db:close()
end)

testaux.case("Test 8: Insert and retrieve large field values (1024 bytes)", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query([[
		CREATE TEMPORARY TABLE IF NOT EXISTS big_data_test
		(id INT PRIMARY KEY, data VARCHAR(1024))
	]])
	testaux.assertneq(res, nil, "Test 8: Should create table")

	local big_data = string.rep("D", 1024)
	local res, err = db:query("INSERT INTO big_data_test VALUES (1, ?)", big_data)
	testaux.assertneq(res, nil, "Test 8.1: Should insert big data")
	assert(res)
	testaux.asserteq(res.affected_rows, 1, "Test 8.2: Should affect 1 row")

	local res, err = db:query("SELECT data FROM big_data_test WHERE id = 1")
	testaux.assertneq(res, nil, "Test 8.3: Should retrieve big data")
	assert(res)
	testaux.asserteq(#res[1].data, 1024, "Test 8.4: Should maintain data length")

	db:close()
end)

testaux.case("Test 9: Handle very large field values (65536 bytes)", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query([[
		CREATE TEMPORARY TABLE IF NOT EXISTS huge_data_test
		(id INT PRIMARY KEY, data TEXT(65540))
	]])
	testaux.assertneq(res, nil, "Test 9: Should create table")

	local huge_data = string.rep("F", 65536)
	local res, err = db:query("INSERT INTO huge_data_test VALUES (1, ?)", huge_data)
	testaux.assertneq(res, nil, "Test 9.1: Should insert huge data")
	assert(res)
	testaux.asserteq(res.affected_rows, 1, "Test 9.2: Should affect 1 row")
	db:close()
end)

testaux.case("Test 10: Verify OK packet message contains changed rows info", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}


	local statements = {
		'drop table if exists test_users',
		'create table test_users (name varchar(10))',
		'insert into test_users values ("name1")',
		'update test_users set name="foo"',
		'drop table if exists test_users',
	}

	local res, err
	for i, stm in ipairs(statements) do
		res, err = db:query(stm)
		testaux.assertneq(res, nil, "Test 10: Should get connection")
		assert(res)
		if i == 4 then
			testaux.assertcontains(res.message, "Rows matched: 1", "Test 10.1: UPDATE info is decoded")
			testaux.assertcontains(res.message, "Changed: 1", "Test 10.2: Changed-row count is preserved")
		end
	end
	db:close()
end)

testaux.case("Test 11: Handle null string values", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query([[
		CREATE TEMPORARY TABLE IF NOT EXISTS null_test
		(id INT PRIMARY KEY, data VARCHAR(10))
	]])
	testaux.assertneq(res, nil, "Test 11: Should create table")

	-- Insert null value using prepared statement
	local res, err = db:query("INSERT INTO null_test VALUES (1, ?)", nil)
	testaux.assertneq(res, nil, "Test 11.1: Should insert null value")
	assert(res)
	testaux.asserteq(res.affected_rows, 1, "Test 11.2: Should affect 1 row")

	-- Retrieve and verify null
	local res, err = db:query("SELECT data FROM null_test WHERE id = 1")
	testaux.assertneq(res, nil, "Test 11.3: Should retrieve null data")
	assert(res)
	testaux.asserteq(res[1].data, nil, "Test 11.4: Should maintain null value")
	db:close()
end)

testaux.case("Test 12: test mysql last_insert_id", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query("CREATE TEMPORARY TABLE IF NOT EXISTS test_users (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50))")
	testaux.assertneq(res, nil, "Test 12: Should create table")

	local res, err = db:query("INSERT INTO test_users (name) VALUES (?)", "Alice")
	testaux.assertneq(res, nil, "Test 12: Should insert data")
	assert(res)
	testaux.asserteq(res.last_insert_id, 1, "Test 12: Should return last insert id")

	db:close()
end)

testaux.case("Test 13: test mysql transaction", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 3,
	}

	local res, err = db:query("DROP TABLE IF EXISTS test_users")
	testaux.assertneq(res, nil, "Test 13.1: Should drop table")
	testaux.asserteq(err, nil, "Test 13.1: Should not return error")

	local res, err = db:query("CREATE TABLE test_users (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50))")
	testaux.assertneq(res, nil, "Test 13.2: Should create table")
	testaux.asserteq(err, nil, "Test 13.2: Should not return error")

	local conn<close> = assert(db:acquire())
	local res, err = conn:begin()
	testaux.assertneq(res, nil, "Test 13.3: Start a transaction")
	testaux.asserteq(err, nil, "Test 13.3: Should not return error")

	local res, err = conn:query("INSERT INTO test_users (name) VALUES (?)", "Alice")
	testaux.assertneq(res, nil, "Test 13.4: Should insert data")
	testaux.asserteq(err, nil, "Test 13.4: Should not return error")

	local res, err = conn:query("SELECT * FROM test_users")
	testaux.asserteq(#res, 1, "Test 13.5: Should select data")
	testaux.asserteq(err, nil, "Test 13.5: Should not return error")

	local res, err = db:query("SELECT * FROM test_users")
	testaux.asserteq(#res, 0, "Test 13.6: Transaction not commit, should not see data")
	testaux.asserteq(err, nil, "Test 13.6: Should not return error")

	local res, err = conn:commit()
	testaux.asserteq(err, nil, "Test 13.7: Should not return error")

	local res, err = conn:commit()
	testaux.asserteq(res, nil, "Test 13.8: Transaction already committed")
	testaux.assertneq(err, nil, "Test 13.8: Should return error")

	local res, err = db:query("SELECT * FROM test_users")
	testaux.asserteq(#res, 1, "Test 13.9: Transaction commit, should see data")
	testaux.asserteq(err, nil, "Test 13.9: Should not return error")

	local res, err = db:query("DROP TABLE IF EXISTS test_users")
	testaux.assertneq(res, nil, "Test 13.10: Should drop table")
	testaux.asserteq(err, nil, "Test 13.10: Should not return error")

	local res, err = db:query("CREATE TABLE test_users (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50))")
	testaux.assertneq(res, nil, "Test 13.11: Should create table")
	testaux.asserteq(err, nil, "Test 13.11: Should not return error")

	local res, err = conn:begin()
	testaux.assertneq(res, nil, "Test 13.12: Start another transaction on the same connection")
	testaux.asserteq(err, nil, "Test 13.12: Should not return error")

	local res, err = conn:query("INSERT INTO test_users (name) VALUES (?)", "Alice")
	testaux.assertneq(res, nil, "Test 13.13: Should insert data")
	testaux.asserteq(err, nil, "Test 13.13: Should not return error")

	local res, err = conn:rollback()
	testaux.asserteq(err, nil, "Test 13.14: Should not return error")

	local res, err = conn:rollback()
	testaux.asserteq(res, nil, "Test 13.15: Transaction already rolled back")
	testaux.assertneq(err, nil, "Test 13.15: Should return error")

	local res, err = db:query("SELECT * FROM test_users")
	testaux.asserteq(#res, 0, "Test 13.16: Transaction rollback, should not see data")
	testaux.asserteq(err, nil, "Test 13.16: Should not return error")

	local res, err = db:query("DROP TABLE IF EXISTS test_users")
	testaux.assertneq(res, nil, "Test 13.17: Should drop table")
	testaux.asserteq(err, nil, "Test 13.17: Should not return error")

	db:close()
end)

testaux.case("Test 14: test mysql query with date", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query("CREATE TABLE test_users (id INT PRIMARY KEY AUTO_INCREMENT, date DATE)")
	testaux.assertneq(res, nil, "Test 14: Should create table")

	local res, err = db:query("INSERT INTO test_users (date) VALUES (?)", "2022-01-01")
	testaux.assertneq(res, nil, "Test 14: Should insert data")
	testaux.asserteq(err, nil, "Test 14: Should not return error")

	local res, err = db:query("SELECT date FROM test_users where date = ?", "2022-01-01")
	testaux.assertneq(res, nil, "Test 14: Should select data")
	testaux.asserteq(err, nil, "Test 14: Should not return error")
	assert(res)
	testaux.asserteq(res[1].date, "2022-01-01", "Test 14: Should select data")

	local res, err = db:query("DROP TABLE IF EXISTS test_users")
	testaux.assertneq(res, nil, "Test 14: Should drop table")
	testaux.asserteq(err, nil, "Test 14: Should not return error")

	db:close()
end)

testaux.case("Test 15: test caching_sha2_password authentication (MySQL 8.0+)", function()
	local db = opendb {
		database = "test",
	}

	local res, err = db:query("SELECT @@version AS version")
	testaux.assertneq(res, nil, "Test 15.1: Should connect with default authentication")

	if res[1].version:find("MariaDB", 1, true) then
		print("Skipping caching_sha2_password on MariaDB")
		db:close()
		return
	end

	local create_user_sql = [[
		CREATE USER IF NOT EXISTS 'sha2testuser'@'%'
		IDENTIFIED WITH caching_sha2_password BY 'sha2testpass'
	]]
	res, err = db:query(create_user_sql)
	assert(res, err and err.message)
	assert(db:query("GRANT ALL ON test.* TO 'sha2testuser'@'%'"))
	assert(db:query("FLUSH PRIVILEGES"))
	db:close()

	-- Test connecting with the sha2 user
	local db2 = opendb {
		user = "sha2testuser",
		password = "sha2testpass",
		database = "test",
	}

	local res2, err2 = db2:ping()
	testaux.assertneq(res2, nil, "Test 15.2: Should authenticate with caching_sha2_password")

	-- Test query with sha2 user
	local query_res, query_err = db2:query("SELECT CURRENT_USER() AS user, 1+1 AS result")
	testaux.assertneq(query_res, nil, "Test 15.3: Should execute query with sha2 user")
	---@cast query_res -nil
	testaux.asserteq(query_res[1].result, 2, "Test 15.4: Should return correct result")

	db2:close()

	-- Test second connection (should use cached password - fast auth path)
	local db3 = opendb {
		user = "sha2testuser",
		password = "sha2testpass",
		database = "test",
	}

	local res3, err3 = db3:ping()
	testaux.assertneq(res3, nil, "Test 15.5: Should use fast auth with cached password")
	db3:close()

	-- Cleanup
	local db4 = opendb()
	db4:query("DROP USER IF EXISTS 'sha2testuser'@'%'")
	db4:close()
end)

testaux.case("Test 16: test utf8mb4 charset support", function()
	local db = opendb {
		database = "test",
		charset = "utf8mb4",
	}

	-- Use a regular table instead of temporary
	db:query("DROP TABLE IF EXISTS emoji_test")
	local res, err = db:query("CREATE TABLE IF NOT EXISTS emoji_test (id INT PRIMARY KEY, content VARCHAR(100)) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
	testaux.assertneq(res, nil, "Test 16.1: Should create table with utf8mb4 charset")

	-- Test multi-byte characters (avoiding emoji to reduce complexity)
	local text = "Hello World 世界"
	res, err = db:query("INSERT INTO emoji_test VALUES (?, ?)", 1, text)
	testaux.assertneq(res, nil, "Test 16.2: Should insert multi-byte data" .. (err and (": " .. err.message) or ""))

	res, err = db:query("SELECT content FROM emoji_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 16.3: Should retrieve multi-byte data")
	if res then
		testaux.asserteq(res[1].content, text, "Test 16.4: Should maintain multi-byte characters")
	end

	db:query("DROP TABLE IF EXISTS emoji_test")
	db:close()
end)

testaux.case("Test 17: test prepared statement cache validation", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local res, err = db:query("CREATE TEMPORARY TABLE IF NOT EXISTS cache_test (id INT PRIMARY KEY, value INT)")
	testaux.assertneq(res, nil, "Test 17.1: Should create table")

	-- Execute same query multiple times to test statement cache
	for i = 1, 5 do
		res, err = db:query("INSERT INTO cache_test VALUES (?, ?)", i, i * 10)
		testaux.assertneq(res, nil, "Test 17.2." .. i .. ": Should insert data with cached statement")
	end

	-- Verify all inserts
	res, err = db:query("SELECT COUNT(*) as cnt FROM cache_test")
	testaux.assertneq(res, nil, "Test 17.3: Should count rows")
	assert(res)
	testaux.asserteq(res[1].cnt, 5, "Test 17.4: Should have 5 rows")

	db:close()
end)

testaux.case("Test 18: Prepare one SQL statement at a time", function()
	local db = opendb {max_idle_conns = 1, max_open_conns = 1}
	local res, err = db:query("SELECT 1; SELECT 2")
	testaux.asserteq(res, nil, "Test 18.1: Reject two statements in a single prepare")
	testaux.asserteq(err.errno, 1064, "Test 18.2: Return the server syntax error")
	res = assert(db:query("SELECT 1 AS first_result"))
	testaux.asserteq(res[1].first_result, 1, "Test 18.3: Run a single statement after the error")
	db:close()
end)

testaux.case("Test 19: test connection pool with max_open_conns = 0 (unlimited)", function()
	local db = opendb {
		database = "test",
		max_open_conns = 0,  -- unlimited
		max_idle_conns = 0,  -- no cache
	}

	-- Create many concurrent connections
	local wg = waitgroup.new()
	local success_count = 0
	for i = 1, 10 do
		wg:fork(function()
			local res, err = db:query("SELECT 1")
			if res then
				success_count = success_count + 1
			end
		end)
	end
	wg:wait()

	testaux.asserteq(success_count, 10, "Test 19: Should handle unlimited connections")
	db:close()
end)

testaux.case("Test 20: test connection object methods directly", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	local conn<close>, err = db:acquire()
	testaux.asserteq(err, nil, "Test 20.1: Should get connection")
	assert(conn)

	-- Test conn:ping()
	local res, err = conn:ping()
	testaux.assertneq(res, nil, "Test 20.2: Should ping via connection object")
	---@cast res -nil
	testaux.asserteq(res.server_status & 1, 0, "Test 20.2a: Acquire without a transaction")
	assert(conn:begin())
	-- Test conn:query()
	res, err = conn:query("SELECT 1 as val")
	testaux.assertneq(res, nil, "Test 20.3: Should query via connection object")
	assert(res)
	testaux.asserteq(res[1].val, 1, "Test 20.4: Should get correct result")

	-- Test conn:commit()
	res, err = conn:commit()
	testaux.asserteq(err, nil, "Test 20.5: Should commit transaction")
	res = assert(conn:query("SELECT CONNECTION_ID() AS id"))
	testaux.asserteq(res[1].id, conn.connection_id, "Test 20.6: Commit keeps the same session")

	db:close()
end)

testaux.case("Test 21: test PING command detailed response", function()
	local db = opendb {
		database = "test",
	}

	local res, err = db:ping()
	testaux.assertneq(res, nil, "Test 21.1: Should ping successfully")
	testaux.asserteq(err, nil, "Test 21.2: Should not have error")

	-- Verify OK packet structure
	assert(res)
	testaux.asserteq(res.type, "OK", "Test 21.3: Should be OK packet")
	testaux.assertneq(res.server_status, nil, "Test 21.4: Should have server_status")

	db:close()
end)

testaux.case("Test 22: test special data types (JSON, DECIMAL, BIT)", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,  -- Force single connection to ensure TEMPORARY TABLE works
	}

	-- MySQL can change the spacing and key order when it stores JSON.
	local json = require "silly.encoding.json"
	local data = {name = "Alice", age = 30, tags = {"user", "active"}}
	assert(db:query("CREATE TEMPORARY TABLE json_test (id INT PRIMARY KEY, data JSON)"))
	local res, err = db:query("INSERT INTO json_test VALUES (?, ?)", 1, json.encode(data))
	testaux.assertneq(res, nil, "Test 22.1: Insert JSON data")
	res, err = db:query("SELECT data FROM json_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 22.2: Read JSON data")
	testaux.asserteq(json.decode(res[1].data), data, "Test 22.3: Keep the JSON values")

	-- Test DECIMAL type
	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS decimal_test (id INT PRIMARY KEY, price DECIMAL(10,2))")
	res, err = db:query("INSERT INTO decimal_test VALUES (?, ?)", 1, "12345.67")
	testaux.assertneq(res, nil, "Test 22.4: Should insert DECIMAL data")

	res, err = db:query("SELECT price FROM decimal_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 22.5: Should retrieve DECIMAL data")
	assert(res)
	testaux.asserteq(res[1].price, "12345.67", "Test 22.6: Should maintain DECIMAL precision")

	-- Test BIT type
	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS bit_test (id INT PRIMARY KEY, flags BIT(8))")
	res, err = db:query("INSERT INTO bit_test VALUES (?, b'10101010')", 1)
	testaux.assertneq(res, nil, "Test 22.7: Should insert BIT data")

	res, err = db:query("SELECT flags FROM bit_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 22.8: Should retrieve BIT data")
	assert(res)
	testaux.assertneq(res[1].flags, nil, "Test 22.9: Should have BIT data")

	db:close()
end)

testaux.case("Test 23: Report a duplicate key warning", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	assert(db:query("CREATE TEMPORARY TABLE warning_test (id INT PRIMARY KEY)"))
	local sql = "INSERT IGNORE INTO warning_test VALUES (?)"
	local first = assert(db:query(sql, 1))
	testaux.asserteq(first.affected_rows, 1, "Test 23.1: Insert the new row")
	local second = assert(db:query(sql, 1))
	testaux.asserteq(second.affected_rows, 0, "Test 23.2: Ignore the duplicate row")
	-- MySQL can also warn about CLIENT_NO_SCHEMA on both inserts.
	testaux.asserteq(second.warning_count, first.warning_count + 1,
		"Test 23.3: The duplicate key adds one warning")

	db:close()
end)

testaux.case("Test 24: test BLOB types (TINYBLOB, BLOB, MEDIUMBLOB, LONGBLOB)", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	assert(db:query([[
		CREATE TEMPORARY TABLE blob_test (
			b1 TINYBLOB, b2 BLOB, b3 MEDIUMBLOB, b4 LONGBLOB
		)
	]]))
	local tiny = string.rep("\xab", 255)
	local blob = string.rep("\xcd", 16384)
	local medium = string.rep("a\0", 32768)
	local long = "\0\1\2\xff"
	assert(db:query("INSERT INTO blob_test VALUES (?, ?, ?, ?)", tiny, blob, medium, long))
	local rows = assert(db:query("SELECT * FROM blob_test"))
	local row = rows[1]
	testaux.asserteq(row.b1 == tiny, true, "Test 24.1: TINYBLOB at its size limit")
	testaux.asserteq(row.b2 == blob, true, "Test 24.2: Read a 16 KiB BLOB")
	testaux.asserteq(row.b3 == medium, true, "Test 24.3: MEDIUMBLOB with embedded zeros")
	testaux.asserteq(row.b4, long, "Test 24.4: Read the following LONGBLOB")
	db:close()
end)

testaux.case("Test 25: test ENUM and SET types", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	-- Test ENUM type
	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS enum_test (id INT PRIMARY KEY, status ENUM('active', 'inactive', 'pending'))")

	local res, err = db:query("INSERT INTO enum_test VALUES (?, ?)", 1, "active")
	testaux.assertneq(res, nil, "Test 25.1: Should insert ENUM data")

	res, err = db:query("SELECT status FROM enum_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 25.2: Should retrieve ENUM data")
	assert(res)
	testaux.asserteq(res[1].status, "active", "Test 25.3: Should maintain ENUM value")

	-- Test SET type
	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS set_test (id INT PRIMARY KEY, permissions SET('read', 'write', 'execute'))")

	res, err = db:query("INSERT INTO set_test VALUES (?, ?)", 1, "read,write")
	testaux.assertneq(res, nil, "Test 25.4: Should insert SET data")

	res, err = db:query("SELECT permissions FROM set_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 25.5: Should retrieve SET data")
	assert(res)
	testaux.assertneq(res[1].permissions, nil, "Test 25.6: Should have SET data")

	db:close()
end)

testaux.case("Test 26: test TIMESTAMP with microsecond precision", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS timestamp_test (id INT PRIMARY KEY, created_at TIMESTAMP(6))")

	local res, err = db:query("INSERT INTO timestamp_test VALUES (?, NOW(6))", 1)
	testaux.assertneq(res, nil, "Test 26.1: Should insert TIMESTAMP with microseconds")

	res, err = db:query("SELECT created_at FROM timestamp_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 26.2: Should retrieve TIMESTAMP data")
	assert(res)
	-- Verify microsecond precision (should contain decimal point)
	testaux.assertneq(res[1].created_at:find("%."), nil, "Test 26.3: Should have microsecond precision")

	db:close()
end)

testaux.case("Test 27: test connection pool cleanup on error", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 2,
		max_open_conns = 2,
	}

	-- Execute a query that will fail
	local res, err = db:query("SELECT * FROM nonexistent_table_xyz")
	testaux.asserteq(res, nil, "Test 27.1: Should fail on invalid table")
	testaux.assertneq(err, nil, "Test 27.2: Should return error")

	-- Verify pool is still functional after error
	res, err = db:query("SELECT 1 as val")
	testaux.assertneq(res, nil, "Test 27.3: Should work after previous error")

	db:close()
end)

testaux.case("Test 28: test very long SQL query", function()
	local db = opendb {
		database = "test",
	}

	-- Build a long query with many UNION ALL
	local long_query = "SELECT 1 as num"
	for i = 2, 100 do
		long_query = long_query .. " UNION ALL SELECT " .. i
	end

	local res, err = db:query(long_query)
	testaux.assertneq(res, nil, "Test 28.1: Should handle long SQL query")
	assert(res)
	testaux.asserteq(#res, 100, "Test 28.2: Should return 100 rows")

	db:close()
end)

testaux.case("Test 29: test TIME type with negative values", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS time_test (id INT PRIMARY KEY, duration TIME)")

	-- Test negative time value
	local res, err = db:query("INSERT INTO time_test VALUES (?, ?)", 1, "-12:30:45")
	testaux.assertneq(res, nil, "Test 29.1: Should insert negative TIME value")

	res, err = db:query("SELECT duration FROM time_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 29.2: Should retrieve negative TIME")
	assert(res)
	testaux.asserteq(res[1].duration, "-12:30:45", "Test 29.3: Preserve the complete negative TIME value")

	db:close()
end)

testaux.case("Test 30: test prepared statement with all NULL parameters", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 1,
	}

	db:query("CREATE TEMPORARY TABLE IF NOT EXISTS null_params_test (id INT PRIMARY KEY, val1 INT, val2 VARCHAR(50), val3 DATE)")

	local res, err = db:query("INSERT INTO null_params_test VALUES (?, ?, ?, ?)", 1, nil, nil, nil)
	testaux.assertneq(res, nil, "Test 30.1: Should insert all NULL parameters")

	res, err = db:query("SELECT * FROM null_params_test WHERE id = ?", 1)
	testaux.assertneq(res, nil, "Test 30.2: Should retrieve NULL data")
	assert(res)
	testaux.asserteq(res[1].val1, nil, "Test 30.3: val1 should be NULL")
	testaux.asserteq(res[1].val2, nil, "Test 30.4: val2 should be NULL")
	testaux.asserteq(res[1].val3, nil, "Test 30.5: val3 should be NULL")

	db:close()
end)

testaux.case("Test 31: test transaction auto-rollback on connection close without explicit commit/rollback", function()
	local db = opendb {
		database = "test",
		max_idle_conns = 1,
		max_open_conns = 3,
	}

	-- Prepare test table
	db:query("DROP TABLE IF EXISTS test_autorollback")
	local res, err = db:query("CREATE TABLE test_autorollback (id INT PRIMARY KEY, value INT)")
	testaux.assertneq(res, nil, "Test 31.1: Should create table")

	-- Start a transaction and insert data, but don't commit/rollback
	do
		local conn = assert(db:acquire())
		local ok, err = conn:begin()
		testaux.asserteq(err, nil, "Test 31.2: Should begin transaction")
		assert(ok)

		res, err = conn:query("INSERT INTO test_autorollback VALUES (?, ?)", 1, 100)
		testaux.assertneq(res, nil, "Test 31.3: Should insert data in transaction")

		-- Verify data is visible within transaction
		res, err = conn:query("SELECT * FROM test_autorollback")
		testaux.asserteq(#res, 1, "Test 31.4: Should see data within transaction")

		-- Close transaction connection WITHOUT commit/rollback
		-- This should trigger automatic rollback via session_release()
		conn:close()
	end

	-- Now verify that the data was rolled back
	res, err = db:query("SELECT * FROM test_autorollback")
	testaux.assertneq(res, nil, "Test 31.5: Should query after transaction close")
	testaux.asserteq(#res, 0, "Test 31.6: Transaction should have been auto-rolled back, no data should exist")

	-- Cleanup
	db:query("DROP TABLE IF EXISTS test_autorollback")
	db:close()
end)

local function assert_error(fn, reason, label)
	local ok, err = pcall(fn)
	testaux.asserteq(ok, false, label)
	testaux.assertcontains(err, reason, label .. ": reason")
end

testaux.case("Test 32: Idle expiration releases pool capacity", function()
	local db = opendb {max_idle_conns = 1, max_open_conns = 1, max_idle_time = 1000}
	assert(db:ping())
	testaux.elapse(2200)
	testaux.asserteq(db.open_count, 0, "Test 32.1: Expired connection is not counted")
	assert(awaitresult(forkresult(function()
		return db:ping()
	end), "replacement after idle expiration"))
	db:close()
end)

testaux.case("Test 33: Lifetime expiration uses creation time", function()
	local db = opendb {max_idle_conns = 1, max_lifetime = 60000}
	assert(db:ping())
	local old = db.idle_sessions[1]
	local sock = old.sock
	old.created_at = old.created_at - 60000
	assert(db:ping())
	testaux.assertneq(db.idle_sessions[1].sock, sock, "Test 33.1: Lifetime is independent of return time")
	testaux.asserteq(db.open_count, 1, "Test 33.2: Replacing expired connection preserves count")
	db:close()
end)

testaux.case("Test 34: A server disconnect frees the only slot for a waiting query", function()
	local db = opendb {max_open_conns = 1, max_idle_conns = 1}
	local conn = assert(db:acquire())
	local id = conn.connection_id
	local done = forkresult(function()
		return db:query("SELECT CONNECTION_ID() AS id")
	end)
	testaux.asserteq(db.waiting_for_conn:size(), 1, "Test 34.1: Wait for the borrowed session")

	local control = opendb()
	local result, err = control:query("KILL CONNECTION " .. id)
	control:close()
	assert(result, err and err.message)
	local ok, perr = conn:ping()
	testaux.asserteq(ok, nil, "Test 34.2: The server closed the connection")
	testaux.assertneq(perr, nil, "Test 34.3: Report the lost session")
	conn:close()
	local rows, qerr = awaitresult(done, "waiter after broken connection")
	assert(rows, qerr and qerr.message)
	testaux.assertneq(rows[1].id, id, "Test 34.4: Resume the query on a new session")
	db:close()
end)

testaux.case("Test 35: Pool close rejects waiting and subsequent requests", function()
	local db = opendb {max_open_conns = 1, max_idle_conns = 1}
	local conn = assert(db:acquire())
	local done = forkresult(function()
		return db:query("SELECT 1")
	end)
	db:close()
	local result, err = awaitresult(done, "waiter after pool close")
	testaux.asserteq(result, nil, "Test 35.1: Waiting query cannot execute after close")
	testaux.asserteq(err.message, "pool is closed", "Test 35.2: Waiting query reports pool closure")
	for _, method in ipairs({"ping", "acquire", "query"}) do
		local result, err = db[method](db, "SELECT 1")
		testaux.asserteq(result, nil, "Test 35.3: Closed pool rejects " .. method)
		testaux.asserteq(err.message, "pool is closed", "Test 35.4: Closed pool error")
	end
	assert(conn:ping())
	conn:close()
	testaux.asserteq(db.open_count, 0, "Test 35.5: Close the borrowed session on return")
end)

testaux.case("Test 36: Repeated close cannot affect a later transaction", function()
	local db = opendb {max_idle_conns = 2, max_open_conns = 1}
	local old = assert(db:acquire())
	assert(old:begin())
	assert(old:commit())
	old:close()
	old:close()
	local current = assert(db:acquire())
	assert(current:begin())
	testaux.assertneq(old, current, "Test 36.1: Each checkout has its own connection handle")
	testaux.asserteq(old.connection_id, current.connection_id, "Test 36.1b: Reuse the same session")
	old:close()
	local status = assert(current:ping()).server_status
	testaux.asserteq(status & 1, 1, "Test 36.2: Old handle cannot clear SERVER_STATUS_IN_TRANS")
	local result, err = old:query("SELECT 1")
	testaux.asserteq(result, nil, "Test 36.3: Closed handle cannot issue a query")
	testaux.assertneq(err, nil, "Test 36.4: Closed handle reports an error")
	result, err = old:begin()
	testaux.asserteq(result, nil, "Test 36.4a: Closed handle cannot start a transaction")
	testaux.asserteq(err.message, "connection is closed", "Test 36.4b: Report a closed handle")
	assert(current:rollback())
	current:close()
	db:close()
	testaux.asserteq(db.open_count, 0, "Test 36.5: Connection is destroyed once")
end)

testaux.case("Test 37: Invalid parameters retire their acquired session", function()
	local db = opendb {max_open_conns = 1, max_idle_conns = 1}
	assert_error(function()
		db:query("SELECT ?", {})
	end, "invalid parameter type", "Test 37.1: Reject unsupported parameter type")
	testaux.asserteq(db.open_count, 0, "Test 37.2: Error does not leak a pool slot")
	assert_error(function()
		db:query("SELECT ?", 1, 2)
	end, "require param_count", "Test 37.3: Reject incorrect parameter count")
	testaux.asserteq(db.open_count, 0, "Test 37.4: Argument mismatch does not leak a pool slot")
	assert(db:ping())
	db:close()
end)

local function dbcase(name, body, max_packet_size)
	testaux.case(name, function()
		local db = opendb {
			database = "silly_mysql_ci",
			max_open_conns = 1,
			max_idle_conns = 1,
			max_packet_size = max_packet_size,
		}
		local function query(sql, ...)
			local result, err = db:query(sql, ...)
			assert(result, err and err.message)
			return result
		end
		local ok, err = pcall(body, query, db)
		db:close()
		assert(ok, err)
	end)
end

dbcase("Test 38: Bind mixed parameters after buffer growth", function(query)
	local data = string.rep("abc\0", 25000)
	local rows = query([[
		SELECT ? AS payload, ? IS NULL AS is_null, CAST(? AS SIGNED) AS num, ? AS tail
	]], data, nil, -123, "end")
	local row = rows[1]
	testaux.asserteq(row.payload == data, true, "Test 38.1: Preserve the large parameter")
	testaux.asserteq(row.is_null, 1, "Test 38.2: Preserve the NULL bitmap")
	testaux.asserteq(row.num, -123, "Test 38.3: Preserve the signed parameter")
	testaux.asserteq(row.tail, "end", "Test 38.4: Preserve the final parameter")
end)

dbcase("Test 39: Decode MEDIUMINT columns without shifting the next field", function(query)
	query([[
		CREATE TEMPORARY TABLE medium_values (
			s MEDIUMINT, u MEDIUMINT UNSIGNED, marker TINYINT
		)
	]])
	query("INSERT INTO medium_values VALUES (-8388608, 16777215, 42), (8388607, 0, 43)")
	local rows = query("SELECT s, u, marker FROM medium_values ORDER BY s")
	testaux.asserteq(rows, {
		{s = -8388608, u = 16777215, marker = 42},
		{s = 8388607, u = 0, marker = 43},
	}, "Test 39: Signed and unsigned MEDIUMINT boundaries")
end)

dbcase("Test 40: Preserve midnight in DATETIME and TIMESTAMP columns", function(query)
	query("SET time_zone = '+00:00'")
	query("CREATE TEMPORARY TABLE midnight_values (d DATE, dt DATETIME, ts TIMESTAMP)")
	local day = "2024-02-29"
	local midnight = day .. " 00:00:00"
	query("INSERT INTO midnight_values VALUES (?, ?, ?)", day, midnight, midnight)
	local rows = query("SELECT d, dt, ts FROM midnight_values")
	testaux.asserteq(rows, {{d = day, dt = midnight, ts = midnight}},
		"Test 40: Distinguish DATE from midnight")
end)

dbcase("Test 41: Drain all results of a stored procedure", function(query)
	local before = query("SELECT CONNECTION_ID() AS id")
	local rows = query("CALL result_sets()")
	testaux.asserteq(rows, {{item_id = 7}, {item_name = "two", quantity = 2}},
		"Test 41.1: Each result set uses its own column definitions")
	local after = query("SELECT CONNECTION_ID() AS id, 1 AS n")
	testaux.asserteq(after, {{id = before[1].id, n = 1}},
		"Test 41.2: Consume the final OK before reusing the session")
end)

dbcase("Test 42: Round trip a fragmented LONGBLOB", function(query)
	local size = 17 * 1024 * 1024
	query("CREATE TEMPORARY TABLE large_blob (payload LONGBLOB)")
	local data = string.rep("x", size - 1) .. "z"
	query("INSERT INTO large_blob VALUES (?)", data)
	local rows = query("SELECT payload FROM large_blob")
	testaux.asserteq(rows[1].payload == data, true, "Test 42.1: Preserve every byte")
	local count = query("SELECT COUNT(*) AS n FROM large_blob")
	testaux.asserteq(count[1].n, 1, "Test 42.2: Reuse the session after a fragmented row")
end)

dbcase("Test 43: Read a result set across the packet sequence wrap", function(query)
	local parts = {}
	for i = 1, 300 do
		parts[i] = "SELECT " .. i .. " AS n"
	end
	local rows = query(table.concat(parts, " UNION ALL ") .. " ORDER BY n")
	testaux.asserteq(#rows, 300, "Test 43.1: Receive every row")
	for i, row in ipairs(rows) do
		assert(row.n == i, "Unexpected row at position " .. i)
	end
end)

dbcase("Test 44: Replace the session after an oversized row", function(query, db)
	local before = query("SELECT CONNECTION_ID() AS id")
	local rows, err = db:query("SELECT REPEAT('x', 8192) AS payload")
	testaux.asserteq(rows, nil, "Test 44.1: Reject the oversized row")
	testaux.assertcontains(err.message, "max_packet_size", "Test 44.2: Report the client limit")
	testaux.asserteq(db.open_count, 0, "Test 44.3: Release the only pool slot")
	local after = query("SELECT CONNECTION_ID() AS id, 1 AS n")
	testaux.asserteq(after[1].n, 1, "Test 44.4: Run the next query")
	testaux.assertneq(after[1].id, before[1].id, "Test 44.5: Use a new session")
end, 4096)

dbcase("Test 45: Refresh result columns after ALTER TABLE", function(query, db)
	query("CREATE TEMPORARY TABLE changing_columns (id INT)")
	query("INSERT INTO changing_columns VALUES (7)")
	local sql = "SELECT * FROM changing_columns"
	testaux.asserteq(query(sql), {{id = 7}}, "Test 45.1: Original integer column")
	local stmt = assert(db.idle_sessions[1].stmt_cache[sql])
	query([[
		ALTER TABLE changing_columns
			CHANGE COLUMN id label VARCHAR(16),
			ADD COLUMN marker TINYINT NOT NULL DEFAULT 42
	]])
	local rows = query(sql)
	testaux.asserteq(rows, {{label = "7", marker = 42}},
		"Test 45.2: Use the new column names, types and count")
	assert(db.idle_sessions[1].stmt_cache[sql] == stmt, "Expected a cached statement")
end)

local function check_statements(conn, prepared, closed, label)
	-- SHOW itself uses a prepared statement. Its CLOSE comes after this reply.
	local rows = assert(conn:query([[
		SHOW SESSION STATUS WHERE Variable_name IN ('Com_stmt_prepare', 'Com_stmt_close')
	]]))
	local counts = {}
	for _, row in ipairs(rows) do
		counts[row.Variable_name] = tonumber(row.Value)
	end
	testaux.asserteq(counts, {Com_stmt_prepare = prepared, Com_stmt_close = closed}, label)
end

testaux.case("Test 46: Close the least recently used statement on the server", function()
	local db = opendb {database = "information_schema", max_stmts = 3}
	local conn<close> = assert(db:acquire())
	-- A fixed parameter type keeps MySQL from preparing the statement again on first use.
	local a = "SELECT CAST(? AS SIGNED) AS a"
	local b = "SELECT CAST(? AS SIGNED) AS b"
	assert(conn:query(a, 1))
	assert(conn:query(b, 2))
	check_statements(conn, 3, 0, "Test 46.1: Cache both queries and SHOW")

	-- Read a again so b becomes the oldest entry.
	assert(conn:query(a, 3))
	assert(conn:query("SELECT 4 AS c"))
	check_statements(conn, 4, 1, "Test 46.2: One new prepare replaces one statement")
	local rows = assert(conn:query(a, 5))
	testaux.asserteq(rows[1].a, 5, "Test 46.3: Bind the new value")
	check_statements(conn, 4, 1, "Test 46.4: Keep a ready to use")
	assert(conn:query(b, 6))
	check_statements(conn, 5, 2, "Test 46.5: Prepare b again after eviction")
	db:close()
end)

testaux.case("Test 47: Close uncached statements even when binding fails", function()
	local db = opendb {database = "information_schema", max_stmts = 0}
	local conn<close> = assert(db:acquire())
	local sql = "SELECT CAST(? AS SIGNED) AS n"
	assert(conn:query(sql, 1))
	assert(conn:query(sql, 2))
	check_statements(conn, 3, 2, "Test 47.1: Prepare and close the same SQL twice")
	assert_error(function()
		conn:query(sql, {})
	end, "invalid parameter type", "Test 47.2: Fail after prepare")
	check_statements(conn, 5, 4, "Test 47.3: Close the previous SHOW and the failed statement")
	db:close()
end)

testaux.case("Test 48: The same SQL can have different columns on two connections", function()
	local db = opendb {database = "silly_mysql_ci", max_open_conns = 2}
	local left<close> = assert(db:acquire())
	local right<close> = assert(db:acquire())
	testaux.assertneq(left.connection_id, right.connection_id, "Test 48.1: Borrow two sessions")
	assert(left:query("CREATE TEMPORARY TABLE local_data (id INT)"))
	assert(right:query("CREATE TEMPORARY TABLE local_data (label VARCHAR(16), n INT)"))
	assert(left:query("INSERT INTO local_data VALUES (7)"))
	assert(right:query("INSERT INTO local_data VALUES ('second', 8)"))
	local sql = "SELECT * FROM local_data"
	for _ = 1, 2 do
		local a = assert(left:query(sql))
		local b = assert(right:query(sql))
		testaux.asserteq(a, {{id = 7}}, "Test 48.2: Use the first session's table")
		testaux.asserteq(b, {{label = "second", n = 8}}, "Test 48.3: Use the second session's table")
	end
	db:close()
end)

testaux.case("Test 49: Continue a transaction after a duplicate key error", function()
	local db = opendb {database = "silly_mysql_ci"}
	local conn<close> = assert(db:acquire())
	assert(conn:query("CREATE TEMPORARY TABLE tx_items (id INT PRIMARY KEY) ENGINE=InnoDB"))
	assert(conn:begin())
	local insert = "INSERT INTO tx_items VALUES (?)"
	assert(conn:query(insert, 1))
	local res, err = conn:query(insert, 1)
	testaux.asserteq(res, nil, "Test 49.1: Reject the duplicate row")
	testaux.asserteq(err.errno, 1062, "Test 49.2: Return the duplicate key error")
	testaux.asserteq(err.sqlstate, "23000", "Test 49.3: Preserve the constraint SQLSTATE")
	testaux.asserteq(assert(conn:ping()).server_status & 1, 1, "Test 49.4: Keep the transaction open")
	assert(conn:query(insert, 2))
	assert(conn:commit())
	local rows = assert(conn:query("SELECT id FROM tx_items ORDER BY id"))
	testaux.asserteq(rows, {{id = 1}, {id = 2}}, "Test 49.5: Commit both successful inserts")
	db:close()
end)

testaux.case("Test 50: A Lua error discards the session and rolls back the transaction", function()
	local db = opendb {database = "silly_mysql_ci", max_open_conns = 1, max_idle_conns = 1}
	assert(db:query("CREATE TABLE tx_abort (id INT PRIMARY KEY) ENGINE=InnoDB"))
	local old_id
	local insert = "INSERT INTO tx_abort VALUES (1)"
	assert_error(function()
		local conn<close> = assert(db:acquire())
		old_id = conn.connection_id
		assert(conn:begin())
		assert(conn:query(insert))
		error("abort transaction")
	end, "abort transaction", "Test 50.1: Exit the scope with an error")
	testaux.asserteq(db.open_count, 0, "Test 50.2: Release the only slot")
	local next_conn<close> = assert(db:acquire())
	testaux.assertneq(next_conn.connection_id, old_id, "Test 50.3: Replace the old session")
	-- The same primary key can be inserted only after the server rolls back the first insert.
	local res = assert(next_conn:query(insert))
	testaux.asserteq(res.affected_rows, 1, "Test 50.4: Reuse the key after rollback")
	assert(next_conn:query("DROP TABLE tx_abort"))
	db:close()
end)

dbcase("Test 51: A procedure error after a result set discards partial rows", function(query, db)
	local before = query("SELECT CONNECTION_ID() AS id")
	local rows, err = db:query("CALL fail_after_result()")
	testaux.asserteq(rows, nil, "Test 51.1: Do not return the first result as a success")
	testaux.asserteq(err.sqlstate, "45000", "Test 51.2: Read the final error packet")
	testaux.asserteq(err.message, "failed after first result", "Test 51.3: Preserve the message")
	local after = query("SELECT CONNECTION_ID() AS id, 7 AS n")
	testaux.asserteq(after, {{id = before[1].id, n = 7}}, "Test 51.4: Reuse the same session")
end)

dbcase("Test 52: Rebind NULL values across bitmap bytes", function(query)
	query([[
		CREATE TEMPORARY TABLE nullable (
			id INT, a INT, b INT, c INT, d INT, e INT, f INT, g INT, h INT, tail INT
		)
	]])
	local insert = "INSERT INTO nullable VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
	-- The row bitmap starts two bits later than the parameter bitmap.
	query(insert, 1, nil, 3, nil, nil, 6, nil, 8, nil, 10)
	query(insert, 2, 2, nil, 4, 5, nil, 7, nil, 9, nil)
	local rows = query("SELECT * FROM nullable ORDER BY id")
	testaux.asserteq(rows, {
		{id = 1, b = 3, e = 6, g = 8, tail = 10},
		{id = 2, a = 2, c = 4, d = 5, f = 7, h = 9},
	}, "Test 52: Reset the NULL bits on every execution")
end)

dbcase("Test 53: End a full-size packet with an empty fragment", function(query)
	local max_payload = 0xffffff
	-- EXECUTE uses 10 header bytes, 4 parameter bytes and a 4-byte string length.
	local n = max_payload - 18
	local sent = query("SELECT OCTET_LENGTH(?) AS n", string.rep("a", n))
	testaux.asserteq(sent[1].n, n, "Test 53.1: The server read the complete parameter")
	-- A one-column binary row uses a header byte, a NULL byte and a 4-byte length.
	local rows = query("SELECT REPEAT('b', ?) AS payload", max_payload - 6)
	testaux.asserteq(#rows[1].payload, max_payload - 6, "Test 53.2: Accept a row at the limit")
	testaux.asserteq(query("SELECT 1 AS n"), {{n = 1}}, "Test 53.3: Read the next reply")
end, 0xffffff)
