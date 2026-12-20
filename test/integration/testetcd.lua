local waitgroup = require "silly.sync.waitgroup"
local channel = require "silly.sync.channel"
local etcd = require "silly.store.etcd"
local testaux = require "test.testaux"

-- The compaction test changes the history of the entire cluster.
local ETCD_ENDPOINT = assert(os.getenv("SILLY_ETCD_TEST_ADDR"), "Run sh test/integration/run.sh etcd")

local function newclient()
	-- Return the first server error, including errors from old revisions and leases.
	return assert(etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
		retry = 1,
		retry_sleep = 0,
	})
end

local function start_read(watcher)
	return testaux.forkresult(function()
		return watcher:read()
	end)
end

local function read_watch(watcher)
	return testaux.awaitresult(start_read(watcher), "etcd watch response")
end

-- Test 1: Basic connection and CRUD operations
testaux.case("Test 1: Basic CRUD operations", function()
	print("-----Test 1: Basic CRUD operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
		retry = 3,
		retry_sleep = 100,
	}
	testaux.assertneq(c, nil, "Test 1.1: Connect to etcd")

	-- Test 1.2: Put a key
	local res, err = c:put {
		key = "/test/key1",
		value = "value1",
	}
	testaux.assertneq(res, nil, "Test 1.2: Put key1")
	testaux.assertneq(res.header, nil, "Test 1.3: Put response has header")

	-- Test 1.4: Get the key
	res, err = c:get {
		key = "/test/key1",
	}
	testaux.assertneq(res, nil, "Test 1.4: Get key1")
	testaux.assertneq(res.kvs, nil, "Test 1.5: Get response has kvs")
	testaux.asserteq(#res.kvs, 1, "Test 1.6: Get returns one key")
	testaux.asserteq(res.kvs[1].key, "/test/key1", "Test 1.7: Key matches")
	testaux.asserteq(res.kvs[1].value, "value1", "Test 1.8: Value matches")

	-- Test 1.9: Update with prev_kv
	res, err = c:put {
		key = "/test/key1",
		value = "value2",
		prev_kv = true,
	}
	testaux.assertneq(res, nil, "Test 1.9: Update key1")
	testaux.assertneq(res.prev_kv, nil, "Test 1.10: Update returns prev_kv")
	testaux.asserteq(res.prev_kv.value, "value1", "Test 1.11: Previous value matches")

	-- Test 1.12: Delete the key
	res, err = c:delete {
		key = "/test/key1",
		prev_kv = true,
	}
	testaux.assertneq(res, nil, "Test 1.12: Delete key1")
	testaux.asserteq(res.deleted, 1, "Test 1.13: One key deleted")
	testaux.assertneq(res.prev_kvs, nil, "Test 1.14: Delete returns prev_kvs")
	testaux.asserteq(res.prev_kvs[1].value, "value2", "Test 1.15: Deleted value matches")

	-- Test 1.16: Get non-existent key
	res, err = c:get {
		key = "/test/key1",
	}
	testaux.assertneq(res, nil, "Test 1.16: Get deleted key returns empty")
	testaux.asserteq(res.count, 0, "Test 1.17: Get returns zero count")

	c:close()
	testaux.success("Test 1: Basic CRUD operations passed")
end)

-- Test 2: Prefix operations
testaux.case("Test 2: Prefix operations", function()
	print("-----Test 2: Prefix operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 2.1: Connect to etcd")

	-- Test 2.2: Put multiple keys with same prefix
	c:put { key = "/test/prefix/a", value = "value_a" }
	c:put { key = "/test/prefix/b", value = "value_b" }
	c:put { key = "/test/prefix/c", value = "value_c" }
	c:put { key = "/test/other", value = "value_other" }

	-- Test 2.3: Get with prefix
	local res, err = c:get {
		key = "/test/prefix/",
		prefix = true,
	}
	testaux.assertneq(res, nil, "Test 2.3: Get with prefix")
	testaux.asserteq(res.count, 3, "Test 2.4: Returns 3 keys")

	-- Test 2.5: Get with prefix and limit
	res, err = c:get {
		key = "/test/prefix/",
		prefix = true,
		limit = 2,
	}
	testaux.assertneq(res, nil, "Test 2.5: Get with prefix and limit")
	testaux.asserteq(#res.kvs, 2, "Test 2.6: Returns 2 keys")
	testaux.asserteq(res.more, true, "Test 2.7: Indicates more keys available")

	-- Test 2.8: Delete with prefix
	res, err = c:delete {
		key = "/test/prefix/",
		prefix = true,
	}
	testaux.assertneq(res, nil, "Test 2.8: Delete with prefix")
	testaux.asserteq(res.deleted, 3, "Test 2.9: Deleted 3 keys")

	-- Cleanup
	c:delete { key = "/test/other" }
	c:close()
	testaux.success("Test 2: Prefix operations passed")
end)

-- Test 3: Lease operations
testaux.case("Test 3: Lease operations", function()
	print("-----Test 3: Lease operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 3.1: Connect to etcd")

	-- Test 3.2: Grant a lease
	local res, err = c:grant {
		TTL = 10,  -- 10 seconds
	}
	testaux.assertneq(res, nil, "Test 3.2: Grant lease")
	testaux.assertneq(res.ID, nil, "Test 3.3: Lease has ID")
	testaux.asserteq(res.TTL, 10, "Test 3.4: Lease TTL is 10")

	local lease_id = res.ID

	-- Test 3.5: Put with lease
	res, err = c:put {
		key = "/test/lease_key",
		value = "lease_value",
		lease = lease_id,
	}
	testaux.assertneq(res, nil, "Test 3.5: Put key with lease")

	-- Test 3.6: TTL query
	res, err = c:ttl {
		ID = lease_id,
		keys = true,
	}
	testaux.assertneq(res, nil, "Test 3.6: Query lease TTL")
	testaux.asserteq(res.ID, lease_id, "Test 3.7: TTL response ID matches")
	testaux.assertneq(res.keys, nil, "Test 3.8: TTL returns attached keys")
	testaux.asserteq(#res.keys, 1, "Test 3.9: One key attached")
	testaux.asserteq(res.keys[1], "/test/lease_key", "Test 3.10: Attached key matches")

	-- Test 3.11: Keepalive
	c:keepalive(lease_id)

	res, err = c:ttl {
		ID = lease_id,
	}
	testaux.assertneq(res, nil, "Test 3.11: TTL after keepalive")
	testaux.assertgt(res.TTL, 0, "Test 3.12: TTL is still positive after keepalive")

	-- Test 3.13: Revoke lease
	res, err = c:revoke {
		ID = lease_id,
	}
	testaux.assertneq(res, nil, "Test 3.13: Revoke lease")

	-- Test 3.14: Key should be deleted after revoke
	res, err = c:get {
		key = "/test/lease_key",
	}
	testaux.assertneq(res, nil, "Test 3.14: Get key after lease revoked")
	testaux.asserteq(res.count, 0, "Test 3.15: Key deleted with lease")

	c:close()
	testaux.success("Test 3: Lease operations passed")
end)

-- Test 4: Watch operations
testaux.case("Test 4: Watch operations", function()
	print("-----Test 4: Watch operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 4.1: Connect to etcd")

	assert(c:delete { key = "/test/watch/", prefix = true })

	-- Test 4.2: Watch a key
	local watcher, err = c:watch {
		key = "/test/watch/key1",
	}
	testaux.assertneq(watcher, nil, "Test 4.2: Create watcher")

	-- Test 4.3: Put a key
	assert(c:put { key = "/test/watch/key1", value = "watched_value" })

	-- Test 4.4: Receive watch event
	local watch_res, watch_err = read_watch(watcher)
	testaux.assertneq(watch_res, nil, "Test 4.4: Receive watch event")
	testaux.assertneq(watch_res.events, nil, "Test 4.5: Watch response has events")
	testaux.asserteq(#watch_res.events, 1, "Test 4.6: One event received")
	testaux.asserteq(watch_res.events[1].kv.key, "/test/watch/key1", "Test 4.7: Event key matches")
	testaux.asserteq(watch_res.events[1].kv.value, "watched_value", "Test 4.8: Event value matches")

	watcher:cancel()

	-- Test 4.9: Watch with prefix
	local watcher2, err = c:watch {
		key = "/test/watch/",
		prefix = true,
	}
	testaux.assertneq(watcher2, nil, "Test 4.9: Create prefix watcher")

	-- Write the next key after the first reply so etcd cannot batch the events.
	assert(c:put { key = "/test/watch/a", value = "a" })

	-- Test 4.11: Receive first event
	watch_res, watch_err = read_watch(watcher2)
	testaux.assertneq(watch_res, nil, "Test 4.11: Receive first prefix event")
	testaux.asserteq(#watch_res.events, 1, "Test 4.12: One event in first response")

	-- Test 4.13: Receive second event
	assert(c:put { key = "/test/watch/b", value = "b" })
	watch_res, watch_err = read_watch(watcher2)
	testaux.assertneq(watch_res, nil, "Test 4.13: Receive second prefix event")
	testaux.asserteq(#watch_res.events, 1, "Test 4.14: One event in second response")
	watcher2:cancel()

	-- Cleanup
	c:delete { key = "/test/watch/", prefix = true }
	c:close()
	testaux.success("Test 4: Watch operations passed")
end)

-- Test 5: Concurrent operations
testaux.case("Test 5: Concurrent operations", function()
	print("-----Test 5: Concurrent operations (100 concurrent puts)-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 5.1: Connect to etcd")

	-- Cleanup first
	c:delete { key = "/test/concurrent/", prefix = true }

	local wg = waitgroup.new()
	local success_count = 0
	local concurrent_count = 100

	-- Test 5.2: Concurrent puts
	for i = 1, concurrent_count do
		wg:fork(function()
			local key = string.format("/test/concurrent/key_%d", i)
			local value = string.format("value_%d", i)
			local res, err = c:put {
				key = key,
				value = value,
			}
			if res then
				success_count = success_count + 1
			end
		end)
	end

	wg:wait()
	testaux.asserteq(success_count, concurrent_count, "Test 5.2: All concurrent puts succeeded")

	-- Test 5.3: Verify all keys exist
	local res, err = c:get {
		key = "/test/concurrent/",
		prefix = true,
	}
	testaux.assertneq(res, nil, "Test 5.3: Get all concurrent keys")
	testaux.asserteq(res.count, concurrent_count, "Test 5.4: All keys retrieved")

	-- Cleanup
	c:delete { key = "/test/concurrent/", prefix = true }
	c:close()
	testaux.success("Test 5: Concurrent operations passed")
end)

-- Test 6: Multiple leases with keepalive
testaux.case("Test 6: Multiple leases with keepalive", function()
	print("-----Test 6: Multiple leases with keepalive-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 6.1: Connect to etcd")

	-- Test 6.2: Grant multiple leases
	local lease1 = c:grant { TTL = 5 }
	local lease2 = c:grant { TTL = 5 }
	local lease3 = c:grant { TTL = 5 }

	testaux.assertneq(lease1, nil, "Test 6.2: Grant lease1")
	testaux.assertneq(lease2, nil, "Test 6.3: Grant lease2")
	testaux.assertneq(lease3, nil, "Test 6.4: Grant lease3")

	-- Test 6.5: Start keepalive for all leases
	c:keepalive(lease1.ID)
	c:keepalive(lease2.ID)
	c:keepalive(lease3.ID)

	-- All three leases must outlive their original TTL.
	testaux.elapse((lease1.TTL + 1) * 1000)

	local ttl1 = c:ttl { ID = lease1.ID }
	local ttl2 = c:ttl { ID = lease2.ID }
	local ttl3 = c:ttl { ID = lease3.ID }

	testaux.assertneq(ttl1, nil, "Test 6.6: TTL1 query succeeded")
	testaux.assertneq(ttl2, nil, "Test 6.7: TTL2 query succeeded")
	testaux.assertneq(ttl3, nil, "Test 6.8: TTL3 query succeeded")
	testaux.assertgt(ttl1.TTL, 0, "Test 6.9: Lease1 still alive")
	testaux.assertgt(ttl2.TTL, 0, "Test 6.10: Lease2 still alive")
	testaux.assertgt(ttl3.TTL, 0, "Test 6.11: Lease3 still alive")

	-- Cleanup
	c:revoke { ID = lease1.ID }
	c:revoke { ID = lease2.ID }
	c:revoke { ID = lease3.ID }
	c:close()
	testaux.success("Test 6: Multiple leases with keepalive passed")
end)

-- Test 7: Watch with delete events
testaux.case("Test 7: Watch with delete events", function()
	print("-----Test 7: Watch with delete events-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 7.1: Connect to etcd")

	-- Put initial key
	local put = assert(c:put { key = "/test/watch_delete", value = "initial" })

	-- Test 7.2: Create watcher
	local watcher, err = c:watch {
		key = "/test/watch_delete",
		start_revision = put.header.revision + 1,
	}
	testaux.assertneq(watcher, nil, "Test 7.2: Create watcher")

	-- Test 7.3: Update key
	assert(c:put { key = "/test/watch_delete", value = "updated" })

	-- Test 7.4: Receive put event
	local res1 = read_watch(watcher)
	testaux.assertneq(res1, nil, "Test 7.4: Receive put event")
	testaux.asserteq(res1.events[1].type, "PUT", "Test 7.5: Event type is PUT")
	testaux.asserteq(res1.events[1].kv.value, "updated", "Test 7.6: Updated value matches")

	-- Test 7.7: Receive delete event
	assert(c:delete { key = "/test/watch_delete" })
	local res2 = read_watch(watcher)
	testaux.assertneq(res2, nil, "Test 7.7: Receive delete event")
	testaux.asserteq(res2.events[1].type, "DELETE", "Test 7.8: Event type is DELETE")

	watcher:cancel()
	c:close()
	testaux.success("Test 7: Watch with delete events passed")
end)

-- Test 8: Compact operation
testaux.case("Test 8: Compact operation", function()
	print("-----Test 8: Compact operation-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 8.1: Connect to etcd")

	-- Test 8.2: Put some keys to create history
	local res1 = c:put { key = "/test/compact", value = "v1" }
	local revision1 = res1.header.revision

	c:put { key = "/test/compact", value = "v2" }
	local res3 = c:put { key = "/test/compact", value = "v3" }
	local revision3 = res3.header.revision

	testaux.assertneq(revision1, nil, "Test 8.2: Got revision1")
	testaux.assertneq(revision3, nil, "Test 8.3: Got revision3")

	-- Test 8.4: Compact to revision1
	local compact_res, compact_err = c:compact {
		revision = revision1,
	}
	testaux.assertneq(compact_res, nil, "Test 8.4: Compact succeeded")

	-- Test 8.5: Current value should still be accessible
	local res = c:get { key = "/test/compact" }
	testaux.assertneq(res, nil, "Test 8.5: Get after compact")
	testaux.asserteq(res.kvs[1].value, "v3", "Test 8.6: Current value is v3")

	-- Cleanup
	c:delete { key = "/test/compact" }
	c:close()
	testaux.success("Test 8: Compact operation passed")
end)

-- Test 9: Sorting operations
testaux.case("Test 9: Sorting operations", function()
	print("-----Test 9: Sorting operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 9.1: Connect to etcd")

	-- Cleanup and create test data
	c:delete { key = "/test/sort/", prefix = true }

	c:put { key = "/test/sort/c", value = "3" }
	c:put { key = "/test/sort/a", value = "1" }
	c:put { key = "/test/sort/b", value = "2" }

	-- Test 9.2: Sort by key ascending (default)
	local res = c:get {
		key = "/test/sort/",
		prefix = true,
		sort_target = "KEY",
		sort_order = "ASCEND",
	}
	testaux.assertneq(res, nil, "Test 9.2: Get with sort")
	testaux.asserteq(res.kvs[1].key, "/test/sort/a", "Test 9.3: First key is 'a'")
	testaux.asserteq(res.kvs[2].key, "/test/sort/b", "Test 9.4: Second key is 'b'")
	testaux.asserteq(res.kvs[3].key, "/test/sort/c", "Test 9.5: Third key is 'c'")

	-- Test 9.6: Sort by key descending
	res = c:get {
		key = "/test/sort/",
		prefix = true,
		sort_target = "KEY",
		sort_order = "DESCEND",
	}
	testaux.assertneq(res, nil, "Test 9.6: Get with descending sort")
	testaux.asserteq(res.kvs[1].key, "/test/sort/c", "Test 9.7: First key is 'c'")
	testaux.asserteq(res.kvs[3].key, "/test/sort/a", "Test 9.8: Last key is 'a'")

	-- Each key now has a different version. The last write also changes the largest value.
	assert(c:put {key = "/test/sort/c", value = "5"})
	assert(c:put {key = "/test/sort/c", value = "6"})
	assert(c:put {key = "/test/sort/a", value = "7"})
	local first = {VALUE = "a", VERSION = "c", CREATE = "b", MOD = "a"}
	for target, key in pairs(first) do
		local req = {
			key = "/test/sort/",
			prefix = true,
			sort_target = target,
			sort_order = "DESCEND",
			limit = 1,
		}
		local page = assert(c:get(req))
		testaux.asserteq(#page.kvs, 1, "Test 9.9: One result per page")
		testaux.asserteq(page.kvs[1].key, "/test/sort/" .. key,
			"Test 9.10: Sort by " .. target .. " before applying the limit")
		local again = assert(c:get(req))
		testaux.asserteq(again.kvs[1].key, page.kvs[1].key,
			"Test 9.11: Keep the sort order when reusing the " .. target .. " query")
	end

	-- Cleanup
	c:delete { key = "/test/sort/", prefix = true }
	c:close()
	testaux.success("Test 9: Sorting operations passed")
end)

-- Test 10: Client close and cleanup
testaux.case("Test 10: Client close and cleanup", function()
	print("-----Test 10: Client close and cleanup-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 10.1: Connect to etcd")

	-- Create some watchers
	local w1 = c:watch { key = "/test/close/1" }
	local w2 = c:watch { key = "/test/close/2" }

	testaux.assertneq(w1, nil, "Test 10.2: Watcher1 created")
	testaux.assertneq(w2, nil, "Test 10.3: Watcher2 created")

	-- Create some leases
	local l1 = c:grant { TTL = 60 }
	testaux.assertneq(l1, nil, "Test 10.4: Lease created")
	c:keepalive(l1.ID)

	-- Test 10.5: Close client
	c:close()

	-- Test 10.6: Watcher read should fail after close
	local res, err = read_watch(w1)
	testaux.asserteq(res, nil, "Test 10.6: Watcher read fails after close")
	testaux.asserteq(err, "client closed", "Test 10.7: Watcher reports the client close")

	testaux.success("Test 10: Client close and cleanup passed")
end)

-- Test 11: Keepalive edge cases
testaux.case("Test 11: Keepalive edge cases", function()
	print("-----Test 11: Keepalive edge cases-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 11.1: Connect to etcd")

	-- Test 11.2: Keepalive on valid lease
	local res = c:grant { TTL = 5 }
	local lease_id = res.ID
	c:keepalive(lease_id)

	res = c:ttl { ID = lease_id }
	testaux.assertneq(res, nil, "Test 11.2: Keepalive on valid lease")
	testaux.assertgt(res.TTL, 0, "Test 11.3: Lease is still alive after keepalive")

	-- Test 11.4: Keepalive on same lease twice (idempotent)
	c:keepalive(lease_id)
	c:keepalive(lease_id)
	res = c:ttl { ID = lease_id }
	testaux.assertgt(res.TTL, 0, "Test 11.4: Double keepalive is idempotent")

	-- Test 11.5: Keepalive on multiple leases
	local lease2 = c:grant { TTL = 5 }
	local lease3 = c:grant { TTL = 5 }
	c:keepalive(lease2.ID)
	c:keepalive(lease3.ID)

	res = c:ttl { ID = lease2.ID }
	testaux.assertgt(res.TTL, 0, "Test 11.5: Multiple keepalives work")

	-- Cleanup
	c:revoke { ID = lease_id }
	c:revoke { ID = lease2.ID }
	c:revoke { ID = lease3.ID }
	c:close()

	testaux.success("Test 11: Keepalive edge cases passed")
end)

-- Test 12: Watch cancel edge cases
testaux.case("Test 12: Watch cancel edge cases", function()
	print("-----Test 12: Watch cancel edge cases-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 12.1: Connect to etcd")

	-- Cleanup first
	c:delete { key = "/test/cancel/", prefix = true }

	-- Test 12.2: Cancel watcher, then verify read fails
	local w = c:watch { key = "/test/cancel/key1" }
	w:cancel()

	local res, err = read_watch(w)
	testaux.asserteq(res, nil, "Test 12.2: Read after cancel returns nil")
	testaux.asserteq(err, "watch canceled", "Test 12.3: Read after cancel returns error")

	-- Test 12.4: Double cancel (idempotent)
	local w2 = c:watch { key = "/test/cancel/key2" }
	w2:cancel()
	w2:cancel()  -- Should not error
	testaux.success("Test 12.4: Double cancel is safe")

	-- Test 12.5: Cancel during active watch
	local w3 = assert(c:watch { key = "/test/cancel/key3" })
	local done = start_read(w3)
	w3:cancel()
	local result, err = testaux.awaitresult(done, "watch reader canceled")
	testaux.asserteq(result, nil, "Test 12.5: Cancel wakes the reader")
	testaux.asserteq(err, "watch canceled", "Test 12.6: Reader reports cancellation")

	c:close()

	testaux.success("Test 12: Watch cancel edge cases passed")
end)

-- Test 13: Concurrent watchers
testaux.case("Test 13: Concurrent watchers", function()
	print("-----Test 13: Concurrent watchers-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 13.1: Connect to etcd")

	-- Cleanup
	local before = assert(c:delete { key = "/test/multiwatch/", prefix = true })

	-- Test 13.2: Create multiple watchers
	local watchers, readers = {}, {}
	for i = 1, 10 do
		local w = assert(c:watch {
			key = "/test/multiwatch/key",
			start_revision = before.header.revision + 1,
		})
		watchers[i] = w
		readers[i] = start_read(w)
	end

	-- Test 13.3: Trigger event, all watchers should receive it
	assert(c:put { key = "/test/multiwatch/key", value = "broadcast" })

	for i, done in ipairs(readers) do
		local res, err = testaux.awaitresult(done, "watcher " .. i)
		assert(res, err)
		testaux.asserteq(#res.events, 1, "Test 13.3: One event per watcher")
		testaux.asserteq(res.events[1].kv.value, "broadcast", "Test 13.3: Receive the same value")
	end

	-- Test 13.4: Cancel all watchers
	for i = 1, 10 do
		watchers[i]:cancel()
	end

	-- Cleanup
	c:delete { key = "/test/multiwatch/", prefix = true }
	c:close()

	testaux.success("Test 13: Concurrent watchers passed")
end)

-- Test 14: Range operations edge cases
testaux.case("Test 14: Range operations", function()
	print("-----Test 14: Range operations-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 14.1: Connect to etcd")

	-- Cleanup and setup test data
	c:delete { key = "/test/range/", prefix = true }
	c:put { key = "/test/range/a", value = "1" }
	c:put { key = "/test/range/b", value = "2" }
	c:put { key = "/test/range/c", value = "3" }
	c:put { key = "/test/range/d", value = "4" }
	c:put { key = "/test/range/e", value = "5" }

	-- Test 14.2: Limit parameter
	local res = c:get { key = "/test/range/", prefix = true, limit = 2 }
	testaux.assertneq(res, nil, "Test 14.2: Get with limit")
	testaux.asserteq(#res.kvs, 2, "Test 14.3: Limit returns exactly 2 keys")
	testaux.asserteq(res.more, true, "Test 14.4: More flag is true")

	-- Test 14.5: Count only
	res = c:get { key = "/test/range/", prefix = true, count_only = true }
	testaux.asserteq(res.count, 5, "Test 14.5: Count only returns correct count")
	testaux.asserteq(#res.kvs, 0, "Test 14.6: Count only returns empty kvs")

	-- Test 14.7: Keys only
	res = c:get { key = "/test/range/", prefix = true, keys_only = true }
	testaux.asserteq(#res.kvs, 5, "Test 14.7: Keys only returns all keys")
	for i, kv in ipairs(res.kvs) do
		testaux.assertneq(kv.key, nil, "Test 14.8: Key exists in keys_only mode")
	end

	-- Test 14.9: Sorting by key ascending
	res = c:get {
		key = "/test/range/",
		prefix = true,
		sort_target = "KEY",
		sort_order = "ASCEND",
	}
	testaux.assertneq(res, nil, "Test 14.9: Get with sorting")
	testaux.asserteq(res.kvs[1].key, "/test/range/a", "Test 14.10: First key is 'a' in ascending order")

	-- Test 14.11: Sorting by key descending
	res = c:get {
		key = "/test/range/",
		prefix = true,
		sort_target = "KEY",
		sort_order = "DESCEND",
	}
	testaux.asserteq(res.kvs[1].key, "/test/range/e", "Test 14.11: First key is 'e' in descending order")

	-- Cleanup
	c:delete { key = "/test/range/", prefix = true }
	c:close()

	testaux.success("Test 14: Range operations passed")
end)

-- Test 15: Revision tracking
testaux.case("Test 15: Revision tracking", function()
	print("-----Test 15: Revision tracking-----")

	local c, err = etcd.newclient {
		endpoints = {ETCD_ENDPOINT},
	}
	testaux.assertneq(c, nil, "Test 15.1: Connect to etcd")

	-- Cleanup
	c:delete { key = "/test/revision/", prefix = true }

	-- Test 15.2: Initial revision
	local res = c:put { key = "/test/revision/key", value = "v1" }
	local rev1 = res.header.revision

	-- Test 15.3: Revision increases with each operation
	res = c:put { key = "/test/revision/key", value = "v2" }
	local rev2 = res.header.revision
	testaux.assertgt(rev2, rev1, "Test 15.3: Revision increases after put")

	-- Test 15.4: Delete also increases revision
	res = c:delete { key = "/test/revision/key" }
	local rev3 = res.header.revision
	testaux.assertgt(rev3, rev2, "Test 15.4: Revision increases after delete")

	-- Test 15.5: Get doesn't increase revision
	res = c:get { key = "/test/revision/other" }
	local rev4 = res.header.revision
	testaux.asserteq(rev4, rev3, "Test 15.5: Get doesn't increase revision")

	-- Test 15.6: Multiple puts increase revision
	for i = 1, 5 do
		c:put { key = "/test/revision/multi", value = tostring(i) }
	end
	res = c:get { key = "/test/revision/multi" }
	testaux.assertgt(res.header.revision, rev4, "Test 15.6: Multiple puts increase revision")

	-- Cleanup
	c:delete { key = "/test/revision/", prefix = true }
	c:close()

	testaux.success("Test 15: Revision tracking passed")
end)

testaux.case("Test 16: Read all pages at the revision of the first page", function()
	local c = newclient()
	local prefix = "/test/pages/"
	for _, key in ipairs({"a", "b", "d"}) do
		assert(c:put {key = prefix .. key, value = key})
	end
	local first = assert(c:get {key = prefix, prefix = true, limit = 2})
	testaux.asserteq(first.count, 3, "Test 16.1: Count includes keys on later pages")
	testaux.asserteq(first.more, true, "Test 16.2: Another page is available")
	testaux.asserteq(first.kvs[2].key, prefix .. "b", "Test 16.3: End of the first page")

	-- Change the next page before reading it.
	assert(c:delete {key = prefix .. "d"})
	assert(c:put {key = prefix .. "c", value = "c"})
	local next_key = first.kvs[2].key .. "\0"
	local old = assert(c:get {
		key = next_key, range_end = prefix .. "z", revision = first.header.revision,
	})
	testaux.asserteq(old.count, 1, "Test 16.4: Exclude the last key from page one")
	testaux.asserteq(old.kvs[1].value, "d", "Test 16.5: The snapshot still has the deleted key")
	local current = assert(c:get {key = next_key, range_end = prefix .. "z"})
	testaux.asserteq(current.kvs[1].value, "c", "Test 16.6: A new read sees the replacement")
	assert(c:delete {key = prefix, prefix = true})
	c:close()
end)

testaux.case("Test 17: Filter by creation and modification revision", function()
	local c = newclient()
	local prefix = "/test/revisions/"
	assert(c:put {key = prefix .. "before", value = "before"})
	local a = assert(c:put {key = prefix .. "a", value = "old"})
	local b = assert(c:put {key = prefix .. "b", value = "other"})
	local changed = assert(c:put {key = prefix .. "a", value = "new"})
	local created = assert(c:get {
		key = prefix, prefix = true,
		min_create_revision = a.header.revision, max_create_revision = a.header.revision,
	})
	-- count covers the whole range. Only kvs reflects the revision filter.
	testaux.asserteq(#created.kvs, 1, "Test 17.1: Only one key was created then")
	local kv = created.kvs[1]
	testaux.asserteq(kv.value, "new", "Test 17.2: A creation filter returns the current value")
	testaux.asserteq(kv.version, 2, "Test 17.3: The update increased the key version")
	testaux.asserteq(kv.create_revision, a.header.revision, "Test 17.4: Keep the creation revision")
	testaux.asserteq(kv.mod_revision, changed.header.revision, "Test 17.5: Record the last update")
	local modified = assert(c:get {
		key = prefix, prefix = true,
		min_mod_revision = b.header.revision, max_mod_revision = b.header.revision,
	})
	testaux.asserteq(#modified.kvs, 1, "Test 17.6: Match both revision bounds")
	testaux.asserteq(modified.kvs[1].key, prefix .. "b", "Test 17.7: Exclude the later update")
	assert(c:delete {key = prefix, prefix = true})
	c:close()
end)

testaux.case("Test 18: A binary prefix ending in 0xff stops at the next prefix", function()
	local c = newclient()
	local prefix = "/test/binary/\xff"
	local left, right = "/test/binary/\xfe", "/test/binary0"
	local data = string.rep("\0\xff\r\n", 32768)
	assert(c:put {key = left, value = "left"})
	assert(c:put {key = right, value = "right"})
	assert(c:put {key = prefix .. "\0", value = data})
	assert(c:put {key = prefix .. "\xff", value = "last"})
	local range = assert(c:get {key = prefix, prefix = true})
	testaux.asserteq(range.count, 2, "Test 18.1: Read only the two matching keys")
	testaux.asserteq(range.kvs[1].value == data, true, "Test 18.2: Read the full binary value")
	local removed = assert(c:delete {key = prefix, prefix = true, prev_kv = true})
	testaux.asserteq(removed.deleted, 2, "Test 18.3: Delete only the matching keys")
	local previous = {}
	for _, kv in ipairs(removed.prev_kvs) do
		previous[kv.key] = kv.value
	end
	testaux.asserteq(previous[prefix .. "\0"] == data, true, "Test 18.4: Keep the old binary value")
	testaux.asserteq(previous[prefix .. "\xff"], "last", "Test 18.5: Keep the last old value")
	for _, key in ipairs({left, right}) do
		local kept = assert(c:get {key = key})
		testaux.asserteq(kept.count, 1, "Test 18.6: Both neighbors survive")
		assert(c:delete {key = key})
	end
	c:close()
end)

testaux.case("Test 19: Move a key between leases without changing its value", function()
	local c = newclient()
	local key = "/test/move-lease"
	local old = assert(c:grant {TTL = 60})
	local new = assert(c:grant {TTL = 60})
	assert(c:put {key = key, value = "first", lease = old.ID})
	assert(c:put {key = key, value = "updated", ignore_lease = true})
	local moved = assert(c:put {key = key, lease = new.ID, ignore_value = true, prev_kv = true})
	testaux.asserteq(moved.prev_kv.lease, old.ID, "Test 19.1: The value update kept its lease")
	local from = assert(c:ttl {ID = old.ID, keys = true})
	local to = assert(c:ttl {ID = new.ID, keys = true})
	testaux.asserteq(from.keys, {}, "Test 19.2: Detach from the old lease")
	testaux.asserteq(to.keys, {key}, "Test 19.3: Attach to the new lease")
	assert(c:revoke {ID = old.ID})
	local res = assert(c:get {key = key})
	testaux.asserteq(res.kvs[1].value, "updated", "Test 19.4: The new lease kept the value")
	testaux.asserteq(res.kvs[1].lease, new.ID, "Test 19.5: Read the new lease ID")
	assert(c:revoke {ID = new.ID})
	res = assert(c:get {key = key})
	testaux.asserteq(res.count, 0, "Test 19.6: Only the new lease can delete the key")
	c:close()
end)

testaux.case("Test 20: Filter past watch events and read the deleted value", function()
	local c = newclient()
	local key = "/test/watch-filters"
	local first = assert(c:put {key = key, value = "old"})
	local removed = assert(c:delete {key = key})
	local last = assert(c:put {key = key, value = "new"})

	-- Both watches start before an event they must skip.
	local deletes = assert(c:watch {
		key = key, start_revision = first.header.revision, filter_put = true, prev_kv = true,
	})
	local puts = assert(c:watch {
		key = key, start_revision = removed.header.revision, filter_delete = true,
	})
	local d = assert(read_watch(deletes)).events[1]
	testaux.asserteq(d.type, "DELETE", "Test 20.1: filter_put skips the first write")
	testaux.asserteq(d.kv.mod_revision, removed.header.revision, "Test 20.2: Match the delete")
	testaux.asserteq(d.prev_kv.value, "old", "Test 20.3: Read the value before deletion")
	local p = assert(read_watch(puts)).events[1]
	testaux.asserteq(p.type, "PUT", "Test 20.4: filter_delete skips the deletion")
	testaux.asserteq(p.kv.mod_revision, last.header.revision, "Test 20.5: Match the next write")
	testaux.asserteq(p.kv.value, "new", "Test 20.6: Read the new value")
	deletes:cancel()
	puts:cancel()
	assert(c:delete {key = key})
	c:close()
end)

testaux.case("Test 21: Recover after a read and a watch at a compacted revision", function()
	local c = newclient()
	local key = "/test/compacted"
	local first = assert(c:put {key = key, value = "old"})
	local cutoff = assert(c:put {key = key, value = "middle"})
	local last = assert(c:put {key = key, value = "current"})
	assert(c:compact {revision = cutoff.header.revision, physical = true})

	local res, err = c:get {key = key, revision = first.header.revision}
	testaux.asserteq(res, nil, "Test 21.1: Reject the old revision")
	testaux.assertcontains(err, "compacted", "Test 21.2: Return the compaction error")
	local stale = assert(c:watch {key = key, start_revision = first.header.revision})
	res, err = read_watch(stale)
	testaux.asserteq(res, nil, "Test 21.3: Do not return a partial watch history")
	testaux.assertcontains(err, "compacted at revision " .. cutoff.header.revision,
		"Test 21.4: Report the compaction revision")
	local fresh = assert(c:watch {key = key, start_revision = last.header.revision})
	local event = assert(read_watch(fresh)).events[1]
	testaux.asserteq(event.kv.value, "current", "Test 21.5: Start a new watch on the same client")
	fresh:cancel()
	assert(c:delete {key = key})
	c:close()
end)

testaux.case("Test 22: List a 64-bit lease ID and reject writes after revoke", function()
	local c = newclient()
	local id = 0x20000000000001
	local grant = assert(c:grant {ID = id, TTL = 60})
	testaux.asserteq(grant.ID == id, true, "Test 22.1: Keep all bits in the requested ID")
	local leases = assert(c:leases())
	local found = false
	for _, lease in ipairs(leases.leases) do
		if lease.ID == id then
			found = true
			break
		end
	end
	testaux.asserteq(found, true, "Test 22.2: Find the same ID in the lease list")
	assert(c:revoke {ID = id})
	local key = "/test/revoked-lease"
	local res, err = c:put {key = key, value = "rejected", lease = id}
	testaux.asserteq(res, nil, "Test 22.3: Reject a revoked lease")
	testaux.assertcontains(err, "lease not found", "Test 22.4: Report the missing lease")
	res = assert(c:get {key = key})
	testaux.asserteq(res.count, 0, "Test 22.5: A failed write leaves no key")
	c:close()
end)

-- etcd can return the missing events together or in separate replies.
local function read_revisions(watcher, res, last)
	local revisions = {}
	while true do
		for _, event in ipairs(res.events) do
			revisions[#revisions + 1] = event.kv.mod_revision
		end
		if revisions[#revisions] >= last then
			return revisions
		end
		res = assert(read_watch(watcher))
	end
end

local function hold_disconnect(sock)
	local disconnected, resume = channel.new(), channel.new()
	local read = sock.read
	-- Hold the read error until the other client has finished writing.
	-- This keeps the watch offline without changing how the client reconnects.
	sock.read = function(self, ...)
		local data, err = read(self, ...)
		if not data then
			self.read = read
			disconnected:push(true)
			testaux.await(resume, "writes during disconnect")
		end
		return data, err
	end
	return disconnected, resume
end

testaux.case("Test 23: Resume a watch after losing the TCP connection", function()
	local c = newclient()
	local writer = newclient()
	local key = "/test/watch-reconnect"
	local first = assert(c:put {key = key, value = "first"})
	local sock = assert(c.conn[1].channel.conn)
	local disconnected, resume = hold_disconnect(sock)
	local watcher = assert(c:watch {key = key, start_revision = first.header.revision})
	local initial = assert(read_watch(watcher))
	testaux.asserteq(initial.events[1].kv.value, "first", "Test 23.1: Read before disconnect")
	local pending = start_read(watcher)
	assert(sock:close())
	testaux.await(disconnected, "watch socket closed")
	local updated = assert(writer:put {key = key, value = "updated"})
	local removed = assert(writer:delete {key = key})
	local restored = assert(writer:put {key = key, value = "restored"})
	resume:push(true)

	local res = assert(testaux.awaitresult(pending, "first event after reconnect"))
	local revisions = read_revisions(watcher, res, restored.header.revision)
	testaux.asserteq(revisions, {
		updated.header.revision, removed.header.revision, restored.header.revision,
	}, "Test 23.2: Read each missed revision once and in order")
	testaux.asserteq(c.conn[1].channel.conn ~= sock, true, "Test 23.3: Use a new TCP connection")
	local live = assert(writer:put {key = key, value = "live"})
	res = assert(read_watch(watcher))
	testaux.asserteq(#res.events, 1, "Test 23.4: No old events remain")
	testaux.asserteq(res.events[1].kv.mod_revision, live.header.revision,
		"Test 23.5: The same watcher keeps receiving new writes")
	watcher:cancel()
	assert(writer:delete {key = key})
	writer:close()
	c:close()
end)

testaux.case("Test 24: Resume at the creation revision before the first event", function()
	local c = newclient()
	local writer = newclient()
	local key = "/test/watch-first-change"
	local old = assert(c:put {key = key, value = "old"})
	local sock = assert(c.conn[1].channel.conn)
	local disconnected, resume = hold_disconnect(sock)
	local default = assert(c:watch {key = key})
	local zero = assert(c:watch {key = key, start_revision = 0})
	local watchers = {default, zero}
	assert(sock:close())
	testaux.await(disconnected, "watch socket closed")
	local missed = assert(writer:put {key = key, value = "offline"})
	resume:push(true)
	-- The start revision is inclusive, so the old value can appear again.
	for _, watcher in ipairs(watchers) do
		local res = assert(read_watch(watcher))
		local revisions = read_revisions(watcher, res, missed.header.revision)
		testaux.asserteq(revisions, {old.header.revision, missed.header.revision},
			"Test 24.1: Replay the creation revision and the offline change")
	end
	local live = assert(writer:put {key = key, value = "live"})
	for _, watcher in ipairs(watchers) do
		local res = assert(read_watch(watcher))
		testaux.asserteq(res.events[1].kv.mod_revision, live.header.revision,
			"Test 24.2: Read new events after reconnect")
		watcher:cancel()
	end
	assert(writer:delete {key = key})
	writer:close()
	c:close()
end)

testaux.case("Test 25: Resume after compaction up to the last watch progress notification", function()
	local c = newclient()
	local writer = newclient()
	local key = "/test/watch-progress"
	local first = assert(c:put {key = key .. "/other", value = "old"})
	local latest = assert(c:put {key = key .. "/other", value = "new"})
	local sock = assert(c.conn[1].channel.conn)
	local disconnected, resume = hold_disconnect(sock)
	local w = assert(c:watch {
		key = key, start_revision = first.header.revision, progress_notify = true,
	})
	local progress = assert(read_watch(w))
	testaux.asserteq(#progress.events, 0, "Test 25.1: Receive a progress notification")
	testaux.asserteq(progress.header.revision, latest.header.revision,
		"Test 25.2: Cover both writes to the other key")
	assert(sock:close())
	testaux.await(disconnected, "watch socket closed")
	assert(writer:compact {revision = progress.header.revision, physical = true})
	local missed = assert(writer:put {key = key, value = "offline"})
	resume:push(true)
	local res = assert(read_watch(w))
	local revisions = read_revisions(w, res, missed.header.revision)
	testaux.asserteq(revisions, {missed.header.revision},
		"Test 25.3: Read the change made after compaction")
	w:cancel()
	assert(writer:delete {key = key, prefix = true})
	writer:close()
	c:close()
end)

testaux.case("Test 26: Watch all keys with an empty start key", function()
	local c = newclient()
	local key = "/test/fromkey"
	local put = assert(c:put {key = key, value = "value"})
	local w = assert(c:watch {key = "", fromkey = true, start_revision = put.header.revision})
	local res = assert(read_watch(w))
	w:cancel()
	assert(c:delete {key = key})
	c:close()
	testaux.asserteq(res.events[1].kv.key, key, "Test 26.1: Receive a write to a nonempty key")
end)

testaux.case("Test 27: Watch an explicit range with both flags disabled", function()
	local c = newclient()
	local prefix = "/test/watch-bounds/"
	local first = assert(c:put {key = prefix .. "ab", value = "at the upper bound"})
	assert(c:put {key = prefix .. "b", value = "outside the prefix"})
	assert(c:put {key = prefix .. "aa", value = "inside"})
	local w = assert(c:watch {
		key = prefix .. "a", prefix = false, fromkey = false,
		range_end = prefix .. "ab", start_revision = first.header.revision,
	})
	local res = assert(read_watch(w))
	w:cancel()
	assert(c:delete {key = prefix, prefix = true})
	c:close()
	testaux.asserteq(res.events[1].kv.key, prefix .. "aa", "Test 27.1: Skip both earlier writes")
end)
