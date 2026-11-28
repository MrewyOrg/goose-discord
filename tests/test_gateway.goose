import std;
import os;
import json;
import discord from "..";

fn expect_connect(actions: discord::GwActions, resume: bool) {
    assert(actions.n == 1);
    match actions.items[0] {
        Connect c => { assert(c.resume == resume); },
        _ => { abort("expected Connect"); },
    }
}

fn expect_close(actions: discord::GwActions, code: u16) {
    assert(actions.n > 0);
    match actions.items[0] {
        Close c => { assert(c.code == code); },
        _ => { abort("expected Close"); },
    }
}

fn expect_fatal(actions: discord::GwActions, code: i64) {
    assert(actions.n == 1);
    match actions.items[0] {
        Fatal f => { assert(f.code == code); },
        _ => { abort("expected Fatal"); },
    }
}

fn test_gateway_walk() {
    var st = discord::ShardState { shard_id: 2, .. };
    var pacer = discord::identify_pacer(1);
    let jitter = 0.4;
    let interval = 41250;
    let first_beat = 16500;
    expect_connect(discord::gateway_step(st, discord::GwInput.Tick, 0, jitter, pacer), false);
    discord::gateway_step(st, discord::GwInput.Connected, 0, jitter, pacer);
    assert(st.phase == discord::ShardPhase.WaitHello && st.seq == -1);
    var actions = discord::gateway_step(st, discord::GwInput.Hello { interval_ms: interval }, 0, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendIdentify);
    assert(st.next_heartbeat_ms == first_beat && st.phase == discord::ShardPhase.Identifying);

    var cfg = discord::GatewayConfig {
        token: "test\"token", intents: discord::INTENT_GUILDS | discord::INTENT_MESSAGE_CONTENT,
        num_shards: 4, large_threshold: 100, ..
    };
    var payload: u8[>..] = [];
    var expected: u8[>..] = [];
    discord::build_identify(payload, cfg, st.shard_id);
    format(expected, "{\"op\":2,\"d\":{\"token\":\"test\\\"token\",\"intents\":32769,\"properties\":{\"os\":\"",
           if discord::dn_is_macos() { "macos" } else { "linux" },
           "\",\"browser\":\"goose-discord\",\"device\":\"goose-discord\"},\"compress\":false,\"large_threshold\":100,\"shard\":[2,4]}}");
    assert(payload == expected);

    assert(discord::gateway_step(st, discord::GwInput.Tick, first_beat - 1, jitter, pacer).n == 0);
    actions = discord::gateway_step(st, discord::GwInput.Tick, first_beat, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendHeartbeat && st.ack_pending);
    payload.clear();
    discord::build_heartbeat(payload, st.seq);
    assert(payload == "{\"op\":1,\"d\":null}");
    discord::gateway_step(st, discord::GwInput.HeartbeatAck, first_beat + 1, jitter, pacer);
    assert(!st.ack_pending && st.last_ack_ms == first_beat + 1);

    let ready = discord::GwInput.Dispatch {
        seq: 1, ready: true, resumed: false, session_id: "session-1", resume_url: "wss://resume.example",
    };
    actions = discord::gateway_step(st, ready, first_beat + 2, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.Emit);
    assert(st.phase == discord::ShardPhase.Ready && st.seq == 1 && st.backoff_ms == 1000);
    assert(st.session_id.s == "session-1" && st.resume_url.s == "wss://resume.example");

    let second_beat = first_beat + interval;
    actions = discord::gateway_step(st, discord::GwInput.Tick, second_beat, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendHeartbeat);
    payload.clear();
    discord::build_heartbeat(payload, st.seq);
    assert(payload == "{\"op\":1,\"d\":1}");
    discord::gateway_step(st, discord::GwInput.HeartbeatAck, second_beat + 1, jitter, pacer);

    let third_beat = second_beat + interval;
    actions = discord::gateway_step(st, discord::GwInput.Tick, third_beat, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendHeartbeat);
    let zombie = third_beat + interval;
    actions = discord::gateway_step(st, discord::GwInput.Tick, zombie, jitter, pacer);
    expect_close(actions, 4900);
    assert(actions.n == 2 && actions.items[1] == discord::GwAction.Wait);
    assert(st.phase == discord::ShardPhase.Backoff && st.want_resume && st.backoff_ms == 2000);
    assert(discord::gateway_step(st, discord::GwInput.Tick, zombie + 999, jitter, pacer).n == 0);
    let reopen = zombie + 1000;
    expect_connect(discord::gateway_step(st, discord::GwInput.Tick, reopen, jitter, pacer), true);
    discord::gateway_step(st, discord::GwInput.Connected, reopen + 1, jitter, pacer);
    actions = discord::gateway_step(st, discord::GwInput.Hello { interval_ms: interval }, reopen + 2, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendResume);
    assert(st.phase == discord::ShardPhase.Resuming);
    payload.clear();
    discord::build_resume(payload, cfg.token, st.session_id.s, st.seq);
    assert(payload == "{\"op\":6,\"d\":{\"token\":\"test\\\"token\",\"session_id\":\"session-1\",\"seq\":1}}");

    actions = discord::gateway_step(st, discord::GwInput.Dispatch {
        seq: 2, ready: false, resumed: true, session_id: "", resume_url: "",
    }, reopen + 3, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.Emit);
    assert(st.phase == discord::ShardPhase.Ready && st.seq == 2 && st.backoff_ms == 1000);

    let invalidated = reopen + 4;
    actions = discord::gateway_step(st, discord::GwInput.InvalidSession { resumable: false }, invalidated, jitter, pacer);
    expect_close(actions, 1000);
    assert(st.seq == -1 && st.session_id.s.len == 0 && st.resume_url.s.len == 0 && !st.want_resume);
    assert(st.reconnect_at_ms == invalidated + 2600 && st.phase == discord::ShardPhase.Backoff);
    assert(discord::gateway_step(st, discord::GwInput.Tick, invalidated + 2599, jitter, pacer).n == 0);
    expect_connect(discord::gateway_step(st, discord::GwInput.Tick, invalidated + 2600, jitter, pacer), false);
    discord::gateway_step(st, discord::GwInput.Connected, invalidated + 2601, jitter, pacer);
    actions = discord::gateway_step(st, discord::GwInput.Hello { interval_ms: interval }, invalidated + 2602, jitter, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendIdentify);
    expect_fatal(discord::gateway_step(st, discord::GwInput.Closed { code: 4004 }, invalidated + 2603, jitter, pacer), 4004);
    assert(st.phase == discord::ShardPhase.Dead);
    assert(discord::gateway_step(st, discord::GwInput.Tick, invalidated + 20000, jitter, pacer).n == 0);
}

fn test_reconnect_and_heartbeat_request() {
    var st = discord::ShardState { phase: discord::ShardPhase.Ready, seq: 5, session_id: discord::fixed64("previous"),
                                  next_heartbeat_ms: 5000, .. };
    let saved = st;
    var pacer = discord::identify_pacer(1);
    let sent = discord::gateway_step(st, discord::GwInput.HeartbeatRequest, 0, 0.0, pacer);
    assert(sent.n == 1 && sent.items[0] == discord::GwAction.SendHeartbeat);
    assert(st.ack_pending && st.next_heartbeat_ms == 5000);

    st = saved;
    let immediate = discord::gateway_step(st, discord::GwInput.Reconnect, 0, 0.5, pacer);
    expect_close(immediate, 4900);
    assert(immediate.n == 2 && st.want_resume && st.phase == discord::ShardPhase.Connecting);
    match immediate.items[1] {
        Connect c => { assert(c.resume); },
        _ => { abort("expected reconnect"); },
    }
    st = saved;
    let delayed = discord::gateway_step(st, discord::GwInput.InvalidSession { resumable: true }, 0, 0.5, pacer);
    expect_close(delayed, 4900);
    assert(delayed.n == 2 && delayed.items[1] == discord::GwAction.Wait);
    assert(st.want_resume && st.seq == 5 && st.session_id.s == "previous");
    assert(st.phase == discord::ShardPhase.Backoff && st.reconnect_at_ms == 3000);
    assert(discord::gateway_step(st, discord::GwInput.Tick, 2999, 0.0, pacer).n == 0);
    expect_connect(discord::gateway_step(st, discord::GwInput.Tick, 3000, 0.0, pacer), true);
    st = saved;
    expect_fatal(discord::gateway_step(st, discord::GwInput.Closed { code: 4014 }, 0, 0.0, pacer), 4014);
    assert(st.phase == discord::ShardPhase.Dead);
    st = saved;
    discord::gateway_step(st, discord::GwInput.Closed { code: 4009 }, 0, 0.0, pacer);
    assert(st.phase == discord::ShardPhase.Backoff && !st.want_resume && st.seq == -1);
    expect_connect(discord::gateway_step(st, discord::GwInput.Tick, 1000, 0.0, pacer), false);

    st = saved;
    let resumable: i64[12] = [4000, 4001, 4002, 4005, 4006, 4008, 1000, 1001, 1006, 0, 4015, 4999];
    var now = 0;
    for code in resumable {
        let delay = st.backoff_ms;
        discord::gateway_step(st, discord::GwInput.Closed { code: code }, now, 0.0, pacer);
        assert(st.reconnect_at_ms == now + delay && st.want_resume);
        now += delay;
        expect_connect(discord::gateway_step(st, discord::GwInput.Tick, now, 0.0, pacer), true);
    }
    assert(st.backoff_ms == 60000);
}

fn test_resume_endpoint_fallback() {
    var pacer = discord::identify_pacer(1);
    var st = discord::ShardState { phase: discord::ShardPhase.Ready, seq: 5, session_id: discord::fixed64("previous"),
                                  resume_url: discord::fixed256("wss://resume.example"), .. };
    discord::gateway_step(st, discord::GwInput.Reconnect, 0, 0.0, pacer);
    for i in 3 {
        let now = st.reconnect_at_ms;
        if i >= 1 { discord::gateway_step(st, discord::GwInput.Connected, now, 0.0, pacer); }
        if i == 2 {
            let resume = discord::gateway_step(st, discord::GwInput.Hello { interval_ms: 10000 }, now, 0.0, pacer);
            assert(resume.n == 1 && resume.items[0] == discord::GwAction.SendResume);
        }
        discord::gateway_step(st, discord::GwInput.Closed { code: 0 }, now, 0.0, pacer);
        expect_connect(discord::gateway_step(st, discord::GwInput.Tick, st.reconnect_at_ms, 0.0, pacer), i < 2);
        if i < 2 { assert(st.seq == 5 && st.resume_connect_failures == i + 1); }
    }
    assert(!st.want_resume && st.session_id.s.len == 0 && st.resume_url.s.len == 0);
    let now = st.reconnect_at_ms;
    discord::gateway_step(st, discord::GwInput.Connected, now, 0.0, pacer);
    let actions = discord::gateway_step(st, discord::GwInput.Hello { interval_ms: 10000 }, now, 0.0, pacer);
    assert(actions.n == 1 && actions.items[0] == discord::GwAction.SendIdentify);
}

fn test_heartbeat_deadline() {
    var pacer = discord::identify_pacer(1);
    var st = discord::ShardState { phase: discord::ShardPhase.Ready, heartbeat_interval_ms: 5000,
                                  next_heartbeat_ms: 10000, .. };
    let sent = discord::gateway_step(st, discord::GwInput.HeartbeatRequest, 10000, 0.0, pacer);
    assert(sent.n == 1 && sent.items[0] == discord::GwAction.SendHeartbeat);
    assert(st.heartbeat_sent_ms == 10000 && st.next_heartbeat_ms == 10000);
    assert(discord::gateway_step(st, discord::GwInput.Tick, 10000, 0.0, pacer).n == 0);
    assert(discord::gateway_step(st, discord::GwInput.Tick, 14999, 0.0, pacer).n == 0);
    let pending = st;
    expect_close(discord::gateway_step(st, discord::GwInput.Tick, 15000, 0.0, pacer), 4900);

    st = pending;
    discord::gateway_step(st, discord::GwInput.HeartbeatAck, 14999, 0.0, pacer);
    let periodic = discord::gateway_step(st, discord::GwInput.Tick, 15000, 0.0, pacer);
    assert(periodic.n == 1 && periodic.items[0] == discord::GwAction.SendHeartbeat);
    var paused = discord::GwActions { .. };
    discord::gateway_periodic_heartbeat(st, paused, 20000, false);
    assert(paused.n == 1 && paused.items[0] == discord::GwAction.SendHeartbeat);
    // Still unacknowledged: the deadline stays with the oldest heartbeat (15000).
    assert(st.phase == discord::ShardPhase.Ready && st.heartbeat_sent_ms == 15000);

    // A server request just before expiry must not postpone it (review r2 #7).
    var st2 = discord::ShardState { phase: discord::ShardPhase.Ready, heartbeat_interval_ms: 5000,
                                   next_heartbeat_ms: 5000, .. };
    let first = discord::gateway_step(st2, discord::GwInput.Tick, 5000, 0.0, pacer);
    assert(first.n == 1 && first.items[0] == discord::GwAction.SendHeartbeat && st2.heartbeat_sent_ms == 5000);
    let req = discord::gateway_step(st2, discord::GwInput.HeartbeatRequest, 9999, 0.0, pacer);
    assert(req.n == 1 && req.items[0] == discord::GwAction.SendHeartbeat && st2.heartbeat_sent_ms == 5000);
    expect_close(discord::gateway_step(st2, discord::GwInput.Tick, 10000, 0.0, pacer), 4900);
}

fn test_identify_order() {
    // max_concurrency 1: shard 1 may not take its first Identify before shard 0.
    var pacer = discord::identify_pacer(1);
    discord::pacer_set_range(pacer, 0, 2);
    assert(!discord::pacer_try(pacer, 1, 100000));
    // Blocked on ordering must not look "available now" (no poll spin).
    assert(discord::pacer_next_ms(pacer, 1, 100000) > 100000);
    assert(discord::pacer_try(pacer, 0, 100000));
    assert(!discord::pacer_try(pacer, 1, 100001));      // ordering ok now, bucket still pacing
    assert(discord::pacer_try(pacer, 1, 105000));
    // max_concurrency 2: shards 0 and 1 form group 0; shard 2 waits for both.
    var p2 = discord::identify_pacer(2);
    discord::pacer_set_range(p2, 0, 3);
    assert(discord::pacer_try(p2, 1, 0));
    assert(!discord::pacer_try(p2, 2, 0));
    // A shard that dies fatally releases the groups behind it.
    discord::pacer_abandon(p2, 0);
    assert(discord::pacer_try(p2, 2, 0));
}

fn test_identify_quota() {
    let started = 10000;
    let reset = started + 6000;
    var pacer = discord::identify_pacer(16, 1, 2, 6000, started);
    let hello = discord::GwInput.Hello { interval_ms: 40000 };
    var first = discord::ShardState { phase: discord::ShardPhase.WaitHello, .. };
    var second = discord::ShardState { shard_id: 1, phase: discord::ShardPhase.WaitHello, .. };
    var third = discord::ShardState { shard_id: 2, phase: discord::ShardPhase.WaitHello, .. };
    var resume = discord::ShardState { shard_id: 3, phase: discord::ShardPhase.WaitHello, seq: 4,
                                      session_id: discord::fixed64("saved"), want_resume: true, .. };

    let reserved = discord::gateway_step(first, hello, started, 0.5, pacer);
    assert(reserved.n == 1 && reserved.items[0] == discord::GwAction.SendIdentify && pacer.session_remaining == 0);
    let notice = discord::gateway_step(second, hello, started, 0.5, pacer);
    assert(notice.n == 1 && notice.items[0] == discord::GwAction.IdentifyDeferred && !second.identify_sent);
    assert(discord::gateway_step(third, hello, started, 0.5, pacer).n == 0 && !third.identify_sent);
    let resumed = discord::gateway_step(resume, hello, started, 0.5, pacer);
    assert(resumed.n == 1 && resumed.items[0] == discord::GwAction.SendResume && pacer.session_remaining == 0);
    assert(discord::pacer_next_ms(pacer, 1, reset - 1) == reset);
    assert(discord::gateway_step(second, discord::GwInput.Tick, reset - 1, 0.0, pacer).n == 0);
    let retry = discord::gateway_step(second, discord::GwInput.Tick, reset, 0.0, pacer);
    assert(retry.n == 1 && retry.items[0] == discord::GwAction.SendIdentify && pacer.session_remaining == 1);
    let next = discord::gateway_step(third, discord::GwInput.Tick, reset, 0.0, pacer);
    assert(next.n == 1 && next.items[0] == discord::GwAction.SendIdentify && pacer.session_remaining == 0);
    assert(!pacer.quota_reported);
}

fn test_worker_exit_decision() {
    var states: discord::ShardState[2] = [discord::ShardState { .. }; 2];
    var pacer = discord::identify_pacer(1);
    assert(!discord::gateway_should_exit(states));
    expect_fatal(discord::gateway_step(states[0], discord::GwInput.Closed { code: 4014 }, 0, 0.0, pacer), 4014);
    assert(!discord::gateway_should_exit(states));
    expect_fatal(discord::gateway_step(states[1], discord::GwInput.Closed { code: 4004 }, 0, 0.0, pacer), 4004);
    assert(discord::gateway_should_exit(states));
}

fn test_pacer_and_limiter() {
    var pacer = discord::identify_pacer(1);
    assert(discord::pacer_try(pacer, 0, 0));
    assert(!discord::pacer_try(pacer, 1, 4999) && discord::pacer_next_ms(pacer, 1, 7) == 5000);

    var st = discord::ShardState { shard_id: 1, .. };
    discord::gateway_step(st, discord::GwInput.Connected, 1, 0.5, pacer);
    assert(discord::gateway_step(st, discord::GwInput.Hello { interval_ms: 41250 }, 2, 0.5, pacer).n == 0);
    assert(st.phase == discord::ShardPhase.Identifying && !st.identify_sent);
    assert(discord::gateway_step(st, discord::GwInput.Tick, 4999, 0.5, pacer).n == 0);
    let retry = discord::gateway_step(st, discord::GwInput.Tick, 5000, 0.5, pacer);
    assert(retry.n == 1 && retry.items[0] == discord::GwAction.SendIdentify);
    assert(discord::gateway_step(st, discord::GwInput.Tick, 5001, 0.5, pacer).n == 0);

    pacer = discord::identify_pacer(16);
    for i in 16 { assert(discord::pacer_try(pacer, i, 0)); }
    assert(!discord::pacer_try(pacer, 16, 4999));
    assert(discord::pacer_try(pacer, 16, 5000) && discord::pacer_try(pacer, 1, 5000));
    let guild = discord::snowflake((25 << 22) | 42);
    assert(discord::shard_for_guild(guild, 16) == 9);

    for i in 115 { assert(discord::gateway_try_send(st, i)); }
    assert(!discord::gateway_try_send(st, 115));
    for i in 5 { assert(discord::gateway_try_send(st, 115 + i, true)); }
    assert(!discord::gateway_try_send(st, 59999, true));
    assert(discord::gateway_try_send(st, 60000, true));
    assert(!discord::gateway_try_send(st, 60005));
    assert(discord::gateway_try_send(st, 60006));
}

fn test_classify(text: const u8[:], op: i64) {
    var r = json::reader(text);
    var scratch: u8[>..] = [];
    var fields = discord::GwInputFields { .. };
    let input = discord::classify(r, scratch, fields);
    assert(fields.valid == (op >= 0));
    match input {
        Hello h => { assert(op == 10 && h.interval_ms == 41250); },
        HeartbeatAck => { assert(op == 11); },
        HeartbeatRequest => { assert(op == 1); },
        Reconnect => { assert(op == 7); },
        InvalidSession s => { assert(op == 9 && s.resumable == ends_with(text, "true}")); },
        Dispatch d => {
            assert(op == 0 && d.seq == 42);
            if d.ready {
                assert(!d.resumed && d.session_id == "session-1" && d.resume_url == "wss://resume.example");
            } else {
                assert(d.resumed == (fields.event == "RESUMED") && d.session_id == "" && d.resume_url == "");
            }
        },
        Tick => { assert(op < 0); },
        _ => { abort("unexpected Gateway input"); },
    }
}

fn test_protocol() {
    test_classify("{\"d\":{\"heartbeat_interval\":41250},\"s\":null,\"op\":10,\"t\":null}", 10);
    test_classify("{\"op\":11,\"d\":null}", 11);
    test_classify("{\"op\":1,\"d\":null}", 1);
    test_classify("{\"op\":7,\"d\":null}", 7);
    test_classify("{\"op\":9,\"d\":true}", 9);
    test_classify("{\"op\":9,\"d\":false}", 9);
    test_classify("{\"d\":{\"session_id\":\"session\\u002d1\",\"resume_gateway_url\":\"wss:\\/\\/resume.example\"},\"t\":\"READY\",\"s\":42,\"op\":0}", 0);
    test_classify("{\"op\":0,\"t\":\"RESUMED\",\"s\":42,\"d\":{}}", 0);
    test_classify("{\"op\":0,\"t\":\"MESSAGE_CREATE\",\"s\":42,\"d\":{\"session_id\":\"ignore\"}}", 0);
    test_classify("{\"op\":10,\"d\":{\"heartbeat_interval\":0}}", -1);
    test_classify("{\"op\":9,\"d\":null}", -1);
    test_classify("{\"op\":300,\"d\":null}", -1);
    test_classify("{\"op\":11}junk", -1);

    var url: u8[>..] = [];
    discord::gateway_url_with_query(url, "wss://resume.example:8443/gateway/?v=8");
    assert(url == "wss://resume.example:8443/gateway/?v=10&encoding=json&compress=zlib-stream");
    let parts, ok = discord::gateway_parse_url(url);
    assert(ok && parts.host == "resume.example" && parts.authority == "resume.example:8443");
    assert(parts.port == 8443 && parts.path == "/gateway/?v=10&encoding=json&compress=zlib-stream");
    let base, base_ok = discord::gateway_parse_url("wss://gateway.discord.gg");
    assert(base_ok && base.port == 443 && base.path == "/");
    let _, bad = discord::gateway_parse_url("wss://gateway.discord.gg:65536/");
    assert(!bad);
}

thread_fn queue_worker() {
    let cmd, got = qget<discord::GatewayCmd>(1000);
    assert(got && cmd.kind == discord::CMD_SEND_RAW && cmd.shard_id == 2 && cmd.resume);
    assert(cmd.payload.len == 20000);
    for byte, i in cmd.payload { assert(byte == (i % 251) as u8); }

    var w = discord::GatewayWorker { cfg: discord::GatewayConfig { .. }, pacer: discord::identify_pacer(1), count: 0, .. };
    discord::gateway_qput(w, 2, discord::FRAME_DISPATCH, "{\"op\":0,\"t\":\"RESUMED\",\"s\":1,\"d\":{}}");
    var payload: u8[>..] = [];
    payload.append("{\"op\":0,\"t\":\"LARGE_TEST\",\"s\":2,\"d\":{\"large\":\"");
    payload.resize(40000 - 3, 'x');
    payload.append("\"}}");
    discord::gateway_qput(w, 2, discord::FRAME_DISPATCH, payload);
    discord::gateway_qput(w, 2, discord::FRAME_SHUTDOWN, "");
}

struct QueueContext { count: i64 = 0, shutdown: bool = false }

fn queue_handler(ctx: QueueContext&, event: discord::GatewayEvent) {
    match event {
        Resumed ev => { assert(ctx.count == 0 && ev.shard_id == 2); },
        Unknown ev => {
            assert(ctx.count == 1 && ev.shard_id == 2 && ev.event_name == "LARGE_TEST");
            let prefix = "{\"op\":0,\"t\":\"LARGE_TEST\",\"s\":2,\"d\":";
            let start = "{\"large\":\"";
            assert(ev.raw_json.len == 40000 - prefix.len - 1);
            assert(starts_with(ev.raw_json, start) && ends_with(ev.raw_json, "\"}"));
            for byte in ev.raw_json[start.len..ev.raw_json.len - 2] { assert(byte == 'x'); }
        },
        Shutdown => { ctx.shutdown = true; },
        _ => { abort("unexpected queued event"); },
    }
    ctx.count++;
}

fn test_queue() {
    qlimit<discord::WireFrame>(1);
    let worker = thread_spawn(queue_worker);
    var payload: u8[>..] = [];
    for i in 20000 { payload.push((i % 251) as u8); }
    assert(qput(discord::GatewayCmd { kind: discord::CMD_SEND_RAW, shard_id: 2, resume: true, payload: copy(payload) }));
    assert(qput(discord::GatewayCmd { kind: discord::CMD_RECONNECT, shard_id: 2, resume: true, payload: [] }));
    // The worker reaches the second dispatch while the first fills the queue.
    let deferred, got = qget<discord::DeferredGatewayCommand>(1000);
    assert(got && deferred.cmd.kind == discord::CMD_RECONNECT && deferred.cmd.shard_id == 2);
    var ctx = QueueContext { .. };
    assert(discord::dispatch_one_tick(ctx, 1000, queue_handler));
    assert(discord::dispatch_one_tick(ctx, 1000, queue_handler));
    assert(!discord::dispatch_one_tick(ctx, 1000, queue_handler));
    assert(ctx.count == 3 && ctx.shutdown && thread_wait(worker));
}

fn test_backpressure_shutdown() {
    var w = discord::GatewayWorker { cfg: discord::GatewayConfig { .. }, pacer: discord::identify_pacer(1), count: 1, .. };
    w.table.connections[0].inflater = discord::dn_inflate_init();
    assert(w.table.connections[0].inflater >= 0);
    assert(qput(discord::WireFrame { shard_id: 0, kind: discord::FRAME_DISPATCH, data: [] }));
    assert(qput(discord::GatewayCmd { kind: discord::CMD_SHUTDOWN, shard_id: 0, resume: false, payload: [] }));
    discord::gateway_backpressure_tick(w);
    assert(w.stopping && w.table.connections[0].inflater == -1);
    let frame, got = qpoll<discord::WireFrame>();
    assert(got && frame.kind == discord::FRAME_DISPATCH);
}

fn test_worker_shutdown() {
    var rest = discord::RestClient { .. };
    var client = discord::client(rest, 0);
    var second = discord::client(rest, 0);
    client.cfg.num_shards = 3;
    client.cfg.shard_first = 2;
    client.cfg.shard_count = 2;
    assert(discord::start_gateway(client) == discord::DiscordError.InvalidArgument);
    client.cfg.shard_count = 1;
    // A stale shutdown from the last worker must not preempt this worker's command.
    assert(qput(discord::GatewayCmd { kind: discord::CMD_SHUTDOWN, shard_id: 0, resume: false, payload: [] }));
    assert(discord::start_gateway(client) == discord::DiscordError.Ok);
    assert(discord::start_gateway(second) == discord::DiscordError.InvalidArgument);
    assert(discord::update_presence(client, "online", "", 1) == discord::DiscordError.InvalidArgument);
    assert(discord::reconnect(client, 3) == discord::DiscordError.InvalidArgument);
    assert(discord::update_presence(client, "online", "", 2) == discord::DiscordError.Ok);
    discord::run_loop(client, shutdown_after_failed_command);
    assert(!client.running && client.shutdown_requested && client.application_id.id == 2);
    assert(discord::shutdown(client) == discord::DiscordError.Ok);
    let _, leftover = qpoll<discord::GatewayCmd>();
    assert(!leftover);

    assert(discord::start_gateway(second) == discord::DiscordError.Ok);
    assert(discord::shutdown(second) == discord::DiscordError.Ok);
    discord::run_loop(second, ignore_client_event);
    assert(!second.running);
}

fn ignore_client_event(c: discord::Client&, ev: discord::GatewayEvent) {}

fn shutdown_after_failed_command(c: discord::Client&, ev: discord::GatewayEvent) {
    match ev {
        CommandFailed f => {
            assert(f.shard_id == 2 && f.reason == "shard is not Ready");
            c.application_id = discord::snowflake(f.shard_id);
            assert(discord::shutdown(c) == discord::DiscordError.Ok);
            assert(discord::shutdown(c) == discord::DiscordError.Ok);
        },
        _ => {},
    }
}

fn test_shard_validation() {
    let count, ok = discord::gateway_shard_count(0, 16);
    assert(count == 16 && ok == discord::DiscordError.Ok);
    let _, recommended = discord::gateway_shard_count(0, 17);
    let _, requested = discord::gateway_shard_count(17, 1);
    let _, overridden = discord::gateway_shard_count(1, 17);
    assert(recommended == discord::DiscordError.InvalidArgument && requested == discord::DiscordError.InvalidArgument);
    assert(overridden == discord::DiscordError.InvalidArgument);
    assert(discord::validate_gateway_shards(16, 15, 1) == discord::DiscordError.Ok);
    assert(discord::validate_gateway_shards(16, 15, 2) == discord::DiscordError.InvalidArgument);
    assert(discord::validate_gateway_shards(17, 0, 1) == discord::DiscordError.InvalidArgument);
    assert(discord::validate_gateway_shards(16, 0, 0) == discord::DiscordError.InvalidArgument);
}

fn test_command_failure_decode() {
    var scratch: u8[>..] = [];
    var r = json::reader("{\"shard\":5,\"reason\":\"write \\u0066ailed\"}");
    let event = discord::decode_event(5, discord::FRAME_COMMAND_FAILED, r, scratch);
    assert(discord::event_name(event) == "COMMAND_FAILED");
    match event {
        CommandFailed f => { assert(f.shard_id == 5 && f.reason == "write failed"); },
        _ => { abort("expected command failure"); },
    }
}

fn test_zlib_stream() {
    let first = "{\"op\":0,\"t\":\"TEST\",\"s\":1,\"d\":{\"text\":\"a shared sequence of words repeated between messages\"}}";
    let second = "{\"op\":0,\"t\":\"TEST\",\"s\":2,\"d\":{\"text\":\"a shared sequence of words repeated between messages\"}}";
    discord::dn_deflate_reset(0);
    let inflater = discord::dn_inflate_init();
    assert(inflater >= 0);
    defer { discord::dn_inflate_free(inflater); }
    var compressed: u8[>..] = [];
    var decoded: u8[>..] = [];
    assert(discord::dn_deflate_sync(0, first, compressed) == compressed.len);
    let split = compressed.len - 2;
    assert(discord::dn_inflate_push(inflater, compressed[..split], decoded) == 0 && decoded.len == 0);
    assert(discord::dn_inflate_push(inflater, compressed[split..], decoded) == first.len && decoded == first);
    let first_size = compressed.len;
    decoded.clear();
    compressed.clear();
    assert(discord::dn_deflate_sync(0, second, compressed) == compressed.len && compressed.len < first_size);
    assert(discord::dn_inflate_push(inflater, compressed, decoded) == second.len && decoded == second);
}

fn test_binary_fragments() {
    discord::dn_deflate_reset(0);
    var w = discord::GatewayWorker { cfg: discord::GatewayConfig { .. }, pacer: discord::identify_pacer(1), count: 1, .. };
    let inflater = discord::dn_inflate_init();
    assert(inflater >= 0);
    defer { discord::dn_inflate_free(inflater); }
    w.table.connections[0].inflater = inflater;
    var compressed: u8[>..] = [];
    var text: u8[>..] = [];
    let prefix = "{\"op\":0,\"t\":\"RESUMED\",";
    let suffix = "\"s\":8,\"d\":{}}";
    assert(discord::dn_deflate_sync(0, prefix, compressed) == compressed.len);
    assert(discord::gateway_on_data_frame(w, 0, discord::WsFrameInfo { opcode: discord::WS_OP_BINARY, .. },
                                         compressed, text));
    let _, early = qpoll<discord::WireFrame>();
    assert(!early && w.states[0].seq == -1);
    compressed.clear();
    assert(discord::dn_deflate_sync(0, suffix, compressed) == compressed.len);
    assert(discord::gateway_on_data_frame(w, 0, discord::WsFrameInfo { fin: true, opcode: discord::WS_OP_CONT, .. },
                                         compressed, text));
    let frame, got = qpoll<discord::WireFrame>();
    assert(got && frame.kind == discord::FRAME_DISPATCH && frame.data == str(prefix, suffix));
    assert(w.states[0].seq == 8);
}

fn main() {
    test_gateway_walk();
    test_reconnect_and_heartbeat_request();
    test_resume_endpoint_fallback();
    test_heartbeat_deadline();
    test_identify_order();
    test_identify_quota();
    test_worker_exit_decision();
    test_pacer_and_limiter();
    test_protocol();
    test_queue();
    test_backpressure_shutdown();
    test_worker_shutdown();
    test_shard_validation();
    test_command_failure_decode();
    test_zlib_stream();
    test_binary_fragments();
    print("test_gateway: OK");
}
