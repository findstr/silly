---
title: silly.store.mysql
icon: database
category:
  - API参考
tag:
  - 数据库
  - MySQL
  - 存储
---

# silly.store.mysql

`silly.store.mysql` 是面向 MySQL 5.x/8.x 和 MariaDB 的异步客户端，支持连接池、预处理语句和事务。

登录时，驱动根据服务端握手或认证切换请求选择 `mysql_native_password`、`caching_sha2_password` 或 `sha256_password`。
服务端未声明插件协商能力时，驱动使用 `mysql_native_password`。服务端指定其他插件时，登录会返回错误。

## 模块导入

```lua validate
local mysql = require "silly.store.mysql"
```

## 核心概念

### 连接池

连接池管理数据库连接的生命周期，提供以下特性：

- **自动连接管理**: 按需创建连接，空闲时回收
- **连接复用**: 减少连接建立开销
- **并发控制**: 限制最大并发连接数
- **健康检查**: 自动清理过期和空闲连接
- **等待队列**: 连接池满时自动排队等待

### 预处理语句

所有查询自动使用预处理语句（Prepared Statements）：

- **性能优化**: 语句缓存，减少解析开销
- **参数绑定**：驱动将参数值和 SQL 语句分开发送。
- **类型安全**: 自动处理数据类型转换
- **透明使用**: 使用 `?` 占位符即可

### 事务支持

用 `db:acquire()` 借出一条连接，在这条连接上调用 `conn:begin()` 开启事务。
`conn:commit()` 和 `conn:rollback()` 结束事务，连接仍由当前协程持有。
使用 `<close>` 或调用 `conn:close()` 归还连接。

---

## 数据库客户端 API

### mysql.open(opts)

创建数据库客户端 `db`。它在内部管理连接池，可以由多个协程共享。

- **参数**:
  - `opts`: `table` - 连接池配置表
    - `addr`: `string` - 数据库地址，格式 `"host:port"`（默认 `"127.0.0.1:3306"`）
    - `connect_timeout`: `integer|nil` (可选) - TCP 建连超时（毫秒）；不设置时不指定建连期限
    - `user`: `string` - 用户名
    - `password`: `string` - 密码
    - `database`: `string|nil` (可选) - 数据库名（默认空）
    - `charset`: `string|nil` (可选) - 字符集（默认 `"_default"`，推荐 `"utf8mb4"`）
    - `max_open_conns`: `integer|nil` (可选) - 最大打开连接数，0 表示无限制（默认 0）
    - `max_idle_conns`: `integer|nil` (可选) - 最大空闲连接数（默认 0）
    - `max_idle_time`: `integer|nil` (可选) - 连接最大空闲时间（毫秒），0 表示不限制（默认 0）
    - `max_lifetime`: `integer|nil` (可选) - 连接最大生命周期（毫秒），0 表示不限制（默认 0）
    - `max_packet_size`: `integer|nil` (可选) - 单个接收逻辑包的字节上限，按所有分片的有效载荷合计（默认 64 MiB）。查询结果按编码后的单行计算，整个结果集可以超过此上限。超限时驱动返回错误并丢弃连接。
    - `max_stmts`: `integer|nil` (可选) - 每条物理连接缓存的预处理语句数上限。取非负整数，默认 128，设为 0 禁用缓存。
- **返回值**:
  - 返回数据库客户端 `db`。调用 `db:ping()`、`db:query()` 或 `db:acquire()` 时按需建立连接。
- **示例**:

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

关闭空闲连接并取消正在进行的登录。已经借出的连接可以继续使用，归还时会被关闭。

- **参数**: 无
- **返回值**: 无
- **注意**: 等待连接的协程和后续请求都会收到 `nil, err_packet`。重复调用 `db:close()` 是安全的。
- **示例**:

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

检查与数据库的连接是否有效（异步）。

- **参数**: 无
- **返回值**:
  - 成功: `ok_packet, nil` - OK 响应包和 nil
  - 失败: `nil, err_packet` - nil 和错误包
- **异步**: 会挂起协程直到收到响应
- **示例**:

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

执行 SQL 查询（异步）。

- **参数**:
  - `sql`: `string` - SQL 语句，使用 `?` 作为参数占位符
  - `...`: 可变参数 - SQL 参数值（支持 nil, boolean, number, string）
- **返回值**:
  - SELECT 查询: `row[], nil` - 结果行数组和 nil
  - INSERT/UPDATE/DELETE: `ok_packet, nil` - OK 响应包和 nil
  - 失败: `nil, err_packet` - nil 和错误包
- **异步**: 会挂起协程直到查询完成
- **注意**:
  - 自动使用预处理语句
  - 参数类型自动转换
  - nil 参数表示 SQL NULL
  - 存储过程的多个结果集会被完整读取，各结果集的行按顺序合并到返回数组
- **示例**:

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

从池中借出一条独占连接。成功返回 `conn, nil`，失败返回 `nil, err_packet`。
如果连接数已达上限且没有空闲连接，当前协程会等待。

借出连接时不会自动开启事务。需要连续使用同一份临时表或会话变量时，通过 `conn:query()` 执行所有相关语句。
`db:query()` 会单独借用连接，在池中只有一条连接且已被占用时可能一直等待。

只有借到连接的协程可以使用和归还它。句柄提供 `connection_id` 和 `server_version` 两个字段。
使用 `<close>` 或显式调用 `conn:close()` 归还连接。借用失败时 `conn` 为 `nil`，无需关闭。

---

## 连接 API

在 `db:acquire()` 返回的连接句柄上调用以下方法。结束事务后仍然可以使用该句柄。

### conn:begin()

在当前连接上开启事务。成功返回 `ok_packet, nil`，失败返回 `nil, err_packet`。
如果已经在事务中，再次调用会返回 `already in transaction`，原事务保持不变。
提交或回滚后可以在同一条连接上继续查询或再次开启事务。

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

在当前连接上执行查询。如果已开启事务，查询会加入该事务。

- **参数**: 同 `db:query()`
- **返回值**: 同 `db:query()`
- **异步**: 会挂起协程直到查询完成
- **示例**:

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

检查当前连接是否可用。

- **参数**: 无
- **返回值**: 同 `db:ping()`
- **异步**: 会挂起协程直到收到响应
- **示例**:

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

提交事务（异步）。

- **参数**: 无
- **返回值**:
  - 成功: `ok_packet, nil` - OK 响应包和 nil
  - 失败: `nil, err_packet` - nil 和错误包
- **异步**: 会挂起协程直到提交完成
- **注意**:
  - 提交后可以继续使用这条连接。
  - 重复提交会返回错误
  - 使用 `<close>` 或 `conn:close()` 归还连接。
- **示例**:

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

回滚事务（异步）。

- **参数**: 无
- **返回值**:
  - 成功: `ok_packet, nil` - OK 响应包和 nil
  - 失败: `nil, err_packet` - nil 和错误包
- **异步**: 会挂起协程直到回滚完成
- **注意**:
  - 回滚后可以继续使用这条连接。
  - 重复回滚会返回错误
  - 使用 `<close>` 或 `conn:close()` 归还连接。
- **示例**:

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

归还连接并使当前句柄失效。

- **参数**: 无
- **返回值**: 无
- **注意**:
  - 正常关闭时会自动回滚未结束的事务。因异常触发 `<close>` 时，驱动直接丢弃连接，不等待回滚响应。
  - 可以重复调用。关闭后，该句柄不能再执行查询，也不会影响复用同一物理连接的后续事务
  - 连接归还到池中或释放
- **示例**:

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

## 数据类型

### ok_packet

执行成功的响应包（INSERT/UPDATE/DELETE/COMMIT/ROLLBACK）。

- **字段**:
  - `type`: `string` - 固定为 `"OK"`
  - `affected_rows`: `integer` - 受影响的行数
  - `last_insert_id`: `integer` - 最后插入的自增 ID
  - `server_status`: `integer` - 服务器状态标志
  - `warning_count`: `integer` - 警告数量
  - `message`: `string|nil` - 服务器消息（可选）

### err_packet

错误响应包。

- **字段**:
  - `type`: `string` - 固定为 `"ERR"`
  - `errno`: `integer|nil` - MySQL 错误码
  - `sqlstate`: `string|nil` - SQLSTATE 错误码
  - `message`: `string` - 错误消息

### row

查询结果行。

- **类型**: `table` - 键值对表
- **键**: `string` - 列名（小写）
- **值**: 数据类型根据 MySQL 类型自动转换：
  - `TINYINT/SMALLINT/INT/BIGINT` → `integer`
  - `FLOAT/DOUBLE` → `number`
  - `DECIMAL` → `string`
  - `VARCHAR/TEXT/BLOB` → `string`
  - `DATE/TIME/DATETIME/TIMESTAMP` → `string`
  - `NULL` → `nil`

---

## 使用示例

### 示例1：基本 CRUD 操作

完整的增删改查示例：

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

    -- 创建表
    conn:query([[
        CREATE TEMPORARY TABLE users (
            id INT PRIMARY KEY AUTO_INCREMENT,
            username VARCHAR(50) UNIQUE NOT NULL,
            email VARCHAR(100),
            age INT,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        )
    ]])

    -- INSERT - 插入数据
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

    -- 批量插入
    conn:query("INSERT INTO users (username, age) VALUES (?, ?)", "bob", 25)
    conn:query("INSERT INTO users (username, age) VALUES (?, ?)", "charlie", 35)

    -- SELECT - 查询数据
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

    -- UPDATE - 更新数据
    res, err = conn:query("UPDATE users SET age = ? WHERE username = ?", 31, "alice")
    if not res then
        db:close()
        print(err.message)
        return
    end
    print("Updated rows:", res.affected_rows)

    -- DELETE - 删除数据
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

### 示例2：事务处理

银行转账事务示例：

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

    -- 创建账户表
    conn:query([[
        CREATE TEMPORARY TABLE accounts (
            id INT PRIMARY KEY,
            name VARCHAR(50),
            balance DECIMAL(10, 2)
        )
    ]])
    conn:query("INSERT INTO accounts VALUES (1, 'Alice', 1000.00)")
    conn:query("INSERT INTO accounts VALUES (2, 'Bob', 500.00)")

    -- 转账函数
    local function transfer(from_id, to_id, amount)
        local started, err = conn:begin()
        if not started then
            return false, "Failed to begin transaction: " .. err.message
        end

        -- 检查余额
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

        -- 扣款
        res, err = conn:query(
            "UPDATE accounts SET balance = balance - ? WHERE id = ?",
            amount, from_id
        )
        if not res then
            conn:rollback()
            return false, "Debit failed: " .. err.message
        end

        -- 到账
        res, err = conn:query(
            "UPDATE accounts SET balance = balance + ? WHERE id = ?",
            amount, to_id
        )
        if not res then
            conn:rollback()
            return false, "Credit failed: " .. err.message
        end

        -- 提交事务
        local ok, err = conn:commit()
        if not ok then
            return false, "Commit failed: " .. err.message
        end

        return true, "Transfer successful"
    end

    -- 执行转账
    local ok, msg = transfer(1, 2, 100)
    print(msg)

    -- 验证结果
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

### 示例3：连接池配置

生产环境的连接池配置示例：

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
        -- 限制最大 20 个并发连接
        max_open_conns = 20,
        -- 保持 5 个空闲连接以快速响应
        max_idle_conns = 5,
        -- 空闲连接 10 分钟后关闭
        max_idle_time = 600000,
        -- 连接最多使用 1 小时
        max_lifetime = 3600000,
        -- 单个接收逻辑包上限为 64 MiB
        max_packet_size = 64 * 1024 * 1024,
    }

    -- 定期健康检查（演示运行 2 次）
    local function health_check()
        for i = 1, 2 do
            local ok, err = db:ping()
            if ok then
                print("Database healthy")
            else
                print("Database unhealthy:", err.message)
            end
            if i < 2 then
                silly.sleep(30000)  -- 每 30 秒检查一次
            end
        end
    end

    task.fork(health_check)

    -- 应用逻辑...
    local res = db:query("SELECT COUNT(*) as count FROM users")
    print("Total users:", res[1].count)

    -- 优雅关闭
    db:close()
end)
```

### 示例4：NULL 值处理

处理 NULL 值的示例：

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

    -- 创建表（允许 NULL）
    conn:query([[
        CREATE TEMPORARY TABLE profiles (
            id INT PRIMARY KEY AUTO_INCREMENT,
            username VARCHAR(50) NOT NULL,
            email VARCHAR(100),
            phone VARCHAR(20)
        )
    ]])

    -- 插入包含 NULL 的数据
    conn:query(
        "INSERT INTO profiles (username, email, phone) VALUES (?, ?, ?)",
        "alice", "alice@example.com", nil  -- phone 为 NULL
    )
    conn:query(
        "INSERT INTO profiles (username, email, phone) VALUES (?, ?, ?)",
        "bob", nil, "1234567890"  -- email 为 NULL
    )

    -- 查询并处理 NULL
    local res = conn:query("SELECT * FROM profiles")
    for _, profile in ipairs(res) do
        print(string.format(
            "Username: %s, Email: %s, Phone: %s",
            profile.username,
            profile.email or "N/A",
            profile.phone or "N/A"
        ))
    end

    -- 查询 NULL 值
    res = conn:query("SELECT * FROM profiles WHERE email IS NULL")
    print("Profiles without email:", #res)

    db:close()
end)
```

### 示例5：日期和时间类型

处理日期和时间类型：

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

    -- 创建表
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

    -- 插入日期时间数据
    conn:query([[
        INSERT INTO events (name, event_date, event_time, created_at)
        VALUES (?, ?, ?, ?)
    ]], "Conference", "2025-12-25", "14:30:00", "2025-10-13 10:00:00")

    -- 查询日期时间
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

    -- 使用 NOW() 等 MySQL 函数
    conn:query([[
        INSERT INTO events (name, event_date, event_time, created_at)
        VALUES (?, CURDATE(), CURTIME(), NOW())
    ]], "Today's Event")

    res = conn:query("SELECT name, created_at FROM events WHERE DATE(created_at) = CURDATE()")
    print("Today's events:", #res)

    db:close()
end)
```

### 示例6：大数据量处理

处理大数据量的最佳实践：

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

    -- 创建表
    conn:query([[
        CREATE TEMPORARY TABLE documents (
            id INT PRIMARY KEY AUTO_INCREMENT,
            title VARCHAR(200),
            content TEXT
        )
    ]])

    -- 批量插入（分批处理）
    local batch_size = 100
    local total_docs = 500

    for batch_start = 1, total_docs, batch_size do
        local batch_end = math.min(batch_start + batch_size - 1, total_docs)

        for i = batch_start, batch_end do
            conn:query(
                "INSERT INTO documents (title, content) VALUES (?, ?)",
                string.format("Document %d", i),
                string.rep("Content ", 100)  -- 模拟较大内容
            )
        end

        print(string.format("Inserted documents %d-%d", batch_start, batch_end))
    end

    -- 分页查询大结果集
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

    -- 查询统计信息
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

### 示例7：并发查询

使用协程实现并发查询：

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
        max_open_conns = 5,  -- 允许 5 个并发连接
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

### 示例8：错误处理

完整的错误处理示例：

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

    -- 辅助函数：安全执行查询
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

    -- 创建表
    conn:query([[
        CREATE TEMPORARY TABLE products (
            id INT PRIMARY KEY,
            name VARCHAR(50) UNIQUE
        )
    ]])

    -- 成功插入
    local res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 1, "Product A")
    if res then
        print("Insert successful, affected rows:", res.affected_rows)
    end

    -- 重复主键错误
    res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 1, "Product B")
    -- 输出: Error code: 1062, Message: Duplicate entry '1' for key 'PRIMARY'

    -- UNIQUE 约束错误
    res = safe_query(conn, "INSERT INTO products VALUES (?, ?)", 3, "Product A")
    -- 输出: Error code: 1062, Message: Duplicate entry 'Product A' for key 'name'

    -- 表不存在错误
    res = safe_query(conn, "SELECT * FROM non_existent_table")
    -- 输出: Error code: 1146, Message: Table '*.non_existent_table' doesn't exist

    -- 语法错误
    res = safe_query(conn, "SELCT * FROM products")
    -- 输出: Error code: 1064, Message: You have an error in your SQL syntax

    -- 连接错误处理
    local bad_db = mysql.open {
        addr = "127.0.0.1:3307",  -- 错误端口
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

## 注意事项

### 1. 协程要求

所有数据库操作必须在协程中执行：

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

-- 错误：不能在主线程调用
-- local db = mysql.open{...}
-- db:query("SELECT 1")  -- 会挂起导致死锁

-- 正确：在协程中调用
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

### 2. 连接池生命周期

连接池应该在应用启动时创建，关闭时销毁，而不是每次查询都创建：

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"
local task = require "silly.task"

-- 不推荐：每次查询创建连接池
task.fork(function()
    local db = mysql.open{addr = "127.0.0.1:3306", user = "root", password = "root"}
    db:query("SELECT 1")
    db:close()
end)

-- 推荐：复用连接池
local db = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 10,
    max_idle_conns = 5,
}

task.fork(function()
    -- 查询 1
    db:query("SELECT 1")
end)

task.fork(function()
    -- 查询 2（复用连接池）
    db:query("SELECT 2")
end)
```

### 3. 归还连接

`lookup` 返回时，`<close>` 会自动归还连接，提前返回错误时也一样。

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

### 4. 参数类型

SQL 参数支持以下 Lua 类型：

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

    -- 支持的类型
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
    assert(row.flag == 1)  -- boolean 读回为整数
    assert(row.nullable == nil)

    db:close()
end)
```

### 5. 字符集配置

推荐使用 `utf8mb4` 字符集以支持完整的 Unicode（包括 emoji）：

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
        charset = "utf8mb4",  -- 支持 emoji 和完整 Unicode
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

    -- 插入包含 emoji 的文本
    conn:query("INSERT INTO messages (content) VALUES (?)", "Hello 👋 World 🌍!")

    local res = conn:query("SELECT * FROM messages")
    print(res[1].content)  -- 输出: Hello 👋 World 🌍!

    db:close()
end)
```

### 6. 错误处理

始终检查返回值并处理错误：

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

### 7. 预处理语句缓存

每条物理连接按 SQL 文本缓存预处理语句。只改变参数值时可以复用缓存。连接归还后，只要物理连接还在，缓存就会保留。
缓存已满时，驱动先在服务端关闭最久未使用的语句，再准备新语句。设置 `max_stmts = 0` 后仍会使用预处理协议，每次执行完就关闭语句。

下面的示例在同一条连接上依次执行第 1、2、1、3 条语句。第 1 条刚刚复用过，因此准备第 3 条时会淘汰第 2 条。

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

### 8. 连接池配置建议

根据应用负载合理配置连接池：

```lua validate
local silly = require "silly"
local mysql = require "silly.store.mysql"

-- 低负载应用（如内部工具）
local db_low = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 5,
    max_idle_conns = 2,
    max_idle_time = 300000, -- 5 分钟
    max_lifetime = 1800000, -- 30 分钟
}

-- 中等负载应用（如小型 API 服务）
local db_medium = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 20,
    max_idle_conns = 5,
    max_idle_time = 600000, -- 10 分钟
    max_lifetime = 3600000, -- 1 小时
}

-- 高负载应用（如大型 Web 服务）
local db_high = mysql.open {
    addr = "127.0.0.1:3306",
    user = "root",
    password = "root",
    max_open_conns = 100,
    max_idle_conns = 20,
    max_idle_time = 300000, -- 5 分钟（快速释放）
    max_lifetime = 3600000, -- 1 小时
}

local task = require "silly.task"

task.fork(function()
    -- 使用相应的连接池...
    db_low:close()
    db_medium:close()
    db_high:close()
end)
```

---

## 性能建议

### 1. 使用预处理语句

将变化的值作为参数传入，保持 SQL 文本不变。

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

    -- 高效：SQL 相同，复用预处理语句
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

### 2. 批量操作

大量数据操作时使用批量插入：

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

    -- 低效：逐行插入
    local start = time.monotonic()
    for i = 1, 100 do
        conn:query("INSERT INTO batch_test VALUES (?, ?)", i, i)
    end
    print("Individual inserts:", time.monotonic() - start, "ms")

    -- 高效：批量插入（构建大 SQL）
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

### 3. 合理配置连接池

根据并发量调整连接池大小：

```lua validate
local time = require "silly.time"
local mysql = require "silly.store.mysql"
local waitgroup = require "silly.sync.waitgroup"
local task = require "silly.task"

task.fork(function()
    -- 场景：10 个并发查询
    local db = mysql.open {
        addr = "127.0.0.1:3306",
        user = "root",
        password = "root",
        database = "test",
        max_open_conns = 10,  -- 匹配并发数
        max_idle_conns = 5,   -- 保持一半空闲连接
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

### 4. 在同一连接上批量提交

在同一条连接上比较逐条提交和批量提交。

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

    -- 低效：每次查询单独提交
    local start = time.monotonic()
    for i = 1, 100 do
        conn:query("INSERT INTO txn_test VALUES (?, ?)", i, i)
    end
    print("Without transaction:", time.monotonic() - start, "ms")

    conn:query("DELETE FROM txn_test")

    -- 高效：批量操作在一个事务中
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

### 5. 索引优化

合理使用索引加速查询：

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

    -- 创建表并添加索引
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

    -- 插入测试数据
    for i = 1, 1000 do
        conn:query(
            "INSERT INTO indexed_test (user_id, email) VALUES (?, ?)",
            i % 100,
            string.format("user%d@example.com", i)
        )
    end

    -- 使用索引的查询（快）
    local start = time.monotonic()
    local res = conn:query("SELECT * FROM indexed_test WHERE user_id = ?", 50)
    print(string.format("Indexed query: %.2f ms, rows: %d",
        time.monotonic() - start, #res))

    -- 使用 EXPLAIN 分析查询
    res = conn:query("EXPLAIN SELECT * FROM indexed_test WHERE user_id = ?", 50)
    print("Query uses index:", res[1].key)

    db:close()
end)
```

---

## 参见

- [silly](../silly.md) - 核心模块
- [silly.store.redis](./redis.md) - Redis 客户端
- [silly.store.etcd](./etcd.md) - Etcd 客户端
- [silly.sync.waitgroup](../sync/waitgroup.md) - 协程等待组
- [silly.encoding.json](../encoding/json.md) - JSON 编解码
