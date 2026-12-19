---
title: silly.store.mysql
icon: database
category:
  - API Reference
tag:
  - Database
  - MySQL
  - Storage
---

# silly.store.mysql

`silly.store.mysql` is an asynchronous client for MySQL 5.x/8.x and MariaDB.
It supports connection pooling, prepared statements and transactions.

The driver uses the plugin named in the server handshake or authentication switch request.
It supports `mysql_native_password`, `caching_sha2_password` and `sha256_password`.
If the server does not advertise plugin negotiation, the driver uses `mysql_native_password`.
Login fails if the server requests an unsupported plugin.

## Module Import

```lua validate
local mysql = require "silly.store.mysql"
```

## Core Concepts

### Connection Pool

The connection pool manages the lifecycle of database connections, providing the following features:

- **Automatic Connection Management**: Creates connections on demand, reclaims when idle
- **Connection Reuse**: Reduces connection establishment overhead
- **Concurrency Control**: Limits maximum concurrent connections
- **Health Checks**: Automatically cleans up expired and idle connections
- **Wait Queue**: Automatically queues when connection pool is full

### Prepared Statements

All queries automatically use prepared statements:

- **Performance Optimization**: Statement caching reduces parsing overhead
- **Parameter binding** sends parameter values separately from the SQL statement.
- **Type Safety**: Automatic data type conversion
- **Transparent Usage**: Just use `?` placeholders

### Transaction Support

Use `db:acquire()` to check out a connection, then call `conn:begin()` to start a transaction.
After `conn:commit()` or `conn:rollback()` the caller keeps the connection.
Use `<close>` or call `conn:close()` to return it to the pool.

---

## Database API

### mysql.open(opts)

Create a database client (`db`) that owns a connection pool. Coroutines can share the client.

- **Parameters**:
  - `opts`: `table` - Connection pool configuration table
    - `addr`: `string` - Database address in format `"host:port"` (default `"127.0.0.1:3306"`)
    - `connect_timeout`: `integer|nil` (optional) - TCP connection timeout in milliseconds. Unset by default.
    - `user`: `string` - Username
    - `password`: `string` - Password
    - `database`: `string|nil` (optional) - Database name (default empty)
    - `charset`: `string|nil` (optional) - Character set (default `"_default"`, recommend `"utf8mb4"`)
    - `max_open_conns`: `integer|nil` (optional) - Maximum open connections, 0 means unlimited (default 0)
    - `max_idle_conns`: `integer|nil` (optional) - Maximum idle connections (default 0)
    - `max_idle_time`: `integer|nil` (optional) - Maximum idle time for connections (milliseconds), 0 means unlimited (default 0)
    - `max_lifetime`: `integer|nil` (optional) - Maximum connection lifetime (milliseconds), 0 means unlimited (default 0)
    - `max_packet_size`: `integer|nil` (optional) - Maximum incoming logical packet size in bytes, summed across fragment payloads (default 64 MiB). For query results, the limit applies to each encoded row. The entire result set can be larger. The driver returns an error and discards the connection if the limit is exceeded.
    - `max_stmts`: `integer|nil` (optional) - Maximum cached statements per physical connection (default 128). Use a non-negative integer. Set it to 0 to disable caching.
- **Returns**:
  - A database client (`db`). It opens connections on demand when you call `db:ping()`, `db:query()` or `db:acquire()`.
- **Example**:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        charset = "utf8mb4",
        max_open_conns = 10,
        max_idle_conns = 5,
        max_idle_time = 60000,
        max_lifetime = 3600000,
    }

    local ok, err = db:ping()
    if ok then
        print("Database connection successful")
    else
        print("Database connection failed:", err.message)
    end

    db:close()
end)
```

### db:close()

Close idle connections and cancel pending logins. Connections already checked out remain usable until their owners return them.

- **Parameters**: None
- **Returns**: None
- **Note**: New requests and callers waiting for a connection receive `nil, err_packet`. Calling `db:close()` again is safe.
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }

    local rows, err = db:query("SELECT 1 AS n")
    if not rows then
        print(err.message)
    end

    db:close()
end)
```

### db:ping()

Checks if the database connection is valid (asynchronous).

- **Parameters**: None
- **Returns**:
  - Success: `ok_packet, nil` - OK response packet and nil
  - Failure: `nil, err_packet` - nil and error packet
- **Async**: Suspends coroutine until response is received
- **Example**:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }

    local ok, err = db:ping()
    if ok then
        print("Database is alive")
        print("Server status:", ok.server_status)
    else
        print("Ping failed:", err.message)
    end

    db:close()
end)
```

### db:query(sql, ...)

Executes SQL query (asynchronous).

- **Parameters**:
  - `sql`: `string` - SQL statement, use `?` as parameter placeholder
  - `...`: Variable arguments - SQL parameter values (supports nil, boolean, number, string)
- **Returns**:
  - SELECT query: `row[], nil` - Result row array and nil
  - INSERT/UPDATE/DELETE: `ok_packet, nil` - OK response packet and nil
  - Failure: `nil, err_packet` - nil and error packet
- **Async**: Suspends coroutine until query completes
- **Note**:
  - Automatically uses prepared statements
  - Parameter types are automatically converted
  - nil parameter represents SQL NULL
  - The driver reads all result sets from a stored procedure and returns their rows in order in one array.
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local rows, err = db:query("SELECT ? + ? AS total", 2, 3)
    if rows then
        print(rows[1].total)
    else
        print(err.message)
    end

    db:close()
end)
```

### db:acquire()

Check out a connection for exclusive use. This returns `conn, nil` on success or `nil, err_packet` on failure.
If the pool is at capacity and no connection is idle, the coroutine waits.

Acquiring a connection does not start a transaction. Use `conn:query()` for all statements that need the same temporary table or session variables.
`db:query()` checks out a separate connection and can wait indefinitely if you hold the only one.

Only the coroutine that acquired the connection may use or close it. The handle exposes `connection_id` and `server_version`.
Use `<close>` or call `conn:close()` to return it. A failed acquisition leaves `conn` nil, so there is nothing to close.

---

## Connection API

Use the methods below on the handle returned by `db:acquire()`. Ending a transaction keeps that handle open.

### conn:begin()

Start a transaction on the current connection. This returns `ok_packet, nil` on success or `nil, err_packet` on failure.
A second call during a transaction returns `already in transaction` and leaves the active transaction intact.
After a commit or rollback, you can run more queries or start another transaction on the same connection.

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:begin()
    if not ok then
        db:close()
        print(err.message)
        return
    end

    local rows
    rows, err = conn:query("SELECT CONNECTION_ID() AS id")
    if not rows then
        db:close()
        print(err.message)
        return
    end
    print(rows[1].id)
    ok, err = conn:commit()
    if not ok then
        print(err.message)
    end

    db:close()
end)
```

### conn:query(sql, ...)

Run the query on this connection. If a transaction is active, the query runs in that transaction.

- **Parameters**: Same as `db:query()`
- **Returns**: Same as `db:query()`
- **Async**: Suspends coroutine until query completes
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:query("CREATE TEMPORARY TABLE products (id INT, stock INT)")
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:query("INSERT INTO products VALUES (?, ?)", 1, 100)
    if not ok then
        db:close()
        print(err.message)
        return
    end
    local rows, err = conn:query("SELECT stock FROM products WHERE id = ?", 1)
    if rows then
        print(rows[1].stock)
    else
        print(err.message)
    end

    db:close()
end)
```

### conn:ping()

Check whether the connection is alive.

- **Parameters**: None
- **Returns**: Same as `db:ping()`
- **Async**: Suspends coroutine until response is received
- **Example**:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:ping()
    if ok then
        print("Connection is healthy")
    else
        print("Connection lost", err.message)
    end

    db:close()
end)
```

### conn:commit()

Commits transaction (asynchronous).

- **Parameters**: None
- **Returns**:
  - Success: `ok_packet, nil` - OK response packet and nil
  - Failure: `nil, err_packet` - nil and error packet
- **Async**: Suspends coroutine until commit completes
- **Note**:
  - You can keep using the connection after commit.
  - Repeated commits will return an error
  - Use `<close>` or `conn:close()` to return the connection.
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:query("CREATE TEMPORARY TABLE logs (id INT PRIMARY KEY)")
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:begin()
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:query("INSERT INTO logs VALUES (?)", 1)
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:commit()
    if not ok then
        db:close()
        print(err.message)
        return
    end

    local rows, err = conn:query("SELECT COUNT(*) AS n FROM logs")
    if rows then
        print(rows[1].n)  -- 1
    else
        print(err.message)
    end

    db:close()
end)
```

### conn:rollback()

Rolls back transaction (asynchronous).

- **Parameters**: None
- **Returns**:
  - Success: `ok_packet, nil` - OK response packet and nil
  - Failure: `nil, err_packet` - nil and error packet
- **Async**: Suspends coroutine until rollback completes
- **Note**:
  - You can keep using the connection after rollback.
  - Repeated rollbacks will return an error
  - Use `<close>` or `conn:close()` to return the connection.
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:query("CREATE TEMPORARY TABLE logs (id INT PRIMARY KEY)")
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:begin()
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:query("INSERT INTO logs VALUES (?)", 1)
    if not ok then
        db:close()
        print(err.message)
        return
    end
    ok, err = conn:rollback()
    if not ok then
        db:close()
        print(err.message)
        return
    end

    local rows, err = conn:query("SELECT COUNT(*) AS n FROM logs")
    if rows then
        print(rows[1].n)  -- 0
    else
        print(err.message)
    end

    db:close()
end)
```

### conn:close()

Release the connection and invalidate this handle.

- **Parameters**: None
- **Returns**: None
- **Note**:
  - Normal closure rolls back an unfinished transaction. When `<close>` runs during error handling, the driver discards the connection without waiting for a rollback response.
  - Repeated calls are safe. After closing, the handle cannot issue queries or affect a later transaction that reuses the connection
  - Connection is returned to pool or released
- **Example**:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }

    local conn, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end
    local rows, err = conn:query("SELECT 1")
    conn:close()
    if not rows then
        print(err.message)
    end

    do
        local other<close>, err = db:acquire()
        if not other then
            db:close()
            print(err.message)
            return
        end
        local ok, err = other:ping()
        if not ok then
            print(err.message)
        end
    end

    db:close()
end)
```

---

## Data Types

### ok_packet

Successful response packet (INSERT/UPDATE/DELETE/COMMIT/ROLLBACK).

- **Fields**:
  - `type`: `string` - Fixed as `"OK"`
  - `affected_rows`: `integer` - Number of affected rows
  - `last_insert_id`: `integer` - Last inserted auto-increment ID
  - `server_status`: `integer` - Server status flags
  - `warning_count`: `integer` - Number of warnings
  - `message`: `string|nil` - Server message (optional)

### err_packet

Error response packet.

- **Fields**:
  - `type`: `string` - Fixed as `"ERR"`
  - `errno`: `integer|nil` - MySQL error code
  - `sqlstate`: `string|nil` - SQLSTATE error code
  - `message`: `string` - Error message

### row

Query result row.

- **Type**: `table` - Key-value table
- **Keys**: `string` - Column names (lowercase)
- **Values**: Data types automatically converted based on MySQL types:
  - `TINYINT/SMALLINT/INT/BIGINT` → `integer`
  - `FLOAT/DOUBLE` → `number`
  - `DECIMAL` → `string`
  - `VARCHAR/TEXT/BLOB` → `string`
  - `DATE/TIME/DATETIME/TIMESTAMP` → `string`
  - `NULL` → `nil`

---

## Usage Examples

### Example 1: Basic CRUD Operations

Complete create, read, update, delete example:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create table
    conn:query([[
        CREATE TEMPORARY TABLE users (
            id INT PRIMARY KEY AUTO_INCREMENT,
            username VARCHAR(50) UNIQUE NOT NULL,
            email VARCHAR(100),
            age INT,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        )
    ]])

    -- INSERT - Insert data
    local res, err = conn:query(
        "INSERT INTO users (username, email, age) VALUES (?, ?, ?)",
        "alice", "alice@example.com", 30
    )
    if not res then
        db:close()
        print(err.message)
        return
    end
    print("Inserted user ID:", res.last_insert_id)

    -- Batch insert
    conn:query("INSERT INTO users (username, age) VALUES (?, ?)", "bob", 25)
    conn:query("INSERT INTO users (username, age) VALUES (?, ?)", "charlie", 35)

    -- SELECT - Query data
    res, err = conn:query("SELECT * FROM users WHERE age >= ?", 30)
    if not res then
        db:close()
        print(err.message)
        return
    end
    print("Found users:", #res)
    for _, user in ipairs(res) do
        print(string.format("  ID=%d, username=%s, age=%d",
            user.id, user.username, user.age))
    end

    -- UPDATE - Update data
    res, err = conn:query("UPDATE users SET age = ? WHERE username = ?", 31, "alice")
    if not res then
        db:close()
        print(err.message)
        return
    end
    print("Updated rows:", res.affected_rows)

    -- DELETE - Delete data
    res, err = conn:query("DELETE FROM users WHERE username = ?", "bob")
    if not res then
        db:close()
        print(err.message)
        return
    end
    print("Deleted rows:", res.affected_rows)

    db:close()
end)
```

### Example 2: Transaction Processing

Bank transfer transaction example:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create accounts table
    conn:query([[
        CREATE TEMPORARY TABLE accounts (
            id INT PRIMARY KEY,
            name VARCHAR(50),
            balance DECIMAL(10, 2)
        )
    ]])
    conn:query("INSERT INTO accounts VALUES (1, 'Alice', 1000.00)")
    conn:query("INSERT INTO accounts VALUES (2, 'Bob', 500.00)")

    -- Transfer function
    local function transfer(from_id, to_id, amount)
        local started, err = conn:begin()
        if not started then
            return false, "Failed to begin transaction: " .. err.message
        end

        -- Check balance
        local res, err = conn:query("SELECT balance FROM accounts WHERE id = ?", from_id)
        if not res then
            conn:rollback()
            return false, "Query failed: " .. err.message
        end

        if #res == 0 then
            conn:rollback()
            return false, "Account not found"
        end

        local balance = tonumber(res[1].balance)
        if balance < amount then
            conn:rollback()
            return false, "Insufficient balance"
        end

        -- Debit
        res, err = conn:query(
            "UPDATE accounts SET balance = balance - ? WHERE id = ?",
            amount, from_id
        )
        if not res then
            conn:rollback()
            return false, "Debit failed: " .. err.message
        end

        -- Credit
        res, err = conn:query(
            "UPDATE accounts SET balance = balance + ? WHERE id = ?",
            amount, to_id
        )
        if not res then
            conn:rollback()
            return false, "Credit failed: " .. err.message
        end

        -- Commit transaction
        local ok, err = conn:commit()
        if not ok then
            return false, "Commit failed: " .. err.message
        end

        return true, "Transfer successful"
    end

    -- Execute transfer
    local ok, msg = transfer(1, 2, 100)
    print(msg)

    -- Verify results
    local res, err = conn:query("SELECT * FROM accounts ORDER BY id")
    if not res then
        db:close()
        print(err.message)
        return
    end
    for _, account in ipairs(res) do
        print(string.format("%s: $%.2f", account.name, account.balance))
    end

    db:close()
end)
```

### Example 3: Connection Pool Configuration

Production environment connection pool configuration example:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "app_user",
        password = "secure_password",
        database = "production_db",
        charset = "utf8mb4",
        -- Limit to 20 concurrent connections
        max_open_conns = 20,
        -- Keep 5 idle connections for fast response
        max_idle_conns = 5,
        -- Close idle connections after 10 minutes
        max_idle_time = 600000,
        -- Connections last at most 1 hour
        max_lifetime = 3600000,
        -- Limit incoming logical packets to 64 MiB
        max_packet_size = 64 * 1024 * 1024,
    }

    -- Periodic health check (demo runs 2 times)
    local function health_check()
        for i = 1, 2 do
            local ok, err = db:ping()
            if ok then
                print("Database healthy")
            else
                print("Database unhealthy:", err.message)
            end
            if i < 2 then
                silly.sleep(30000)  -- Check every 30 seconds
            end
        end
    end

    task.fork(health_check)

    -- Application logic...
    local res = db:query("SELECT COUNT(*) as count FROM users")
    print("Total users:", res[1].count)

    -- Graceful shutdown
    db:close()
end)
```

### Example 4: NULL Value Handling

Example of handling NULL values:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create table (allow NULL)
    conn:query([[
        CREATE TEMPORARY TABLE profiles (
            id INT PRIMARY KEY AUTO_INCREMENT,
            username VARCHAR(50) NOT NULL,
            email VARCHAR(100),
            phone VARCHAR(20)
        )
    ]])

    -- Insert data with NULL
    conn:query(
        "INSERT INTO profiles (username, email, phone) VALUES (?, ?, ?)",
        "alice", "alice@example.com", nil  -- phone is NULL
    )
    conn:query(
        "INSERT INTO profiles (username, email, phone) VALUES (?, ?, ?)",
        "bob", nil, "1234567890"  -- email is NULL
    )

    -- Query and handle NULL
    local res = conn:query("SELECT * FROM profiles")
    for _, profile in ipairs(res) do
        print(string.format(
            "Username: %s, Email: %s, Phone: %s",
            profile.username,
            profile.email or "N/A",
            profile.phone or "N/A"
        ))
    end

    -- Query NULL values
    res = conn:query("SELECT * FROM profiles WHERE email IS NULL")
    print("Profiles without email:", #res)

    db:close()
end)
```

### Example 5: Date and Time Types

Handling date and time types:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create table
    conn:query([[
        CREATE TEMPORARY TABLE events (
            id INT PRIMARY KEY AUTO_INCREMENT,
            name VARCHAR(100),
            event_date DATE,
            event_time TIME,
            created_at DATETIME,
            updated_at TIMESTAMP
        )
    ]])

    -- Insert date/time data
    conn:query([[
        INSERT INTO events (name, event_date, event_time, created_at)
        VALUES (?, ?, ?, ?)
    ]], "Conference", "2025-12-25", "14:30:00", "2025-10-13 10:00:00")

    -- Query date/time
    local res = conn:query("SELECT * FROM events WHERE event_date >= ?", "2025-01-01")
    for _, event in ipairs(res) do
        print(string.format(
            "Event: %s, Date: %s, Time: %s, Created: %s",
            event.name,
            event.event_date,
            event.event_time,
            event.created_at
        ))
    end

    -- Use MySQL functions like NOW()
    conn:query([[
        INSERT INTO events (name, event_date, event_time, created_at)
        VALUES (?, CURDATE(), CURTIME(), NOW())
    ]], "Today's Event")

    res = conn:query("SELECT name, created_at FROM events WHERE DATE(created_at) = CURDATE()")
    print("Today's events:", #res)

    db:close()
end)
```

### Example 6: Large Data Handling

Best practices for handling large amounts of data:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        max_packet_size = 64 * 1024 * 1024,  -- 64 MiB
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create table
    conn:query([[
        CREATE TEMPORARY TABLE documents (
            id INT PRIMARY KEY AUTO_INCREMENT,
            title VARCHAR(200),
            content TEXT
        )
    ]])

    -- Batch insert (process in batches)
    local batch_size = 100
    local total_docs = 500

    for batch_start = 1, total_docs, batch_size do
        local batch_end = math.min(batch_start + batch_size - 1, total_docs)

        for i = batch_start, batch_end do
            conn:query(
                "INSERT INTO documents (title, content) VALUES (?, ?)",
                string.format("Document %d", i),
                string.rep("Content ", 100)  -- Simulate larger content
            )
        end

        print(string.format("Inserted documents %d-%d", batch_start, batch_end))
    end

    -- Paginated query for large result sets
    local page_size = 50
    local page = 1

    while true do
        local offset = (page - 1) * page_size
        local res = conn:query(
            "SELECT id, title FROM documents ORDER BY id LIMIT ? OFFSET ?",
            page_size, offset
        )

        if #res == 0 then
            break
        end

        print(string.format("Page %d: %d documents", page, #res))
        page = page + 1
    end

    -- Query statistics
    local res = conn:query([[
        SELECT
            COUNT(*) as total,
            AVG(LENGTH(content)) as avg_size,
            MAX(LENGTH(content)) as max_size
        FROM documents
    ]])
    print(string.format(
        "Total: %d, Avg size: %.0f bytes, Max size: %d bytes",
        res[1].total, res[1].avg_size, res[1].max_size
    ))

    db:close()
end)
```

### Example 7: Concurrent Queries

Using coroutines for concurrent queries:

```lua validate
local mysql = require "silly.store.mysql"
local waitgroup = require "silly.sync.waitgroup"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        max_open_conns = 5,  -- Allow 5 concurrent connections
    }

    local wg = waitgroup.new()
    local results = {}
    for i = 1, 5 do
        wg:fork(function()
            local rows, err = db:query("SELECT ? AS n, CONNECTION_ID() AS id", i)
            results[i] = rows and rows[1] or err
        end)
    end
    wg:wait()
    for i = 1, 5 do
        local result = results[i]
        if result.message then
            print(result.message)
        else
            print(result.n, result.id)
        end
    end

    db:close()
end)
```

### Example 8: Error Handling

Complete error handling example:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Helper function: Safe query execution
    local function safe_query(conn, sql, ...)
        local res, err = conn:query(sql, ...)
        if not res then
            print("Query failed:", sql)
            print("Error code:", err.errno or "N/A")
            print("SQL state:", err.sqlstate or "N/A")
            print("Message:", err.message)
            return nil
        end
        return res
    end

    -- Create table
    conn:query([[
        CREATE TEMPORARY TABLE products (
            id INT PRIMARY KEY,
            name VARCHAR(50) UNIQUE
        )
    ]])

    -- Successful insert
    local res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 1, "Product A")
    if res then
        print("Insert successful, affected rows:", res.affected_rows)
    end

    -- Duplicate primary key error
    res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 1, "Product B")
    -- Output: Error code: 1062, Message: Duplicate entry '1' for key 'PRIMARY'

    -- UNIQUE constraint error
    res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 3, "Product A")
    -- Output: Error code: 1062, Message: Duplicate entry 'Product A' for key 'name'

    -- Table doesn't exist error
    res = safe_query(conn, "SELECT * FROM non_existent_table")
    -- Output: Error code: 1146, Message: Table '*.non_existent_table' doesn't exist

    -- Syntax error
    res = safe_query(conn, "SELCT * FROM products")
    -- Output: Error code: 1064, Message: You have an error in your SQL syntax

    -- Connection error handling
    local bad_db = mysql.open {
        addr = "127.0.0.1:3307",  -- Wrong port
        user = "root",
        password = "root",
    }
    res, err = bad_db:ping()
    if not res then
        print("Connection error:", err.message)
    end

    bad_db:close()
    db:close()
end)
```

---

## Notes

### 1. Coroutine Requirement

All database operations must be executed in coroutines:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

-- Wrong: Cannot call in main thread
-- local db = mysql.open{...}
-- db:query("SELECT 1")  -- Will hang causing deadlock

-- Correct: Call in coroutine
task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }
    local res = db:query("SELECT 1")
    -- ...
    db:close()
end)
```

### 2. Connection Pool Lifecycle

Connection pools should be created at application startup and destroyed at shutdown, not created for each query:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

-- Not recommended: Create connection pool for each query
task.fork(function()
    local db = mysql.open{addr = "127.0.0.1:3306", user = "root", password = "root"}
    db:query("SELECT 1")
    db:close()
end)

-- Recommended: Reuse connection pool
local db = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 10,
    max_idle_conns = 5,
}

task.fork(function()
    -- Query 1
    db:query("SELECT 1")
end)

task.fork(function()
    -- Query 2 (reuse connection pool)
    db:query("SELECT 2")
end)
```

### 3. Returning connections

The `<close>` variable returns the connection on every exit from `lookup`, including the error path.

```lua validate
local function lookup(db, id)
    local conn<close>, err = db:acquire()
    if not conn then
        return nil, err
    end
    local rows, err = conn:query("SELECT ? AS id", id)
    if not rows then
        return nil, err
    end
    return rows[1], nil
end
```

### 4. Parameter Types

SQL parameters support the following Lua types:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    conn:query([[
        CREATE TEMPORARY TABLE types_test (
            id INT,
            str VARCHAR(50),
            num INT,
            flag BOOLEAN,
            nullable VARCHAR(50)
        )
    ]])

    -- Supported types
    conn:query(
        "INSERT INTO types_test VALUES (?, ?, ?, ?, ?)",
        123,         -- number → INT
        "hello",     -- string → VARCHAR
        42,          -- number → INT
        true,        -- boolean → 1 (TINYINT)
        nil          -- nil → NULL
    )

    local res = conn:query("SELECT * FROM types_test")
    local row = res[1]
    assert(row.id == 123)
    assert(row.str == "hello")
    assert(row.num == 42)
    assert(row.flag == 1)  -- boolean reads back as integer
    assert(row.nullable == nil)

    db:close()
end)
```

### 5. Character Set Configuration

Recommend using `utf8mb4` character set to support full Unicode (including emoji):

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        charset = "utf8mb4",  -- Support emoji and full Unicode
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    conn:query([[
        CREATE TEMPORARY TABLE messages (
            id INT PRIMARY KEY AUTO_INCREMENT,
            content VARCHAR(200)
        ) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci
    ]])

    -- Insert text containing emoji
    conn:query("INSERT INTO messages (content) VALUES (?)", "Hello 👋 World 🌍!")

    local res = conn:query("SELECT * FROM messages")
    print(res[1].content)  -- Output: Hello 👋 World 🌍!

    db:close()
end)
```

### 6. Error Handling

Always check return values and handle errors:

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
    }

    local rows, err = db:query("SELECT 1 AS num")
    if rows then
        print(rows[1].num)
    else
        print(err.errno, err.message)
    end

    db:close()
end)
```

### 7. Prepared Statement Caching

Each physical connection caches prepared statements by SQL text. Changing only the bound values reuses the cached statement. Returning the connection to the pool preserves its cache as long as the connection stays open.
When the cache is full, the driver closes the least recently used statement on the server before preparing a new one. With `max_stmts = 0`, the driver prepares each statement and closes it after execution.

The example runs queries 1, 2, 1 and 3 on one connection. Reusing query 1 makes query 2 the one evicted when query 3 arrives.

```lua validate
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        max_stmts = 2,
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local sql = {"SELECT ? AS n", "SELECT ? + 1 AS n", "SELECT ? * 2 AS n"}
    for i, index in ipairs({1, 2, 1, 3}) do
        local rows, err = conn:query(sql[index], i)
        if not rows then
            print(err.message)
            break
        end
        print(rows[1].n)
    end
    db:close()
end)
```

### 8. Connection Pool Configuration Recommendations

Configure connection pool based on application load:

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"

-- Low load application (e.g., internal tools)
local db_low = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 5,
    max_idle_conns = 2,
    max_idle_time = 300000, -- 5 minutes
    max_lifetime = 1800000, -- 30 minutes
}

-- Medium load application (e.g., small API service)
local db_medium = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 20,
    max_idle_conns = 5,
    max_idle_time = 600000, -- 10 minutes
    max_lifetime = 3600000, -- 1 hour
}

-- High load application (e.g., large web service)
local db_high = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 100,
    max_idle_conns = 20,
    max_idle_time = 300000, -- 5 minutes (quick release)
    max_lifetime = 3600000, -- 1 hour
}

local task = require "silly.task"

task.fork(function()
    -- Use appropriate connection pool...
    db_low:close()
    db_medium:close()
    db_high:close()
end)
```

---

## Performance Recommendations

### 1. Use Prepared Statements

Use bound parameters to keep the SQL text identical across calls.

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    local ok, err = conn:query("CREATE TEMPORARY TABLE perf_test (id INT, val INT)")
    if not ok then
        db:close()
        print(err.message)
        return
    end

    -- Efficient: SQL is identical, reuses prepared statement
    local start = time.monotonic()
    for i = 1, 1000 do
        ok, err = conn:query("INSERT INTO perf_test VALUES (?, ?)", i, i * 10)
        if not ok then
            db:close()
            print(err.message)
            return
        end
    end
    local elapsed = time.monotonic() - start
    print(string.format("Prepared statement: %.2f ms", elapsed))

    db:close()
end)
```

### 2. Batch Operations

Use batch insert for large data operations:

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    conn:query("CREATE TEMPORARY TABLE batch_test (id INT, val INT)")

    -- Inefficient: Insert row by row
    local start = time.monotonic()
    for i = 1, 100 do
        conn:query("INSERT INTO batch_test VALUES (?, ?)", i, i)
    end
    print("Individual inserts:", time.monotonic() - start, "ms")

    -- Efficient: Batch insert (build large SQL)
    local values = {}
    for i = 1, 100 do
        table.insert(values, string.format("(%d, %d)", i, i))
    end
    start = time.monotonic()
    conn:query("INSERT INTO batch_test VALUES " .. table.concat(values, ","))
    print("Batch insert:", time.monotonic() - start, "ms")

    db:close()
end)
```

### 3. Proper Connection Pool Configuration

Adjust connection pool size based on concurrency:

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local waitgroup = require "silly.sync.waitgroup"
local task = require "silly.task"

task.fork(function()
    -- Scenario: 10 concurrent queries
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        max_open_conns = 10,  -- Match concurrency
        max_idle_conns = 5,   -- Keep half idle connections
    }

    local wg = waitgroup.new()
    local start = time.monotonic()

    for i = 1, 10 do
        wg:fork(function()
            db:query("SELECT SLEEP(0.1)")
        end)
    end

    wg:wait()
    local elapsed = time.monotonic() - start
    print(string.format("10 concurrent queries: %.0f ms", elapsed))

    db:close()
end)
```

### 4. Batch commits on one connection

Compare individual commits and a single batch commit using the same connection.

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    conn:query("CREATE TEMPORARY TABLE txn_test (id INT, val INT)")

    -- Inefficient: Each query commits separately
    local start = time.monotonic()
    for i = 1, 100 do
        conn:query("INSERT INTO txn_test VALUES (?, ?)", i, i)
    end
    print("Without transaction:", time.monotonic() - start, "ms")

    conn:query("DELETE FROM txn_test")

    -- Efficient: Batch operations in one transaction
    start = time.monotonic()
    local ok, err = conn:begin()
    if not ok then
        db:close()
        print(err.message)
        return
    end
    for i = 1, 100 do
        conn:query("INSERT INTO txn_test VALUES (?, ?)", i, i)
    end
    ok, err = conn:commit()
    if not ok then
        db:close()
        print(err.message)
        return
    end
    print("With transaction:", time.monotonic() - start, "ms")

    db:close()
end)
```

### 5. Index Optimization

Use indexes appropriately to speed up queries:

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

task.fork(function()
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
    }

    local conn<close>, err = db:acquire()
    if not conn then
        db:close()
        print(err.message)
        return
    end

    -- Create table and add indexes
    conn:query([[
        CREATE TEMPORARY TABLE indexed_test (
            id INT PRIMARY KEY AUTO_INCREMENT,
            user_id INT,
            email VARCHAR(100),
            created_at TIMESTAMP,
            INDEX idx_user_id (user_id),
            INDEX idx_email (email)
        )
    ]])

    -- Insert test data
    for i = 1, 1000 do
        conn:query(
            "INSERT INTO indexed_test (user_id, email) VALUES (?, ?)",
            i % 100,
            string.format("user%d@example.com", i)
        )
    end

    -- Indexed query (fast)
    local start = time.monotonic()
    local res = conn:query("SELECT * FROM indexed_test WHERE user_id = ?", 50)
    print(string.format("Indexed query: %.2f ms, rows: %d",
        time.monotonic() - start, #res))

    -- Use EXPLAIN to analyze query
    res = conn:query("EXPLAIN SELECT * FROM indexed_test WHERE user_id = ?", 50)
    print("Query uses index:", res[1].key)

    db:close()
end)
```

---

## See Also

- [silly](../silly.md) - Core module
- [silly.store.redis](./redis.md) - Redis client
- [silly.store.etcd](./etcd.md) - Etcd client
- [silly.sync.waitgroup](../sync/waitgroup.md) - Coroutine wait group
- [silly.encoding.json](../encoding/json.md) - JSON encoding/decoding
