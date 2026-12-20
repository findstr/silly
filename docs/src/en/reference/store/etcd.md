---
title: silly.store.etcd
icon: database
category:
  - API Reference
tag:
  - Storage
  - etcd
  - Distributed Configuration
---

# silly.store.etcd

The `silly.store.etcd` module provides a client for interacting with the etcd v3 API. It is implemented based on gRPC and provides wrappers for etcd's core features (such as key-value storage, leases, and watches). etcd is a distributed, reliable key-value storage system commonly used for configuration management, service discovery, and distributed coordination.

## Module Import

```lua validate
local etcd = require "silly.store.etcd"
```

## Core Concepts

### etcd v3 API

The etcd v3 API is based on gRPC and provides the following core features:

- **Key-Value Store (KV)**: Supports CRUD operations, range queries, version control
- **Lease**: Sets time-to-live (TTL) for key-value pairs; keys are automatically deleted when lease expires
- **Watch**: Monitors key change events, supports historical version replay
- **Transaction**: Atomically executes multiple operations


### Key ranges

By default, `get()`, `watch()` and `delete()` select a single key.
To select a range, use one of `prefix = true`, `fromkey = true` or `range_end`.
If you combine them, the client raises an error before sending the request.
Setting `prefix` or `fromkey` to `false` leaves that option disabled.

etcd compares keys by byte. The upper bound `range_end` is exclusive.
`range_end = "\0"` means no upper bound. An explicit `range_end = ""` selects only the start key.
With `prefix = true` or `fromkey = true`, `key = ""` selects all keys.

### Lease Keep-Alive

The client automatically manages lease keep-alive:

- Automatically starts background keep-alive task after creating a lease
- Periodically sends keep-alive requests to extend lease TTL
- Automatically stops keep-alive when lease is revoked

### Retry Mechanism

The client has a built-in retry mechanism to improve reliability:

- Retries 5 times by default
- Configurable retry count and interval
- Automatically sleeps before retrying on failure

---

## API Reference

### etcd.newclient(conf)

Creates a new etcd client instance.

- **Parameters**:
  - `conf`: `table` - Client configuration table
    - `endpoints`: `string[]` (required) - List of etcd server addresses, e.g., `{"127.0.0.1:2379"}`
    - `retry`: `integer|nil` (optional) - Number of retries on request failure, defaults to 5
    - `retry_sleep`: `integer|nil` (optional) - Wait time between retries (milliseconds), defaults to 1000
    - `timeout`: `number|nil` (optional) - gRPC request timeout (seconds)
- **Returns**:
  - Success: `silly.store.etcd.client` - etcd client object
  - Failure: Throws an error
- **Async**: No
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
        timeout = 5,
        retry = 3,
        retry_sleep = 500,
    }

    print("etcd client created successfully")
end)
```

---

## Key-Value Storage API

### client:put(req)

Stores a key-value pair in etcd. If the key already exists, updates its value.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `key`: `string` (required) - Key to store
    - `value`: `string` (required) - Value to store
    - `lease`: `integer|nil` (optional) - Associated lease ID; key is automatically deleted when lease expires
    - `prev_kv`: `boolean|nil` (optional) - If `true`, returns the key-value pair before the operation
    - `ignore_value`: `boolean|nil` (optional) - If `true`, etcd updates the key with the current value (only updates version number)
    - `ignore_lease`: `boolean|nil` (optional) - If `true`, etcd updates the key with the current lease
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header containing cluster information and version number
    - `prev_kv`: `mvccpb.KeyValue|nil` - If `prev_kv` was set, returns the key-value pair before the operation
  - Failure: `nil, string` - nil and error message
- **Async**: Yes (suspends coroutine until operation completes or times out)
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Store simple key-value pair
    local res, err = client:put {
        key = "config/app/name",
        value = "MyApp",
    }

    if not res then
        print("Put failed:", err)
        return
    end

    print("Put successful, revision:", res.header.revision)

    -- Store and get old value
    local res2, err = client:put {
        key = "config/app/name",
        value = "MyApp v2",
        prev_kv = true,
    }

    if res2 and res2.prev_kv then
        print("Old value:", res2.prev_kv.value)
        print("Old version:", res2.prev_kv.version)
    end
end)
```

### client:get(req)

Gets key-value pairs by key, prefix or range. You can reuse the same request table because `get()` leaves `req` unchanged.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `key`: `string` (required) - Key to get
    - `prefix`: `boolean|nil` (optional) - If `true`, gets all keys with this prefix
    - `fromkey`: `boolean|nil` (optional) - If `true`, reads from `key` onward.
    - `range_end`: `string|nil` (optional) - Exclusive upper bound. See [Key ranges](#key-ranges).
    - `limit`: `number|nil` (optional) - Limits the number of keys returned
    - `revision`: `number|nil` (optional) - Specifies historical revision number to query keys at that revision
    - `sort_order`: `"NONE"|"ASCEND"|"DESCEND"|nil` (optional) - Sort order
    - `sort_target`: `"KEY"|"VERSION"|"CREATE"|"MOD"|"VALUE"|nil` (optional) - Sort target field
    - `serializable`: `boolean|nil` (optional) - If `true`, uses serializable read (better performance but may read stale data)
    - `keys_only`: `boolean|nil` (optional) - If `true`, returns only keys not values
    - `count_only`: `boolean|nil` (optional) - If `true`, returns only the count of keys
    - `min_mod_revision`: `number|nil` (optional) - Filter condition: minimum modification revision
    - `max_mod_revision`: `number|nil` (optional) - Filter condition: maximum modification revision
    - `min_create_revision`: `number|nil` (optional) - Filter condition: minimum creation revision
    - `max_create_revision`: `number|nil` (optional) - Filter condition: maximum creation revision
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
    - `kvs`: `mvccpb.KeyValue[]` - Array of key-value pairs
    - `more`: `boolean` - Whether there are more keys (when using `limit`)
    - `count`: `number` - Total count of keys
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Store some data first
    client:put {key = "config/db/host", value = "localhost"}
    client:put {key = "config/db/port", value = "3306"}
    client:put {key = "config/cache/host", value = "redis"}

    -- Get single key
    local res1, err = client:get {key = "config/db/host"}
    if res1 and res1.kvs[1] then
        print("DB Host:", res1.kvs[1].value)
    end

    -- Get all keys with prefix "config/db/"
    local res2, err = client:get {
        key = "config/db/",
        prefix = true,
    }

    if res2 then
        print("Found", res2.count, "keys with prefix config/db/")
        for i, kv in ipairs(res2.kvs) do
            print(kv.key, "=", kv.value)
        end
    end

    -- Get keys but return only key names
    local res3, err = client:get {
        key = "config/",
        prefix = true,
        keys_only = true,
    }

    if res3 then
        for i, kv in ipairs(res3.kvs) do
            print("Key:", kv.key)
        end
    end

    -- Sorted query
    local res4, err = client:get {
        key = "config/",
        prefix = true,
        sort_order = "DESCEND",
        sort_target = "KEY",
    }
end)
```

### client:delete(req)

Deletes a key or a [range of keys](#key-ranges). You can reuse the request table.
Omitting `key` raises an error before the client sends the request.

**With `key = ""` and either `prefix = true` or `fromkey = true`, `delete()` removes all keys in etcd.**

- **Parameters**:
  - `req`: `table` - Request parameters
    - `key`: `string` (required) - Key to delete
    - `prefix`: `boolean|nil` (optional) - If `true`, deletes all keys with this prefix
    - `fromkey`: `boolean|nil` (optional) - If `true`, deletes from `key` onward.
    - `range_end`: `string|nil` (optional) - Exclusive upper bound.
    - `prev_kv`: `boolean|nil` (optional) - If `true`, returns the deleted key-value pairs
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
    - `deleted`: `integer` - Number of keys deleted
    - `prev_kvs`: `mvccpb.KeyValue[]` - If `prev_kv` was set, returns array of deleted key-value pairs
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Store data first
    client:put {key = "temp/key1", value = "value1"}
    client:put {key = "temp/key2", value = "value2"}

    -- Delete single key and get old value
    local res1, err = client:delete {
        key = "temp/key1",
        prev_kv = true,
    }

    if res1 and res1.prev_kvs[1] then
        print("Deleted key:", res1.prev_kvs[1].key)
        print("Old value:", res1.prev_kvs[1].value)
    end

    -- Delete all keys with prefix "temp/"
    local res2, err = client:delete {
        key = "temp/",
        prefix = true,
    }

    if res2 then
        print("Deleted", res2.deleted, "keys")
    end
end)
```

### client:compact(req)

Compacts the etcd key-value storage to release space occupied by historical versions.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `revision`: `integer` (required) - Revision number to compact to; historical data older than this revision will be deleted
    - `physical`: `boolean|nil` (optional) - If `true`, forces physical compaction (immediately releases space)
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Note**: After compaction, historical data before the compacted revision cannot be queried
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Perform some write operations
    for i = 1, 10 do
        client:put {key = "counter", value = tostring(i)}
    end

    -- Get current revision number
    local res, err = client:get {key = "counter"}
    if res then
        local current_revision = res.header.revision
        print("Current revision:", current_revision)

        -- Compact to before current revision (keep recent history)
        local compact_res, err = client:compact {
            revision = current_revision - 5,
            physical = true,
        }

        if compact_res then
            print("Compaction successful")
        end
    end
end)
```

---

## Lease API

### client:grant(req)

Creates a lease. Leases can be associated with key-value pairs; when a lease expires, all associated keys are automatically deleted.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `TTL`: `integer` (required) - Lease time-to-live (seconds)
    - `ID`: `integer|nil` (optional) - Specifies lease ID (if 0 or not specified, etcd automatically assigns one)
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
    - `ID`: `integer` - Assigned lease ID
    - `TTL`: `integer` - Actual TTL (server may adjust)
    - `error`: `string|nil` - Error message (if any)
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Note**: After creating a lease, the client automatically starts a background keep-alive task
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create a 60-second lease
    local lease_res, err = client:grant {
        TTL = 60,
    }

    if not lease_res then
        print("Grant lease failed:", err)
        return
    end

    local lease_id = lease_res.ID
    print("Lease granted, ID:", lease_id, "TTL:", lease_res.TTL)

    -- Associate key with lease
    local put_res, err = client:put {
        key = "temp/session",
        value = "active",
        lease = lease_id,
    }

    if put_res then
        print("Key associated with lease")
    end

    -- Lease automatically renews (client background keep-alive)
    -- After 60 seconds, if lease is not revoked, key will be automatically deleted
end)
```

### client:revoke(req)

Revokes a lease. When a lease is revoked, all associated keys are immediately deleted.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `ID`: `integer` (required) - Lease ID to revoke
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Note**: After revoking a lease, the client automatically stops the keep-alive task for that lease
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create lease
    local lease_res = client:grant {TTL = 60}
    if not lease_res then
        return
    end

    local lease_id = lease_res.ID

    -- Associate key with lease
    client:put {
        key = "temp/data",
        value = "will be deleted",
        lease = lease_id,
    }

    -- Verify key exists
    local get_res = client:get {key = "temp/data"}
    print("Key exists:", get_res and get_res.kvs[1] ~= nil)

    -- Revoke lease
    local revoke_res, err = client:revoke {ID = lease_id}
    if revoke_res then
        print("Lease revoked")
    end

    -- Verify key has been deleted
    local get_res2 = client:get {key = "temp/data"}
    print("Key exists after revoke:", get_res2 and get_res2.kvs[1] ~= nil)
end)
```

### client:ttl(req)

Queries the remaining time-to-live of a lease and the list of associated keys.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `ID`: `integer` (required) - Lease ID to query
    - `keys`: `boolean|nil` (optional) - If `true`, returns all keys attached to this lease
- **Returns**:
  - Success: `table` - Response object
    - `header`: `etcd.ResponseHeader` - Response header
    - `ID`: `integer` - Lease ID
    - `TTL`: `integer` - Remaining TTL (seconds), lease will expire within TTL+1 seconds
    - `grantedTTL`: `integer` - Initial TTL when created or renewed
    - `keys`: `string[]` - If `keys` was requested, returns list of associated keys
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create lease and associate keys
    local lease_res = client:grant {TTL = 60}
    local lease_id = lease_res.ID

    client:put {key = "session/user1", value = "data1", lease = lease_id}
    client:put {key = "session/user2", value = "data2", lease = lease_id}

    -- Query lease information (including associated keys)
    local ttl_res, err = client:ttl {
        ID = lease_id,
        keys = true,
    }

    if ttl_res then
        print("Lease ID:", ttl_res.ID)
        print("Remaining TTL:", ttl_res.TTL, "seconds")
        print("Granted TTL:", ttl_res.grantedTTL, "seconds")
        print("Associated keys:")
        for i, key in ipairs(ttl_res.keys) do
            print("  -", key)
        end
    end
end)
```

### client:leases()

Lists all active leases.

- **Parameters**: None
- **Returns**:
  - Success: `table` - Response object
    - `leases`: `table[]` - List of leases, each element contains:
      - `ID`: `integer` - Lease ID
  - Failure: `nil, string` - nil and error message
- **Async**: Yes
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create several leases
    local lease1 = client:grant {TTL = 60}
    local lease2 = client:grant {TTL = 120}

    -- List all leases
    local res, err = client:leases()
    if res then
        print("Total leases:", #res.leases)
        for i, lease in ipairs(res.leases) do
            print("Lease", i, "ID:", lease.ID)
        end
    end
end)
```

### client:keepalive(id)

Register a lease ID for automatic keep-alive. The client spawns a background task the first time it is called; subsequent calls on the same ID are idempotent no-ops.

- **Parameters**:
  - `id`: `integer` - the lease ID to keep alive
- **Returns**: none
- **Behavior**:
  - On first call, spawns a background coroutine that renews the lease periodically (before the server-side TTL halves).
  - A single client tracks all registered lease IDs through one shared stream.
  - If the keep-alive task hits `keepalivetimeout` without a successful renewal, the lease is dropped from the registry and the underlying stream is closed.
  - Use `client:revoke{ID = ...}` when you want to actually expire the lease.
- **Example**:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local lease_res = client:grant {TTL = 60}
    local lease_id = lease_res.ID

    -- From here on the client renews this lease in the background.
    client:keepalive(lease_id)
end)
```

### client:close()

Tear the client down: close the watch stream, stop the lease keep-alive coroutine, and release the underlying HTTP/2 connections. Safe to call more than once; subsequent calls return immediately.

- **Returns**: none
- **Note**: After `close`, ongoing `put`/`get`/`watch`/... calls fail; a brand-new client must be constructed via `etcd.newclient` if you want to talk to the cluster again.

---

## Watch API

### client:watch(req)

The call waits for etcd to confirm the watch. Once it returns a watcher, you can write to the key right away. The client retries connection failures until the server replies or you close the client.

All watches on a client share one gRPC stream. If etcd rejects a single watch, other watches continue. If a permanent error such as `PERMISSION_DENIED` ends the stream, the client stops retrying. Pending `watch()` calls return `nil, err`. For existing watches, `read()` returns queued messages before reporting the same error. Once you fix the problem, you can start new watches on the same client.

- **Parameters**:
  - `req`: `table` - Request parameters
    - `key`: `string` (required) - Key to watch
    - `prefix`: `boolean|nil` (optional) - If `true`, watches all keys with this prefix
    - `fromkey`: `boolean|nil` (optional) - If `true`, watches from `key` onward.
    - `range_end`: `string|nil` (optional) - Exclusive upper bound. See [Key ranges](#key-ranges).
    - `start_revision`: `integer|nil` (optional) - Include events from this revision onward. Omit it or set it to `0` to watch new changes.
    - `prev_kv`: `boolean|nil` (optional) - Include the previous value when available.
    - `progress_notify`: `boolean|nil` (optional) - If `true`, periodically sends progress notifications
    - `filter_put` - `boolean|nil` (optional). If `true`, the server skips PUT events.
    - `filter_delete` - `boolean|nil` (optional). If `true`, the server skips DELETE events.
- **Returns**:
  - Success: `silly.store.etcd.watcher` - Use `stream:read()` to read events and `stream:cancel()` to stop watching.
  - On failure, the call returns `nil, err`.
- **Async**: Yes
- **Cancellation** - `stream:cancel()` stops the watch locally and wakes a waiting reader, even while disconnected. `stream:read()` returns any queued events first, then returns `nil, "watch canceled"`. The client skips canceled watches when it reconnects.
- **Reconnection** - Before the first event or progress notification, a watch resumes at its explicit start revision or, by default, at the revision in the creation reply. This can replay a change from that revision. After an event or progress notification, the watch resumes at the next revision.
- **Compaction** - If etcd has removed the required history, `stream:read()` returns `nil, err` with the compaction revision. Read the current data with `client:get()` and start a new watch at `result.header.revision + 1`.
- **Example**:

```lua validate
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local stream, err = client:watch {key = "config/", prefix = true}
    if not stream then
        print("Watch failed:", err)
        client:close()
        return
    end

    task.fork(function()
        print("Watching config/ prefix...")

        local deleted = false
        while not deleted do
            local res, err = stream:read()
            if not res then
                print("Watch error:", err)
                break
            end

            -- Process events
            for _, event in ipairs(res.events) do
                if event.type == "PUT" then
                    print("PUT:", event.kv.key, "=", event.kv.value)
                elseif event.type == "DELETE" then
                    deleted = event.kv.key == "config/app"
                    print("DELETE:", event.kv.key)
                end
            end
        end

        stream:cancel()
        client:close()
    end)

    -- Main coroutine makes some changes to trigger watch events
    client:put {key = "config/app", value = "v1"}
    client:put {key = "config/app", value = "v2"}
    client:delete {key = "config/app"}
end)
```

---

## Usage Examples

### Example 1: Configuration Management

Using etcd to store and read application configuration:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local json = require "silly.encoding.json"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Store configuration
    local config = {
        database = {
            host = "localhost",
            port = 3306,
            name = "mydb",
        },
        cache = {
            host = "localhost",
            port = 6379,
        },
    }

    client:put {
        key = "/config/app/database",
        value = json.encode(config.database),
    }

    client:put {
        key = "/config/app/cache",
        value = json.encode(config.cache),
    }

    print("Configuration stored")

    -- Read configuration
    local res = client:get {
        key = "/config/app/",
        prefix = true,
    }

    if res then
        print("Found", res.count, "configuration items:")
        for _, kv in ipairs(res.kvs) do
            local conf = json.decode(kv.value)
            print(kv.key, "=>", json.encode(conf))
        end
    end
end)
```

### Example 2: Service Discovery

Using leases to implement service registration and discovery:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local json = require "silly.encoding.json"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Service registration
    local service_info = {
        name = "api-server",
        host = "192.168.1.100",
        port = 8080,
        version = "1.0.0",
    }

    -- Create lease (service instance lifecycle)
    local lease = client:grant {TTL = 10}
    local lease_id = lease.ID

    -- Register service
    local service_key = string.format(
        "/services/%s/%s:%d",
        service_info.name,
        service_info.host,
        service_info.port
    )

    client:put {
        key = service_key,
        value = json.encode(service_info),
        lease = lease_id,
    }

    print("Service registered:", service_key)

    -- Service discovery
    local discover_res = client:get {
        key = "/services/api-server/",
        prefix = true,
    }

    if discover_res then
        print("Found", discover_res.count, "service instances:")
        for _, kv in ipairs(discover_res.kvs) do
            local info = json.decode(kv.value)
            print(string.format(
                "  - %s:%d (version %s)",
                info.host,
                info.port,
                info.version
            ))
        end
    end

    -- Service automatically deregisters when lease expires
    -- Or manually revoke lease to deregister service
    silly.sleep(5000)
    client:revoke {ID = lease_id}
    print("Service unregistered")
end)
```

### Example 3: Watching Configuration Changes

Real-time monitoring of configuration changes and updating application state:

```lua validate
local time = require "silly.time"
local etcd = require "silly.store.etcd"
local json = require "silly.encoding.json"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Current configuration
    local current_config = {}

    local stream = client:watch {
        key = "/config/app/",
        prefix = true,
    }

    if not stream then
        client:close()
        return
    end

    -- Start watch coroutine
    task.fork(function()
        print("Watching configuration changes...")

        while true do
            local res = stream:read()
            if not res then
                break
            end

            for _, event in ipairs(res.events) do
                local key = event.kv.key

                if event.type == "PUT" then
                    local value = json.decode(event.kv.value)
                    current_config[key] = value
                    print("Config updated:", key)
                    print("New value:", json.encode(value))

                    -- Trigger config reload logic
                    -- reload_config(key, value)

                elseif event.type == "DELETE" then
                    current_config[key] = nil
                    print("Config deleted:", key)

                    -- Trigger config cleanup logic
                    -- clear_config(key)
                end
            end
        end

        stream:cancel()
    end)

    -- Main thread: Initialize configuration
    local init_res = client:get {
        key = "/config/app/",
        prefix = true,
    }

    if init_res then
        for _, kv in ipairs(init_res.kvs) do
            current_config[kv.key] = json.decode(kv.value)
        end
        print("Initial config loaded:", #init_res.kvs, "items")
    end

    -- Simulate configuration changes
    time.sleep(1000)
    client:put {
        key = "/config/app/timeout",
        value = json.encode({value = 30, unit = "seconds"}),
    }

    time.sleep(1000)
    client:put {
        key = "/config/app/timeout",
        value = json.encode({value = 60, unit = "seconds"}),
    }

    time.sleep(1000)
    client:delete {key = "/config/app/timeout"}
end)
```

### Example 4: Key-Value Version Control

Using etcd's MVCC features to implement version control:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local key = "document/readme"

    -- Update the same key multiple times
    print("Creating document versions...")

    for i = 1, 5 do
        local content = string.format("Version %d content", i)
        local res = client:put {
            key = key,
            value = content,
        }

        if res then
            print(string.format(
                "Version %d saved, revision: %d",
                i,
                res.header.revision
            ))
        end

        silly.sleep(100)
    end

    -- Get current version
    local current = client:get {key = key}
    if current and current.kvs[1] then
        local kv = current.kvs[1]
        print("\nCurrent version:")
        print("  Value:", kv.value)
        print("  Version:", kv.version)
        print("  Mod Revision:", kv.mod_revision)
        print("  Create Revision:", kv.create_revision)
    end

    -- Get historical version (need to know specific revision)
    -- Note: Need to query historical versions before compaction
    local history = client:get {
        key = key,
        revision = current.header.revision - 2,
    }

    if history and history.kvs[1] then
        print("\nHistorical version (2 revisions ago):")
        print("  Value:", history.kvs[1].value)
    end
end)
```

### Example 5: Transactional Operations

Using etcd for atomic multi-key operations (note: requires underlying gRPC client):

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Set initial values first
    client:put {key = "counter/a", value = "10"}
    client:put {key = "counter/b", value = "20"}

    print("Initial values set")

    -- Read current values
    local res_a = client:get {key = "counter/a"}
    local res_b = client:get {key = "counter/b"}

    if res_a and res_b and res_a.kvs[1] and res_b.kvs[1] then
        local val_a = tonumber(res_a.kvs[1].value)
        local val_b = tonumber(res_b.kvs[1].value)

        print("Counter A:", val_a)
        print("Counter B:", val_b)
        print("Sum:", val_a + val_b)

        -- Update counters
        client:put {key = "counter/a", value = tostring(val_a + 1)}
        client:put {key = "counter/b", value = tostring(val_b + 1)}

        print("\nCounters incremented")

        -- Read new values
        res_a = client:get {key = "counter/a"}
        res_b = client:get {key = "counter/b"}

        if res_a and res_b and res_a.kvs[1] and res_b.kvs[1] then
            print("Counter A:", res_a.kvs[1].value)
            print("Counter B:", res_b.kvs[1].value)
        end
    end
end)
```

### Example 6: Health Check and Heartbeat

Using leases to implement service health checks:

```lua validate
local time = require "silly.time"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create lease (heartbeat interval)
    local lease = client:grant {TTL = 5}
    local lease_id = lease.ID

    -- Register heartbeat key
    local heartbeat_key = "/health/service-1"
    client:put {
        key = heartbeat_key,
        value = tostring(os.time()),
        lease = lease_id,
    }

    print("Heartbeat registered with", lease_id)

    -- Monitoring coroutine
    task.fork(function()
        local stream = client:watch {
            key = heartbeat_key,
        }

        if not stream then
            return
        end

        print("Monitoring heartbeat...")

        while true do
            local res = stream:read()
            if not res then
                break
            end

            for _, event in ipairs(res.events) do
                if event.type == "PUT" then
                    print("Heartbeat updated:", event.kv.value)
                elseif event.type == "DELETE" then
                    print("WARNING: Service heartbeat lost!")
                    -- Trigger alert
                end
            end
        end

        stream:cancel()
    end)

    -- Keep the heartbeat key alive until the service stops.
    client:keepalive(lease_id)
    time.sleep(15000)

    -- Revoke lease (simulate service stop)
    print("Stopping service...")
    client:revoke {ID = lease_id}

    time.sleep(1000)
    print("Service stopped")
end)
```

### Example 7: Graceful Shutdown and Resource Cleanup

Properly handling etcd client lifecycle:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create lease and resources
    local lease = client:grant {TTL = 60}
    local lease_id = lease.ID

    local resources = {
        "/temp/resource1",
        "/temp/resource2",
        "/temp/resource3",
    }

    -- Register resources
    for _, key in ipairs(resources) do
        client:put {
            key = key,
            value = "active",
            lease = lease_id,
        }
        print("Registered:", key)
    end

    -- Simulate work
    print("Working...")
    silly.sleep(3000)

    -- Graceful shutdown: Clean up resources
    print("Shutting down...")

    -- Method 1: Revoke lease (automatically deletes all associated keys)
    local revoke_res = client:revoke {ID = lease_id}
    if revoke_res then
        print("Lease revoked, all resources cleaned up")
    end

    -- Method 2: Manually delete resources (if not using lease)
    -- for _, key in ipairs(resources) do
    --     client:delete {key = key}
    -- end

    -- Verify cleanup result
    silly.sleep(100)

    local check_res = client:get {
        key = "/temp/",
        prefix = true,
    }

    if check_res then
        print("Remaining resources:", check_res.count)
    end

    print("Shutdown complete")
end)
```

---

## Notes

### 1. Coroutine Requirement

All etcd client methods must be called in coroutines because they are asynchronous operations:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"

-- Wrong: Cannot call directly in main thread
-- local client = etcd.newclient({endpoints = {"127.0.0.1:2379"}})
-- local res = client:get({key = "foo"})  -- Will block or fail

-- Correct: Call in coroutine
task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local res = client:get {key = "foo"}
    -- Process result...
end)
```

### 2. Automatic Lease Keep-Alive

After creating a lease, the client automatically starts a background keep-alive task; no need to manually call `keepalive`:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create lease
    local lease = client:grant {TTL = 10}
    local lease_id = lease.ID

    -- No need to manually call keepalive
    -- Client automatically renews in background

    -- Associate key with lease
    client:put {
        key = "temp/data",
        value = "will live for 10+ seconds",
        lease = lease_id,
    }

    -- Lease automatically renews until you revoke it
    silly.sleep(30000)  -- Even after 10 seconds, lease is still valid

    -- Revoke lease to stop automatic keep-alive
    client:revoke {ID = lease_id}
end)
```

### 3. Error Handling

Always check return values and handle errors:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
        retry = 3,
        retry_sleep = 1000,
    }

    -- Correct: Check for errors
    local res, err = client:put {
        key = "test/key",
        value = "test value",
    }

    if not res then
        print("Put failed:", err)
        -- Handle error (retry, alert, etc.)
        return
    end

    print("Put successful")

    -- Check lease operations
    local lease, err = client:grant {TTL = 60}
    if not lease then
        print("Grant lease failed:", err)
        return
    end

    print("Lease granted:", lease.ID)
end)
```

### 4. Watch Stream Lifecycle

Watch stream objects need to be properly managed:

```lua validate
local time = require "silly.time"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local stream = client:watch {
        key = "config/",
        prefix = true,
    }

    if not stream then
        return
    end

    -- Read events in separate coroutine
    task.fork(function()
        while true do
            local res, err = stream:read()

            if not res then
                print("Watch ended:", err)
                break
            end

            -- Process events...
        end

        client:close()
    end)

    -- Main coroutine can continue executing other tasks
    time.sleep(10000)

    -- Cancel the watch to wake the reader.
    stream:cancel()
end)
```

### 5. Key Name Conventions

Recommend using hierarchical key name conventions for convenient prefix queries and management:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Recommended: Use /-separated hierarchical structure
    client:put {key = "/config/app/database/host", value = "localhost"}
    client:put {key = "/config/app/database/port", value = "3306"}
    client:put {key = "/config/app/cache/host", value = "redis"}

    -- Avoid: Flat key names
    -- client:put {key = "config-app-database-host", value = "localhost"}

    -- Benefits of hierarchical structure: Convenient prefix queries
    local res = client:get {
        key = "/config/app/database/",
        prefix = true,
    }

    if res then
        print("Found database config:", res.count, "items")
    end
end)
```

### 6. Revision Numbers and Compaction

etcd uses MVCC, and each modification increases the revision number. Regularly compact to avoid excessive space usage:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Perform many updates
    for i = 1, 100 do
        client:put {key = "counter", value = tostring(i)}
    end

    -- Get current revision number
    local res = client:get {key = "counter"}
    if res then
        local current_rev = res.header.revision
        print("Current revision:", current_rev)

        -- Compact old versions (keep recent 50 versions)
        local compact_rev = current_rev - 50
        if compact_rev > 0 then
            local compact_res = client:compact {
                revision = compact_rev,
                physical = true,
            }

            if compact_res then
                print("Compacted to revision:", compact_rev)
            end
        end
    end
end)
```

---

## Performance Recommendations

### 1. Batch Operations

For multiple independent key-value operations, consider concurrent execution to improve performance:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local waitgroup = require "silly.sync.waitgroup"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    local wg = waitgroup.new()
    local keys = {"key1", "key2", "key3", "key4", "key5"}

    -- Concurrent write to multiple keys
    for _, key in ipairs(keys) do
        wg:fork(function()
            client:put {
                key = "batch/" .. key,
                value = "value-" .. key,
            }
        end)
    end

    wg:wait()
    print("All keys written")
end)
```

### 2. Use Prefix Queries

Avoid multiple single-key queries; use prefix queries to get multiple related keys at once:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Not recommended: Multiple single-key queries
    -- local host = client:get {key = "/config/db/host"}
    -- local port = client:get {key = "/config/db/port"}
    -- local user = client:get {key = "/config/db/user"}

    -- Recommended: Use prefix query to get all config at once
    local res = client:get {
        key = "/config/db/",
        prefix = true,
    }

    if res then
        local config = {}
        for _, kv in ipairs(res.kvs) do
            local field = kv.key:match("/config/db/(.+)")
            config[field] = kv.value
        end

        print("DB config:", config.host, config.port, config.user)
    end
end)
```

### 3. Watch Filtering

Use filters to reduce unnecessary event notifications:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Only watch delete events
    local stream = client:watch {
        key = "/temp/",
        prefix = true,
        filter_put = true,
    }

    if stream then
        while true do
            local res = stream:read()
            if not res then
                break
            end

            -- Will only receive delete events
            for _, event in ipairs(res.events) do
                print("Deleted:", event.kv.key)
            end
        end

        stream:cancel()
    end
end)
```

### 4. Lease Reuse

For multiple temporary keys, reusing the same lease can reduce overhead:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    local client = etcd.newclient {
        endpoints = {"127.0.0.1:2379"},
    }

    -- Create one lease
    local lease = client:grant {TTL = 60}
    local lease_id = lease.ID

    -- Multiple keys share the same lease
    local temp_keys = {
        "session/user1",
        "session/user2",
        "session/user3",
    }

    for _, key in ipairs(temp_keys) do
        client:put {
            key = "/temp/" .. key,
            value = "active",
            lease = lease_id,  -- Share lease
        }
    end

    print("All keys registered with lease:", lease_id)

    -- Revoke lease once to delete all associated keys
    silly.sleep(10000)
    client:revoke {ID = lease_id}
    print("All keys deleted")
end)
```

### 5. Reasonable Retry Parameters

Adjust retry parameters based on network environment:

```lua validate
local silly = require "silly"
local etcd = require "silly.store.etcd"
local task = require "silly.task"

task.fork(function()
    -- LAN environment: Fast fail
    local client_lan = etcd.newclient {
        endpoints = {"192.168.1.100:2379"},
        retry = 2,
        retry_sleep = 100,
        timeout = 2,
    }

    -- Cross-region environment: More retries and longer timeout
    local client_wan = etcd.newclient {
        endpoints = {"remote.example.com:2379"},
        retry = 5,
        retry_sleep = 2000,
        timeout = 10,
    }
end)
```

---

## See Also

- [silly.store.mysql](./mysql.md) - MySQL database client
- [silly.store.redis](./redis.md) - Redis client
- [silly.net.grpc](../net/grpc.md) - gRPC client/server
- [silly.sync.mutex](../sync/mutex.md) - Local mutex
- [silly.encoding.json](../encoding/json.md) - JSON encoding/decoding
