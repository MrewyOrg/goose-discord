<div align="center">

# goose-discord

**A native, memory-safe Discord API v10 library for the [Goose](https://github.com/aardappel/goose) programming language.**

Gateway · REST · Slash commands · zlib-stream · sharding · no heap, no GC

[![CI](https://github.com/MrewyOrg/goose-discord/actions/workflows/ci.yml/badge.svg)](https://github.com/MrewyOrg/goose-discord/actions/workflows/ci.yml)
[![CodeQL](https://github.com/MrewyOrg/goose-discord/actions/workflows/codeql.yml/badge.svg)](https://github.com/MrewyOrg/goose-discord/actions/workflows/codeql.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Discord API v10](https://img.shields.io/badge/Discord%20API-v10-5865F2.svg)](https://discord.com/developers/docs)

</div>

---

> [!NOTE]
> goose-discord is **pre-1.0**. The API may still change between minor versions.
> The full test suite runs on macOS and Linux in CI on every change.

## Highlights

- **Two-thread design.** A dedicated Gateway thread owns TLS, `poll()`, zlib-stream and
  heartbeats; your handlers and all REST calls run on the main thread. They share nothing
  and talk only through flat, typed queues.
- **Constant memory.** Each event is decoded and handled inside its own function frame,
  so its memory is reclaimed when the handler returns. The soak test replays 100,000 frames
  (≈187 MB of content) with flat RSS.
- **Explicit errors.** Every call returns a `DiscordError` or a result struct. No exceptions, no
  hidden unwinding.
- **Compile-time callbacks.** Handlers are generic function values (`run_loop(bot, on_event)`),
  called directly and inlined. No function pointers.
- **Complete REST surface.** 447 model structs and 250 typed endpoints are generated from
  Discord's official OpenAPI spec, with per-route + global rate limiting and 429 retries.
- **Gateway done properly.** Jittered heartbeats, zombie detection, Resume via
  `resume_gateway_url`, Invalid Session handling, close-code policy, an outbound send limiter,
  an identify pacer that respects `max_concurrency` and the session-start quota, and backpressure.

## Quick start

```goose
import std;
import os;
import discord from "path/to/goose-discord";

fn on_event(c: discord::Client&, e: discord::GatewayEvent) {
    match e {
        Ready r => print("ready as ", r.username),
        MessageCreate m => {
            if !m.author_bot && m.content == "!ping" {
                discord::send_message(c, m.channel_id, "Pong!", m.id);
            }
        },
        _ => {},
    }
}

fn main() {
    var token: u8[>..] = [];
    guard env("DISCORD_TOKEN", token) else { exit(2); }

    var rest = discord::RestClient { .. };
    discord::rest_init(rest, token);
    var bot = discord::client(rest, discord::INTENT_GUILD_MESSAGES | discord::INTENT_MESSAGE_CONTENT);
    guard discord::connect(bot) == discord::DiscordError.Ok else { exit(1); }
    discord::run_loop(bot, on_event);
}
```

```bash
goose build bot.goose && DISCORD_TOKEN=... ./bot
```

Threads need a real C compiler, so use `goose build`; `goose run` (TinyCC) cannot host the Gateway thread.
More in [docs/getting-started.md](docs/getting-started.md) and [`examples/`](examples/).

## Requirements

| | |
|---|---|
| Goose compiler | built from [aardappel/goose](https://github.com/aardappel/goose) at the commit pinned in [`ci.yml`](.github/workflows/ci.yml) |
| C toolchain | C11 compiler, CMake ≥ 3.20 |
| Libraries | OpenSSL 3+, libcurl, zlib; Python 3.10+ for codegen (`brew install openssl` / `apt install libssl-dev libcurl4-openssl-dev zlib1g-dev`) |
| Platforms | macOS and Linux, tested in CI on macOS arm64 and Ubuntu x86-64 (Windows not supported) |

The package's C shim is built automatically through CMake (`cmake_target = "discord_net"`),
which resolves Homebrew/system library paths for you.

## How it works

```mermaid
flowchart LR
    subgraph GW["Gateway thread (thread_fn gateway_loop)"]
        TLS["TLS sockets + poll()"] --> WS["RFC 6455 frames"] --> Z["zlib-stream inflate"] --> FSM["Gateway v10 FSM"]
    end
    subgraph MAIN["Main thread"]
        Q1[["qget WireFrame"]] --> DEC["decode → GatewayEvent"] --> H["your handler F(Client&, event)"]
        H --> REST["REST client + rate limiter (libcurl)"]
    end
    FSM -- "qput(WireFrame)" --> Q1
    H -- "qput(GatewayCmd) + wakeup pipe" --> FSM
    REST <--> API[("discord.com/api/v10")]
    TLS <--> GWS[("gateway.discord.gg")]
```

Read [docs/architecture.md](docs/architecture.md) for the full design, state machine and threading model.

## Documentation

| Guide | |
|---|---|
| [Getting started](docs/getting-started.md) | Install, first bot, slash commands, intents |
| [Architecture](docs/architecture.md) | Threads, queues, Gateway FSM, memory model |
| [REST & rate limits](docs/rest-and-rate-limits.md) | Requests, buckets, 429 handling, multipart |
| [Generated API](docs/codegen.md) | Models and endpoints from the OpenAPI spec |
| [Testing](docs/testing.md) | Test suite, soak test, live checks |
| [API overview](docs/api.md) | The public surface at a glance |
| [Design spec](HANDOFF.md) | The original locked-in design decisions |

## Project layout

```text
discord.goose        package entry (namespace discord)
src/                 Goose modules: gateway, events, rest, ratelimit, ws_client, client, …
src/gen_*.goose      generated models and endpoints (do not edit)
csrc/                C shim: TLS, libcurl, zlib, wakeup pipe, SHA-1
tools/codegen.py     OpenAPI → Goose generator (Python stdlib only)
spec/openapi.json    Discord's official OpenAPI 3.1 description
tests/  examples/    root programs importing the package
```

## Development

```bash
export GOOSE=/path/to/goose/build/goose GOOSE_ROOT=/path/to/goose
make check        # C warnings, codegen drift, 5 test programs, examples
```

See [CONTRIBUTING.md](.github/CONTRIBUTING.md). Coding agents start at [AGENTS.md](AGENTS.md).

## Known limitations

- No Voice support in v1, and no entity cache (stateless by design).
- Connection setup blocks the Gateway thread, so with several shards one slow connect can delay the others.
- At most 16 shards per process.

## Community

[Code of Conduct](.github/CODE_OF_CONDUCT.md) · [Support](.github/SUPPORT.md) · [Security](.github/SECURITY.md) · [Changelog](CHANGELOG.md)

## License

[Apache License 2.0](LICENSE). goose-discord is not affiliated with or endorsed by Discord Inc.
