// WireFrame -> GatewayEvent. A dispatch frame carries the full Gateway
// payload; decoding reads "t" and "s" and hands back the "d" object as a raw
// slice, plus the handful of fields the common events need. Every slice in a
// GatewayEvent views the frame's bytes (or `scratch` for escaped strings), so
// an event is only valid inside the tick that decoded it.

import std;
import json;
import src.types;
import src.interactions;

namespace discord;

enum GatewayEvent {
    Ready {
        shard_id: u16,
        session_id: const u8[:],
        resume_gateway_url: const u8[:],
        user_id: Snowflake,
        username: const u8[:],
        application_id: Snowflake,
        guild_count: i64,
        raw: const u8[:],
    },
    Resumed { shard_id: u16 },
    MessageCreate {
        shard_id: u16,
        id: Snowflake,
        channel_id: Snowflake,
        guild_id: Snowflake,
        author_id: Snowflake,
        author_name: const u8[:],
        author_bot: bool,
        content: const u8[:],
        raw: const u8[:],
    },
    MessageUpdate {
        shard_id: u16,
        id: Snowflake,
        channel_id: Snowflake,
        guild_id: Snowflake,
        has_content: bool,
        content: const u8[:],
        raw: const u8[:],
    },
    MessageDelete {
        shard_id: u16,
        id: Snowflake,
        channel_id: Snowflake,
        guild_id: Snowflake,
    },
    InteractionCreate {
        shard_id: u16,
        id: Snowflake,
        kind: i64,
        token: const u8[:],
        command_name: const u8[:],
        raw: const u8[:],
    },
    GuildCreate {
        shard_id: u16,
        id: Snowflake,
        name: const u8[:],
        member_count: i64,
        unavailable: bool,
        raw: const u8[:],
    },
    Unknown {
        shard_id: u16,
        event_name: const u8[:],
        raw_json: const u8[:],
    },
    // Not Discord events: the Gateway thread's own reports.
    // terminal: this was the worker's last live shard; Shutdown follows and
    // the client no longer accepts commands.
    ShardClosed { shard_id: u16, code: i64, fatal: bool, terminal: bool },
    CommandFailed { shard_id: u16, reason: const u8[:] },
    Shutdown,
}

// The pieces of a dispatch payload: its op, name, sequence, and where its
// "d" value starts in the text.
struct DispatchParts {
    name: const u8[:] = "",
    op: i64 = -1,
    seq: i64 = -1,
    d_at: i64 = -1,
}

// Walks the payload object, keeping "t" in `name` (a view of r's text) and
// noting where "d" starts. The decoders then rewind the same reader to d_at:
// every slice an event holds is rooted at that one reader, which the tick owns.
fn split_payload(r: json::Reader&, scratch: u8[>..]&, p: DispatchParts&) {
    json::each_member(r) { key =>
        if key == "op" { p.op = json::read_int(r); }
        else if key == "t" {
            if json::peek(r) == 'n' { json::skip(r); } else { p.name = json::read_string(r, scratch); }
        }
        else if key == "s" {
            if json::peek(r) == 'n' { json::skip(r); } else { p.seq = json::read_int(r); }
        }
        else if key == "d" { json::peek(r); p.d_at = r.pos; json::skip(r); }
        else { json::skip(r); }
    };
}

fn raw_here(r: json::Reader&) -> const u8[:] {
    json::peek(r);
    let start = r.pos;
    json::skip(r);
    return r.text[start..r.pos];
}

fn read_sf(r: json::Reader&, scratch: u8[>..]&) -> Snowflake {
    if json::peek(r) != '"' { json::skip(r); return Snowflake { .. }; }
    let s = json::read_string(r, scratch);
    let v, ok = parse_snowflake(s);
    return v;
}

fn unknown(shard: u16, name: const u8[:], raw: const u8[:]) -> GatewayEvent {
    GatewayEvent.Unknown { shard_id: shard, event_name: name, raw_json: raw }
}

// The fields the decoders pick out, kept in one struct: assigning a string
// view to a struct field is allowed whatever it is rooted at (the reader's
// text or `scratch`), where re-binding a local slice variable is not.
struct EvFields {
    id: Snowflake = Snowflake { .. },
    channel_id: Snowflake = Snowflake { .. },
    guild_id: Snowflake = Snowflake { .. },
    user_id: Snowflake = Snowflake { .. },
    app_id: Snowflake = Snowflake { .. },
    name: const u8[:] = "",
    content: const u8[:] = "",
    has_content: bool = false,
    bot: bool = false,
    session_id: const u8[:] = "",
    resume_url: const u8[:] = "",
    count: i64 = 0,
    unavailable: bool = false,
}

fn read_user_fields(r: json::Reader&, scratch: u8[>..]&, f: EvFields&) {
    json::each_member(r) { k =>
        if k == "id" { f.user_id = read_sf(r, scratch); }
        else if k == "username" && json::peek(r) == '"' { f.name = json::read_string(r, scratch); }
        else if k == "bot" && json::peek(r) != 'n' { f.bot = json::read_bool(r); }
        else { json::skip(r); }
    };
}

fn decode_ready(shard: u16, r: json::Reader&, scratch: u8[>..]&, d: const u8[:]) -> GatewayEvent {
    var f = EvFields { .. };
    json::each_member(r) { key =>
        if key == "session_id" && json::peek(r) == '"' { f.session_id = json::read_string(r, scratch); }
        else if key == "resume_gateway_url" && json::peek(r) == '"' { f.resume_url = json::read_string(r, scratch); }
        else if key == "user" && json::peek(r) == '{' { read_user_fields(r, scratch, f); }
        else if key == "application" && json::peek(r) == '{' {
            json::each_member(r) { k =>
                if k == "id" { f.app_id = read_sf(r, scratch); } else { json::skip(r); }
            };
        }
        else if key == "guilds" && json::peek(r) == '[' { json::each_element(r) { f.count++; json::skip(r); }; }
        else { json::skip(r); }
    };
    if r.error.len > 0 { return unknown(shard, "READY", d); }
    return GatewayEvent.Ready { shard_id: shard, session_id: f.session_id, resume_gateway_url: f.resume_url,
                                user_id: f.user_id, username: f.name, application_id: f.app_id,
                                guild_count: f.count, raw: d };
}

fn decode_message(shard: u16, name: const u8[:], r: json::Reader&, scratch: u8[>..]&, d: const u8[:], update: bool) -> GatewayEvent {
    var f = EvFields { .. };
    json::each_member(r) { key =>
        if key == "id" { f.id = read_sf(r, scratch); }
        else if key == "channel_id" { f.channel_id = read_sf(r, scratch); }
        else if key == "guild_id" { f.guild_id = read_sf(r, scratch); }
        else if key == "content" && json::peek(r) == '"' { f.has_content = true; f.content = json::read_string(r, scratch); }
        else if key == "author" && json::peek(r) == '{' { read_user_fields(r, scratch, f); }
        else { json::skip(r); }
    };
    if r.error.len > 0 { return unknown(shard, name, d); }
    if update {
        return GatewayEvent.MessageUpdate { shard_id: shard, id: f.id, channel_id: f.channel_id, guild_id: f.guild_id,
                                            has_content: f.has_content, content: f.content, raw: d };
    }
    return GatewayEvent.MessageCreate { shard_id: shard, id: f.id, channel_id: f.channel_id, guild_id: f.guild_id,
                                        author_id: f.user_id, author_name: f.name, author_bot: f.bot,
                                        content: f.content, raw: d };
}

fn decode_message_delete(shard: u16, r: json::Reader&, scratch: u8[>..]&, d: const u8[:]) -> GatewayEvent {
    var f = EvFields { .. };
    json::each_member(r) { key =>
        if key == "id" { f.id = read_sf(r, scratch); }
        else if key == "channel_id" { f.channel_id = read_sf(r, scratch); }
        else if key == "guild_id" { f.guild_id = read_sf(r, scratch); }
        else { json::skip(r); }
    };
    if r.error.len > 0 { return unknown(shard, "MESSAGE_DELETE", d); }
    return GatewayEvent.MessageDelete { shard_id: shard, id: f.id, channel_id: f.channel_id, guild_id: f.guild_id };
}

fn decode_guild_create(shard: u16, r: json::Reader&, scratch: u8[>..]&, d: const u8[:]) -> GatewayEvent {
    var f = EvFields { .. };
    json::each_member(r) { key =>
        if key == "id" { f.id = read_sf(r, scratch); }
        else if key == "name" && json::peek(r) == '"' { f.name = json::read_string(r, scratch); }
        else if key == "member_count" && json::peek(r) != 'n' { f.count = json::read_int(r); }
        else if key == "unavailable" && json::peek(r) != 'n' { f.unavailable = json::read_bool(r); }
        else { json::skip(r); }
    };
    if r.error.len > 0 { return unknown(shard, "GUILD_CREATE", d); }
    return GatewayEvent.GuildCreate { shard_id: shard, id: f.id, name: f.name, member_count: f.count,
                                      unavailable: f.unavailable, raw: d };
}

fn decode_interaction(shard: u16, r: json::Reader&, scratch: u8[>..]&, d: const u8[:]) -> GatewayEvent {
    var info = InteractionInfo { .. };
    guard parse_interaction(r, scratch, info) else { return unknown(shard, "INTERACTION_CREATE", d); }
    return GatewayEvent.InteractionCreate { shard_id: shard, id: info.id, kind: info.kind, token: info.token,
                                            command_name: info.command_name, raw: d };
}

fn close_code_of(r: json::Reader&) -> i64, bool {
    var code = 0;
    var terminal = false;
    json::each_member(r) { key =>
        if key == "code" && json::peek(r) != 'n' { code = json::read_int(r); }
        else if key == "terminal" && (json::peek(r) == 't' || json::peek(r) == 'f') { terminal = json::read_bool(r); }
        else { json::skip(r); }
    };
    return code, terminal;
}

struct CommandFailureFields { shard: i64, reason: const u8[:] = "" }

fn decode_command_failure(shard: u16, r: json::Reader&, scratch: u8[>..]&) -> GatewayEvent {
    var fields = CommandFailureFields { shard: shard, .. };
    json::each_member(r) { key =>
        if key == "shard" { fields.shard = json::read_int(r); }
        else if key == "reason" && json::peek(r) == '"' { fields.reason = json::read_string(r, scratch); }
        else { json::skip(r); }
    };
    guard json::finish(r) && fields.shard >= 0 && fields.shard <= 65535 && fields.reason.len > 0 else {
        return unknown(shard, "COMMAND_FAILED", r.text);
    }
    return GatewayEvent.CommandFailed { shard_id: fields.shard as u16, reason: fields.reason };
}

// Decodes the frame whose bytes `r` reads (a reader over the whole frame,
// at its start). Slices in the result view r's text or `scratch`.
fn decode_event(shard: u16, kind: u8, r: json::Reader&, scratch: u8[>..]&) -> GatewayEvent {
    if kind == FRAME_SHUTDOWN { return GatewayEvent.Shutdown; }
    if kind == FRAME_COMMAND_FAILED { return decode_command_failure(shard, r, scratch); }
    if kind == FRAME_FATAL || kind == FRAME_CLOSED {
        let code, terminal = close_code_of(r);
        return GatewayEvent.ShardClosed { shard_id: shard, code: code, fatal: kind == FRAME_FATAL, terminal: terminal };
    }
    var p = DispatchParts { .. };
    split_payload(r, scratch, p);
    let name = p.name;
    guard json::finish(r) && p.op == 0 && p.d_at >= 0 else { return unknown(shard, name, r.text); }
    r.pos = p.d_at;
    let d = raw_here(r);
    r.pos = p.d_at;
    if name == "READY" { return decode_ready(shard, r, scratch, d); }
    if name == "RESUMED" { return GatewayEvent.Resumed { shard_id: shard }; }
    if name == "MESSAGE_CREATE" { return decode_message(shard, name, r, scratch, d, false); }
    if name == "MESSAGE_UPDATE" { return decode_message(shard, name, r, scratch, d, true); }
    if name == "MESSAGE_DELETE" { return decode_message_delete(shard, r, scratch, d); }
    if name == "INTERACTION_CREATE" { return decode_interaction(shard, r, scratch, d); }
    if name == "GUILD_CREATE" { return decode_guild_create(shard, r, scratch, d); }
    return unknown(shard, name, d);
}

fn event_name(e: GatewayEvent) -> const u8[:] {
    match e {
        Ready => "READY",
        Resumed => "RESUMED",
        MessageCreate => "MESSAGE_CREATE",
        MessageUpdate => "MESSAGE_UPDATE",
        MessageDelete => "MESSAGE_DELETE",
        InteractionCreate => "INTERACTION_CREATE",
        GuildCreate => "GUILD_CREATE",
        Unknown u => u.event_name,
        ShardClosed => "SHARD_CLOSED",
        CommandFailed => "COMMAND_FAILED",
        Shutdown => "SHUTDOWN",
    }
}

// One tick on the handler side: take at most one frame (waiting up to
// timeout_ms), decode it and call F(client, event). Everything transient
// (the frame copy, the scratch for escaped strings) lives in this frame and
// is released when it returns, so a loop of ticks runs in constant space.
// Returns false once the Gateway thread has shut down.
fn dispatch_one_tick<C, F>(client: C&, timeout_ms: i64) -> bool {
    let frame, got = qget<WireFrame>(timeout_ms);
    guard got else { return true; }
    var scratch: u8[>..] = [];
    var r = json::reader(frame.data);
    let ev = decode_event(frame.shard_id, frame.kind, r, scratch);
    F(client, ev);
    return frame.kind != FRAME_SHUTDOWN;
}

// Decode-and-dispatch over bytes already in hand (tests, replay): the same
// per-call frame discipline without the queue.
fn dispatch_bytes<C, F>(client: C&, shard: u16, kind: u8, data: const u8[:]) {
    var scratch: u8[>..] = [];
    var r = json::reader(data);
    let ev = decode_event(shard, kind, r, scratch);
    F(client, ev);
}
