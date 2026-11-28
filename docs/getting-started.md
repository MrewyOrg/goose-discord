# Getting started

## 1. Toolchain

goose-discord runs on macOS and Linux (both tested in CI; Windows is not supported). It needs the Goose
compiler, a C11 compiler, CMake ≥ 3.20, OpenSSL 3+, libcurl and zlib.

```bash
# macOS
brew install cmake openssl
# Debian / Ubuntu
sudo apt install cmake pkg-config libssl-dev libcurl4-openssl-dev zlib1g-dev
```

Build Goose at the commit pinned in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) (`GOOSE_REF`):

```bash
git clone https://github.com/aardappel/goose && cd goose
git checkout <GOOSE_REF>
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build --parallel
export PATH="$PWD/build:$PATH"
```

## 2. Add the package

In your program's **root file**, declare the package by path or by git ref:

```goose
import discord from "../goose-discord";              // a local checkout
// import discord from "MrewyOrg/goose-discord@v0.1.0"; // a tagged release
```

The first `goose build` compiles the package's C shim with CMake
(`building the package discord's C with CMake`) and caches it under `~/.goose`.

## 3. Create a bot

1. Create an application in the [Developer Portal](https://discord.com/developers/applications) and add a bot.
2. Enable the **Message Content** intent if you read message text (privileged).
3. Invite it with the `bot` and `applications.commands` scopes.
4. Export the token: `export DISCORD_TOKEN=...` — never commit it.

## 4. Your first bot

[`examples/ping_bot.goose`](../examples/ping_bot.goose) answers `!ping`:

```bash
cd examples && goose build ping_bot.goose && ./ping_bot
```

```mermaid
sequenceDiagram
    participant U as User
    participant D as Discord
    participant G as Gateway thread
    participant M as Main thread (handler)
    U->>D: "!ping"
    D->>G: MESSAGE_CREATE (zlib-stream)
    G->>M: WireFrame
    M->>M: MessageCreate → on_event
    M->>D: POST /channels/{id}/messages "Pong!"
```

Handlers are ordinary functions with the signature `fn(c: discord::Client&, e: discord::GatewayEvent)`,
passed by name: `discord::run_loop(bot, on_event)`. Event fields are views valid **only during the call**.

## 5. Slash commands

[`examples/slash_bot.goose`](../examples/slash_bot.goose) registers `/ping` in one guild and answers it:

```bash
DISCORD_TOKEN=... DISCORD_GUILD_ID=... ./slash_bot
```

```goose
InteractionCreate i => {
    if i.kind == discord::INTERACTION_APPLICATION_COMMAND && i.command_name == "ping" {
        discord::respond_message(c, i.id, i.token, "Pong!", true);   // ephemeral
    }
},
```

Interaction callbacks are exempt from the bot-wide global rate limit, so they are never
delayed past Discord's 3-second window by other traffic. For slow work, call
`respond_deferred` first and send a follow-up later.

## 6. Intents and sharding

Combine `discord::INTENT_*` constants with `|`. `connect(bot)` asks `GET /gateway/bot` for the
recommended shard count (up to 16 per process) and the identify concurrency; pass
`connect(bot, n)` to choose the count yourself. For custom topologies, fill `bot.cfg` and call
`start_gateway(bot)`.

## 7. Errors and lifecycle

- Every call returns a `DiscordError` (or a `RestResult` with `err`, `status`, `retries`, `retry_after_ms`).
  `discord::error_name(err)` gives a readable name.
- `ShardClosed { fatal: true }` means the shard will not reconnect (for example 4004: bad token,
  4014: disallowed intents). When the last shard dies, `run_loop` returns on its own.
- `CommandFailed { reason }` reports a presence update or reconnect the worker could not perform.
- `shutdown(bot)` closes every shard cleanly; `run_loop` returns once the worker has exited.
