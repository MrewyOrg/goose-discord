// The public facade: a Client ties the Main thread's REST client to the
// Gateway thread. Main owns RestClient + libcurl (including the
// GET /gateway/bot bootstrap) and handles every event; the Gateway thread
// (gateway_loop) owns TLS, poll(), zlib-stream and heartbeats. They talk only
// through the flat WireFrame / GatewayCmd queues plus the wakeup pipe.
//
//   var rest = discord::RestClient { .. };
//   discord::rest_init(rest, token);
//   var bot = discord::client(rest, discord::INTENT_GUILD_MESSAGES | discord::INTENT_MESSAGE_CONTENT);
//   guard discord::connect(bot) == discord::DiscordError.Ok else { ... }
//   discord::run_loop(bot, on_event);      // fn on_event(c: discord::Client&, e: discord::GatewayEvent)

import std;
import os;
import json;
import src.types;
import src.native;
import src.rest;
import src.events;
import src.interactions;
import src.gen_endpoints;
import src.gateway;
import src.shard;

namespace discord;

// The typed queues are process-wide. Only the main thread uses this guard.
var gateway_active = false;

struct Client {
    rest: RestClient&,
    cfg: GatewayConfig = GatewayConfig { .. },
    thread_id: i64 = -1,
    running: bool = false,
    shutdown_requested: bool = false,
    // The session-start quota in cfg came from a GET /gateway/bot that no
    // worker has used yet. A stale snapshot would hand a restarted worker
    // starts it already spent, so start_gateway refuses one.
    bootstrap_fresh: bool = false,
    user_id: Snowflake = Snowflake { .. },
    application_id: Snowflake = Snowflake { .. },
    events: i64 = 0,
    // How long one tick waits for a frame before returning to the loop.
    tick_ms: i64 = 250,
}

fn client(rest: RestClient&, intents: u32) -> Client {
    var c = Client { rest: rest, .. };
    c.cfg.intents = intents;
    c.cfg.token.append(rest.token);
    return c;
}

fn validate_gateway_shards(num_shards: i64, shard_first: i64, shard_count: i64) -> DiscordError {
    guard num_shards > 0 && num_shards <= GATEWAY_MAX_SHARDS &&
          shard_count > 0 && shard_count <= num_shards &&
          shard_first >= 0 && shard_first <= num_shards - shard_count else {
        return DiscordError.InvalidArgument;
    }
    return DiscordError.Ok;
}

fn gateway_shard_count(requested: u16, recommended: i64) -> u16, DiscordError {
    let count = if requested > 0 { requested as i64 } else { recommended };
    guard recommended > 0 && recommended <= GATEWAY_MAX_SHARDS &&
          validate_gateway_shards(count, 0, count) == DiscordError.Ok else {
        return 0, DiscordError.InvalidArgument;
    }
    return count as u16, DiscordError.Ok;
}

// Bootstraps over REST (GET /gateway/bot), then starts the Gateway thread.
// `shards` 0 means "what Discord recommends".
fn connect(c: Client&, shards: u16 = 0) -> DiscordError {
    guard !gateway_active && !c.running && shards <= GATEWAY_MAX_SHARDS else {
        return DiscordError.InvalidArgument;
    }
    var info = GatewayBotInfo { .. };
    let res = get_gateway_bot(c.rest, info);
    guard res.err == DiscordError.Ok else { return res.err; }
    let n, err = gateway_shard_count(shards, info.shards);
    guard err == DiscordError.Ok else { return err; }
    guard info.session_total > 0 && info.session_remaining >= 0 &&
          info.session_remaining <= info.session_total && info.session_reset_after_ms >= 0 &&
          info.session_reset_after_ms <= SESSION_START_WINDOW_MS else { return DiscordError.JsonParse; }
    c.cfg.url.clear();
    c.cfg.url.append(info.url.s);
    c.cfg.num_shards = n;
    c.cfg.shard_first = 0;
    c.cfg.shard_count = n;
    c.cfg.max_concurrency = min(65535, max(1, info.max_concurrency)) as u16;
    c.cfg.session_total = info.session_total;
    c.cfg.session_remaining = info.session_remaining;
    c.cfg.session_reset_after_ms = info.session_reset_after_ms;
    c.bootstrap_fresh = true;
    return start_gateway(c);
}

fn discard_gateway_command() -> bool {
    let _, got = qpoll<GatewayCmd>();
    return got;
}

// Starts the Gateway thread with c.cfg as it is (tests and custom sharding).
fn start_gateway(c: Client&) -> DiscordError {
    guard !gateway_active && !c.running else { return DiscordError.InvalidArgument; }
    let err = validate_gateway_shards(c.cfg.num_shards, c.cfg.shard_first, c.cfg.shard_count);
    guard err == DiscordError.Ok else { return err; }
    // A known quota (session_remaining >= 0) is only valid once: reconnect
    // with connect() for a fresh one. -1 (unknown) is not paced by quota.
    guard c.cfg.session_remaining < 0 || c.bootstrap_fresh else { return DiscordError.InvalidArgument; }
    let w = dn_wakeup_create();
    guard w >= 0 else { return DiscordError.Network; }
    c.cfg.wakeup_id = w;
    qlimit<WireFrame>(1024);
    while discard_gateway_command() {}
    c.shutdown_requested = false;
    c.thread_id = thread_spawn(gateway_loop, c.cfg);
    c.bootstrap_fresh = false;
    c.running = true;
    gateway_active = true;
    return DiscordError.Ok;
}

// Queues a command for the Gateway thread and wakes its poll().
fn send_command(c: Client&, kind: u8, shard_id: u16, resume: bool, payload: const u8[:]) -> DiscordError {
    if kind == CMD_SHUTDOWN && c.shutdown_requested { return DiscordError.Ok; }
    guard c.running else { return DiscordError.Shutdown; }
    guard kind == CMD_SHUTDOWN || !c.shutdown_requested else { return DiscordError.Shutdown; }
    // Discord closes a connection (4002) on outbound payloads over 4096 bytes.
    guard kind != CMD_SEND_RAW || (payload.len > 0 && payload.len <= 4096) else { return DiscordError.InvalidArgument; }
    guard kind == CMD_SHUTDOWN || (shard_id >= c.cfg.shard_first &&
          shard_id - c.cfg.shard_first < c.cfg.shard_count) else { return DiscordError.InvalidArgument; }
    guard qput(GatewayCmd { kind: kind, shard_id: shard_id, resume: resume, payload: payload }) else {
        return DiscordError.QueueFull;
    }
    if kind == CMD_SHUTDOWN { c.shutdown_requested = true; }
    dn_wakeup_signal(c.cfg.wakeup_id);
    return DiscordError.Ok;
}

// Op 3 Presence Update. status: "online", "idle", "dnd", "invisible".
fn update_presence(c: Client&, status: const u8[:], activity: const u8[:] = "", shard_id: u16 = 0) -> DiscordError {
    var p: u8[>..] = [];
    p.append("{\"op\":3,\"d\":{\"since\":null,\"afk\":false,");
    json::format_key(p, "status"); json::format_string(p, status); p.push(',');
    json::format_key(p, "activities");
    if activity.len > 0 {
        p.append("[{\"type\":0,");
        json::format_key(p, "name"); json::format_string(p, activity);
        p.append("}]");
    } else {
        p.append("[]");
    }
    p.append("}}");
    return send_command(c, CMD_SEND_RAW, shard_id, false, p);
}

fn reconnect(c: Client&, shard_id: u16 = 0, resume: bool = true) -> DiscordError {
    return send_command(c, CMD_RECONNECT, shard_id, resume, "");
}

// Asks the Gateway thread to close every shard; run_loop returns once it has.
fn shutdown(c: Client&) -> DiscordError {
    return send_command(c, CMD_SHUTDOWN, 0, false, "");
}

// Library-side bookkeeping before the user's handler sees an event.
fn observe(c: Client&, e: GatewayEvent) {
    c.events++;
    match e {
        Ready r => {
            c.user_id = r.user_id;
            if r.application_id.id != 0 { c.application_id = r.application_id; }
        },
        Shutdown => { c.shutdown_requested = true; },
        ShardClosed s => { if s.terminal { c.shutdown_requested = true; } },
        _ => {},
    }
}

// One scoped tick: everything decoded for this event is reclaimed on return.
fn poll_and_dispatch_tick<F: fn(Client&, GatewayEvent)>(c: Client&) -> bool {
    return dispatch_one_tick(c, c.tick_ms) { cl, ev =>
        observe(cl, ev);
        F(cl, ev);
    };
}

fn run_loop<F: fn(Client&, GatewayEvent)>(c: Client&) {
    guard c.running else { return; }
    loop {
        let cont = poll_and_dispatch_tick(c, F);
        if !cont { break; }
    }
    if c.thread_id >= 0 { thread_wait(c.thread_id); }
    c.thread_id = -1;
    c.running = false;
    if c.cfg.wakeup_id >= 0 { dn_wakeup_close(c.cfg.wakeup_id); }
    c.cfg.wakeup_id = -1;
    c.shutdown_requested = true;
    gateway_active = false;
}

// ---- Convenience REST helpers ----------------------------------------------------

// POST /channels/{id}/messages with plain content (optionally as a reply).
fn send_message(c: Client&, channel_id: Snowflake, content: const u8[:], reply_to: Snowflake = Snowflake { .. }) -> RestResult {
    var body: u8[>..] = [];
    message_json(body, content, reply_to);
    var out: u8[>..] = [];
    return create_message(c.rest, channel_id, body, out);
}

// Answers an interaction with a channel message.
fn respond_message(c: Client&, interaction_id: Snowflake, token: const u8[:], content: const u8[:],
                   ephemeral: bool = false) -> RestResult {
    var body: u8[>..] = [];
    message_response_json(body, content, ephemeral);
    var out: u8[>..] = [];
    return create_interaction_response(c.rest, interaction_id, token, "", body, out);
}

fn respond_deferred(c: Client&, interaction_id: Snowflake, token: const u8[:], ephemeral: bool = false) -> RestResult {
    var body: u8[>..] = [];
    deferred_response_json(body, ephemeral);
    var out: u8[>..] = [];
    return create_interaction_response(c.rest, interaction_id, token, "", body, out);
}

// Reads the application id (needed to register commands before READY).
fn fetch_application_id(c: Client&) -> DiscordError {
    var out: u8[>..] = [];
    let res = get_my_application(c.rest, out);
    guard res.err == DiscordError.Ok else { return res.err; }
    var r = json::reader(out);
    var scratch: u8[>..] = [];
    var id = Snowflake { .. };
    json::each_member(r) { key =>
        if key == "id" && json::peek(r) == '"' {
            let v, ok = parse_snowflake(json::read_string(r, scratch));
            if ok { id = v; }
        } else { json::skip(r); }
    };
    guard json::finish(r) && id.id != 0 else { return DiscordError.JsonParse; }
    c.application_id = id;
    return DiscordError.Ok;
}
