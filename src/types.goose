// Core types: Snowflake, fixed inline strings, intents, explicit errors and
// result structs. Everything here is flat and fixed-size so it can cross the
// Gateway thread queues and live inside other structs.

import std;

namespace discord;

let API_BASE = "https://discord.com/api/v10";
let USER_AGENT = "DiscordBot (https://github.com/MrewyOrg/goose-discord, 0.1.0)";
let DISCORD_EPOCH_MS: i64 = 1420070400000;

// ---- Snowflake -------------------------------------------------------------

struct Snowflake { id: u64 = 0 }

fn snowflake(id: u64) -> Snowflake { Snowflake { id: id } }

// Parses the decimal string form Discord uses in JSON.
fn parse_snowflake(s: const u8[:]) -> Snowflake, bool {
    guard s.len > 0 && s.len <= 20 else { return Snowflake { .. }, false; }
    for c in s { guard c >= '0' && c <= '9' else { return Snowflake { .. }, false; } }
    let v, ok = parse_uint(s);
    return Snowflake { id: v }, ok;
}

fn is_zero(s: Snowflake) -> bool { s.id == 0 }

// Milliseconds since the Unix epoch at which the id was minted.
fn timestamp_ms(s: Snowflake) -> i64 { (s.id >> 22) as i64 + DISCORD_EPOCH_MS }

// Appends the decimal digits (no quotes).
fn format(out: u8[>..]&, s: Snowflake) {
    // u64 decimal without going through i64.
    if s.id == 0 { out.push('0'); return; }
    var buf: u8[20] = [0; 20];
    var n = 0;
    var v = s.id;
    while v > 0 {
        buf[n] = ('0' + (v % 10) as! u8);
        v /= 10;
        n++;
    }
    while n > 0 { n--; out.push(buf[n]); }
}

// Appends the JSON string form: "123".
fn format_json(out: u8[>..]&, s: Snowflake) {
    out.push('"');
    format(out, s);
    out.push('"');
}

// ---- Fixed inline strings ----------------------------------------------------

struct FixedStr64  { s: u8[..64] = [] }
struct FixedStr256 { s: u8[..256] = [] }
struct FixedStr512 { s: u8[..512] = [] }

fn fixed64(src: const u8[:]) -> FixedStr64 {
    var f = FixedStr64 { .. };
    f.s.append(src[..min(src.len, 64)]);
    return f;
}
fn fixed256(src: const u8[:]) -> FixedStr256 {
    var f = FixedStr256 { .. };
    f.s.append(src[..min(src.len, 256)]);
    return f;
}
fn fixed512(src: const u8[:]) -> FixedStr512 {
    var f = FixedStr512 { .. };
    f.s.append(src[..min(src.len, 512)]);
    return f;
}

// ---- Gateway intents ---------------------------------------------------------

let INTENT_GUILDS: u32 = 1 << 0;
let INTENT_GUILD_MEMBERS: u32 = 1 << 1;
let INTENT_GUILD_MODERATION: u32 = 1 << 2;
let INTENT_GUILD_EXPRESSIONS: u32 = 1 << 3;
let INTENT_GUILD_INTEGRATIONS: u32 = 1 << 4;
let INTENT_GUILD_WEBHOOKS: u32 = 1 << 5;
let INTENT_GUILD_INVITES: u32 = 1 << 6;
let INTENT_GUILD_VOICE_STATES: u32 = 1 << 7;
let INTENT_GUILD_PRESENCES: u32 = 1 << 8;
let INTENT_GUILD_MESSAGES: u32 = 1 << 9;
let INTENT_GUILD_MESSAGE_REACTIONS: u32 = 1 << 10;
let INTENT_GUILD_MESSAGE_TYPING: u32 = 1 << 11;
let INTENT_DIRECT_MESSAGES: u32 = 1 << 12;
let INTENT_DIRECT_MESSAGE_REACTIONS: u32 = 1 << 13;
let INTENT_DIRECT_MESSAGE_TYPING: u32 = 1 << 14;
let INTENT_MESSAGE_CONTENT: u32 = 1 << 15;
let INTENT_GUILD_SCHEDULED_EVENTS: u32 = 1 << 16;
let INTENT_AUTO_MODERATION_CONFIGURATION: u32 = 1 << 20;
let INTENT_AUTO_MODERATION_EXECUTION: u32 = 1 << 21;
let INTENT_GUILD_MESSAGE_POLLS: u32 = 1 << 24;
let INTENT_DIRECT_MESSAGE_POLLS: u32 = 1 << 25;

// ---- Errors ------------------------------------------------------------------

enum DiscordError {
    Ok,
    InvalidArgument,
    Network,
    Tls,
    Timeout,
    HttpStatus,        // non-2xx other than 429
    RateLimited,       // 429 after the retry cap
    Unauthorized,      // 401
    Forbidden,         // 403
    NotFound,          // 404
    JsonParse,
    WsHandshake,
    WsProtocol,
    WsClosed,
    GatewayFatal,      // fatal close code (4004, 4010-4014)
    Compression,
    QueueFull,
    Shutdown,
}

fn ok(e: DiscordError) -> bool { e == DiscordError.Ok }

fn error_name(e: DiscordError) -> const u8[:] {
    match e {
        Ok => "ok",
        InvalidArgument => "invalid argument",
        Network => "network error",
        Tls => "TLS error",
        Timeout => "timeout",
        HttpStatus => "HTTP error status",
        RateLimited => "rate limited",
        Unauthorized => "unauthorized",
        Forbidden => "forbidden",
        NotFound => "not found",
        JsonParse => "JSON parse error",
        WsHandshake => "WebSocket handshake failed",
        WsProtocol => "WebSocket protocol error",
        WsClosed => "WebSocket closed",
        GatewayFatal => "fatal Gateway close code",
        Compression => "zlib-stream error",
        QueueFull => "queue full",
        Shutdown => "shut down",
    }
}

// A REST call's outcome. The body itself lives in the caller-provided
// builder; this carries the metadata.
struct RestResult {
    err: DiscordError = DiscordError.Ok,
    status: i32 = 0,
    retries: i32 = 0,
    retry_after_ms: i64 = 0,
}

// A WebSocket-level outcome.
struct WsResult {
    err: DiscordError = DiscordError.Ok,
    close_code: u16 = 0,
    bytes: i64 = 0,
}

// ---- Cross-thread messages -----------------------------------------------------
// Both are flat (no slices or references) and variable-size: the inline u8[]
// payload crosses qput/qget as one contiguous copy of its exact length.

let FRAME_DISPATCH: u8 = 0;   // data: the full Gateway payload JSON {"op":0,"t":..,"s":..,"d":..}
let FRAME_FATAL: u8 = 1;      // data: {"code":<close code>,"reason":"..."}; the shard stopped for good
let FRAME_CLOSED: u8 = 2;     // data: {"code":<close code>}; the shard is reconnecting
let FRAME_SHUTDOWN: u8 = 3;   // the Gateway thread has finished closing its shards
let FRAME_COMMAND_FAILED: u8 = 4;  // data: {"shard":<id>,"reason":"..."}

struct WireFrame {
    shard_id: u16,
    kind: u8,
    data: u8[],
}

let CMD_SEND_RAW: u8 = 0;     // payload: a Gateway payload JSON to send (e.g. op 3 presence)
let CMD_RECONNECT: u8 = 1;    // drop the connection; resume when `resume`
let CMD_SHUTDOWN: u8 = 2;     // close every shard with 1000 and exit the thread

struct GatewayCmd {
    kind: u8,
    shard_id: u16,
    resume: bool,
    payload: u8[],
}

// Everything the Gateway thread needs, passed by value to thread_spawn.
struct GatewayConfig {
    url: u8[..256] = [],          // wss://gateway.discord.gg (from GET /gateway/bot)
    token: u8[..128] = [],
    intents: u32 = 0,
    shard_first: u16 = 0,         // the shards this thread runs: [shard_first, shard_first + shard_count)
    shard_count: u16 = 1,
    num_shards: u16 = 1,          // total shards of the bot
    max_concurrency: u16 = 1,
    session_total: i64 = 1000,
    session_remaining: i64 = -1,  // -1 for custom startup without a /gateway/bot snapshot
    session_reset_after_ms: i64 = 0,
    wakeup_id: i32 = -1,
    large_threshold: u16 = 50,
}
