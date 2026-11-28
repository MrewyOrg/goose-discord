# API overview

Everything lives in namespace `discord` (`import discord from "...";`).

## Client lifecycle

| Function | |
|---|---|
| `rest_init(rest: RestClient&, token)` | Prepare the REST client (main thread) |
| `client(rest, intents) -> Client` | A client bound to that REST client |
| `connect(c, shards = 0) -> DiscordError` | `GET /gateway/bot`, then start the Gateway thread |
| `start_gateway(c) -> DiscordError` | Start with a hand-made `c.cfg` |
| `run_loop(c, handler)` | Dispatch events until the worker exits |
| `poll_and_dispatch_tick(c, handler) -> bool` | One tick, for custom loops |
| `update_presence(c, status, activity = "", shard = 0)` | Op 3 presence update |
| `reconnect(c, shard = 0, resume = true)` / `shutdown(c)` | Control the Gateway |
| `fetch_application_id(c)` | Fill `c.application_id` before READY |

## Events (`GatewayEvent`)

| Variant | Key fields |
|---|---|
| `Ready` | `session_id`, `user_id`, `username`, `application_id`, `guild_count`, `raw` |
| `Resumed` | `shard_id` |
| `MessageCreate` | `id`, `channel_id`, `guild_id`, `author_id`, `author_name`, `author_bot`, `content`, `raw` |
| `MessageUpdate` | `id`, `channel_id`, `guild_id`, `has_content`, `content`, `raw` |
| `MessageDelete` | `id`, `channel_id`, `guild_id` |
| `InteractionCreate` | `id`, `kind`, `token`, `command_name`, `raw` (use `parse_interaction` for more) |
| `GuildCreate` | `id`, `name`, `member_count`, `unavailable`, `raw` |
| `Unknown` | `event_name`, `raw_json` (every other dispatch) |
| `ShardClosed` | `code`, `fatal`, `terminal` |
| `CommandFailed` | `reason` |
| `Shutdown` | the worker exited |

Slices in an event are valid only during the handler call.

## REST helpers

| Function | |
|---|---|
| `send_message(c, channel_id, content, reply_to = 0)` | Post a message |
| `respond_message(c, interaction_id, token, content, ephemeral = false)` | Answer an interaction |
| `respond_deferred(c, interaction_id, token, ephemeral = false)` | Defer, answer later |
| `request(rest, method, route_key, path, body, out)` | Raw JSON request |
| `request_multipart(rest, method, route_key, path, payload_json, files, out)` | Raw multipart request |
| 250 generated endpoints | See [codegen.md](codegen.md) |

## JSON builders (`src/interactions.goose`)

`slash_command_json`, `CommandOption`, `button_json`, `begin_action_row`/`end_action_row`,
`message_json`, `message_response_json`, `deferred_response_json`, `pong_json`,
`parse_interaction` → `InteractionInfo`.

## Core types

`Snowflake { id: u64 }` (`parse_snowflake`, `timestamp_ms`, `format`, `format_json`),
`FixedStr64/256/512`, `INTENT_*` constants, `DiscordError` (`error_name`), `RestResult`, `WsResult`.
