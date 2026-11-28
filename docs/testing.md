# Testing

```bash
export GOOSE=/path/to/goose/build/goose GOOSE_ROOT=/path/to/goose
make check          # cc + check-codegen + test + examples (what CI runs)
make test_gateway   # one program
```

Threads need `goose build`: every test is built into an executable beside its source and run.
CI runs the same `make` targets on macOS (arm64) and Ubuntu (x86-64) for every push and pull request.

| Program | Covers |
|---|---|
| `tests/test_ws.goose` | RFC 6455: `Sec-WebSocket-Accept` vector, upgrade validation (incl. folded headers), masking, 7/16/64-bit lengths, fragmentation, ping/pong, close codes, protocol errors |
| `tests/test_ratelimit.goose` | Major-parameter buckets, shared bucket ids, `Reset-After`/`Reset`, shared/global/route 429s, the 50/s window, LRU eviction, interaction exemption, token sanitizing, multipart |
| `tests/test_gateway.goose` | The pure FSM end to end (Hello → heartbeat → Identify → READY → zombie → Resume → Invalid Session → fatal), heartbeat deadlines, identify pacing and ordering, session quota, send limiter, payload classification, queue transfer over 16 KB, zlib-stream fragments |
| `tests/test_models.goose` | Anonymized READY / MESSAGE_CREATE / INTERACTION_CREATE / GUILD_CREATE fixtures, generated models round-trip with null handling, 64-bit snowflakes, `Unknown` fallback |
| `tests/test_soak.goose` | 100,000 frames through the real thread → queue → per-tick dispatch path, asserting flat RSS |

```mermaid
flowchart LR
    P["producer thread_fn<br/>100,000 varied frames"] -- "qput (qlimit 1024)" --> Q[["WireFrame queue"]]
    Q --> T["dispatch_one_tick × 100,001"]
    T --> C["count + checksum per event type"]
    T --> R["RSS sampled at 10k and at the end<br/>growth < 8 MiB"]
```

## Live check (manual)

No test talks to Discord. To exercise real TLS, the WebSocket upgrade, zlib-stream and the
close-code path without a working bot, run a client with a deliberately **invalid** token:
`GET /gateway/bot` returns HTTP 401, and the Gateway closes with **4004**, reported as
`ShardClosed { fatal: true, terminal: true }`, after which `run_loop` returns.

With a real bot, run `examples/ping_bot` or `examples/slash_bot` against a private test guild.
