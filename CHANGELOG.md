## Unreleased

### Added
- `net.free(ptr)` to release raw receive buffers.
- Optional HTTP/2 client PING keepalive for HTTP and gRPC.
- `headeronly` on HTTP/2 client streams identifies responses completed by their initial headers.
- `adt.queue:remove(value)`.
- `adt.list:movefront(value)` and `adt.list:moveback(value)`.
- Optional decoded field-list limit in `http2.hpack.unpack()`.
- `net.http.url` module with URL parsing (`parse`), resolution (`resolve`), reconstruction (`build`), query escaping/unescaping (`queryescape`, `queryunescape`), and path escaping/unescaping (`pathescape`, `pathunescape`).
- HTTP client redirect support (301/302/303/307/308) with loop detection and max redirect limit.
- `client.close()` to gracefully shut down pooled connections.

### Changed
- etcd: `client:watch()` waits for the server to confirm the watch. If the server rejects it, the call returns `nil, err`.
- Use `filter_put` and `filter_delete` to skip PUT and DELETE events in etcd watches. `client:watch()` ignores the old `NOPUT`, `NODELETE` and `filters` options.
- In the etcd client, `watcher:cancel()` takes effect locally even while disconnected. `read()` returns queued events before reporting `"watch canceled"`.
- etcd: `get()`, `watch()` and `delete()` raise an error if you use more than one of `prefix = true`, `fromkey = true` and `range_end`.
- Replace MySQL `pool:begin()` with `db:acquire()` followed by `conn:begin()`.
- MySQL caches up to 128 prepared statements per connection by default. Set `max_stmts` to change the limit or use `0` to disable caching.
- MySQL pool options `max_idle_time` and `max_lifetime` now use milliseconds, matching `connect_timeout`. Multiply existing values by 1000 to keep the same durations.
- MySQL applies `connect_timeout` to TCP setup and enforces `max_packet_size` on each incoming logical packet. The default packet limit increases from 1 MiB to 64 MiB.
- Remove `silly.tls.ctx.free()` and let Lua garbage collection release TLS contexts.
- TLS writes read fragment arrays directly, bypassing `__len` and `__index`.
- C extensions use `silly_push_error(L, code)`; `silly_error_table()` is removed.
- `http.request()` and `client:request()` accept optional `endstream` and `timeout` arguments.
- `stream:respond()` accepts `endstream` to finish a response without a body.
- `http2.hpack.unpack()` returns the decoded header list.
- URL parsing and encoding extracted from `net.http.helper` into `net.http.url`; `helper.parseurl`/`urlencode`/`urldecode` replaced by `url.parse`/`queryescape`/`pathunescape`.
- h1 derives Host from the URL authority; h2 generates `:authority` and forwards caller-supplied `host` fields. Caller header tables remain unchanged.
- h1 client `read`/`readall` use a single deadline timer instead of passing timeout to each internal `conn:read`, eliminating timeout amplification across chunked/content-length reads.
- `cluster.connect` is now eager: DNS resolution and TCP connect happen immediately (yields, must be called in a coroutine). Return signature changed to `peer?, err?`. Connecting to the same address creates independent connections.
- Auto-reconnect removed. When a connection drops, `call`/`send` returns `nil, "Peer closed"`. Call `cluster.connect()` again to obtain a new peer.
- `accept` callback signature changed from `function(peer, addr)` to `function(peer)`; client address available via `peer.remoteaddr`.
- Peer objects now have `remoteaddr` field (set for both incoming and outgoing connections); `addr` field removed.
- `cluster.call`/`send` and the `serve` `call` callback now operate on a raw `data` string — the `marshal`/`unmarshal` config options and the integer `cmd` argument are removed; serialization and dispatch are left to the business layer. Cluster sessions are now 64-bit; request and response wire headers use `[session(8)][traceid(8)]` and `[session(8)]` respectively. This is a breaking wire-protocol change requiring all peers to upgrade together.

### Fixed
- `adt.list` handles `false` values when linking, removing and iterating over elements.
- Socket: preserve zombie send errors, report peer resets on Windows, and release queued send buffers at runtime exit.
- Worker: fix error lookup and callback reset from nested Lua calls.
- TLS: fix stalled reads, write failures during renegotiation, buffered data loss after errors, and connection setup leaks.
- TLS: prevent crashes after certificate reload and preserve the active configuration when reload fails.
- Redis: honor close during connection setup and release pending requests on write or malformed reply failures.
- MySQL: fix parameter encoding, packet and result set decoding, authentication and connection pool cleanup.
- etcd: honor descending order for all sort targets and keep the sort order when reusing a `get()` request.
- etcd: `get()` and `watch()` now cover all keys with `key = ""` and `fromkey = true`. **`delete()` with these options now deletes all keys.**
- etcd: `delete()` rejects a missing key and leaves the caller's range options unchanged.
- etcd: report permanent gRPC errors to all watches on the stream and stop retrying.
- etcd: close watch and lease keepalive streams that finish opening after the client closes.
- etcd: resume a watch from its creation revision before the first event and use progress notifications to avoid reading compacted history.
- HTTP/2: fix flow control, graceful shutdown and protocol handling.
- Buffer: reject read lengths and buffered sizes above `2^31-1` bytes.
- gRPC: preserve status and message from trailers-only responses.
- HPACK: fix table synchronization, incorrect header decoding and packing memory errors.
- Cluster now drops responses that arrive after their request timed out instead of attempting to wake a missing coroutine.
- Host header no longer duplicated when both the URL and user header table contain a host value.
- Chunk size parsing handles missing hex before `tonumber` in h1.
- h1 client now correctly skips 1xx informational responses (100, 103, etc.) and waits for the final response.
- Reset eof flag after 100-continue response in h1.

## v0.7.1 (Apr 10, 2026)

### Added
- `sync.singleflight` to suppress duplicate concurrent work.
- `perf.hrtime` for high-resolution timing.
- `net.addr` module extracted, centralized host:port handling.
- Snappy and LZ4 codecs in `compress`.

### Changed
- Logger redesigned with a ring buffer and async flushing.
- JSON encoding module rewritten in C for performance and RFC 8259 compliance.
- DNS resolver reimplemented with a C-based wire format parser.
- Cluster packet header expanded to 4 bytes and packet size limits enforced (may affect protocol compatibility).
- Hive workers now inherit package path and restrict module access.
- Profiler renamed to `perf`.
- Timer refactored to use unified command buffer instead of separate after/cancel buffers.
- Timer shutdown sequence refactored with explicit thread termination via OP_EXIT commands.

### Fixed
- TLS: propagate handshake/write errors to callers; fix UAF in server ALPN handling.
- Signal: fix async-signal-unsafe handler and cross-thread `lua_sethook` race.
- HTTP/2: validate `:status` in responses; skip content-length validation for no-body responses; mask `WINDOW_UPDATE` reserved bit; remove duplicate SETTINGS ACK during handshake.
- Worker: fix `lua_close` order to prevent use-after-free.
- Timer: refine locking in flipbuf and timer pool.

## v0.7.0 (Dec 28, 2025)

### Added
- New peer-based cluster implementation (`cluster.lua`) as an alternative to legacy cluster APIs.
- Interactive Lua REPL when running without a script or from stdin.
- MySQL `caching_sha2_password` authentication support and connection pooling.
- Etcd v3 client (kv, lease, watch).
- Unified timeout support for `tcp.connect`, `tls.connect`, and `net.connect`.
- Public C API layer (`api.c`) for embedding and integration.
- `silly.hive` thread pool for offloading blocking operations.
- Zlib compression support.
- Dockerfile for containerized builds and deployment.

### Changed

#### Breaking changes
- **Lua runtime upgraded to 5.5.0**.
- Modules reorganized into namespaces (`silly.net`, `silly.store`, `silly.security`, `silly.internal`).
- TCP, UDP, and TLS networking APIs refactored to object-oriented, coroutine-friendly interfaces.
- UDP receive model changed from callbacks to pull-based APIs (e.g. `udp:recvfrom()`).
- HTTP/1.x and HTTP/2 APIs redesigned for protocol correctness.
- `tcp.read` / `tls.read` now return `nil, err` on error and `"" , err` on EOF.
- Legacy `cluster.rpc` and `cluster.msg` APIs removed.
- Internal entry point `silly.start()` made private as `silly._start`.

#### Improvements
- HTTP/2 implementation reworked with proper flow control and stream lifecycle handling.
- gRPC behavior improved for large requests via correct HTTP/2 frame fragmentation handling.
- Socket subsystem refactored with new pooling, ID handling, and error semantics.
- Socket read path redesigned to use a bounded temporary buffer instead of prediction-based growth.
- UDP implementation rewritten to align with coroutine-based networking model.
- WebSocket implementation refined for RFC 6455 compliance.
- TLS enhanced to support loading certificates from PEM content and dynamic reload.
- Redis client API updated (`redis.new` replacing `redis:connect`, `redis.call` added).
- Internal error handling standardized to use string-based error descriptions instead of numeric errno.
- Tracing improved with more robust trace ID generation.
- Logging improved (fixed format specifiers, better consistency, deterministic table truncation using `{...}`, and fallback of unsupported value types to string).
- Atomic operations migrated from GCC built-ins to C11 atomics.
- Platform-specific code isolated into `unix/` and `win/` directories.
- Internal source layout and naming normalized (drop `silly_` prefix, rename `silly-src` → `src`, `lualib-src` → `luaclib-src`).
- Crypto reimplemented on top of OpenSSL.

### Fixed
- HTTP/2 trailer headers arriving before response body.
- Race conditions in `sync.channel`.
- Timer session race conditions.
- Socket-related race conditions and stability issues.

---

## v0.6.0 (Dec 18, 2024)

### Fixed
- Fix websocket frame header byte order
- Fix http2 scheme header and reset_frame error code
- Fix http2 window handling
- Fix various lint warnings

### Added
- Add gRPC support
- Add signal support
- Add cancel support for timer and redesign node cache
- Add Prometheus metrics
- Add distributed tracing via log (experimental)
- Add cluster.lua as a flexible alternative to cluster.rpc and cluster.msg
- Add LuaLS/lua-language-server annotations for type checking and navigation
- Support TLS SNI certificates
- Support automatic HTTP/HTTP2 protocol switching
- Support ETCDv3 client (kv, lease, watch) partially

### Changed
- Handle websocket connection close gracefully
- Remove trailing '\r\n' from Redis responses
- Refine endless loop warnings and include tracebacks
- Unify code style using clang-format
- Reimplement startup mechanism and module layout
- Reimplement logger with log levels (debug, info, warn, error) and improved performance

---

## v0.5.0 (Dec 1, 2021)

### Fixed
- Fix incorrect session type in netpacket.rpcpack
- Fix incorrect lua_gc invocation
- Handle socket close events in send_msg_tcp/send_msg_udp

### Added
- Add cluster module for cluster networking
- Allow startup parameters to override environment variables
- Add examples for timer, socket, rpc, http, and websocket
- Optimize core.timeout for large timer workloads
- Extend crypto module with URL-safe base64, sha256, digestsign, and digestverify
- Support TLS SNI and ALPN
- Support HTTP/2
- Refine patch mechanism for flexibility
- Add extended monitor data (timer events, memory usage)

---

## v0.4.0 (Nov 2, 2020)

### Fixed
- Fix timer session race condition
- Fix tls.read returning corrupted data
- Fix DNS name cache
- Fix sys.socketq authentication race condition
- Fix DNS session overflow
- Fix netpacket hash collision handling
- Ensure no code executes after core.exit()
- Fix saux.rpc handling of multiple messages per loop
- Fix saux.rpc timer leak

### Added
- Support IPv6 DNS server addresses
- Add DOM parser for HTTP
- Add wakegroup for waiting on coroutine groups
- Add fd round-back check for sys.socket
- Add monitor thread for slow event detection
- Abstract task (coroutine wrapper for socket and timer events)
- Extend console with task and network debug info
- Support numeric index keys in core.env
- Add flow control
- Upgrade to Lua 5.4 and enable generational GC by default

---

## v0.3.0 (Oct 1, 2017)

### Fixed
- Expand netpacket queue
- Fix netstream.check and netstream GC
- Fix profiler timestamp handling
- Fix AES-CBC mode
- Reset Redis dbindex on reconnect

### Added
- Add SSL support for http.client
- Add base64 support
- Add hotpatch support for Lua code
- Add pidfile support
- Use jemalloc as default memory allocator
- Import accept4 on Linux
- Support configurable CPU affinity on Linux
- Add include directive to config files
- Replace old RPC with saux.rpc and saux.msg
- Add socket tag for debugging
- Support shell environment expansion in config files
- Support multicast data sending
- Synchronize zproto to support float
- Support nested CNAME resolution in DNS
- Allow socket.write to accept string arrays
- Add Redis pipeline support
- Extend core.write to support lightuserdata and string arrays
- Handle file descriptor exhaustion during accept
- Remove lualib-log and refine daemon logger

---

## v0.2.2 (Jan 3, 2017)

### Fixed
- Fix HTTP protocol handling
- Fix socket trysend behavior

### Added
- Add new profiler
- Increase default max packet size to 65535
- Increase default listen backlog to 256

---

## v0.2.1 (Oct 9, 2016)

### Fixed
- Fix daemon log buffer mode
- Fix zproto map key synchronization bug
- Fix netpacket memory leak
- Fix UDP message memory leak

### Added
- Update to Lua 5.3.3
- Track Lua VM memory usage
- Allow custom daemon log paths
- Add silly.channel synchronization primitive
- Add core.wait2 and core.wakeup2 interfaces

---

## v0.2.0 (Aug 8, 2016)

Initial release.

- Basic socket I/O
- Core libraries
