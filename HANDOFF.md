# `goose-discord` — Implementation Handoff Specification

Build **`goose-discord`**, a native, memory-safe Discord API v10 library for **Wouter van Oortmerssen's Goose programming language** (`aardappel/goose`).

---

## 1. Locked-In Design Decisions

| Decision | Choice |
|---|---|
| **Target Language** | `aardappel/goose` (heapless, stack-allocated systems language compiling to C) |
| **v1 Scope** | Discord API v10 **Gateway + REST + Slash Interactions** (no Voice in v1) |
| **Concurrency** | **2-Thread Split**: dedicated Gateway `thread_fn` <-> Main Handler/REST thread via flat variable-size `WireFrame` typed queues (`qput`/`qget<T>`) + flat `GatewayCmd` queue + POSIX self-pipe wakeup |
| **Native Transport** | Self-contained C shim (`csrc/discord_net.h` + `csrc/discord_net.c`) linked via `cmake_target = "discord_net";` in `discord.build` (**OpenSSL**, **`libcurl`**, **`zlib`**) |
| **Gateway Compression** | `zlib-stream` enabled |
| **Entity Caching** | **Stateless / cache-free** by default |
| **Error Style** | **Explicit Error return values** (`DiscordError` + result structs; no hidden exception unwinding) |
| **Models & Endpoints** | **Python OpenAPI codegen** (`tools/codegen.py`) consuming `discord/discord-api-spec` `specs/openapi.json` |
| **Platform Target** | macOS / Linux POSIX first |

---

## 2. Existing Environment Artifacts on This Machine

Two prerequisites were already prepared and verified during planning:
- **Built Goose Compiler**: `$GOOSE_ROOT/build/goose`
  - Verified with `clang 21.0.0`, `cmake 4.5.0`, `git 2.56.1`
  - Verified running `samples/01_tour.goose` and building/running multi-threaded `samples/23_mandelbrot_threads.goose` (10 threads, 5.9 ms).
- **Downloaded Discord OpenAPI 3.1.0 Spec**: `spec/openapi.json` (from `discord/discord-api-spec`)
  - 157 paths, 542 schemas. Copy it into `<repo>/spec/openapi.json` before running `tools/codegen.py`.

---

## 3. Verified Goose Language & Compiler Findings

These details were verified directly against `aardappel/goose` compiler sources (`src/native.h`, `src/build.h`, `src/buildfile.h`, `src/runtime/goose.h`, `src/runtime/runtime.h`), `stdlib/`, and `docs/`:

1. **Use `cmake_target` in `discord.build` (Do NOT rely on `c_libs` on macOS)**:
   - In `goose/src/native.h`, `c_libs` prepends `-l` to every entry (`-lssl`), so `-L/opt/homebrew/lib` **cannot** be passed via `c_libs`. On macOS arm64, `clang` does not search `/opt/homebrew/include` or `/opt/homebrew/lib` by default.
   - **Solution**: Use `cmake_target = "discord_net";` and `exclude = ["tools", "examples", "tests", "spec"];` in `discord.build` with a minimal `CMakeLists.txt` calling `find_package(OpenSSL REQUIRED)`, `find_package(CURL REQUIRED)`, and `find_package(ZLIB REQUIRED)`. Goose's `BuildCMakePart` extracts the full absolute library paths into `link.rsp` automatically across macOS, Linux, and Windows.
2. **Exact C FFI ABI**:
   - `const u8[:]` (and `u8[:]`) crosses as `{ uint8_t *data; int64_t len; }` (`sl_u8`); `const i32[:]` (and `i32[:]`) crosses as `{ int32_t *data; int64_t len; }` (`sl_i32`). Note: `goose.h` (included in separately compiled C) defines `gs_rref` and `gs_bld_append`, **not** `sl_u8` or `sl_i32` — define both `typedef struct { uint8_t *data; int64_t len; } sl_u8;` and `typedef struct { int32_t *data; int64_t len; } sl_i32;` in `csrc/discord_net.h`.
   - `u8[>..]&` crosses as `gs_rref` via `#include "goose.h"` and `gs_bld_append(out, ptr, len)`.
   - Static handle pools in `csrc/discord_net.c` MUST protect slot alloc/free with `pthread_mutex_t` because `extern fn` is called from both the Main thread and the Gateway `thread_fn` OS thread.
3. **Threads Require `goose build` (Not `goose run`)**:
   - TinyCC cannot place thread-local storage for `thread_fn` workers. All threaded examples and tests (`test_gateway`, `ping_bot`, `slash_bot`) must be compiled and run with `goose build <file.goose> && ./<exe>`.
4. **Goose Memory, Struct, Module & Callback Rules**:
   - **Per-tick stack reclamation**: Allocating inside a top-level `loop` without an inner function boundary grows the data stack unboundedly. Every Gateway tick (`poll_and_dispatch_tick`) and every REST request MUST run inside a dedicated helper function frame so transient JSON ASTs, inflated payloads, and strings reclaim in **O(1)** on scope exit.
   - **No runtime function pointers or escaping closures**: Callbacks are compile-time generic function-value parameters (`<F: fn(Client&, GatewayEvent)>`), invoked directly as `F(client, event)`.
   - **Ordinary structs vs. `root struct`**: Ordinary structs allow at most **one** resizable field (`T[>..]` / `T[>..<]`) as the **last** field. Use `root struct` for owner structs that hold multiple growable buffers (`Client`, `RestClient`). Note: `root struct` owners must be local/global variables and are passed by reference (`Client&`).
   - **String slice fields**: Struct fields holding string slices MUST be `const u8[:]` so they accept string literals (`""`) and read-only JSON views (`stdlib/json` returns `const u8[:]`).
   - **Flat queue constraint**: `qput` / `qget<T>` / `qpoll<T>` only accept strictly **flat** types (no slices, pointers, or relative links at any depth). An inline variable-size array `u8[]` inside a struct (`struct WireFrame { shard_id: u16, data: u8[] }`) **is** flat and contiguous, so it crosses `qput`/`qget` in a single copy of its exact payload size (verified in `samples/23_mandelbrot_threads.goose`).
   - **Variable-mode vs. fixed-mode ADTs (`GatewayEvent`)**: A `GatewayEvent` containing only scalars and `const u8[:]` slices is valid in either fixed mode (`GatewayEvent`) or variable mode (`GatewayEvent..`). If any variant owns variable-class `u8[]`/`T[]` fields, it must use variable mode (`GatewayEvent..`) and `Variant &v =>` matching.
   - **Package module imports**: Inside package `discord` (`namespace discord;`), files under `src/` are imported relative to the package root as `import src.types;`, `import src.ws_client;`, etc.
5. **Stdlib Modules Already Available**:
   - **Global namespace** (`import std;`, `import os;`, `import dictionary;`, `import slot_pool;`, `import slice_pool;`, `import math;`):
     - `std`: `format`, `str`, `format_int`, `parse_int`, `parse_uint`, `parse_flt`, `hash`, `hash_combine`, `split_once`, `trim`, `starts_with`, `find`.
     - `os`: `clock_ns()`, `time_ns()`, `sleep_ms(ms)`, `random_bytes(out)` (global symbol, **not** `os::random_bytes`), `env(name, out)`.
   - **Namespaced modules**:
     - `base64::`: `base64::encode(out, src)`, `base64::decode(out, src)`.
     - `binary::`: `binary::read_u16be`, `binary::read_u64be`, `binary::write_u16be`, `binary::write_u64be`, etc.
     - `json::`: Both a document tree (`json::parse(text, doc, decoded) -> Node?, u8[>..]`, `json::member`, `json::each`, `json::as_i64`, `json::as_f64`, `json::as_bool`, `json::as_string`) AND a zero-allocation streaming `json::Reader` (`each_member`, `each_element`, `read_string`, `read_int`, `read_number`, `read_bool`, `peek`, `skip`, `finish`), plus writers (`format_key`, `format_string`, `format_int`, `format_bool`, `format_number`).
     - `ffi::`, `regex::`, `csv::`, `exception::`.
6. **Discord `openapi.json` Observed Structure**:
   - 157 paths, 542 schemas; `servers[0].url` is `https://discord.com/api/v10`; `SnowflakeType` is `{"type": "string", "pattern": "^(0|[1-9][0-9]*)$", "format": "snowflake"}`.
   - `ErrorDetails` is the **only** top-level cyclic schema (`MessageResponse.referenced_message` references `BasicMessageResponse`, not `MessageResponse`); 92 top-level `oneOf` scalar/enum schemas; 2 `allOf` schemas (`ErrorResponse`, `RatelimitedResponse`); 320 inline property/array `oneOf`/`anyOf` unions (mostly nullable wrappers or polymorphic component/option arrays), plus inline property `allOf` + `enum` wrappers (e.g., `ActionRowComponentResponse.type`).
   - `tools/codegen.py` must unwrap nullable unions (`type: [T, "null"]`, `oneOf: [null, $ref]`) into `(field, has_<field>: bool)`, unwrap single-ref `allOf` + `enum` constant fields, and map polymorphic/cyclic edges to raw JSON slices (`const u8[:]`) so Goose never hits recursive inline structs.

---

## 4. System Architecture (2-Thread Split)

```mermaid
flowchart TD
    subgraph GwThread["Gateway Thread (thread_fn gateway_loop)"]
        Poll["dn_tls_poll (TLS handles + wakeup pipe)"]
        TLS["Non-blocking OpenSSL TLS Stream (SNI + CA verify)"]
        WS["Pure-Goose RFC 6455 WS Client (masking, frames, ping/pong)"]
        Inflate["zlib-stream Persistent Inflater (Z_SYNC_FLUSH 0x00 0x00 0xFF 0xFF)"]
        FSM["Gateway v10 FSM (Op 0-11, jittered heartbeat, zombie detect, Resume)"]
    end

    subgraph Queues["Goose Flat Typed Queues"]
        QIn["WireFrame (flat shard_id + u8[] via qput/qget, qlimit capped)"]
        QOut["GatewayCmd (UpdatePresence, SendRaw, Reconnect, Shutdown) + wakeup signal"]
    end

    subgraph MainThread["Main / Handler & REST Thread (Scoped Per-Tick Frame)"]
        Recv["Receive WireFrame from qget/qpoll"]
        Parse["stdlib/json -> Variable-Mode GatewayEvent ADT"]
        Handler["Generic Callback F(Client&, GatewayEvent) (zero-copy slices)"]
        RL["RateLimitTable (fixed 256-slot LRU bucket map + 50 req/s global)"]
        REST["REST v10 Client (libcurl pool + JSON/multipart)"]
    end

    TLS <--> Poll
    Poll --> WS --> Inflate --> FSM
    FSM -->|"qput(WireFrame)"| QIn
    QIn -->|"qget/qpoll"| Recv --> Parse --> Handler
    Handler --> RL <--> REST
    Handler -->|"qput(GatewayCmd) + dn_wakeup_signal"| QOut
    QOut -->|"qpoll + wakeup pipe"| FSM
```

### Per-Tick Data-Stack Reclamation Invariant

```goose
fn run_loop<F: fn(Client&, GatewayEvent)>(client: Client&) {
    loop {
        // Each WireFrame is decoded and dispatched inside an inner function frame.
        // All transient JSON ASTs, decoded strings, and slices reclaim in O(1) on return.
        let cont = poll_and_dispatch_tick<F>(client);
        if !cont { break; }
    }
}
```

### Cross-Thread `WireFrame` & `GatewayCmd` Protocol

```goose
// Flat variable-size message: crosses qput/qget<WireFrame>() in one contiguous copy
// of the exact payload length (no fixed-4KB chunking or reassembly required).
struct WireFrame {
    shard_id: u16,
    kind: u8,         // 0 = Dispatch/Event JSON, 1 = FatalError, 2 = Closed
    data: u8[],
}

struct GatewayCmd {
    kind: u8,         // 0 = SendRaw, 1 = Reconnect, 2 = Shutdown
    shard_id: u16,
    resume: bool,
    payload: u8[],
}
```
- Main thread sets `qlimit<WireFrame>(1024)` before spawning `gateway_loop` to cap queued memory.

---

## 5. Target Repository Layout

```text
goose-discord/
├── .gitignore              # Ignore compiled binaries, build artifacts, .DS_Store
├── CMakeLists.txt          # Builds static target `discord_net` (OpenSSL, CURL, ZLIB)
├── discord.build           # cmake_target = "discord_net"; exclude = ["tools", "examples", "tests", "spec"];
├── discord.goose           # Public facade (`namespace discord;`) & re-exports
├── spec/
│   └── openapi.json        # Official discord/discord-api-spec OpenAPI 3.1.0
├── tools/
│   └── codegen.py          # Pure-Python 3 stdlib OpenAPI -> Goose models & endpoints generator
├── csrc/
│   ├── discord_net.h       # Flat C FFI header (sl_u8, sl_i32, gs_rref, handle-based API)
│   └── discord_net.c       # POSIX + OpenSSL + libcurl + zlib + wakeup pipe + SHA-1
├── src/                    # Imported internally as `import src.<module>;`
│   ├── types.goose         # Snowflake, Intents, FixedStr64/256/512, DiscordError, result structs
│   ├── ws_client.goose     # Pure-Goose RFC 6455 client (handshake, masking, fragmentation, close codes)
│   ├── ratelimit.goose     # Bounded 256-slot open-addressing LRU bucket map + 50 req/s global limiter
│   ├── rest.goose          # REST v10 client, JSON & multipart/form-data builder, 429 retry
│   ├── gen_models.goose    # Generated by tools/codegen.py (schemas + from_json/to_json)
│   ├── gen_endpoints.goose # Generated by tools/codegen.py (typed REST v10 endpoints)
│   ├── gateway.goose       # Gateway v10 FSM (Op 0-11, jittered heartbeat, zombie, Resume, close policy)
│   ├── shard.goose         # Multi-shard poll() table + max_concurrency identify pacer
│   ├── events.goose        # WireFrame -> GatewayEvent ADT + stdlib/json decoder
│   └── interactions.goose  # Slash command, component & interaction response builders
├── examples/
│   ├── ping_bot.goose      # Minimal Gateway + REST "!ping" bot
│   └── slash_bot.goose     # Guild slash command registration & /ping handler
└── tests/
    ├── test_ws.goose       # RFC 6455 handshake vector, masking, lengths, fragmentation, close codes
    ├── test_ratelimit.goose# Major-param bucket separation, Reset-After, 429 backoff, LRU eviction
    ├── test_gateway.goose  # Mock-transport Gateway FSM + WireFrame queue transfer (>16 KB)
    ├── test_models.goose   # Real Discord v10 JSON payload fixtures + Snowflake codecs
    └── test_soak.goose     # 100,000-frame replay verifying constant stack/RSS high-water mark
```

---

## 6. Layer-by-Layer Implementation Details

### Layer 0: Native C Shim (`CMakeLists.txt`, `discord.build`, `csrc/discord_net.{h,c}`)
- Static handle pools (`DN_MAX_CONNS = 32`, `DN_MAX_INFLATE = 32`, `DN_MAX_WAKEUPS = 16`) guarded by `pthread_mutex_t` for alloc/free.
- **TLS Stream**:
  - `dn_tls_connect(host: const u8[:], port: u16) -> i32` (DNS resolve via `getaddrinfo`, non-blocking socket `O_NONBLOCK`, OpenSSL `SSL_CTX_set_default_verify_paths`, `SSL_set_tlsext_host_name` SNI, `SSL_set1_host` hostname verify, handshake loop with `poll()`).
  - `dn_tls_poll(handles: const i32[:], wakeup_id: i32, timeout_ms: i32, out_events: i32[:]) -> i32` (uses `sl_i32`; returns readable/writable/error/wakeup bitmasks).
  - `dn_tls_read(handle: i32, out: u8[>..]&, max_bytes: i32) -> i32` (appends via `gs_bld_append`; returns bytes read, `0` on `WANT_READ`, `-1` on EOF/error).
  - `dn_tls_write(handle: i32, data: const u8[:]) -> i32` (handles `WANT_WRITE` / partial writes).
  - `dn_tls_close(handle: i32)`.
- **Wakeup Pipe**: `dn_wakeup_create() -> i32`, `dn_wakeup_signal(id: i32)`, `dn_wakeup_drain(id: i32)`, `dn_wakeup_close(id: i32)`.
- **HTTP Client (`libcurl`)**:
  - `dn_http_request(method: const u8[:], url: const u8[:], headers_raw: const u8[:], body: const u8[:], resp_headers_out: u8[>..]&, resp_body_out: u8[>..]&) -> i32` (returns HTTP status code or negative curl error; uses a `pthread_mutex_t`-guarded `CURL*` handle or thread-local easy handle for HTTP/2 + connection pooling).
  - Multipart bodies (`multipart/form-data; boundary=...`) are assembled in Goose (`payload_json` + `files[n]`) and sent through `dn_http_request`.
- **Streaming `zlib-stream`**:
  - `dn_inflate_init() -> i32`, `dn_inflate_push(handle: i32, in_data: const u8[:], out: u8[>..]&) -> i32`, `dn_inflate_reset(handle: i32)`, `dn_inflate_free(handle: i32)`.
  - Preserves persistent `z_stream` sliding window across Gateway binary frames; flushes/emits a complete JSON payload only when the incoming WebSocket message ends with `0x00 0x00 0xFF 0xFF`; always calls `dn_inflate_reset` on every new WebSocket connection (including `Resume`).
- **SHA-1**: `dn_sha1(data: const u8[:], out_20: u8[:]) -> i32` via OpenSSL `SHA1` for RFC 6455 `Sec-WebSocket-Accept`.

### Layer 1: Core Types & Pure-Goose RFC 6455 Client (`src/types.goose`, `src/ws_client.goose`)
- **`Snowflake`**: `struct Snowflake { id: u64 }`, string <-> `u64` JSON parsing/formatting, `timestamp_ms = (id >> 22) + 1420070400000`.
- **`FixedStr64` / `FixedStr256` / `FixedStr512`**: Fixed inline arrays for persistent session IDs, resume URLs, tokens, and rate-limit bucket hashes.
- **`Intents`** constants (`GUILDS`, `GUILD_MESSAGES`, `MESSAGE_CONTENT`, etc.).
- **`DiscordError`**: Enum + explicit result structs (`RestResult`, `WsResult`).
- **`ws_client.goose`**:
  - Abstract byte-stream dispatch (`WsTransport` enum: `Tls { handle: i32 }` / `Mock { ... }`) so `tests/test_ws.goose` tests every RFC 6455 edge case offline.
  - Upgrade handshake: 16 random bytes via `random_bytes` (global `os` function), `base64::encode` for `Sec-WebSocket-Key`, `GET <path> HTTP/1.1` upgrade (e.g., `/?v=10&encoding=json&compress=zlib-stream`), validate `101` + SHA-1 + base64 `Sec-WebSocket-Accept`.
  - Outbound client framing: mandatory 4-byte CSPRNG masking (`MASK = 1`), 7/16/64-bit payload lengths, opcodes `0x1` (Text), `0x2` (Binary), `0x8` (Close), `0x9` (Ping), `0xA` (Pong).
  - Inbound incremental parser: partial reads, fragmented continuations (`FIN = 0` + `0x0`), Binary frames (`0x2`, used by Discord `zlib-stream`) as well as Text (`0x1`), auto-`Pong` on `Ping`, 2-byte big-endian close code extraction.

### Layer 2: REST v10 & Rate Limiter (`src/ratelimit.goose`, `src/rest.goose`)
- Base URL: `https://discord.com/api/v10`.
- Fixed-capacity 256-slot open-addressing map with LRU eviction mapping `FNV-1a(method, route_with_major_param)` -> Discord opaque `X-RateLimit-Bucket` -> `{ remaining: u16, reset_at_ms: i64 }`.
- 50 req/s global sliding-window limiter + `global_blocked_until_ms`.
- Pre-request gate + post-response header parser preferring relative `X-RateLimit-Reset-After` (floating-point seconds parsed via `parse_flt` and converted to ms using monotonic `clock_ns()`) over wall-clock `X-RateLimit-Reset` (immune to clock skew), plus `429` JSON `retry_after` (float seconds) with bounded retry cap. Ignore `X-RateLimit-Scope: shared` for bot per-route bucket depletion.
- Mandatory `Authorization: Bot <token>` and `User-Agent: DiscordBot (https://github.com/MrewyOrg/goose-discord, 0.1.0)`.

### OpenAPI Codegen (`tools/codegen.py` -> `src/gen_models.goose`, `src/gen_endpoints.goose`)
- Pure Python 3 stdlib (zero pip dependencies).
- Parses `spec/openapi.json` deterministically:
  - Emits enums/constants for scalar `oneOf` schemas, flat structs with `has_<field>: bool` for nullable/optional fields, unwraps inline `allOf` + `enum` discriminator fields, and breaks cycles (`ErrorDetails`) and polymorphic unions (`Component`s) into `const u8[:]` raw JSON slices.
  - Emits `from_json` (via `stdlib/json`) and `to_json` (via `json::format_*`).
  - Emits typed endpoint functions in `gen_endpoints.goose` with route templates and major-parameter rate-limit keys (`channel_id`, `guild_id`, `webhook_id`).

### Layers 3–5: Gateway v10 FSM, Sharding, Events, Interactions & Facade
- **`gateway.goose`**:
  - **Bootstrap ownership**: The **Main thread** (owner of `RestClient` + `libcurl`) calls `GET /gateway/bot` during startup and passes the flat `GatewayConfig` struct (`url`, `token`, `intents`, `num_shards`, `max_concurrency`, `wakeup_id`) to `thread_spawn(gateway_loop, cfg)`. The Gateway thread never touches `libcurl`.
  - Pure `gateway_step(...)` FSM decoupled from sockets for deterministic unit testing + `thread_fn gateway_loop`:
  - `Op 10 Hello` -> jittered first `Op 1 Heartbeat` (`"d": null` before first `s`, integer `s` thereafter) -> `Op 11 ACK` zombie detection; respond immediately with `Op 1` when server sends an `Op 1` heartbeat request.
  - `Op 2 Identify` (`properties: { "os", "browser", "device" }`, 1 per 5s `max_concurrency` pacer) vs `Op 6 Resume` (reconnects to `resume_gateway_url` from `READY` with `?v=10&encoding=json&compress=zlib-stream` appended and `dn_inflate_reset` called).
  - `Op 7 Reconnect`, `Op 9 Invalid Session` (`d == true` resume vs `d == false` 1–5s jitter + wipe), close-code policy (fatal: `4004`, `4010`–`4014`; non-resumable: `4003`, `4007`, `4009`; resumable: `4000`–`4002`, `4008`, EOF with exponential backoff).
  - Outbound Gateway 120 events / 60s limiter reserving headroom for Heartbeats.
  - Note: Check `zlib-stream` Binary (`0x2`) messages, push through `dn_inflate_push`, and on `0x00 0x00 0xFF 0xFF` suffix emit a flat `WireFrame` via `qput`.
- **`shard.goose`**: Multi-shard `poll()` table + centralized identify pacer.
- **`events.goose`**: Receives `WireFrame` via `qget`/`qpoll` inside a scoped per-tick frame -> `GatewayEvent` ADT (`Ready`, `Resumed`, `MessageCreate`, `MessageUpdate`, `MessageDelete`, `InteractionCreate`, `GuildCreate`, `Unknown { event_name, raw_json }`).
- **`interactions.goose`**: Slash command, option, component, and response builders (`Pong`, `ChannelMessageWithSource`, `DeferredChannelMessageWithSource`).
- **`discord.goose` + `examples/ping_bot.goose` + `examples/slash_bot.goose`**.

---

## 7. Verification Suite

Build and run all tests via `$GOOSE_ROOT/build/goose build <test.goose> && ./<test>`:
1. `tests/test_ws.goose`: RFC 6455 `Sec-WebSocket-Accept` vector (`dGhlIHNhbXBsZSBub25jZQ==` -> `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`), masking, 7/16/64-bit lengths, fragmented reassembly, Binary + Text frames, Ping->Pong, Close codes.
2. `tests/test_ratelimit.goose`: Major vs minor param bucket isolation, `Reset-After` float-seconds parsing, `shared` scope exclusion, global vs route `429`, LRU eviction past 256 buckets.
3. `tests/test_gateway.goose`: Mock-transport FSM (`Hello` -> jittered `Heartbeat` (`d: null` -> `d: seq`) + `Identify` -> `READY` -> zombie close -> `Resume` -> `Invalid Session(false)` -> fatal `4004`/`4014`) + `WireFrame` queue transfer (including >16 KB payload).
4. `tests/test_models.goose`: Anonymized Discord v10 JSON payloads (`READY`, `MESSAGE_CREATE`, `INTERACTION_CREATE`, `GUILD_CREATE`), 64-bit Snowflake round-trips, `Unknown` fallback.
5. `tests/test_soak.goose`: Replay 100,000 synthetic frames through the per-tick stack path and assert constant RSS / zero stack leak.
6. Compile-check `examples/ping_bot.goose` and `examples/slash_bot.goose`, then optionally live-test against a Discord test server with `DISCORD_TOKEN`.
