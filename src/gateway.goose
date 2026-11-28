import std;
import os;
import json;
import src.types;
import src.native;
import src.ws_client;
import src.shard;

namespace discord;

enum ShardPhase { Idle, Connecting, WaitHello, Identifying, Resuming, Ready, Backoff, Dead }

let GW_SEND_LIMIT = 120;
let GW_NON_HEARTBEAT_LIMIT = 115;
let GW_SEND_WINDOW_MS = 60000;
let GW_RECONNECT_CLOSE = 4900;
let GW_RESUME_CONNECT_LIMIT = 3;

struct ShardState {
    shard_id: u16 = 0,
    phase: ShardPhase = ShardPhase.Idle,
    seq: i64 = -1,
    // The newest sequence whose dispatch reached the event queue. If the queue
    // stays full past GW_BACKPRESSURE_MAX_MS the shard resumes from here, so
    // Discord replays everything the handler has not been given.
    admitted_seq: i64 = -1,
    session_id: FixedStr64 = FixedStr64 { .. },
    resume_url: FixedStr256 = FixedStr256 { .. },
    heartbeat_interval_ms: i64 = 0,
    next_heartbeat_ms: i64 = 0,
    ack_pending: bool = false,
    heartbeat_sent_ms: i64 = 0,
    last_ack_ms: i64 = 0,
    backoff_ms: i64 = 1000,
    reconnect_at_ms: i64 = 0,
    want_resume: bool = false,
    resume_connect_failures: i64 = 0,
    close_code: i64 = 0,
    identify_sent: bool = false,
    sends_ms: i64[120] = [0; 120],
    sends_first: i64 = 0,
    sends_count: i64 = 0,
}

enum GwInput {
    Connected,
    Hello { interval_ms: i64 },
    HeartbeatAck,
    HeartbeatRequest,
    Dispatch { seq: i64, ready: bool, resumed: bool, session_id: const u8[:], resume_url: const u8[:] },
    Reconnect,
    InvalidSession { resumable: bool },
    Closed { code: i64 },
    Tick,
}

enum GwAction {
    SendHeartbeat,
    SendIdentify,
    SendResume,
    Close { code: u16 },
    Connect { resume: bool },
    Emit,
    IdentifyDeferred,
    Fatal { code: i64 },
    Wait,
}

struct GwActions {
    n: i64 = 0,
    items: GwAction[8] = [GwAction.Wait; 8],
}

fn gateway_add_action(actions: GwActions&, action: GwAction) {
    actions.items[actions.n] = action;
    actions.n++;
}

// Reserves one send in this connection's rolling 60 s window.
fn gateway_try_send(st: ShardState&, now_ms: i64, heartbeat: bool = false) -> bool {
    while st.sends_count > 0 && now_ms - st.sends_ms[st.sends_first] >= GW_SEND_WINDOW_MS {
        st.sends_first = (st.sends_first + 1) % GW_SEND_LIMIT;
        st.sends_count--;
    }
    let limit = if heartbeat { GW_SEND_LIMIT } else { GW_NON_HEARTBEAT_LIMIT };
    guard st.sends_count < limit else { return false; }
    st.sends_ms[(st.sends_first + st.sends_count) % GW_SEND_LIMIT] = now_ms;
    st.sends_count++;
    return true;
}

fn gateway_has_session(st: ShardState&) -> bool {
    return st.seq >= 0 && st.session_id.s.len > 0;
}

fn gateway_clear_session(st: ShardState&) {
    st.seq = -1;
    st.admitted_seq = -1;
    st.session_id.s.clear();
    st.resume_url.s.clear();
    st.want_resume = false;
    st.resume_connect_failures = 0;
}

fn gateway_note_resume_failure(st: ShardState&) {
    guard st.want_resume && st.resume_url.s.len > 0 &&
          (st.phase == ShardPhase.Connecting || st.phase == ShardPhase.WaitHello ||
           st.phase == ShardPhase.Resuming) else { return; }
    st.resume_connect_failures++;
    if st.resume_connect_failures >= GW_RESUME_CONNECT_LIMIT { gateway_clear_session(st); }
}

fn gateway_start_connect(st: ShardState&, actions: GwActions&) {
    st.phase = ShardPhase.Connecting;
    st.heartbeat_interval_ms = 0;
    st.ack_pending = false;
    gateway_add_action(actions, GwAction.Connect { resume: st.want_resume });
}

fn gateway_delay(st: ShardState&, now_ms: i64, delay_ms: i64) {
    st.phase = ShardPhase.Backoff;
    st.reconnect_at_ms = now_ms + delay_ms;
    st.heartbeat_interval_ms = 0;
    st.ack_pending = false;
}

fn gateway_backoff(st: ShardState&, now_ms: i64) {
    gateway_delay(st, now_ms, st.backoff_ms);
    st.backoff_ms = min(st.backoff_ms * 2, 60000);
}

fn gateway_restart(st: ShardState&, actions: GwActions&, resume: bool) {
    if !resume { gateway_clear_session(st); }
    st.want_resume = resume && gateway_has_session(st);
    let code: u16 = if st.want_resume { GW_RECONNECT_CLOSE } else { 1000 };
    gateway_add_action(actions, GwAction.Close { code: code });
    gateway_start_connect(st, actions);
}

fn gateway_identify(st: ShardState&, actions: GwActions&, pacer: IdentifyPacer&, now_ms: i64) {
    guard !st.identify_sent else { return; }
    if pacer_try(pacer, st.shard_id, now_ms) {
        st.identify_sent = true;
        gateway_add_action(actions, GwAction.SendIdentify);
    } else if pacer.session_remaining == 0 && !pacer.quota_reported {
        pacer.quota_reported = true;
        gateway_add_action(actions, GwAction.IdentifyDeferred);
    }
}

fn gateway_heartbeat(st: ShardState&, actions: GwActions&, now_ms: i64) {
    // The ACK deadline belongs to the OLDEST unacknowledged heartbeat: an
    // extra heartbeat (e.g. answering op 1) must not push it back.
    if !st.ack_pending { st.heartbeat_sent_ms = now_ms; }
    st.ack_pending = true;
    gateway_add_action(actions, GwAction.SendHeartbeat);
}

fn gateway_periodic_heartbeat(st: ShardState&, actions: GwActions&, now_ms: i64, check_ack: bool) {
    guard st.heartbeat_interval_ms > 0 && now_ms >= st.next_heartbeat_ms else { return; }
    if check_ack && st.ack_pending {
        let ack_deadline_ms = st.heartbeat_sent_ms + st.heartbeat_interval_ms;
        if now_ms < ack_deadline_ms {
            st.next_heartbeat_ms = ack_deadline_ms;
            return;
        }
        gateway_note_resume_failure(st);
        st.want_resume = gateway_has_session(st);
        st.close_code = GW_RECONNECT_CLOSE;
        gateway_add_action(actions, GwAction.Close { code: GW_RECONNECT_CLOSE });
        gateway_backoff(st, now_ms);
        gateway_add_action(actions, GwAction.Wait);
        return;
    }
    gateway_heartbeat(st, actions, now_ms);
    st.next_heartbeat_ms = now_ms + st.heartbeat_interval_ms;
}

// Callers share one pacer across shards. A denied Identify stays unsent in
// Identifying and is retried on Tick. Use a monotonic clock and jitter in [0, 1).
fn gateway_step(st: ShardState&, input: GwInput, now_ms: i64, jitter: f64, pacer: IdentifyPacer&) -> GwActions {
    var actions = GwActions { .. };
    guard st.phase != ShardPhase.Dead else { return actions; }

    match input {
        Connected => {
            st.phase = ShardPhase.WaitHello;
            st.heartbeat_interval_ms = 0;
            st.ack_pending = false;
            st.last_ack_ms = 0;
            st.identify_sent = false;
            st.sends_first = 0;
            st.sends_count = 0;
        },
        Hello h => {
            guard st.phase == ShardPhase.WaitHello && h.interval_ms > 0 else { return actions; }
            st.heartbeat_interval_ms = h.interval_ms;
            st.next_heartbeat_ms = now_ms + (h.interval_ms * jitter) as i64;
            if st.want_resume && gateway_has_session(st) {
                st.phase = ShardPhase.Resuming;
                gateway_add_action(actions, GwAction.SendResume);
            } else {
                st.phase = ShardPhase.Identifying;
                gateway_identify(st, actions, pacer, now_ms);
            }
        },
        HeartbeatAck => {
            st.ack_pending = false;
            st.last_ack_ms = now_ms;
        },
        HeartbeatRequest => { gateway_heartbeat(st, actions, now_ms); },
        Dispatch d => {
            // Resumed sessions may replay dispatches before the RESUMED event.
            if st.phase == ShardPhase.Resuming || d.ready { st.resume_connect_failures = 0; }
            if d.seq >= 0 { st.seq = d.seq; }
            if d.ready {
                st.session_id = fixed64(d.session_id);
                st.resume_url = fixed256(d.resume_url);
            }
            if d.ready || d.resumed {
                st.phase = ShardPhase.Ready;
                st.backoff_ms = 1000;
                st.want_resume = false;
            }
            gateway_add_action(actions, GwAction.Emit);
        },
        Reconnect => { gateway_restart(st, actions, true); },
        InvalidSession v => {
            st.resume_connect_failures = 0;
            st.want_resume = v.resumable && gateway_has_session(st);
            if !st.want_resume { gateway_clear_session(st); }
            let code: u16 = if st.want_resume { GW_RECONNECT_CLOSE } else { 1000 };
            gateway_add_action(actions, GwAction.Close { code: code });
            gateway_delay(st, now_ms, 1000 + (jitter * 4000) as i64);
            gateway_add_action(actions, GwAction.Wait);
        },
        Closed c => {
            st.close_code = c.code;
            st.heartbeat_interval_ms = 0;
            st.ack_pending = false;
            if c.code >= 0 && c.code <= 65535 && ws_close_is_fatal(c.code as u16) {
                st.phase = ShardPhase.Dead;
                pacer_abandon(pacer, st.shard_id);
                gateway_add_action(actions, GwAction.Fatal { code: c.code });
            } else {
                gateway_note_resume_failure(st);
                if c.code == 4003 || c.code == 4007 || c.code == 4009 { gateway_clear_session(st); }
                st.want_resume = gateway_has_session(st);
                gateway_backoff(st, now_ms);
                gateway_add_action(actions, GwAction.Wait);
            }
        },
        Tick => {
            if st.phase == ShardPhase.Idle || (st.phase == ShardPhase.Backoff && now_ms >= st.reconnect_at_ms) {
                gateway_start_connect(st, actions);
                return actions;
            }
            gateway_periodic_heartbeat(st, actions, now_ms, true);
            if st.phase == ShardPhase.Identifying { gateway_identify(st, actions, pacer, now_ms); }
        },
    }
    return actions;
}

fn build_heartbeat(out: u8[>..]&, seq: i64) {
    out.append("{\"op\":1,\"d\":");
    if seq < 0 { out.append("null"); } else { json::format_int(out, seq); }
    out.push('}');
}

fn build_identify(out: u8[>..]&, cfg: GatewayConfig&, shard_id: i64) {
    out.append("{\"op\":2,\"d\":{\"token\":");
    json::format_string(out, cfg.token);
    out.append(",\"intents\":");
    json::format_int(out, cfg.intents);
    out.append(",\"properties\":{\"os\":");
    json::format_string(out, if dn_is_macos() { "macos" } else { "linux" });
    out.append(",\"browser\":\"goose-discord\",\"device\":\"goose-discord\"},\"compress\":false,\"large_threshold\":");
    json::format_int(out, cfg.large_threshold);
    out.append(",\"shard\":[");
    json::format_int(out, shard_id);
    out.push(',');
    json::format_int(out, cfg.num_shards);
    out.append("]}}");
}

fn build_resume(out: u8[>..]&, token: const u8[:], session_id: const u8[:], seq: i64) {
    out.append("{\"op\":6,\"d\":{\"token\":");
    json::format_string(out, token);
    out.append(",\"session_id\":");
    json::format_string(out, session_id);
    out.append(",\"seq\":");
    json::format_int(out, seq);
    out.append("}}");
}

struct GwInputFields {
    valid: bool = false,
    op: i64 = -1,
    seq: i64 = -1,
    event: const u8[:] = "",
    data_at: i64 = -1,
    interval_ms: i64 = 0,
    session_id: const u8[:] = "",
    resume_url: const u8[:] = "",
}

// Tick is a sentinel when out.valid is false. Dispatch views are borrowed
// from the caller's reader and scratch builder.
fn classify(r: json::Reader&, scratch: u8[>..]&, out: GwInputFields&) -> GwInput {
    out = GwInputFields { .. };
    json::each_member(r) { key =>
        if key == "op" { out.op = json::read_int(r); }
        else if key == "s" && json::peek(r) != 'n' { out.seq = json::read_int(r); }
        else if key == "t" && json::peek(r) == '"' { out.event = json::read_string(r, scratch); }
        else if key == "d" { json::peek(r); out.data_at = r.pos; json::skip(r); }
        else { json::skip(r); }
    };
    guard json::finish(r) else { return GwInput.Tick; }

    match out.op {
        11 => { out.valid = true; return GwInput.HeartbeatAck; },
        1 => { out.valid = true; return GwInput.HeartbeatRequest; },
        7 => { out.valid = true; return GwInput.Reconnect; },
        0 => {
            let ready = out.event == "READY";
            if ready && out.data_at >= 0 {
                r.pos = out.data_at;
                json::each_member(r) { key =>
                    if key == "session_id" && json::peek(r) == '"' { out.session_id = json::read_string(r, scratch); }
                    else if key == "resume_gateway_url" && json::peek(r) == '"' { out.resume_url = json::read_string(r, scratch); }
                    else { json::skip(r); }
                };
            }
            guard r.error.len == 0 else { return GwInput.Tick; }
            out.valid = true;
            return GwInput.Dispatch { seq: out.seq, ready: ready, resumed: out.event == "RESUMED",
                                      session_id: out.session_id, resume_url: out.resume_url };
        },
        9 => {
            guard out.data_at >= 0 else { return GwInput.Tick; }
            r.pos = out.data_at;
            let resumable = json::read_bool(r);
            guard r.error.len == 0 else { return GwInput.Tick; }
            out.valid = true;
            return GwInput.InvalidSession { resumable: resumable };
        },
        10 => {
            guard out.data_at >= 0 else { return GwInput.Tick; }
            r.pos = out.data_at;
            json::each_member(r) { key =>
                if key == "heartbeat_interval" { out.interval_ms = json::read_int(r); }
                else { json::skip(r); }
            };
            guard r.error.len == 0 && out.interval_ms > 0 else { return GwInput.Tick; }
            out.valid = true;
            return GwInput.Hello { interval_ms: out.interval_ms };
        },
        _ => { return GwInput.Tick; },
    }
}

fn gateway_url_with_query(out: u8[>..]&, base_url: const u8[:]) {
    let base, _, _ = split_once(base_url, '?');
    var end = base.len;
    while end > 0 && base[end - 1] == '/' { end--; }
    out.append(base[..end]);
    out.append("/?v=10&encoding=json&compress=zlib-stream");
}

struct GatewayUrl {
    host: const u8[:] = "",
    authority: const u8[:] = "",
    path: const u8[:] = "/",
    port: u16 = 443,
}

// Parses a wss URL into its TLS host and HTTP request target.
fn gateway_parse_url(url: const u8[:]) -> GatewayUrl, bool {
    var parts = GatewayUrl { .. };
    guard starts_with(url, "wss://") else { return parts, false; }
    for byte in url {
        guard byte > ' ' && byte < 127 && byte != '#' && byte != 92 else { return parts, false; }
    }
    let authority, _, has_path = split_once(url[6..], '/');
    guard authority.len > 0 && find(authority, "@") < 0 && find(authority, "?") < 0 else { return parts, false; }
    let host, port_text, has_port = split_once(authority, ':');
    guard host.len > 0 else { return parts, false; }
    if has_port {
        for c in port_text { guard c >= '0' && c <= '9' else { return parts, false; } }
        let port, ok = parse_uint(port_text);
        guard ok && port > 0 && port <= 65535 else { return parts, false; }
        parts.port = port as u16;
    }
    parts.host = host;
    parts.authority = authority;
    if has_path { parts.path = url[6 + authority.len..]; }
    return parts, true;
}

let GW_POLL_MAX_MS = 250;
let GW_HANDSHAKE_TIMEOUT_MS = 10000;
let GW_READ_BYTES: i32 = 65536;
let GW_MAX_UPGRADE_BYTES = 16 * 1024;
let GW_MAX_MESSAGE_BYTES = 32 * 1024 * 1024;
let GW_MAX_CARRY_BYTES = GW_MAX_MESSAGE_BYTES + 125 + 10;
let GW_QUEUE_WAIT_MS = 25;
// How long one frame may wait for room in the event queue before the worker
// gives up on it: a dispatch is then recovered by resuming from the last
// admitted sequence, a status report is dropped.
let GW_BACKPRESSURE_MAX_MS = 30000;

struct GatewayWorker {
    cfg: GatewayConfig,
    pacer: IdentifyPacer,
    count: i64,
    states: ShardState[16] = [ShardState { .. }; 16],
    table: ShardTable = ShardTable { .. },
    stopping: bool = false,
}

// Commands encountered ahead of Shutdown during backpressure stay in FIFO order.
struct DeferredGatewayCommand { cmd: GatewayCmd }

fn gateway_now_ms() -> i64 { clock_ns() / 1000000 }

fn gateway_jitter() -> f64 {
    var bytes: u8[4] = [0; 4];
    guard random_bytes(bytes) else { return 0.5; }
    var value: u32 = 0;
    for byte in bytes { value = (value << 8) | byte; }
    return value / 4294967296.0;
}

fn gateway_write_frame(handle: i32, opcode: u8, payload: const u8[:]) -> bool {
    var frame: u8[>..] = [];
    guard ws_encode_masked(frame, opcode, payload) else { return false; }
    return dn_tls_write(handle, frame) == frame.len;
}

fn gateway_write_event(st: ShardState&, handle: i32, data: const u8[:], heartbeat: bool = false) -> DiscordError {
    guard gateway_try_send(st, gateway_now_ms(), heartbeat) else { return DiscordError.RateLimited; }
    guard gateway_write_frame(handle, WS_OP_TEXT, data) else { return DiscordError.Network; }
    // Native writes can wait on the socket. Keep the reservation through
    // the actual write so it cannot leave the window early.
    let newest = (st.sends_first + st.sends_count - 1) % GW_SEND_LIMIT;
    st.sends_ms[newest] = gateway_now_ms();
    return DiscordError.Ok;
}

fn gateway_close_connection(conn: ShardConnection&, code: u16 = 0) {
    if conn.tls >= 0 {
        if code != 0 {
            var frame: u8[>..] = [];
            if ws_encode_close(frame, code, "") { dn_tls_write(conn.tls, frame); }
        }
        dn_tls_close(conn.tls);
    }
    conn.tls = -1;
    conn.upgrade_key.s.clear();
    conn.fragment_opcode = 0;
    conn.fragment_bytes = 0;
    conn.pending_text_len = 0;
    conn.pending_upgrade_len = 0;
    conn.heartbeat_write_failed = false;
}

fn gateway_free_inflater(conn: ShardConnection&) {
    if conn.inflater >= 0 { dn_inflate_free(conn.inflater); conn.inflater = -1; }
}

fn gateway_stop(w: GatewayWorker&) {
    guard !w.stopping else { return; }
    w.stopping = true;
    for &conn in w.table.connections[..w.count] {
        gateway_close_connection(conn, 1000);
        if conn.inflater >= 0 { dn_inflate_free(conn.inflater); conn.inflater = -1; }
    }
}

fn gateway_backpressure_tick(w: GatewayWorker&) {
    let cmd, got = qget<GatewayCmd>(GW_QUEUE_WAIT_MS);
    if got {
        if cmd.kind == CMD_SHUTDOWN { gateway_stop(w); return; }
        assert(qput(DeferredGatewayCommand { cmd: copy(cmd) }));
    }
    for &st, i in w.states[..w.count] {
        let conn: ShardConnection& = w.table.connections[i];
        if conn.tls < 0 || conn.heartbeat_write_failed { continue; }
        var actions = GwActions { .. };
        gateway_periodic_heartbeat(st, actions, gateway_now_ms(), false);
        if actions.n > 0 && !gateway_send_action(w.cfg, st, w.pacer, conn.tls, actions.items[0]) {
            // Let the regular tick report the failure after the pending frame.
            conn.heartbeat_write_failed = true;
        }
    }
}

// Keep the pending frame in order until there is room, including during
// shutdown. While waiting, pause socket reads, send due heartbeats on every
// shard, and suspend ACK expiry because ACKs may be waiting in those sockets.
// Wait up to 25 ms per retry and close resources as soon as Shutdown arrives.
// max_wait_ms < 0 waits for as long as it takes (the final Shutdown frame).
// Returns false if the frame was not queued within max_wait_ms.
fn gateway_qput(w: GatewayWorker&, shard_id: u16, kind: u8, data: const u8[:],
                max_wait_ms: i64 = GW_BACKPRESSURE_MAX_MS) -> bool {
    let frame = WireFrame { shard_id: shard_id, kind: kind, data: data };
    let started = gateway_now_ms();
    while !qput(frame) {
        if max_wait_ms >= 0 && gateway_now_ms() - started >= max_wait_ms { return false; }
        if w.stopping { sleep_ms(GW_QUEUE_WAIT_MS); }
        else { gateway_backpressure_tick(w); }
    }
    return true;
}

// A fatal report marks itself terminal when it is the last live shard, so the
// client stops accepting commands before the worker's Shutdown frame arrives.
fn gateway_report_close(w: GatewayWorker&, shard_id: u16, kind: u8, code: i64) {
    let terminal = kind == FRAME_FATAL && gateway_should_exit(w.states[..w.count]);
    var data: u8[>..] = [];
    format(data, "{\"code\":", code, ",\"terminal\":", terminal, "}");
    gateway_qput(w, shard_id, kind, data);
}

fn gateway_command_failed(w: GatewayWorker&, shard_id: u16, reason: const u8[:]) {
    var data: u8[>..] = [];
    format(data, "{\"shard\":", shard_id, ",\"reason\":");
    json::format_string(data, reason);
    data.push('}');
    gateway_qput(w, shard_id, FRAME_COMMAND_FAILED, data);
}

fn gateway_lost(w: GatewayWorker&, i: i64, code: i64, reply: u16 = 0) {
    let st: ShardState& = w.states[i];
    gateway_close_connection(w.table.connections[i], reply);
    gateway_step(st, GwInput.Closed { code: code }, gateway_now_ms(), 0.0, w.pacer);
    let kind = if st.phase == ShardPhase.Dead { FRAME_FATAL } else { FRAME_CLOSED };
    if kind == FRAME_FATAL { gateway_free_inflater(w.table.connections[i]); }
    if kind == FRAME_FATAL && gateway_should_exit(w.states[..w.count]) { gateway_stop(w); }
    gateway_report_close(w, st.shard_id, kind, code);
}

// DNS, connect, TLS setup and native writes can still block this worker
// and delay other shards' heartbeats and command handling.
fn gateway_open(conn: ShardConnection&, base_url: const u8[:]) -> bool {
    var url: u8[>..] = [];
    gateway_url_with_query(url, base_url);
    let parts, ok = gateway_parse_url(url);
    guard ok else { return false; }

    if conn.inflater < 0 { conn.inflater = dn_inflate_init(); }
    guard conn.inflater >= 0 else { return false; }
    dn_inflate_reset(conn.inflater);
    conn.tls = dn_tls_connect(parts.host, parts.port);
    guard conn.tls >= 0 else { return false; }

    var key: u8[>..] = [];
    guard ws_make_key(key) else { return false; }
    conn.upgrade_key = fixed64(key);
    var request: u8[>..] = [];
    ws_build_upgrade(request, parts.authority, parts.path, key);
    guard dn_tls_write(conn.tls, request) == request.len else { return false; }
    conn.handshake_deadline_ms = gateway_now_ms() + GW_HANDSHAKE_TIMEOUT_MS;
    return true;
}

fn gateway_send_action(cfg: GatewayConfig&, st: ShardState&, pacer: IdentifyPacer&, handle: i32, action: GwAction) -> bool {
    var data: u8[>..] = [];
    var heartbeat = false;
    match action {
        SendHeartbeat => { heartbeat = true; build_heartbeat(data, st.seq); },
        SendIdentify => { build_identify(data, cfg, st.shard_id); },
        SendResume => { build_resume(data, cfg.token, st.session_id.s, st.seq); },
        _ => { return true; },
    }
    let status = gateway_write_event(st, handle, data, heartbeat);
    if action == GwAction.SendIdentify { pacer_record_identify(pacer, st.shard_id, gateway_now_ms()); }
    return status == DiscordError.Ok;
}

// Returns false when the connection that supplied the current bytes is gone.
fn gateway_execute(w: GatewayWorker&, i: i64, actions: GwActions&, payload: const u8[:] = "",
                   from_command: bool = false) -> bool {
    let st: ShardState& = w.states[i];
    let conn: ShardConnection& = w.table.connections[i];
    var same_connection = true;
    for action in actions.items[..actions.n] {
        guard !w.stopping else { return false; }
        match action {
            SendHeartbeat, SendIdentify, SendResume => {
                if !gateway_send_action(w.cfg, st, w.pacer, conn.tls, action) {
                    gateway_lost(w, i, 0);
                    return false;
                }
            },
            Close c => {
                if conn.tls >= 0 {
                    gateway_close_connection(conn, c.code);
                    st.close_code = c.code;
                    gateway_report_close(w, st.shard_id, FRAME_CLOSED, c.code);
                }
                same_connection = false;
            },
            Connect c => {
                let opened = if c.resume && st.resume_url.s.len > 0 {
                    gateway_open(conn, st.resume_url.s)
                } else {
                    gateway_open(conn, w.cfg.url)
                };
                if !opened {
                    gateway_lost(w, i, 0);
                    if from_command { gateway_command_failed(w, st.shard_id, "could not open the connection"); }
                }
                same_connection = false;
            },
            Emit => {
                if gateway_qput(w, st.shard_id, FRAME_DISPATCH, payload) {
                    st.admitted_seq = st.seq;
                } else if !w.stopping {
                    // The handler has not drained the queue for too long. Forget
                    // the unqueued dispatch and resume from the last queued one.
                    st.seq = st.admitted_seq;
                    gateway_lost(w, i, GW_RECONNECT_CLOSE, GW_RECONNECT_CLOSE);
                    return false;
                }
            },
            IdentifyDeferred => {
                gateway_command_failed(w, st.shard_id, "Identify deferred until the session-start quota resets");
            },
            Fatal f => {
                gateway_close_connection(conn);
                gateway_free_inflater(conn);
                gateway_report_close(w, st.shard_id, FRAME_FATAL, f.code);
                same_connection = false;
            },
            Wait => {},
        }
    }
    return same_connection && !w.stopping;
}

fn gateway_receive_payload(w: GatewayWorker&, i: i64, payload: const u8[:]) -> bool {
    var r = json::reader(payload);
    var scratch: u8[>..] = [];
    var fields = GwInputFields { .. };
    let input = classify(r, scratch, fields);
    guard fields.valid else { return true; }
    let jitter = if fields.op == 10 || fields.op == 9 { gateway_jitter() } else { 0.0 };
    var actions = gateway_step(w.states[i], input, gateway_now_ms(), jitter, w.pacer);
    return gateway_execute(w, i, actions, payload);
}

fn gateway_inflate(w: GatewayWorker&, i: i64, payload: const u8[:], fin: bool) -> bool {
    let inflater = w.table.connections[i].inflater;
    var decoded: u8[>..] = [];
    let bytes = if fin { dn_inflate_push(inflater, payload, decoded) } else { dn_inflate_feed(inflater, payload) };
    if bytes < 0 || bytes > GW_MAX_MESSAGE_BYTES {
        let code: u16 = if bytes == DN_ERR_TOO_BIG || bytes > GW_MAX_MESSAGE_BYTES { 1009 } else { 1007 };
        gateway_lost(w, i, code, code);
        return false;
    }
    return bytes == 0 || gateway_receive_payload(w, i, decoded);
}

fn gateway_on_data_frame(w: GatewayWorker&, i: i64, info: WsFrameInfo, payload: const u8[:], text: u8[>..]&) -> bool {
    let conn: ShardConnection& = w.table.connections[i];
    let continuing = info.opcode == WS_OP_CONT;
    guard continuing == (conn.fragment_opcode != 0) else {
        gateway_lost(w, i, 1002, 1002);
        return false;
    }
    let opcode = if continuing { conn.fragment_opcode } else { info.opcode };
    conn.fragment_opcode = if info.fin { 0 } else { opcode };
    conn.fragment_bytes = if info.fin { 0 } else { conn.fragment_bytes + payload.len };
    if opcode == WS_OP_BINARY { return gateway_inflate(w, i, payload, info.fin); }
    if info.fin && !continuing { return gateway_receive_payload(w, i, payload); }
    text.append(payload);
    guard info.fin else { return true; }
    let keep_reading = gateway_receive_payload(w, i, text);
    text.clear();
    return keep_reading;
}

fn gateway_on_frame(w: GatewayWorker&, i: i64, info: WsFrameInfo, payload: const u8[:], text: u8[>..]&) -> bool {
    let conn: ShardConnection& = w.table.connections[i];
    match info.opcode {
        WS_OP_BINARY, WS_OP_CONT, WS_OP_TEXT => {
            return gateway_on_data_frame(w, i, info, payload, text);
        },
        WS_OP_PING => {
            guard gateway_write_frame(conn.tls, WS_OP_PONG, payload) else {
                gateway_lost(w, i, 0);
                return false;
            }
        },
        WS_OP_CLOSE => {
            var code: i64 = 1005;
            if payload.len > 0 {
                code = ((payload[0] as i64) << 8) | payload[1];
                let valid = (code >= 1000 && code <= 1014 && code != 1004 && code != 1005 && code != 1006) ||
                            (code >= 3000 && code <= 4999);
                guard valid else {
                    gateway_lost(w, i, 1002, 1002);
                    return false;
                }
            }
            gateway_write_frame(conn.tls, WS_OP_CLOSE, payload);
            gateway_lost(w, i, code);
            return false;
        },
        _ => {},
    }
    return true;
}

// Read only when OpenSSL/the socket is ready, or drain the bytes carried
// over from the upgrade immediately. Pending data in C starts with any
// unfinished text message, followed by the bytes of an incomplete frame.
fn gateway_read_frames(w: GatewayWorker&, i: i64, max_bytes: i32) {
    let conn: ShardConnection& = w.table.connections[i];
    var bytes: u8[>..] = [];
    let n = dn_tls_read(conn.tls, bytes, max_bytes);
    if n < 0 {
        gateway_lost(w, i, 0);
        return;
    }
    var offset = conn.pending_text_len;
    var text: u8[>..] = [];
    text.append(bytes[..offset]);
    conn.pending_text_len = 0;
    while offset < bytes.len {
        let tail = bytes[offset..];
        let info, size = ws_parse_frame(tail);
        if size < 0 || info.masked {
            gateway_lost(w, i, 1002, 1002);
            return;
        }
        let message_prefix = if info.opcode == WS_OP_CONT { conn.fragment_bytes } else { 0 };
        if info.payload_len > GW_MAX_MESSAGE_BYTES - message_prefix {
            gateway_lost(w, i, 1009, 1009);
            return;
        }
        if size == 0 { break; }
        guard gateway_on_frame(w, i, info, tail[info.header_len..size], text) else { return; }
        offset += size;
    }
    if text.len + bytes.len - offset > GW_MAX_CARRY_BYTES {
        gateway_lost(w, i, 1009, 1009);
        return;
    }
    if (offset < bytes.len && dn_tls_unread(conn.tls, bytes[offset..]) < 0) ||
       (text.len > 0 && dn_tls_unread(conn.tls, text) < 0) {
        gateway_lost(w, i, 0);
        return;
    }
    conn.pending_text_len = text.len;
}

fn gateway_read_upgrade(w: GatewayWorker&, i: i64) -> bool {
    let conn: ShardConnection& = w.table.connections[i];
    var bytes: u8[>..] = [];
    let n = dn_tls_read(conn.tls, bytes, (GW_MAX_UPGRADE_BYTES - conn.pending_upgrade_len) as i32);
    if n < 0 {
        gateway_lost(w, i, 0);
        return false;
    }
    let end, err = ws_parse_upgrade_response(bytes, conn.upgrade_key.s);
    if err != DiscordError.Ok {
        gateway_lost(w, i, 0);
        return false;
    }
    if end == 0 && bytes.len >= GW_MAX_UPGRADE_BYTES {
        gateway_lost(w, i, 1009, 1009);
        return false;
    }
    if dn_tls_unread(conn.tls, bytes[end..]) < 0 {
        gateway_lost(w, i, 0);
        return false;
    }
    if end == 0 {
        conn.pending_upgrade_len = bytes.len;
        return false;
    }
    conn.pending_upgrade_len = 0;
    conn.upgrade_key.s.clear();
    conn.handshake_deadline_ms = gateway_now_ms() + GW_HANDSHAKE_TIMEOUT_MS;
    gateway_step(w.states[i], GwInput.Connected, gateway_now_ms(), 0.0, w.pacer);
    return true;
}

fn gateway_read(w: GatewayWorker&, i: i64) {
    if w.states[i].phase == ShardPhase.Connecting {
        if gateway_read_upgrade(w, i) {
            // Pending bytes from the upgrade do not trigger poll readiness.
            gateway_read_frames(w, i, 0);
        }
    } else {
        gateway_read_frames(w, i, GW_READ_BYTES);
    }
}

fn gateway_process_command(w: GatewayWorker&, cmd: GatewayCmd&) {
    if cmd.kind == CMD_SHUTDOWN {
        gateway_stop(w);
        return;
    }
    let i = (cmd.shard_id as i64) - w.cfg.shard_first;
    guard i >= 0 && i < w.count else {
        gateway_command_failed(w, cmd.shard_id, "shard is outside the worker range");
        return;
    }
    let st: ShardState& = w.states[i];
    let conn: ShardConnection& = w.table.connections[i];
    if cmd.kind == CMD_RECONNECT && st.phase != ShardPhase.Dead {
        var actions = GwActions { .. };
        gateway_restart(st, actions, cmd.resume);
        gateway_execute(w, i, actions, "", true);
    } else if cmd.kind == CMD_SEND_RAW && st.phase == ShardPhase.Ready {
        match gateway_write_event(st, conn.tls, cmd.payload) {
            RateLimited => { gateway_command_failed(w, cmd.shard_id, "outbound rate limit reached"); },
            Network => {
                gateway_lost(w, i, 0);
                gateway_command_failed(w, cmd.shard_id, "Gateway write failed");
            },
            _ => {},
        }
    } else {
        gateway_command_failed(w, cmd.shard_id, "shard is not Ready");
    }
}

fn gateway_command(w: GatewayWorker&) -> bool {
    var deferred, deferred_got = qpoll<DeferredGatewayCommand>();
    if deferred_got {
        gateway_process_command(w, deferred.cmd);
        return true;
    }
    var cmd, got = qpoll<GatewayCmd>();
    if got { gateway_process_command(w, cmd); }
    return got;
}

fn gateway_should_exit(states: ShardState[:]) -> bool {
    for &st in states {
        if st.phase != ShardPhase.Dead { return false; }
    }
    return true;
}

fn gateway_poll_timeout(w: GatewayWorker&) -> i32 {
    let now_ms = gateway_now_ms();
    var deadline = now_ms + GW_POLL_MAX_MS;
    for &st, i in w.states[..w.count] {
        if st.phase == ShardPhase.Idle { return 0; }
        if st.phase == ShardPhase.Backoff { deadline = min(deadline, st.reconnect_at_ms); }
        if st.phase == ShardPhase.Connecting || st.phase == ShardPhase.WaitHello {
            deadline = min(deadline, w.table.connections[i].handshake_deadline_ms);
        }
        if st.heartbeat_interval_ms > 0 { deadline = min(deadline, st.next_heartbeat_ms); }
        if st.phase == ShardPhase.Identifying && !st.identify_sent {
            deadline = min(deadline, pacer_next_ms(w.pacer, st.shard_id, now_ms));
        }
    }
    return max(0, deadline - now_ms) as i32;
}

fn gateway_tick(w: GatewayWorker&) {
    let table: ShardTable& = w.table;
    var live = 0;
    for i in w.count {
        let handle = table.connections[i].tls;
        if handle >= 0 {
            table.poll_handles[live] = handle;
            table.poll_shards[live] = i;
            live++;
        }
    }
    let timeout = gateway_poll_timeout(w);
    let events = dn_tls_poll_read(table.poll_handles[..live], w.cfg.wakeup_id, timeout, table.poll_events[..live]);
    if events < 0 {
        sleep_ms(1);
    } else {
        if (events & DN_EV_WAKEUP) != 0 { dn_wakeup_drain(w.cfg.wakeup_id); }
        for j in live {
            guard !w.stopping else { return; }
            let i = table.poll_shards[j];
            if (table.poll_events[j] & DN_EV_READ) != 0 {
                gateway_read(w, i);
            } else if (table.poll_events[j] & DN_EV_ERROR) != 0 {
                gateway_lost(w, i, 0);
            }
        }
    }

    while !w.stopping && gateway_command(w) {}
    for i in w.count {
        guard !w.stopping else { return; }
        let now_ms = gateway_now_ms();
        let phase = w.states[i].phase;
        let conn: ShardConnection& = table.connections[i];
        if conn.heartbeat_write_failed ||
           ((phase == ShardPhase.Connecting || phase == ShardPhase.WaitHello) &&
            now_ms >= conn.handshake_deadline_ms) {
            gateway_lost(w, i, 0);
        }
        guard !w.stopping else { return; }
        var actions = gateway_step(w.states[i], GwInput.Tick, now_ms, 0.0, w.pacer);
        gateway_execute(w, i, actions);
    }
}

// Commands deferred during backpressure that never ran are reported as
// cancelled rather than silently dropped.
fn gateway_cancel_deferred(w: GatewayWorker&) -> bool {
    let d, got = qpoll<DeferredGatewayCommand>();
    if got && d.cmd.kind != CMD_SHUTDOWN {
        gateway_command_failed(w, d.cmd.shard_id, "cancelled by shutdown");
    }
    return got;
}

// The main thread owns the wakeup pipe and sets the WireFrame queue limit.
thread_fn gateway_loop(cfg: GatewayConfig) {
    let started_ms = gateway_now_ms();
    let count = cfg.shard_count as i64;
    var w = GatewayWorker {
        cfg: cfg,
        pacer: identify_pacer(cfg.max_concurrency, cfg.session_remaining, cfg.session_total,
                              cfg.session_reset_after_ms, started_ms),
        count: count,
        ..
    };
    // The client validates the range before spawning. Also protect direct users of the worker.
    if count > GATEWAY_MAX_SHARDS || cfg.shard_first + count > cfg.num_shards || cfg.num_shards > GATEWAY_MAX_SHARDS {
        w.count = 0;
    }
    for i in w.count { w.states[i].shard_id = (i + cfg.shard_first) as u16; }
    pacer_set_range(w.pacer, cfg.shard_first, w.count);
    while !w.stopping && !gateway_should_exit(w.states[..w.count]) { gateway_tick(w); }
    gateway_stop(w);
    while gateway_cancel_deferred(w) {}
    gateway_qput(w, cfg.shard_first, FRAME_SHUTDOWN, "", -1);
}
