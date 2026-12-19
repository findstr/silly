local waitgroup = require "silly.sync.waitgroup"
local redis = require "silly.store.redis"
local testaux = require "test.testaux"

-- This suite clears database 11. Only use an isolated server.
local addr = assert(os.getenv("SILLY_REDIS_TEST_ADDR"), "Run sh test/integration/run.sh redis")

local function open(index, auth)
	return redis.new {
		addr = addr,
		auth = auth or "silly-test",
		db = index or 11,
	}
end

local function asserteq(cmd, expect_success, expect_value, success, value)
	testaux.asserteq(success, expect_success, cmd)
	if success then
		testaux.asserteq(value, expect_value, cmd)
	end
end

testaux.case("Test 1: Basic Redis operations", function()
	local db = open()
	assert(db:flushdb())
	asserteq("PING", true, "PONG", db:ping())
	asserteq("SET foo bar", true, "OK", db:set("foo", "bar"))
	asserteq("GET foo", true, "bar", db:get("foo"))
	asserteq("KEYS fo*", true, {"foo"}, db:keys("fo*"))
	asserteq("EXISTS foo", true, 1, db:exists("foo"))
	asserteq("EXISTS hello", true, 0, db:exists("hello"))
	asserteq("DEL foo", true, 1, db:del("foo"))
	asserteq("EXISTS foo", true, 0, db:exists("foo"))
	asserteq("DEL foo", true, 0, db:del("foo"))
	asserteq("SET foo 1", true, "OK", db:set("foo", 1))
	asserteq("TYPE foo", true, "string", db:type("foo"))
	asserteq("TYPE bar", true, "none", db:type("bar"))
	asserteq("LPUSH bar 1", true, 1, db:lpush("bar", 1))
	asserteq("TYPE bar", true, "list", db:type("bar"))
	asserteq("STRLEN bar", false, nil, db:strlen("bar"))
	asserteq("HMSET hash k1 v1 k2 v2", true, "OK", db:hmset("hash", "k1", "v1", "k2", "v2"))
	asserteq("HGET hash k1", true, "v1", db:hget("hash", "k1"))
	local ok, items = db:hgetall("hash")
	assert(ok, items)
	local fields = {}
	for i = 1, #items, 2 do
		fields[items[i]] = items[i + 1]
	end
	testaux.asserteq(fields, {k1 = "v1", k2 = "v2"}, "HGETALL hash")
	db:close()
	testaux.success("Test 1: Basic Redis operations passed")
end)

testaux.case("Test 2: Concurrent operations", function()
	local db = open()
	local testcount = 1024
	local replies = {}
	local wg = waitgroup.new()
	assert(db:del("foo"))
	for i = 1, testcount do
		wg:fork(function()
			local ok, value = db:incr("foo")
			if ok then
				replies[value] = true
			end
		end)
	end
	wg:wait()
	for i = 1, testcount do
		assert(replies[i], "Missing INCR reply " .. i)
	end
	local ok, value = db:get("foo")
	assert(ok, value)
	testaux.asserteq(tonumber(value), testcount, "Test 2: Final counter")
	db:close()
	testaux.success("Test 2: Concurrent operations passed")
end)

testaux.case("Test 3: Pipeline operations", function()
	local db = open()

	-- Test 3.1: Basic pipeline
	assert(db:flushdb())
	local results, err = db:pipeline({
		{"SET", "key1", "value1"},
		{"SET", "key2", "value2"},
		{"GET", "key1"},
		{"GET", "key2"},
	})
	testaux.assertneq(results, nil, "Test 3.1: Pipeline should succeed")
	testaux.asserteq(err, nil, "Test 3.1: Pipeline should not return error")
	assert(results)
	-- Verify pipeline return format: {success1, result1, success2, result2, ...}
	testaux.asserteq(results[1], true, "Test 3.2: First SET should succeed")
	testaux.asserteq(results[2], "OK", "Test 3.2: First SET should return OK")
	testaux.asserteq(results[3], true, "Test 3.3: Second SET should succeed")
	testaux.asserteq(results[4], "OK", "Test 3.3: Second SET should return OK")
	testaux.asserteq(results[5], true, "Test 3.4: First GET should succeed")
	testaux.asserteq(results[6], "value1", "Test 3.4: First GET should return value1")
	testaux.asserteq(results[7], true, "Test 3.5: Second GET should succeed")
	testaux.asserteq(results[8], "value2", "Test 3.5: Second GET should return value2")

	-- Test 3.6: Pipeline with error (wrong type operation)
	assert(db:lpush("list_key", "item1"))
	results, err = db:pipeline({
		{"GET", "key1"},
		{"STRLEN", "list_key"},  -- This will fail
		{"GET", "key2"},
	})
	testaux.assertneq(results, nil, "Test 3.6: Pipeline should return even with error")
	assert(results)
	testaux.asserteq(results[1], true, "Test 3.6: First command should succeed")
	testaux.asserteq(results[2], "value1", "Test 3.6: First command should return value")
	testaux.asserteq(results[3], false, "Test 3.6: Second command should fail")
	testaux.assertneq(results[4], nil, "Test 3.6: Error message should exist")
	testaux.asserteq(results[5], true, "Test 3.6: Third command should succeed")
	testaux.asserteq(results[6], "value2", "Test 3.6: Third command should return value")

	-- Test 3.7: Empty pipeline
	results, err = db:pipeline({})
	testaux.assertneq(results, nil, "Test 3.7: Empty pipeline should succeed")
	testaux.asserteq(#results, 0, "Test 3.7: Empty pipeline should return empty results")

	db:close()
	testaux.success("Test 3: Pipeline operations passed")
end)

testaux.case("Test 4: Return server errors from AUTH and SELECT", function()
	local missing = open(0, "")
	local ok, err = missing:ping()
	missing:close()
	testaux.asserteq(ok, false, "Test 4.1: The server requires a password")
	testaux.assertcontains(err, "NOAUTH", "Test 4.2: No credentials")

	local wrong = open(11, "wrong-password")
	ok, err = wrong:ping()
	wrong:close()
	testaux.asserteq(ok, false, "Test 4.3: Reject the wrong password")
	testaux.assertcontains(err, "WRONGPASS", "Test 4.4: Report the AUTH error")

	local invalid = open(9999)
	local results, err = invalid:pipeline({{"PING"}})
	invalid:close()
	testaux.asserteq(results, nil, "Test 4.5: SELECT failed before the pipeline ran")
	testaux.assertcontains(err, "DB index is out of range", "Test 4.6: Report the SELECT error")
end)

testaux.case("Test 5: Keep binary data, empty strings and missing values distinct", function()
	local db = open()
	local key = "binary\0key\r\n"
	local data = string.rep("\0\r\n\xff", 32768) .. "end"
	assert(db:del("absent"))
	assert(db:mset({key, data, "empty", ""}))
	local ok, items = db:call("MGET", {key, "absent", "empty"})
	assert(ok, items)
	testaux.asserteq(items[1] == data, true, "Test 5.1: Read the whole binary value")
	testaux.asserteq(items[2], nil, "Test 5.2: A missing key gives nil")
	testaux.asserteq(items[3], "", "Test 5.3: Keep the next empty value")

	local results = assert(db:pipeline({{"GET", "absent"}, {"GET", "empty"}, {"PING"}}))
	testaux.asserteq(results, {true, nil, true, "", true, "PONG"},
		"Test 5.4: A nil reply still takes a slot in the pipeline")
	db:close()
end)

testaux.case("Test 6: Drain an EXEC reply with an error and a nested array", function()
	local db = open()
	assert(db:multi())
	assert(db:set("exec:key", "value"))
	assert(db:lpush("exec:key", "wrong type"))
	assert(db:mget("exec:key", "exec:missing", "exec:key"))
	assert(db:strlen("exec:key"))
	local ok, replies = db:exec()
	testaux.asserteq(ok, false, "Test 6.1: One command failed during EXEC")
	testaux.asserteq(replies[1], "OK", "Test 6.2: Keep the first reply")
	testaux.assertcontains(replies[2], "WRONGTYPE", "Test 6.3: Keep the Redis error")
	testaux.asserteq(replies[3], {"value", nil, "value"}, "Test 6.4: Decode the nested MGET")
	testaux.asserteq(replies[4], 5, "Test 6.5: Read the last reply")
	asserteq("Test 6.6: Next command", true, "PONG", db:ping())
	db:close()
end)

testaux.case("Test 7: WATCH conflict returns a nil EXEC reply", function()
	local db = open()
	local writer = open()
	local key = "watch:counter"
	assert(db:set(key, "1"))
	assert(db:watch(key))
	assert(writer:incr(key))
	writer:close()
	local results = assert(db:pipeline({
		{"MULTI"}, {"SET", key, "3"}, {"EXEC"}, {"GET", key},
	}))
	testaux.asserteq(results, {true, "OK", true, "QUEUED", true, nil, true, "2"},
		"Test 7: The aborted transaction leaves the other client's value in place")
	db:close()
end)

testaux.case("Test 8: Reconnect with the same password and database", function()
	local db = open()
	local control = open(0)
	local key = "reconnect:key"
	assert(control:set(key, "default"))
	assert(db:set(key, "selected"))
	asserteq("Test 8.1: Database zero is separate", true, "default", control:get(key))
	local ok, id = db:client("ID")
	assert(ok, id)
	asserteq("Test 8.2: Close the selected client", true, 1, control:client("KILL", "ID", id))
	local alive, err = db:ping()
	testaux.asserteq(alive, false, "Test 8.3: Report the lost connection")
	testaux.assertneq(err, nil, "Test 8.4: Return the transport error")
	asserteq("Test 8.5: Repeat AUTH and SELECT on reconnect", true, "selected", db:get(key))
	local connected, next_id = db:client("ID")
	assert(connected, next_id)
	testaux.assertneq(next_id, id, "Test 8.6: Redis assigned a new client ID")
	db:close()
	control:close()
end)

testaux.case("Test 9: A pipeline waits for a blocking command on the same connection", function()
	local db = open()
	local writer = open()
	local key = "queue:jobs"
	assert(db:del(key))
	local pop = testaux.forkresult(function()
		return db:blpop(key, 0)
	end)
	local queued = testaux.forkresult(function()
		return db:pipeline({{"LLEN", key}, {"PING"}})
	end)
	assert(writer:rpush(key, "job"))
	local ok, item = testaux.awaitresult(pop, "BLPOP reply")
	assert(ok, item)
	testaux.asserteq(item, {key, "job"}, "Test 9.1: Deliver the job to the waiting caller")
	local replies = assert(testaux.awaitresult(queued, "pipeline after BLPOP"))
	testaux.asserteq(replies, {true, 0, true, "PONG"}, "Test 9.2: Route both pipeline replies")
	writer:close()
	db:close()
end)

testaux.case("Test 10: Close wakes a blocked reader and a queued pipeline", function()
	local db = open()
	local key = "queue:blocked"
	assert(db:del(key))
	local reader = testaux.forkresult(function()
		return db:blpop(key, 0)
	end)
	local queued = testaux.forkresult(function()
		return db:pipeline({{"PING"}})
	end)
	db:close()
	local ok, err = testaux.awaitresult(reader, "closed BLPOP")
	testaux.asserteq(ok, false, "Test 10.1: Stop the active reader")
	testaux.assertneq(err, nil, "Test 10.2: Return a read error")
	local results, perr = testaux.awaitresult(queued, "closed pipeline")
	testaux.asserteq(results, nil, "Test 10.3: Return no partial pipeline results")
	testaux.assertneq(perr, nil, "Test 10.4: Wake the queued caller with an error")
end)

testaux.case("Test 11: Preserve 64-bit integers across a counter overflow", function()
	local db = open()
	local key = "large:counter"
	assert(db:set(key, math.maxinteger - 1))
	local ok, value = db:incr(key)
	assert(ok, value)
	testaux.asserteq(math.type(value), "integer", "Test 11.1: Keep the integer type")
	testaux.asserteq(value, math.maxinteger, "Test 11.2: Read the largest signed integer")
	local replies = assert(db:pipeline({{"INCR", key}, {"GET", key}}))
	testaux.asserteq(replies[1], false, "Test 11.3: Redis rejected the overflow")
	testaux.assertcontains(replies[2], "overflow", "Test 11.4: Return the server error")
	testaux.asserteq(replies[4], tostring(math.maxinteger), "Test 11.5: The counter did not change")
	db:close()
end)
