---
name: gateway-and-transport
description: Invariants for the Gateway thread, the C shim and the cross-thread queues. Read before touching src/gateway.goose, src/shard.goose, src/client.goose, src/events.goose or csrc/.
---

# Gateway, queues and the C shim

See `docs/architecture.md` for diagrams. Invariants that tests rely on:

- **Two threads.** Main owns `RestClient`/libcurl (including `GET /gateway/bot`)
  and runs handlers. `thread_fn gateway_loop` owns TLS, `poll()`, zlib-stream
  and heartbeats. The worker never touches libcurl or non-flat globals, and
  never calls `ws_send`/`ws_recv`/`ws_mock_*` (main-thread only).
- **Queues.** Only flat values cross: `WireFrame` (worker → main, `qlimit` 1024)
  and `GatewayCmd` (main → worker, plus `dn_wakeup_signal`). A dispatch that
  cannot be queued for `GW_BACKPRESSURE_MAX_MS` is dropped and its shard resumes
  from `admitted_seq`, so Discord replays it — never drop a dispatch any other way.
- **Per-tick frames.** Every transient buffer lives in a per-tick helper
  (`gateway_tick`, `dispatch_one_tick`, `attempt`) so the data stack is reclaimed
  each iteration; `test_soak` enforces this.
- **FSM purity.** `gateway_step` has no I/O; it takes time and jitter as
  arguments so `test_gateway` is deterministic. Put new protocol behaviour there
  and test it there.
- **Close policy.** Fatal: 4004, 4010–4014. Session wipe: 4003, 4007, 4009.
  Everything else resumes when a session exists, with 1–60 s exponential backoff.
- **C shim.** Every handle pool is mutex-guarded and handles carry generations;
  a failed write poisons the handle (caller must close). `dn_tls_unread`
  prepends; `dn_inflate_feed` buffers non-final fragments, `dn_inflate_push`
  finishes a message. Keep `make cc` warning-free.
- **Known limitation.** Connection setup blocks the worker (multi-shard bots can
  see delayed heartbeats during a slow connect).
