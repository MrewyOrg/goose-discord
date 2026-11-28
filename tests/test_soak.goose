import std;
import os;
import json;
import discord from "..";

let FRAME_COUNT = 100_000;
let WARMUP_COUNT = 10_000;
let RSS_GROWTH_LIMIT = 8 * 1024 * 1024;
let SHARD_ID = 2;

fn message_length(sequence: i64) -> i64 {
    match sequence % 4 {
        0 => 10,
        1 => 128,
        2 => 1024,
        _ => 8192,
    }
}

fn append_message(out: u8[>..]&, sequence: i64) {
    out.append(""","t":"MESSAGE_CREATE","d":{"id":"1100000000000000004","channel_id":"1100000000000000003","author":{"id":"1100000000000000001","username":"orchard-guest"},"content":""");
    // The leading escaped newline forces the decoder to use its scratch buffer.
    out.append("\"\\n");
    out.resize(out.len + message_length(sequence) - 1, 'x');
    out.append("\"}}");
}

fn append_guild(out: u8[>..]&) {
    out.append(""","t":"GUILD_CREATE","d":{"id":"1100000000000000002","name":"The Orchard","member_count":512,"channels":[""");
    for index in 256 {
        if index > 0 { out.push(','); }
        out.append("""{"id":""");
        json::format_string(out, str(1100000000000001000 + index));
        out.append(""","type":0,"name":"orchard-planning-channel","position":""");
        json::format_int(out, index);
        out.append(""","permission_overwrites":[]}""");
    }
    out.append("]}}");
}

fn enqueue(kind: u8, payload: u8[>..]&) {
    let frame = discord::WireFrame { shard_id: SHARD_ID, kind: kind, data: copy(payload) };
    while !qput(frame) { sleep_ms(1); }
}

fn produce_frame(sequence: i64) {
    var payload: u8[>..] = [];
    payload.append("""{"op":0,"s":""");
    json::format_int(payload, sequence);
    if sequence % 1000 == 0 {
        append_guild(payload);
    } else if sequence % 10 == 8 {
        payload.append(""","t":"INTERACTION_CREATE","d":{"id":"1100000000000000006","type":2,"token":"fake-token","member":{"user":{"id":"1100000000000000001"}},"data":{"name":"greet","options":[{"name":"name","type":3,"value":"Pear"}]}}}""");
    } else if sequence % 10 == 9 {
        payload.append(""","t":"TYPING_START","d":{"channel_id":"1100000000000000003","user_id":"1100000000000000001","timestamp":1735732800}}""");
    } else {
        append_message(payload, sequence);
    }
    enqueue(discord::FRAME_DISPATCH, payload);
}

thread_fn producer(n: i64) {
    for sequence in 1..n + 1 { produce_frame(sequence); }
    var empty: u8[>..] = [];
    enqueue(discord::FRAME_SHUTDOWN, empty);
}

struct ReplayCounts {
    total: i64 = 0,
    messages: i64 = 0,
    interactions: i64 = 0,
    guilds: i64 = 0,
    unknown: i64 = 0,
    shutdown: i64 = 0,
    content_bytes: i64 = 0,
    warmup_rss: i64 = 0,
}

fn count_frame(ctx: ReplayCounts&, event: discord::GatewayEvent) {
    ctx.total++;
    match event {
        MessageCreate e => {
            ctx.messages++;
            assert(e.shard_id == SHARD_ID && e.content.len == message_length(ctx.total));
            assert(e.content[0] == '\n' && e.content[e.content.len - 1] == 'x');
            ctx.content_bytes += e.content.len;
        },
        InteractionCreate e => {
            ctx.interactions++;
            assert(ctx.total % 10 == 8);
            assert(e.shard_id == SHARD_ID && e.command_name == "greet");
        },
        GuildCreate e => {
            ctx.guilds++;
            assert(ctx.total % 1000 == 0);
            assert(e.shard_id == SHARD_ID && e.member_count == 512);
            assert(e.raw.len >= 29_000 && e.raw.len <= 33_000);
        },
        Unknown e => {
            ctx.unknown++;
            assert(ctx.total % 10 == 9);
            assert(e.shard_id == SHARD_ID && e.event_name == "TYPING_START");
        },
        Shutdown => {
            ctx.shutdown++;
            assert(ctx.total == FRAME_COUNT + 1);
        },
        _ => abort("unexpected Gateway event variant"),
    }
    if ctx.total == WARMUP_COUNT { ctx.warmup_rss = discord::dn_rss_bytes(); }
}

fn main() {
    qlimit<discord::WireFrame>(1024);
    var ctx = ReplayCounts { .. };
    let start = clock_ns();
    let worker = thread_spawn(producer, FRAME_COUNT);

    // Negative control: hoist the queue read and decode into the long-lived
    // loop frame. Retained frame copies and decode scratch then grow with the
    // replay. Returning from dispatch_one_tick reclaims both on each tick.
    while discord::dispatch_one_tick(ctx, 1000, count_frame) {
        assert(clock_ns() - start < 45_000_000_000);
    }
    let elapsed_ns = clock_ns() - start;
    let end_rss = discord::dn_rss_bytes();
    let peak_rss = discord::dn_peak_rss_bytes();
    assert(thread_wait(worker));

    assert(elapsed_ns > 0);
    print("Replayed ", ctx.total, " frames in ", elapsed_ns / 1_000_000, " ms (",
          ctx.total * 1_000_000_000 / elapsed_ns, " frames/sec)");
    print("RSS bytes at ", WARMUP_COUNT, " frames: ", ctx.warmup_rss,
          ", final: ", end_rss, ", growth: ", end_rss - ctx.warmup_rss, ", peak: ", peak_rss);
    assert(ctx.total == FRAME_COUNT + 1 && ctx.shutdown == 1);
    assert(ctx.messages == 79_900 && ctx.interactions == 10_000 && ctx.guilds == 100 && ctx.unknown == 10_000);
    // Message length buckets (10, 128, 1024 and 8192 bytes) occur
    // 19,900, 20,000, 20,000 and 20,000 times respectively.
    assert(ctx.content_bytes == 187_079_000);
    assert(ctx.warmup_rss > 0 && end_rss > 0 && peak_rss > 0);
    assert(end_rss - ctx.warmup_rss < RSS_GROWTH_LIMIT);
    print("test_soak: OK");
}
