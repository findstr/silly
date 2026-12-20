-- The live tests from test/etcdcheck.lua are now in test/integration/testetcd.lua.
local silly = require "silly"
local task = require "silly.task"
local time = require "silly.time"
local code = require "silly.net.grpc.code"
local channel = require "silly.sync.channel"
local waitgroup = require "silly.sync.waitgroup"
local etcd = require "silly.store.etcd"
local fake_etcd_server = require "test.fake_etcd_server"
local testaux = require "test.testaux"

local pcall = silly.pcall
local FAKE_PORT = 23790

-- Start server once and reuse it for all tests
local server = fake_etcd_server.new(FAKE_PORT)
local ok, err = server:start()
if not ok then
	print("Failed to start fake etcd server:", err)
	os.exit(1)
end

-- Helper function to reset server state between tests
local function reset_server()
	server:reset()
end

-- Helper function to create client
local function create_client()
	local c, err = etcd.newclient {
		endpoints = {"127.0.0.1:" .. FAKE_PORT},
		retry = 3,
		retry_sleep = 100,
	}
	testaux.assertneq(c, nil, "Create etcd client")
	return c
end

local function read_watch(w)
	local done = testaux.forkresult(function()
		return w:read()
	end)
	return testaux.awaitresult(done, "watch response")
end

-- Test 1: Basic CRUD operations with edge cases
testaux.case("Test 1: Basic CRUD edge cases", function()
	print("-----Test 1: Basic CRUD edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 1.1: Empty key handling
	local res, err = c:put { key = "", value = "empty_key" }
	testaux.assertneq(res, nil, "Test 1.1: Put with empty key should work")

	-- Test 1.2: Empty value
	res, err = c:put { key = "/test/empty_value", value = "" }
	testaux.assertneq(res, nil, "Test 1.2: Put with empty value")
	res = c:get { key = "/test/empty_value" }
	testaux.asserteq(res.kvs[1].value, "", "Test 1.3: Get empty value returns empty string")

	-- Test 1.4: Very long key
	local long_key = string.rep("a", 1000)
	res = c:put { key = long_key, value = "long_key_value" }
	testaux.assertneq(res, nil, "Test 1.4: Put with very long key")

	-- Test 1.5: Very long value
	local long_value = string.rep("x", 10000)
	res = c:put { key = "/test/long_value", value = long_value }
	testaux.assertneq(res, nil, "Test 1.5: Put with very long value")
	res = c:get { key = "/test/long_value" }
	testaux.asserteq(#res.kvs[1].value, 10000, "Test 1.6: Get long value returns correct length")

	-- Test 1.7: Update existing key
	c:put { key = "/test/update", value = "v1" }
	res = c:put { key = "/test/update", value = "v2", prev_kv = true }
	testaux.assertneq(res.prev_kv, nil, "Test 1.7: Update returns prev_kv")
	testaux.asserteq(res.prev_kv.value, "v1", "Test 1.8: prev_kv has old value")

	-- Test 1.9: Delete non-existent key
	res = c:delete { key = "/test/nonexistent", prev_kv = true }
	testaux.assertneq(res, nil, "Test 1.9: Delete non-existent key")
	testaux.asserteq(res.deleted, 0, "Test 1.10: Delete count is 0")

	-- Test 1.11: Get non-existent key
	res = c:get { key = "/test/nonexistent" }
	testaux.assertneq(res, nil, "Test 1.11: Get non-existent key returns response")
	testaux.asserteq(res.count, 0, "Test 1.12: Get count is 0")

	c:close()
	testaux.success("Test 1: Basic CRUD edge cases passed")
end)

-- Test 2: Prefix operations edge cases
testaux.case("Test 2: Prefix operations edge cases", function()
	print("-----Test 2: Prefix operations edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 2.1: Empty prefix (get all keys)
	c:put { key = "/a", value = "1" }
	c:put { key = "/b", value = "2" }
	c:put { key = "/c", value = "3" }

	local res = c:get { key = "", prefix = true }
	testaux.assertneq(res, nil, "Test 2.1: Get with empty prefix")
	testaux.asserteq(res.count >= 3, true, "Test 2.2: Get all keys returns at least 3")

	-- Test 2.3: Prefix with no matches
	res = c:get { key = "/nonexistent/prefix/", prefix = true }
	testaux.asserteq(res.count, 0, "Test 2.3: Prefix with no matches returns 0")

	-- Test 2.4: Prefix with single match
	c:put { key = "/unique/key", value = "val" }
	res = c:get { key = "/unique/", prefix = true }
	testaux.asserteq(res.count, 1, "Test 2.4: Prefix with single match")

	-- Test 2.5: Delete with prefix (empty result)
	res = c:delete { key = "/empty/prefix/", prefix = true }
	testaux.asserteq(res.deleted, 0, "Test 2.5: Delete empty prefix returns 0")

	-- Test 2.6: Nested prefixes
	c:put { key = "/a/b/c/d", value = "deep" }
	c:put { key = "/a/b/c/e", value = "deep2" }
	c:put { key = "/a/b/f", value = "mid" }
	res = c:get { key = "/a/b/c/", prefix = true }
	testaux.asserteq(res.count, 2, "Test 2.6: Nested prefix returns 2")

	-- Test 2.7: Keys with special characters
	c:put { key = "/test/key-with-dash", value = "v1" }
	c:put { key = "/test/key_with_underscore", value = "v2" }
	c:put { key = "/test/key.with.dot", value = "v3" }
	res = c:get { key = "/test/", prefix = true }
	testaux.asserteq(res.count >= 3, true, "Test 2.7: Prefix handles special chars")

	c:close()

	testaux.success("Test 2: Prefix operations edge cases passed")
end)

-- Test 3: Lease edge cases
testaux.case("Test 3: Lease edge cases", function()
	print("-----Test 3: Lease edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 3.1: Grant lease with ID 0 (auto-generate)
	local res = c:grant { TTL = 10 }
	testaux.assertneq(res, nil, "Test 3.1: Grant lease with auto ID")
	testaux.assertgt(res.ID, 0, "Test 3.2: Auto-generated ID is positive")
	local lease1 = res.ID

	-- Test 3.3: Grant lease with specific ID
	res = c:grant { TTL = 10, ID = 9999 }
	testaux.assertneq(res, nil, "Test 3.3: Grant lease with specific ID")
	testaux.asserteq(res.ID, 9999, "Test 3.4: Lease ID matches requested")

	-- Test 3.5: Put with non-existent lease (should work but lease won't exist)
	res = c:put { key = "/test/bad_lease", value = "val", lease = 88888 }
	testaux.assertneq(res, nil, "Test 3.5: Put with non-existent lease")

	-- Test 3.6: Attach multiple keys to same lease
	res = c:grant { TTL = 10 }
	local lease2 = res.ID
	c:put { key = "/lease/key1", value = "v1", lease = lease2 }
	c:put { key = "/lease/key2", value = "v2", lease = lease2 }
	c:put { key = "/lease/key3", value = "v3", lease = lease2 }

	res = c:ttl { ID = lease2, keys = true }
	testaux.asserteq(#res.keys, 3, "Test 3.6: Lease has 3 attached keys")

	-- Test 3.7: Revoke lease with multiple keys
	res = c:revoke { ID = lease2 }
	testaux.assertneq(res, nil, "Test 3.7: Revoke lease with multiple keys")

	res = c:get { key = "/lease/", prefix = true }
	testaux.asserteq(res.count, 0, "Test 3.8: All lease keys deleted after revoke")

	-- Test 3.9: TTL query on non-existent lease
	res = c:ttl { ID = 77777 }
	testaux.assertneq(res, nil, "Test 3.9: TTL query on non-existent lease")
	testaux.asserteq(res.TTL, -1, "Test 3.10: Non-existent lease returns TTL -1")

	-- Test 3.11: Revoke non-existent lease (should succeed)
	res = c:revoke { ID = 77777 }
	testaux.assertneq(res, nil, "Test 3.11: Revoke non-existent lease succeeds")

	-- Test 3.12: Leases list
	c:grant { TTL = 10 }
	c:grant { TTL = 20 }
	res = c:leases()
	testaux.assertneq(res, nil, "Test 3.12: List all leases")
	testaux.assertgt(#res.leases, 0, "Test 3.13: Leases list is not empty")

	c:close()

	testaux.success("Test 3: Lease edge cases passed")
end)

-- Test 4: Keepalive edge cases
testaux.case("Test 4: Keepalive edge cases", function()
	print("-----Test 4: Keepalive edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 4.1: Keepalive on valid lease
	local res = c:grant { TTL = 5 }
	local lease_id = res.ID
	c:keepalive(lease_id)
	time.sleep(500)

	res = c:ttl { ID = lease_id }
	testaux.assertneq(res, nil, "Test 4.1: Keepalive on valid lease")
	testaux.assertgt(res.TTL, 0, "Test 4.2: Lease is still alive after keepalive")

	-- Test 4.3: Keepalive on same lease twice (idempotent)
	c:keepalive(lease_id)
	c:keepalive(lease_id)
	res = c:ttl { ID = lease_id }
	testaux.assertgt(res.TTL, 0, "Test 4.3: Double keepalive is idempotent")

	-- Test 4.4: Keepalive on multiple leases
	local lease2 = c:grant { TTL = 5 }
	local lease3 = c:grant { TTL = 5 }
	c:keepalive(lease2.ID)
	c:keepalive(lease3.ID)
	time.sleep(500)

	res = c:ttl { ID = lease2.ID }
	testaux.assertgt(res.TTL, 0, "Test 4.4: Multiple keepalives work")

	-- Test 4.5: Keepalive after revoke (should handle gracefully)
	c:revoke { ID = lease_id }
	-- Keepalive will continue but lease is gone
	time.sleep(100)

	c:close()

	testaux.success("Test 4: Keepalive edge cases passed")
end)

-- Test 5: Watch edge cases
testaux.case("Test 5: Watch edge cases", function()
	print("-----Test 5: Watch edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 5.1: Watch non-existent key
	local watcher, err = c:watch { key = "/nonexistent" }
	testaux.assertneq(watcher, nil, "Test 5.1: Watch non-existent key")

	-- Test 5.2: Create key after watch started
	assert(c:put { key = "/nonexistent", value = "created" })
	local res = read_watch(watcher)
	testaux.assertneq(res, nil, "Test 5.2: Receive event for newly created key")
	testaux.asserteq(#res.events, 1, "Test 5.3: One event received")
	testaux.asserteq(res.events[1].kv.key, "/nonexistent", "Test 5.4: Event key matches")
	watcher:cancel()

	-- Test 5.5: Watch with prefix, multiple events
	local watcher2 = c:watch { key = "/watch/", prefix = true }
	assert(c:put { key = "/watch/a", value = "1" })
	assert(c:put { key = "/watch/b", value = "2" })
	assert(c:delete { key = "/watch/a" })

	local count = 0
	for i = 1, 3 do
		res = read_watch(watcher2)
		if res then
			count = count + #res.events
		end
	end
	testaux.asserteq(count, 3, "Test 5.5: Received 3 events (2 puts + 1 delete)")
	watcher2:cancel()

	-- Test 5.6: Cancel watch immediately
	local watcher3 = c:watch { key = "/test/cancel" }
	watcher3:cancel()
	-- Should be able to cancel without error
	testaux.success("Test 5.6: Immediate cancel works")

	-- Test 5.7: Multiple watchers on same key
	local w1 = c:watch { key = "/multi" }
	local w2 = c:watch { key = "/multi" }
	local wg = waitgroup.new()
	wg:fork(function()
		local r1 = w1:read()
		local r2 = w2:read()
		testaux.assertneq(r1, nil, "Test 5.7: First watcher receives event")
		testaux.assertneq(r2, nil, "Test 5.8: Second watcher receives event")
		w1:cancel()
		w2:cancel()
	end)
	wg:fork(function()
		c:put { key = "/multi", value = "val" }
	end)
	wg:wait()
	-- Test 5.9: Watch overlapping prefixes
	local w_a = c:watch { key = "/overlap/a/", prefix = true }
	local w_all = c:watch { key = "/overlap/", prefix = true }

	c:put { key = "/overlap/a/1", value = "v1" }
	local ra = w_a:read()
	local rall = w_all:read()
	testaux.assertneq(ra, nil, "Test 5.9: Narrow prefix watcher receives event")
	testaux.assertneq(rall, nil, "Test 5.10: Wide prefix watcher receives event")

	w_a:cancel()
	w_all:cancel()

	c:close()

	testaux.success("Test 5: Watch edge cases passed")
end)

-- Test 6: Watch cancel and close edge cases
testaux.case("Test 6: Watch cancel edge cases", function()
	print("-----Test 6: Watch cancel edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 6.1: Cancel watcher, then verify read fails
	local w = c:watch { key = "/cancel/test" }
	w:cancel()
	local res, err = read_watch(w)
	testaux.asserteq(res, nil, "Test 6.1: Read after cancel returns nil")
	testaux.asserteq(err, "watch canceled", "Test 6.2: Read after cancel returns error")

	-- Test 6.3: Double cancel (idempotent)
	local w2 = c:watch { key = "/cancel/test2" }
	w2:cancel()
	w2:cancel()  -- Should not error
	testaux.success("Test 6.3: Double cancel is safe")

	-- Test 6.4: Cancel during active watch
	local w3 = c:watch { key = "/cancel/test3" }
	local pending = testaux.forkresult(function()
		return w3:read()
	end)
	w3:cancel()
	res, err = testaux.awaitresult(pending, "watch reader canceled")
	testaux.asserteq(res, nil, "Test 6.4: Cancel during active watch")
	testaux.asserteq(err, "watch canceled", "Test 6.4: Wake the blocked reader")

	c:close()

	testaux.success("Test 6: Watch cancel edge cases passed")
end)

-- Test 7: Client close edge cases
testaux.case("Test 7: Client close edge cases", function()
	print("-----Test 7: Client close edge cases-----")
	reset_server()

	local c = create_client()

	-- Test 7.1: Create resources before close
	local lease = c:grant { TTL = 60 }
	c:keepalive(lease.ID)
	local w1 = assert(c:watch { key = "/close/test1" })
	assert(c:put { key = "/close/test1", value = "queued" })
	-- The second create reply follows the first watch's event on the same stream.
	local w2 = assert(c:watch { key = "/close/test2" })

	-- Test 7.2: Close client
	c:close()

	-- Test 7.3: Operations after close should fail
	local res, err = c:put { key = "/after/close", value = "val" }
	testaux.asserteq(res, nil, "Test 7.3: Put after close fails")

	-- Test 7.4: An empty watch reports the error at once.
	res, err = read_watch(w2)
	testaux.asserteq(res, nil, "Test 7.4: Watch read after close fails")
	testaux.asserteq(err, "client closed", "Test 7.4: Report the client close")

	-- Test 7.5: Double close (idempotent)
	c:close()
	testaux.success("Test 7.5: Double close is safe")

	res, err = read_watch(w1)
	testaux.asserteq(res.events[1].kv.value, "queued", "Test 7.6: Read the queued event first")
	testaux.asserteq(err, nil, "Test 7.7: Do not return an error with an event")
	res, err = read_watch(w1)
	testaux.asserteq(res, nil, "Test 7.8: No events left after close")
	testaux.asserteq(err, "client closed", "Test 7.9: Report the error after the last event")

	testaux.success("Test 7: Client close edge cases passed")
end)

-- Test 8: Concurrent operations stress test
testaux.case("Test 8: Concurrent operations", function()
	print("-----Test 8: Concurrent operations-----")
	reset_server()

	local c = create_client()
	local wg = waitgroup.new()
	local success_count = 0
	local total_ops = 100

	-- Test 8.1: Concurrent puts
	for i = 1, total_ops do
		wg:fork(function()
			local key = string.format("/concurrent/key_%d", i)
			local res = c:put { key = key, value = tostring(i) }
			if res then
				success_count = success_count + 1
			end
		end)
	end
	wg:wait()

	testaux.asserteq(success_count, total_ops, "Test 8.1: All concurrent puts succeeded")

	-- Test 8.2: Verify all keys exist
	local res = c:get { key = "/concurrent/", prefix = true }
	testaux.asserteq(res.count, total_ops, "Test 8.2: All keys created")

	-- Test 8.3: Concurrent gets
	success_count = 0
	for i = 1, total_ops do
		wg:fork(function()
			local key = string.format("/concurrent/key_%d", i)
			local res = c:get { key = key }
			if res and res.count == 1 then
				success_count = success_count + 1
			end
		end)
	end
	wg:wait()

	testaux.asserteq(success_count, total_ops, "Test 8.3: All concurrent gets succeeded")

	-- Test 8.4: Concurrent deletes
	success_count = 0
	for i = 1, total_ops do
		wg:fork(function()
			local key = string.format("/concurrent/key_%d", i)
			local res = c:delete { key = key }
			if res then
				success_count = success_count + 1
			end
		end)
	end
	wg:wait()

	testaux.asserteq(success_count, total_ops, "Test 8.4: All concurrent deletes succeeded")

	-- Test 8.5: Verify all deleted
	res = c:get { key = "/concurrent/", prefix = true }
	testaux.asserteq(res.count, 0, "Test 8.5: All keys deleted")

	c:close()

	testaux.success("Test 8: Concurrent operations passed")
end)

-- Test 9: Concurrent watch operations
testaux.case("Test 9: Concurrent watchers", function()
	print("-----Test 9: Concurrent watchers-----")
	reset_server()

	local c = create_client()
	local wg = waitgroup.new()

	-- Test 9.1: Create multiple watchers
	local watchers = {}
	for i = 1, 10 do
		watchers[i] = testaux.forkresult(function()
			return c:watch { key = "/multi/watch" }
		end)
	end
	for i = 1, 10 do
		watchers[i] = assert(testaux.awaitresult(watchers[i], "create watch " .. i))
	end

	-- Test 9.2: Trigger event, all watchers should receive it
	assert(c:put { key = "/multi/watch", value = "broadcast" })

	local received_count = 0
	for i = 1, 10 do
		wg:fork(function()
			local res = watchers[i]:read()
			if res and #res.events == 1 then
				received_count = received_count + 1
			end
		end)
	end
	wg:wait()

	testaux.asserteq(received_count, 10, "Test 9.1: All watchers received event")

	-- Test 9.3: Cancel all watchers
	for i = 1, 10 do
		watchers[i]:cancel()
	end

	c:close()

	testaux.success("Test 9: Concurrent watchers passed")
end)

-- Test 10: Range operations edge cases
testaux.case("Test 10: Range operations", function()
	print("-----Test 10: Range operations-----")
	reset_server()

	local c = create_client()

	-- Setup test data
	c:put { key = "/range/a", value = "1" }
	c:put { key = "/range/b", value = "2" }
	c:put { key = "/range/c", value = "3" }
	c:put { key = "/range/d", value = "4" }
	c:put { key = "/range/e", value = "5" }

	-- Test 10.1: Limit parameter
	local res = c:get { key = "/range/", prefix = true, limit = 2 }
	testaux.asserteq(#res.kvs, 2, "Test 10.1: Limit returns exactly 2 keys")
	testaux.asserteq(res.more, true, "Test 10.2: More flag is true")

	-- Test 10.3: Count only
	res = c:get { key = "/range/", prefix = true, count_only = true }
	testaux.asserteq(res.count, 5, "Test 10.3: Count only returns correct count")
	testaux.asserteq(#res.kvs, 0, "Test 10.4: Count only returns empty kvs")

	-- Test 10.5: Keys only
	res = c:get { key = "/range/", prefix = true, keys_only = true }
	testaux.asserteq(#res.kvs, 5, "Test 10.5: Keys only returns all keys")
	for i, kv in ipairs(res.kvs) do
		-- Keys only should not return values (or return empty values)
		testaux.assertneq(kv.key, nil, "Test 10.6: Key exists in keys_only mode")
	end

	-- Test 10.7: Sorting (if supported)
	res = c:get {
		key = "/range/",
		prefix = true,
		sort_target = "KEY",
		sort_order = "ASCEND",
	}
	testaux.asserteq(res.kvs[1].key, "/range/a", "Test 10.7: First key is 'a' in ascending order")

	c:close()

	testaux.success("Test 10: Range operations passed")
end)

-- Test 11: Revision tracking
testaux.case("Test 11: Revision tracking", function()
	print("-----Test 11: Revision tracking-----")
	reset_server()

	local c = create_client()

	-- Test 11.1: Initial revision
	local res = c:put { key = "/rev/test", value = "v1" }
	local rev1 = res.header.revision

	-- Test 11.2: Revision increases with each operation
	res = c:put { key = "/rev/test", value = "v2" }
	local rev2 = res.header.revision
	testaux.assertgt(rev2, rev1, "Test 11.1: Revision increases after put")

	-- Test 11.3: Delete also increases revision
	res = c:delete { key = "/rev/test" }
	local rev3 = res.header.revision
	testaux.assertgt(rev3, rev2, "Test 11.2: Revision increases after delete")

	-- Test 11.4: Get doesn't increase revision
	res = c:get { key = "/rev/other" }
	local rev4 = res.header.revision
	testaux.asserteq(rev4, rev3, "Test 11.3: Get doesn't increase revision")

	-- Test 11.5: Multiple puts increase revision
	for i = 1, 5 do
		c:put { key = "/rev/multi", value = tostring(i) }
	end
	res = c:get { key = "/rev/multi" }
	testaux.assertgt(res.header.revision, rev4, "Test 11.4: Multiple puts increase revision")

	c:close()

	testaux.success("Test 11: Revision tracking passed")
end)

-- Test 12: Custom handler override
testaux.case("Test 12: Custom handler override", function()
	print("-----Test 12: Custom handler override-----")
	reset_server()

	-- Test 12.1: Override Put handler to inject error
	server:set_kv_handler(function(method, req, srv)
		if method == "Put" and req.key == "/blocked" then
			return {
				header = srv.storage:header(),
				-- Return error by not storing the value
			}
		end
		-- Return nil to use default handler
		return nil
	end)

	local c = create_client()

	-- Test 12.2: Normal put should work
	local res = c:put { key = "/normal", value = "works" }
	testaux.assertneq(res, nil, "Test 12.1: Normal put works")

	-- Test 12.3: Blocked key should still get response but not be stored
	res = c:put { key = "/blocked", value = "should_not_store" }
	testaux.assertneq(res, nil, "Test 12.2: Blocked put returns response")

	-- Test 12.4: Verify blocked key was not stored
	local storage = server:get_storage()
	local stored = storage.storage["/blocked"]
	testaux.asserteq(stored, nil, "Test 12.3: Blocked key not in storage")

	-- Test 12.5: Override Lease handler to simulate lease failure
	server:set_lease_handler(function(method, req, srv)
		if method == "LeaseGrant" and req.TTL == 999 then
			return {
				header = srv.storage:header(),
				ID = 0,
				TTL = 0,
				error = "simulated failure",
			}
		end
		return nil
	end)

	res = c:grant { TTL = 999 }
	testaux.assertneq(res, nil, "Test 12.4: Failed lease grant returns response")
	testaux.asserteq(res.error, "simulated failure", "Test 12.5: Error message propagated")

	c:close()

	testaux.success("Test 12: Custom handler override passed")
end)

testaux.case("Test 13: Watch with filters", function()
	reset_server()
	local c = create_client()
	assert(c:watch {key = "/filter/test", filter_put = true})
	local w = assert(c:watch {key = "/prevkv/test", filter_delete = true, prev_kv = true})
	local requests = server:get_watch_requests()
	testaux.asserteq(requests[1].filters, {"NOPUT"}, "Test 13.1: Ask the server to skip puts")
	testaux.asserteq(requests[2].prev_kv, true, "Test 13.2: Request the previous value")
	testaux.asserteq(requests[2].filters, {"NODELETE"}, "Test 13.3: Ask the server to skip deletes")
	assert(c:put {key = "/prevkv/test", value = "new"})
	local res = assert(read_watch(w))
	testaux.asserteq(res.events[1].kv.value, "new", "Test 13.4: Receive puts")
	c:close()
end)

testaux.case("Test 13.5: Ignore raw watch filters", function()
	reset_server()
	local c = create_client()
	local opts = {key = "/raw", filters = {"INVALID"}}
	assert(c:watch(opts))
	testaux.asserteq(server:get_watch_requests()[1].filters, {}, "Test 13.5: Send no filters")
	testaux.asserteq(opts.filters, {"INVALID"}, "Test 13.5: Leave the caller's options unchanged")
	c:close()
end)

testaux.case("Test 13.6: Only enabled watch filters reach the server", function()
	reset_server()
	local c = create_client()
	assert(c:watch {key = "/none", NOPUT = true, NODELETE = true})
	assert(c:watch {key = "/both", filter_put = true, filter_delete = true})
	assert(c:watch {key = "/off", filter_put = false, filter_delete = false})
	local requests = server:get_watch_requests()
	testaux.asserteq(requests[1].filters, {}, "Test 13.6: Ignore unknown options")
	testaux.asserteq(requests[2].filters, {"NOPUT", "NODELETE"}, "Test 13.6: Skip both event types")
	testaux.asserteq(requests[3].filters, {}, "Test 13.6: Keep both event types")
	c:close()
end)

-- Test 14: Compact operation
testaux.case("Test 14: Compact operation", function()
	print("-----Test 14: Compact operation-----")
	reset_server()

	local c = create_client()

	-- Test 14.1: Create some history
	local res = c:put { key = "/compact/test", value = "v1" }
	local rev1 = res.header.revision
	c:put { key = "/compact/test", value = "v2" }
	c:put { key = "/compact/test", value = "v3" }
	local res3 = c:put { key = "/compact/test", value = "v4" }
	local rev3 = res3.header.revision

	-- Test 14.2: Compact to revision
	res = c:compact { revision = rev1 }
	testaux.assertneq(res, nil, "Test 14.1: Compact operation succeeds")

	-- Test 14.3: Current value still accessible
	res = c:get { key = "/compact/test" }
	testaux.asserteq(res.kvs[1].value, "v4", "Test 14.2: Current value still accessible after compact")

	c:close()

	testaux.success("Test 14: Compact operation passed")
end)

-- Test 15: Server reset simulation
testaux.case("Test 15: Server reset", function()
	print("-----Test 15: Server reset-----")
	reset_server()

	local c = create_client()

	-- Test 15.1: Put some data
	c:put { key = "/restart/test", value = "before_reset" }
	local res = c:get { key = "/restart/test" }
	testaux.asserteq(res.count, 1, "Test 15.1: Data exists before reset")

	-- Test 15.2: Reset server (clears all data)
	reset_server()

	-- Test 15.3: Old data is gone after reset
	res = c:get { key = "/restart/test" }
	testaux.asserteq(res.count, 0, "Test 15.2: Data cleared after reset")

	-- Test 15.4: New operations work
	res = c:put { key = "/restart/new", value = "after_reset" }
	testaux.assertneq(res, nil, "Test 15.3: Operations work after reset")

	c:close()

	testaux.success("Test 15: Server reset passed")
end)

-- Test 16: Watch stream reconnection and revision tracking
testaux.case("Test 16: Watch stream reconnection", function()
	print("-----Test 16: Watch stream reconnection-----")
	reset_server()

	local c = create_client()

	-- Test 16.1: Create watcher and check initial start_revision
	server:clear_watch_requests()
	local watcher = c:watch { key = "/reconnect/test" }

	local watch_reqs = server:get_watch_requests()
	testaux.asserteq(#watch_reqs, 1, "Test 16.1: One watch request sent")
	local initial_start_rev = watch_reqs[1].start_revision
	-- Initial watch should have start_revision = 0 or nil (current revision + 1)
	print(string.format("Test 16.2: Initial start_revision = %s", tostring(initial_start_rev)))

	-- Test 16.2: Receive events and track revision
	assert(c:put { key = "/reconnect/test", value = "v1" })
	assert(c:put { key = "/reconnect/test", value = "v2" })
	assert(c:put { key = "/reconnect/test", value = "v3" })

	local res1 = watcher:read()
	testaux.assertneq(res1, nil, "Test 16.3: Receive first event")
	testaux.asserteq(res1.events[1].kv.value, "v1", "Test 16.4: First event value is v1")

	local res2 = watcher:read()
	testaux.asserteq(res2.events[1].kv.value, "v2", "Test 16.5: Second event value is v2")

	local res3 = watcher:read()
	testaux.asserteq(res3.events[1].kv.value, "v3", "Test 16.6: Third event value is v3")
	local last_mod_revision = res3.events[1].kv.mod_revision

	-- Test 16.3: Simulate stream disconnection by closing all streams
	local watchco = assert(c.watchco)
	server:clear_watch_requests()  -- Clear previous requests to track reconnect
	server:close_all_streams()
	server:wait_watch_created(1)
	assert(c:put { key = "/reconnect/test", value = "v4" })
	-- Read the new event
	local res4 = read_watch(watcher)
	testaux.assertneq(res4, nil, "Test 16.8: Receive event after reconnection")
	testaux.asserteq(res4.events[1].kv.value, "v4", "Test 16.9: Event after reconnect is v4")

	-- Test 16.5: Verify client used correct start_revision on reconnect
	watch_reqs = server:get_watch_requests()
	testaux.assertgt(#watch_reqs, 0, "Test 16.10: Watch reconnect requests recorded")

	local reconnect_req = watch_reqs[#watch_reqs]
	testaux.asserteq(reconnect_req.start_revision, last_mod_revision + 1,
		"Test 16.12: Resume after the last event")
	testaux.asserteq(c.watchco, watchco, "Test 16.13: Keep the watch task across reconnects")

	watcher:cancel()
	c:close()

	testaux.success("Test 16: Watch stream reconnection passed")
end)

-- Test 17: Lease keepalive stream reconnection
testaux.case("Test 17: Lease keepalive stream reconnection", function()
	print("-----Test 17: Lease keepalive stream reconnection-----")
	reset_server()

	local c = create_client()

	-- Test 17.1: Create lease with short TTL and start keepalive
	local res = c:grant { TTL = 3 }  -- 3 seconds TTL
	testaux.assertneq(res, nil, "Test 17.1: Grant lease")
	local lease_id = res.ID

	-- Test 17.2: Start keepalive and verify it sends requests
	server:clear_keepalive_requests()
	c:keepalive(lease_id)
	time.sleep(600)  -- Wait for at least one keepalive cycle

	local ka_reqs = server:get_keepalive_requests()
	local count_before = #ka_reqs
	testaux.assertgt(count_before, 0, "Test 17.2: Keepalive requests sent before disconnect")
	print(string.format("Test 17.3: %d keepalive requests before disconnect", count_before))

	-- Test 17.3: Verify lease is alive
	res = c:ttl { ID = lease_id }
	testaux.assertgt(res.TTL, 0, "Test 17.4: Lease is alive with keepalive")

	-- Test 17.4: Put a key with this lease
	c:put { key = "/lease/reconnect", value = "test", lease = lease_id }
	res = c:get { key = "/lease/reconnect" }
	testaux.asserteq(res.count, 1, "Test 17.5: Key exists with lease")

	-- Test 17.5: Simulate stream disconnection by closing all streams
	print("Simulating keepalive stream disconnection...")
	server:clear_keepalive_requests()  -- Clear to track reconnect requests
	local keepaliveco = assert(c.keepaliveco)
	local oldstream = c.keepstream
	server:close_all_streams()

	-- Test 17.6: Wait for keepalive to reconnect and resume
	time.sleep(1000)  -- Wait for reconnection and several keepalive cycles

	ka_reqs = server:get_keepalive_requests()
	local count_after = #ka_reqs
	testaux.assertgt(count_after, 0, "Test 17.6: Keepalive reconnected and resumed")
	testaux.asserteq(oldstream.h2stream.closed, true, "Test 17.6.1: reconnect releases the old keepalive stream")
	print(string.format("Test 17.7: %d keepalive requests after reconnect", count_after))

	-- Test 17.7: Verify lease is still alive (keepalive is working)
	res = c:ttl { ID = lease_id }
	testaux.assertgt(res.TTL, 0, "Test 17.8: Lease still alive after reconnection")

	-- Test 17.8: Wait longer than original TTL to ensure keepalive keeps it alive
	time.sleep(2000)  -- Total time > 3s TTL

	res = c:ttl { ID = lease_id }
	testaux.assertgt(res.TTL, 0, "Test 17.9: Lease kept alive beyond original TTL")

	-- Test 17.9: Verify key still exists (not expired)
	res = c:get { key = "/lease/reconnect" }
	testaux.asserteq(res.count, 1, "Test 17.10: Key still exists (lease not expired)")

	-- Test 17.10: Check that keepalive continues to send requests
	ka_reqs = server:get_keepalive_requests()
	local final_count = #ka_reqs
	testaux.assertgt(final_count, count_after, "Test 17.11: Keepalive continues after reconnect")
	print(string.format("Test 17.12: Total %d keepalive requests, continuous operation confirmed", final_count))
	testaux.asserteq(c.keepaliveco, keepaliveco, "Test 17.13: Keep the lease task across reconnects")

	c:revoke { ID = lease_id }
	c:close()

	testaux.success("Test 17: Lease keepalive stream reconnection passed")
end)

testaux.case("Test 18: Descending range order for each sort target", function()
	reset_server()
	local c = create_client()

	-- Give each sort target a different order.
	local values = {a = "3", b = "2", c = "1"}
	for _, key in ipairs({"c", "a", "b", "a", "a", "c"}) do
		assert(c:put {key = key, value = values[key]})
	end
	local orders = {
		KEY = {"c", "b", "a"},
		VALUE = {"a", "b", "c"},
		VERSION = {"a", "c", "b"},
		CREATE = {"b", "a", "c"},
		MOD = {"c", "a", "b"},
	}
	for target, expected in pairs(orders) do
		local res = assert(c:get {
			key = "", prefix = true,
			sort_target = target, sort_order = "DESCEND",
		})
		local keys = {}
		for i, kv in ipairs(res.kvs) do
			keys[i] = kv.key
		end
		testaux.asserteq(keys, expected, "Test 18: Sort by " .. target .. " in descending order")
	end
	c:close()
end)

testaux.case("Test 19: Resume a watch before the first event", function()
	reset_server()
	local c = create_client()
	local put = assert(c:put {key = "/seed", value = "old"})
	local latest = assert(c:put {key = "/seed", value = "new"})
	local rev = latest.header.revision
	assert(c:watch {key = "/default"})
	assert(c:watch {key = "/zero", start_revision = 0})
	assert(c:watch {key = "/history", start_revision = put.header.revision})
	testaux.asserteq(#server:get_watch_requests(), 3, "Test 19.1: Wait for all three watches")

	server:clear_watch_requests()
	server:close_all_streams()
	server:wait_watch_created(3)
	local starts = {}
	for _, req in ipairs(server:get_watch_requests()) do
		starts[req.key] = req.start_revision or 0
	end
	c:close()
	testaux.asserteq(starts["/default"], rev, "Test 19.2: Resume at the creation revision")
	testaux.asserteq(starts["/zero"], rev, "Test 19.3: Zero uses the same revision")
	testaux.asserteq(starts["/history"], put.header.revision, "Test 19.4: Keep an explicit revision")
end)

testaux.case("Test 20: Close the client before the server confirms a watch", function()
	reset_server()
	local c = create_client()
	local received = channel.new()
	server:set_watch_handler(function(_, stream)
		server:set_watch_handler(nil)
		assert(stream:read())
		received:push(true)
	end)
	local done = testaux.forkresult(function()
		return c:watch {key = "/pending"}
	end)
	testaux.await(received, "watch request")
	c:close()
	local w, err = testaux.awaitresult(done, "client closed during watch creation")
	testaux.asserteq(w, nil, "Test 20.1: Do not return an unconfirmed watch")
	testaux.asserteq(err, "client closed", "Test 20.2: Wake the waiting caller")
	w, err = c:watch {key = "/closed"}
	testaux.asserteq(w, nil, "Test 20.3: Reject a watch on a closed client")
	testaux.asserteq(err, "client closed", "Test 20.4: Return the close reason")
end)

testaux.case("Test 21: A rejected watch does not block other watches", function()
	reset_server()
	local c = create_client()
	local received, reject = channel.new(), channel.new()
	server:set_watch_handler(function(_, stream, srv)
		server:set_watch_handler(nil)
		local req = assert(stream:read())
		received:push(req.create_request.key)
		testaux.await(reject, "reject the first watch")
		-- etcd does not send the requested watch ID on a permission error.
		stream:write {
			header = srv.storage:header(),
			watch_id = -1,
			created = true,
			canceled = true,
			cancel_reason = "permission denied",
		}
	end)
	local denied = testaux.forkresult(function()
		return c:watch {key = "/denied"}
	end)
	testaux.asserteq(testaux.await(received, "first request"), "/denied", "Test 21: First watch")
	local allowed = testaux.forkresult(function()
		return c:watch {key = "/allowed"}
	end)
	reject:push(true)
	local w, err = testaux.awaitresult(denied, "rejected watch")
	testaux.asserteq(w, nil, "Test 21.1: Do not return a rejected watch")
	testaux.asserteq(err, "permission denied", "Test 21.2: Return the server error")
	w = assert(testaux.awaitresult(allowed, "accepted watch"))
	assert(c:put {key = "/allowed", value = "ok"})
	local res = assert(read_watch(w))
	testaux.asserteq(res.events[1].kv.value, "ok", "Test 21.3: Read the first event")
	c:close()
end)

testaux.case("Test 22: Resume after the last watch progress notification", function()
	reset_server()
	local c = create_client()
	local first = assert(c:put {key = "/other", value = "old"})
	local w = assert(c:watch {
		key = "/quiet", start_revision = first.header.revision, progress_notify = true,
	})
	local latest = assert(c:put {key = "/other", value = "new"})
	local storage = server:get_storage()
	local peer = storage.watchers[w.watchid]
	peer.stream:write {watch_id = w.watchid, header = storage:header()}
	local res = assert(read_watch(w))
	testaux.asserteq(#res.events, 0, "Test 22.1: Deliver the progress notification")
	server:clear_watch_requests()
	server:close_all_streams()
	server:wait_watch_created(1)
	local req = server:get_watch_requests()[1]
	c:close()
	testaux.asserteq(req.start_revision, latest.header.revision + 1,
		"Test 22.2: Skip revisions covered by the progress notification")
end)

testaux.case("Test 23: Retry a watch if the stream closes before the first reply", function()
	reset_server()
	local c = create_client()
	server:set_watch_handler(function(_, stream)
		server:set_watch_handler(nil)
		assert(stream:read())
		return {code = code.UNAVAILABLE, message = "stream lost"}
	end)
	local options = {key = "/retry/", prefix = true}
	local done = testaux.forkresult(function()
		return c:watch(options)
	end)
	local w = assert(testaux.awaitresult(done, "watch confirmed on the new stream"))
	assert(c:put {key = "/retry/key", value = "first"})
	local res = assert(read_watch(w))
	testaux.asserteq(res.events[1].kv.value, "first", "Test 23.1: Read the first event")
	testaux.asserteq(options, {key = "/retry/", prefix = true},
		"Test 23.2: Keep the caller's watch options unchanged")
	c:close()
end)

testaux.case("Test 24: Retry a watch when the response ends during a blocked write", function()
	reset_server()
	local c = create_client()
	local peer, release, finished = channel.new(), channel.new(), channel.new()
	server:set_watch_handler(function(_, stream)
		server:set_watch_handler(nil)
		-- Returning would reset the stream and wake the writer for us.
		peer:push(stream.h2stream)
		testaux.await(release, "release the first watch stream", 10000)
		finished:push(true)
		return {code = code.UNAVAILABLE}
	end)

	-- Do not read the request. Its key alone exceeds the initial HTTP/2 window.
	local key = string.rep("k", 65536)
	local done = testaux.forkresult(function()
		return c:watch {key = key}
	end)
	local stream = testaux.await(peer, "first watch stream")
	local queued = testaux.forkresult(function()
		return c:watch {key = "/queued"}
	end)
	testaux.asserteq(c.watchreqc.queue:size(), 1, "Test 24.1: The second watch waits behind the write")
	assert(stream:closewrite(nil, {["grpc-status"] = code.UNAVAILABLE}))
	assert(testaux.awaitresult(done, "retry the blocked watch"))
	assert(testaux.awaitresult(queued, "retry the queued watch"))
	release:push(true)
	testaux.await(finished, "first watch handler finished")
	c:close()
	testaux.asserteq(#server:get_watch_requests(), 2, "Test 24.2: Retry both watches once")
end)

testaux.case("Test 25: Skip pending requests after the watch stream closes", function()
	reset_server()
	local c = create_client()
	local first = assert(c:watch {key = "/first"})
	local second = assert(c:watch {key = "/second"})
	assert(c:watch {key = "/keep"})
	server:clear_watch_requests()

	local stream = assert(c.watchstream)
	local write = stream.write
	local writes = 0
	function stream:write(req)
		writes = writes + 1
		return write(self, req)
	end
	-- Wake the reader first. The first cancel wakes the writer and the second stays queued.
	stream:close()
	first:cancel()
	second:cancel()
	local _, err = read_watch(first)
	testaux.asserteq(err, "watch canceled", "Test 25.1: Finish the first cancel")
	_, err = read_watch(second)
	testaux.asserteq(err, "watch canceled", "Test 25.2: Finish the queued cancel")
	server:wait_watch_created(1)
	c:close()
	testaux.asserteq(writes, 0, "Test 25.3: Skip writes to the old stream")
	testaux.asserteq(server:get_watch_requests()[1].key, "/keep", "Test 25.4: Resume the active watch")
end)

testaux.case("Test 26: Cancel watches while disconnected", function()
	reset_server()
	local c = create_client()
	local queued = assert(c:watch {key = "/queued"})
	assert(c:put {key = "/queued", value = "before cancel"})
	-- The second create reply follows the event on the same stream.
	local waiting = assert(c:watch {key = "/waiting"})
	local reader = testaux.forkresult(function()
		return waiting:read()
	end)

	local offline, resume = channel.new(), channel.new()
	local watch = c.watch_.Watch
	function c.watch_:Watch()
		self.Watch = watch
		offline:push(true)
		testaux.await(resume, "allow watch reconnect", 10000)
		return watch(self)
	end
	server:clear_watch_requests()
	server:close_all_streams()
	testaux.await(offline, "watch stream disconnected")
	waiting:cancel()
	queued:cancel()
	local res, err = testaux.awaitresult(reader, "cancel the offline reader")
	testaux.asserteq(res, nil, "Test 26.1: Wake the reader before reconnect")
	testaux.asserteq(err, "watch canceled", "Test 26.2: Report local cancellation")
	res = assert(read_watch(queued))
	testaux.asserteq(res.events[1].kv.value, "before cancel", "Test 26.3: Keep queued events")
	res, err = read_watch(queued)
	testaux.asserteq(err, "watch canceled", "Test 26.4: Report cancellation after the last event")

	local done = testaux.forkresult(function()
		return c:watch {key = "/new"}
	end)
	resume:push(true)
	assert(testaux.awaitresult(done, "create a watch after reconnect"))
	c:close()
	testaux.asserteq(#server:get_watch_requests(), 1, "Test 26.5: Do not restore canceled watches")
end)

testaux.case("Test 27: Cancel watches while the first restore request is blocked", function()
	reset_server()
	local c = create_client()
	-- Either watch can be first. Both keys exceed the stream's initial send window.
	local key = string.rep("k", 65536)
	local a = assert(c:watch {key = key})
	local b = assert(c:watch {key = key})
	local ready, resume = channel.new(), channel.new()
	server:set_watch_handler(function()
		server:set_watch_handler(nil)
		ready:push(true)
		testaux.await(resume, "read the first restore request")
	end)
	server:clear_watch_requests()
	server:close_all_streams()
	testaux.await(ready, "new watch stream")
	a:cancel()
	b:cancel()

	-- The first create reply still has to consume its slot before the new one.
	local done = testaux.forkresult(function()
		return c:watch {key = "/new"}
	end)
	resume:push(true)
	local w = assert(testaux.awaitresult(done, "create a watch after both cancels"))
	local requests = server:get_watch_requests()
	testaux.asserteq(#requests, 2, "Test 27.1: Skip the unsent create request")
	testaux.asserteq(requests[2].watch_id, w.watchid, "Test 27.2: Match the next create reply")
	-- The server handles earlier requests on this stream before confirming the new watch.
	testaux.asserteq(server:get_storage().watchers[requests[1].watch_id], nil,
		"Test 27.3: Cancel the watch that reached the server")
	assert(c:put {key = "/new", value = "ok"})
	local res = assert(read_watch(w))
	testaux.asserteq(res.events[1].kv.value, "ok", "Test 27.4: Keep the new watch active")
	c:close()
end)

testaux.case("Test 28: Release watch and keepalive tasks on exit", function()
	reset_server()
	local c = create_client()
	local lease = assert(c:grant {TTL = 60})
	assert(c:watch {key = "/close"})
	-- Close while the watch task is waiting and the keepalive task is still queued.
	c:keepalive(lease.ID)
	local watchco, keepaliveco = assert(c.watchco), assert(c.keepaliveco)
	local watchdone, leasedone = channel.new(), channel.new()
	task.hook(nil, function(co)
		if co == watchco then
			watchdone:push(true)
		elseif co == keepaliveco then
			leasedone:push(true)
		end
	end)
	c:close()
	testaux.await(watchdone, "watch task exit")
	testaux.await(leasedone, "keepalive task exit")
	task.hook()
	testaux.asserteq(c.watchco, nil, "Test 28.1: Release the watch task")
	testaux.asserteq(c.keepaliveco, nil, "Test 28.2: Release the keepalive task")
	c:keepalive(lease.ID + 1)
	testaux.asserteq(c.keepaliveco, nil, "Test 28.3: Do not restart keepalive after close")
end)

testaux.case("Test 29: Close a watch stream that arrives after client shutdown", function()
	reset_server()
	local c = create_client()
	local accepted, closed = channel.new(), channel.new()
	server:set_watch_handler(function(_, stream)
		server:set_watch_handler(nil)
		accepted:push(true)
		closed:push({request = stream:read()})
		return {code = code.OK}
	end)
	local watch = c.watch_.Watch
	local stream
	function c.watch_:Watch()
		stream = assert(watch(self))
		-- Wait for this stream to reach the server before the next test installs its handler.
		testaux.await(accepted, "server accepted the late watch stream")
		-- Close before watch_request_task can store the stream in c.watchstream.
		c:close()
		return stream
	end
	local done = testaux.forkresult(function()
		return c:watch {key = "/late"}
	end)
	local w, err = testaux.awaitresult(done, "close during watch setup")
	testaux.asserteq(w, nil, "Test 29.1: Do not start the watch")
	testaux.asserteq(err, "client closed", "Test 29.2: Report the client close")
	testaux.asserteq(stream.h2stream.closed, true, "Test 29.3: Release the late stream")
	testaux.asserteq(c.watchco, nil, "Test 29.4: Release the watch task")
	local peer = testaux.await(closed, "server saw the late watch stream close")
	testaux.asserteq(peer.request, nil, "Test 29.5: Do not send a watch request")
end)

testaux.case("Test 30: Stop all watches when the server rejects the watch stream", function()
	reset_server()
	local c = create_client()
	server:set_watch_handler(function(_, stream, srv)
		server:set_watch_handler(nil)
		local req = assert(stream:read())
		local id = req.create_request.watch_id
		stream:write {header = srv.storage:header(), watch_id = id, created = true}
		stream:write {header = srv.storage:header(), watch_id = id}
		assert(stream:read())
		return {code = code.PERMISSION_DENIED, message = "permission denied"}
	end)
	local active = assert(c:watch {key = "/active", progress_notify = true})
	local pending = testaux.forkresult(function()
		return c:watch {key = "/pending"}
	end)
	local w, err = testaux.awaitresult(pending, "watch stream rejection")
	testaux.asserteq(w, nil, "Test 30.1: Do not retry a rejected stream")
	testaux.asserteq(err, "permission denied", "Test 30.2: Fail the pending watch")
	local res = assert(read_watch(active))
	testaux.asserteq(res.watch_id, active.watchid, "Test 30.3: Keep the queued progress reply")
	res, err = read_watch(active)
	testaux.asserteq(res, nil, "Test 30.4: End the active watch")
	testaux.asserteq(err, "permission denied", "Test 30.5: Report the same stream error")
	testaux.asserteq(c.watchco, nil, "Test 30.6: Stop reconnecting after rejection")
	local done = testaux.forkresult(function()
		return c:watch {key = "/new"}
	end)
	assert(testaux.awaitresult(done, "start a new watch after rejection"))
	c:close()
	testaux.asserteq(#server:get_watch_requests(), 1, "Test 30.7: Only send the new watch")
end)

testaux.case("Test 31: Reuse the same sorted range request", function()
	reset_server()
	local c = create_client()
	assert(c:put {key = "/sort/a", value = "1"})
	assert(c:put {key = "/sort/b", value = "2"})
	local req = {
		key = "/sort/", prefix = true, sort_target = "VALUE", sort_order = "DESCEND", limit = 1,
	}
	local first = assert(c:get(req))
	local second = assert(c:get(req))
	c:close()
	testaux.asserteq(first.kvs[1].key, "/sort/b", "Test 31.1: Read the largest value first")
	testaux.asserteq(second.kvs[1].key, "/sort/b", "Test 31.2: Keep the sort order on reuse")
	testaux.asserteq(req, {
		key = "/sort/", prefix = true, sort_target = "VALUE", sort_order = "DESCEND", limit = 1,
	}, "Test 31.3: Keep the caller's range options unchanged")
end)

testaux.case("Test 32: Close a keepalive stream that arrives after client shutdown", function()
	reset_server()
	local c = create_client()
	local lease = assert(c:grant {TTL = 60})
	local opened = channel.new()
	local keepalive = c.lease.LeaseKeepAlive
	function c.lease:LeaseKeepAlive()
		local stream = assert(keepalive(self))
		-- close() cannot see the stream until LeaseKeepAlive() returns.
		c:close()
		opened:push(stream)
		return stream
	end
	c:keepalive(lease.ID)
	local stream = testaux.await(opened, "late keepalive stream")
	testaux.asserteq(stream.h2stream.closed, true, "Test 32.1: Release the late stream")
	testaux.asserteq(c.keepstream, nil, "Test 32.2: Do not install the stream")
	testaux.asserteq(c.keepaliveco, nil, "Test 32.3: Release the keepalive task")
end)

testaux.case("Test 33: Reject a watch while the first write is blocked", function()
	reset_server()
	local c = create_client()
	server:set_watch_handler(function()
		server:set_watch_handler(nil)
		-- Reject the stream without reading the request or increasing the send window.
		return {code = code.UNAUTHENTICATED}
	end)
	local done = testaux.forkresult(function()
		local w, err = c:watch {key = string.rep("k", 65536)}
		testaux.asserteq(w, nil, "Test 33.1: Stop the blocked write")
		testaux.asserteq(err, "UNAUTHENTICATED", "Test 33.2: Use the status when there is no message")
		-- The old writer may still be waking up when this watch starts.
		return c:watch {key = "/new"}
	end)
	local w = assert(testaux.awaitresult(done, "watch immediately after rejection"))
	local requests = server:get_watch_requests()
	c:close()
	testaux.asserteq(#requests, 1, "Test 33.3: Do not replay the rejected watch")
	testaux.asserteq(requests[1].watch_id, w.watchid, "Test 33.4: Send the new request")
end)

testaux.case("Test 34: Read and delete all keys with an empty start key", function()
	reset_server()
	local c = create_client()
	assert(c:put {key = "\0", value = "first"})
	assert(c:put {key = "a", value = "second"})
	assert(c:put {key = "b", value = "third"})
	assert(c:put {key = "c", value = "last"})
	local all = assert(c:get {key = "", fromkey = true})
	local tail = assert(c:delete {key = "b", fromkey = true})
	local rest = assert(c:delete {key = "", fromkey = true})
	c:close()
	testaux.asserteq(all.count, 4, "Test 34.1: Read all keys, including the NUL key")
	testaux.asserteq(tail.deleted, 2, "Test 34.2: Delete b and c from a nonempty start key")
	testaux.asserteq(rest.deleted, 2, "Test 34.3: Delete all remaining keys")
end)

testaux.case("Test 35: Reject conflicting range options before sending a request", function()
	reset_server()
	local c = create_client()
	local calls = 0
	local function count_request()
		calls = calls + 1
		return {}
	end
	c.kv.Range = count_request
	c.kv.DeleteRange = count_request
	local next_id = c.watchidx
	local cases = {
		{key = "a", prefix = true, fromkey = true},
		{key = "a", prefix = true, range_end = "ab"},
		{key = "", fromkey = true, range_end = "b"},
		{key = "a", prefix = true, range_end = ""},
		{key = "a", fromkey = true, range_end = "\0"},
		{key = "a", prefix = true, fromkey = true, range_end = "ab"},
	}
	for i, opts in ipairs(cases) do
		for _, op in ipairs({"get", "watch", "delete"}) do
			local ok, err = pcall(c[op], c, opts)
			local label = "Test 35." .. i .. ": " .. op .. "() rejects conflicting options"
			testaux.asserteq(ok, false, label)
			testaux.assertcontains(err, "prefix, fromkey and range_end", label)
		end
	end
	c:close()
	testaux.asserteq(calls, 0, "Test 35.7: Send no range or delete request")
	testaux.asserteq(c.watchidx, next_id, "Test 35.8: Allocate no watch ID")
end)

testaux.case("Test 36: Read and delete an explicit range with both flags disabled", function()
	reset_server()
	local c = create_client()
	for _, key in ipairs({"a", "aa", "ab", "b"}) do
		assert(c:put {key = key, value = "v"})
	end
	local opts = {key = "a", prefix = false, fromkey = false, range_end = "ab"}
	local found = assert(c:get(opts))
	local removed = assert(c:delete(opts))
	testaux.asserteq({found.count, removed.deleted}, {2, 2}, "Test 36.1: Read and delete a and aa")
	testaux.asserteq(assert(c:get {key = "ab"}).count, 1, "Test 36.2: Keep the exclusive upper bound")
	testaux.asserteq(assert(c:get {key = "b"}).count, 1, "Test 36.3: Keep the next prefix")
	testaux.asserteq(opts, {key = "a", prefix = false, fromkey = false, range_end = "ab"},
		"Test 36.4: Leave the caller's options unchanged")
	c:close()
end)

testaux.case("Test 37: Reusing delete options must not reuse an old range", function()
	reset_server()
	local c = create_client()
	local opts = {key = "a", fromkey = true}
	assert(c:delete(opts))
	assert(c:put {key = "a", value = "first"})
	assert(c:put {key = "b", value = "next"})
	opts.fromkey = false
	local removed = assert(c:delete(opts))
	testaux.asserteq(removed.deleted, 1, "Test 37.1: Delete a single key after disabling fromkey")
	testaux.asserteq(assert(c:get {key = "b"}).count, 1, "Test 37.2: Keep the next key")
	c:close()
end)

testaux.case("Test 38: A missing key must not delete every key", function()
	reset_server()
	local c = create_client()
	assert(c:put {key = "keep", value = "v"})
	testaux.assert_error(function()
		c:delete {prefix = true}
	end, "Test 38.1: Reject a missing delete key")
	local kept = assert(c:get {key = "keep"})
	c:close()
	testaux.asserteq(kept.count, 1, "Test 38.2: Leave the key intact")
end)

server:stop()

print("")
print("=== All Etcd Fake Server Tests Completed ===")
