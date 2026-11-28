# Architecture

goose-discord is split along one line: **the Gateway thread owns every socket,
the main thread owns everything else.** This page explains the two halves, the
messages between them, the Gateway state machine, and the memory model that keeps
a long-running bot at constant memory.

## Threads and queues

```mermaid
flowchart TD
    subgraph GW["Gateway thread — thread_fn gateway_loop(cfg)"]
        direction TB
        POLL["dn_tls_poll_read<br/>(all shard sockets + wakeup pipe)"]
        TLS["Non-blocking OpenSSL TLS<br/>SNI + certificate/hostname verify"]
        WS["RFC 6455 client<br/>masking · fragments · ping/pong · close"]
        INF["zlib-stream inflater per shard<br/>(00 00 FF FF message boundary)"]
        FSM["gateway_step FSM per shard<br/>heartbeat · identify · resume · close policy"]
        PACE["IdentifyPacer<br/>max_concurrency + session quota"]
        TLS <--> POLL
        POLL --> WS --> INF --> FSM
        FSM <--> PACE
    end

    subgraph Q["Typed queues (flat values only)"]
        QF[["WireFrame { shard_id, kind, data: u8[] }<br/>qlimit 1024"]]
        QC[["GatewayCmd { kind, shard_id, resume, payload: u8[] }"]]
        PIPE(["self-pipe wakeup"])
    end

    subgraph MAIN["Main thread — run_loop(bot, F)"]
        direction TB
        TICK["dispatch_one_tick<br/>(one frame per function frame)"]
        DEC["decode_event → GatewayEvent"]
        HANDLER["F(Client&, GatewayEvent)"]
        REST["RestClient<br/>libcurl · RateLimitTable"]
        TICK --> DEC --> HANDLER --> REST
    end

    FSM -- "qput (dispatches, closes, failures, shutdown)" --> QF --> TICK
    HANDLER -- "update_presence / reconnect / shutdown" --> QC
    HANDLER -. "dn_wakeup_signal" .-> PIPE -.-> POLL
    QC --> FSM
```

| Thread | Owns | Never touches |
|---|---|---|
| Gateway (`gateway_loop`) | TLS handles, `poll()`, inflaters, heartbeats, per-shard FSM state, identify pacer | libcurl, your handler, any non-flat global |
| Main (`run_loop`) | `RestClient` (libcurl, rate-limit table), `Client`, your handler | sockets of the Gateway |

Goose threads share no memory: a `thread_fn` is compiled as a separate program
with its own data stacks. Everything that crosses is a **flat** value (no
references or slices), copied once into the queue. `WireFrame.data` is an inline
`u8[]`, so a 2 MB `GUILD_CREATE` crosses as a single contiguous copy.

### What crosses

| `WireFrame.kind` | Meaning | Becomes |
|---|---|---|
| `FRAME_DISPATCH` (0) | Full op-0 payload `{"op":0,"t":…,"s":…,"d":…}` | `Ready`, `MessageCreate`, …, `Unknown` |
| `FRAME_FATAL` (1) | Shard stopped for good (`{"code":4004,"terminal":true}`) | `ShardClosed { fatal: true }` |
| `FRAME_CLOSED` (2) | Shard reconnecting | `ShardClosed { fatal: false }` |
| `FRAME_SHUTDOWN` (3) | Worker exited | `Shutdown`; `run_loop` returns |
| `FRAME_COMMAND_FAILED` (4) | A command could not run | `CommandFailed { reason }` |

| `GatewayCmd.kind` | Sent by |
|---|---|
| `CMD_SEND_RAW` (0) | `update_presence`, `send_command` (≤ 4096 bytes) |
| `CMD_RECONNECT` (1) | `reconnect(c, shard, resume)` |
| `CMD_SHUTDOWN` (2) | `shutdown(c)` (idempotent) |

## Startup

```mermaid
sequenceDiagram
    autonumber
    participant App as Your main()
    participant Rest as RestClient (main)
    participant GW as gateway_loop (worker)
    participant D as Discord

    App->>Rest: rest_init(token)
    App->>Rest: connect(bot)
    Rest->>D: GET /gateway/bot
    D-->>Rest: url, shards, session_start_limit
    Rest->>GW: thread_spawn(gateway_loop, GatewayConfig)
    loop each shard (paced by max_concurrency)
        GW->>D: TLS + HTTP Upgrade (?v=10&encoding=json&compress=zlib-stream)
        D-->>GW: 101 Switching Protocols
        D-->>GW: op 10 Hello { heartbeat_interval }
        GW->>D: op 1 Heartbeat (after interval × jitter, d: null)
        GW->>D: op 2 Identify (token, intents, shard)
        D-->>GW: op 0 READY (session_id, resume_gateway_url)
        GW-->>App: WireFrame → Ready event
    end
    App->>App: run_loop handles events
```

## The Gateway state machine

Each shard runs the pure function `gateway_step(state, input, now_ms, jitter, pacer) -> actions`.
It does no I/O: time and randomness are inputs, so `tests/test_gateway.goose` drives
it deterministically. The worker turns its actions (`SendHeartbeat`, `SendIdentify`,
`SendResume`, `Close`, `Connect`, `Emit`, `Fatal`) into socket writes and queue puts.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Connecting: Tick → Connect
    Connecting --> WaitHello: 101 upgrade OK
    WaitHello --> Identifying: Hello (no session)
    WaitHello --> Resuming: Hello (session + want_resume)
    Identifying --> Ready: READY
    Resuming --> Ready: RESUMED
    Ready --> Backoff: close / zombie / overflow
    Identifying --> Backoff: Invalid Session / close
    Resuming --> Backoff: Invalid Session / close
    Connecting --> Backoff: connect or handshake failure
    Backoff --> Connecting: reconnect_at reached
    Ready --> Connecting: op 7 Reconnect (resume)
    Connecting --> Dead: fatal close
    Ready --> Dead: fatal close 4004 / 4010–4014
    Dead --> [*]
```

### Rules the FSM implements

- **Heartbeats.** The first one is sent at `interval × jitter` (`"d": null` before any sequence),
  then every interval. A server op 1 is answered immediately. If the **oldest** unacknowledged
  heartbeat gets no op 11 ACK within one interval, the shard is a zombie: close (private code 4900) and resume.
- **Identify vs Resume.** With a session (`session_id` + sequence) the shard resumes against
  `resume_gateway_url`; after three failed resume attempts it forgets the session and identifies
  against the bootstrap URL. Every new connection resets the zlib-stream inflater.
- **Identify pacing.** One Identify per `rate_limit_key = shard_id % max_concurrency` per 5 s;
  the first Identifies run in shard-group order; each one spends a session start, and when the
  quota is exhausted the shard waits for the reset and reports a `CommandFailed` notice.
- **Invalid Session.** `d: false` wipes the session; both cases reconnect after 1–5 s of jitter.
- **Close codes.**

  | Codes | Policy |
  |---|---|
  | 4004, 4010–4014 | Fatal: shard `Dead`, `ShardClosed { fatal: true }`; when every shard is dead the worker exits |
  | 4003, 4007, 4009 | Session wiped, fresh Identify after backoff |
  | everything else (incl. EOF) | Resume if a session exists, exponential backoff 1 s → 60 s |

- **Outbound limit.** 120 sends per 60 s per connection; commands are refused once 115 are used,
  so heartbeats always have headroom. Outbound payloads are capped at 4096 bytes.

## Backpressure

```mermaid
sequenceDiagram
    participant GW as Gateway worker
    participant Q as WireFrame queue (1024)
    participant H as Handler (main)
    GW->>Q: qput(dispatch s=42) — full
    loop every 25 ms, up to 30 s
        GW->>GW: send due heartbeats (ACK expiry paused, reads paused)
        GW->>GW: queue commands, honour Shutdown
        GW->>Q: retry qput
    end
    alt room appeared
        Q-->>H: dispatch s=42
    else still full after 30 s
        GW->>GW: seq := admitted_seq (41), close 4900
        GW->>GW: reconnect + Resume(seq 41)
        Note over GW: Discord replays s=42 onward
    end
```

No dispatch is silently dropped: a frame that cannot be queued is recovered by resuming
from the last sequence that *was* queued.

## Memory model

Goose has no heap. Growable arrays live on data stacks and are freed when the owning
scope ends. Two rules shape the code:

1. **Per-tick frames.** Every transient buffer (socket reads, inflated payloads, JSON
   scratch, REST URLs and headers) is a local of a helper that runs once per iteration —
   `gateway_tick`, `dispatch_one_tick`, `attempt`. Returning from it resets the stack top in
   O(1). A top-level loop that allocated directly would grow without bound.
2. **Views, not copies.** A `GatewayEvent` holds `const u8[:]` views into the frame being
   handled (or a scratch buffer for escaped strings). They are valid only inside your handler
   call; copy what you need to keep (`copy(x)` or a `u8[..N]` field).

```mermaid
flowchart LR
    A["run_loop: loop {"] --> B["dispatch_one_tick()"]
    B --> C["frame = qget()<br/>scratch = []<br/>reader = json::reader(frame)"]
    C --> D["event = decode_event(...)<br/>(views into frame/scratch)"]
    D --> E["F(client, event)"]
    E --> F["return → frame, scratch,<br/>reader freed in O(1)"]
    F --> A
```

`tests/test_soak.goose` replays 100,000 frames through this path and asserts that RSS does not grow.

## The C shim

`csrc/discord_net.{h,c}` is the only C. It is deliberately small and handle-based:

| Area | Functions |
|---|---|
| TLS | `dn_tls_connect`, `dn_tls_poll_read`, `dn_tls_read`, `dn_tls_unread`, `dn_tls_write`, `dn_tls_close` |
| Wakeup | `dn_wakeup_create/signal/drain/close` (self-pipe) |
| HTTP | `dn_http_request` (shared libcurl easy handle, HTTP/2, connection reuse) |
| zlib | `dn_inflate_init/feed/push/reset/free` |
| Misc | `dn_sha1`, `dn_rss_bytes`, `dn_peak_rss_bytes` |

All pools are mutex-guarded because both threads call in; handles carry a generation so a stale
handle can never reach a reused slot; a failed write poisons the handle; network input is capped
(16 KiB upgrade, 32 MiB message, 64 MiB inflated, 32 MiB HTTP body, 256 KiB HTTP headers).
TLS requires 1.2+ with peer and hostname verification.

## Known limitations

- `dn_tls_connect` (DNS, TCP, TLS handshake) blocks the worker: with several shards, a slow
  connect can delay other shards' heartbeats.
- The event queue is bounded by count, not bytes.
- At most 16 shards per process; no Voice; no entity cache.
- POSIX only (macOS, Linux): the C shim uses POSIX sockets, `poll()` and a self-pipe.
