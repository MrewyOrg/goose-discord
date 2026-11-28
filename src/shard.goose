import std;
import src.types;

namespace discord;

let GATEWAY_MAX_SHARDS = 16;
let IDENTIFY_INTERVAL_MS = 5000;
let SESSION_START_WINDOW_MS = 86400000;

struct IdentifyPacer {
    max_concurrency: i64,
    last_identify_ms: i64[16],
    session_total: i64,
    session_remaining: i64,
    session_reset_at_ms: i64,
    quota_reported: bool = false,
    // Initial-Identify ordering (Discord: start the rate-limit groups in shard
    // order). first/count is the worker's shard range; count 0 disables it.
    first: i64 = 0,
    count: i64 = 0,
    started: bool[16] = [false; 16],
}

fn pacer_set_range(p: IdentifyPacer&, first: i64, count: i64) {
    p.first = first;
    p.count = min(max(count, 0), GATEWAY_MAX_SHARDS);
}

// A shard that will never Identify (fatally closed) must not hold back the
// groups after it.
fn pacer_abandon(p: IdentifyPacer&, shard_id: i64) {
    let k = shard_id - p.first;
    if k >= 0 && k < p.count { p.started[k] = true; }
}

// Before its first Identify, shard s waits until every shard of an earlier
// group (j / max_concurrency < s / max_concurrency) has identified once.
fn pacer_order_ok(p: IdentifyPacer&, shard_id: i64) -> bool {
    let k = shard_id - p.first;
    guard p.count > 0 && k >= 0 && k < p.count && !p.started[k] else { return true; }
    let group_start = (shard_id / p.max_concurrency) * p.max_concurrency;
    for j in p.first..min(group_start, p.first + p.count) {
        if !p.started[j - p.first] { return false; }
    }
    return true;
}

fn identify_pacer(max_concurrency: i64, session_remaining: i64 = -1, session_total: i64 = 1000,
                  session_reset_after_ms: i64 = 0, started_ms: i64 = 0) -> IdentifyPacer {
    return IdentifyPacer {
        max_concurrency: min(max(max_concurrency, 1), GATEWAY_MAX_SHARDS),
        last_identify_ms: [-IDENTIFY_INTERVAL_MS; 16],
        session_total: session_total,
        session_remaining: session_remaining,
        session_reset_at_ms: started_ms + session_reset_after_ms,
        ..
    };
}

// Returns now_ms when the bucket is already available.
fn pacer_next_ms(p: IdentifyPacer&, shard_id: i64, now_ms: i64) -> i64 {
    // Waiting on an earlier group is event-driven, not time-driven: report a
    // later deadline so the worker's poll does not spin (it re-checks on every
    // tick, at most GW_POLL_MAX_MS apart).
    guard pacer_order_ok(p, shard_id) else { return now_ms + IDENTIFY_INTERVAL_MS; }
    let bucket = shard_id % p.max_concurrency;
    let quota_ms = if p.session_remaining == 0 { p.session_reset_at_ms } else { now_ms };
    return max(max(now_ms, quota_ms), p.last_identify_ms[bucket] + IDENTIFY_INTERVAL_MS);
}

fn pacer_refresh_quota(p: IdentifyPacer&, now_ms: i64) {
    guard p.session_remaining >= 0 && now_ms >= p.session_reset_at_ms else { return; }
    p.session_remaining = p.session_total;
    // Discord's session-start quota is daily. Anchor the new window at
    // observation time so late processing cannot make a later reset early.
    p.session_reset_at_ms = now_ms + SESSION_START_WINDOW_MS;
    p.quota_reported = false;
}

fn pacer_try(p: IdentifyPacer&, shard_id: i64, now_ms: i64) -> bool {
    pacer_refresh_quota(p, now_ms);
    guard p.session_remaining != 0 && pacer_order_ok(p, shard_id) &&
          pacer_next_ms(p, shard_id, now_ms) == now_ms else { return false; }
    if p.session_remaining > 0 { p.session_remaining--; }
    pacer_record_identify(p, shard_id, now_ms);
    return true;
}

fn pacer_record_identify(p: IdentifyPacer&, shard_id: i64, now_ms: i64) {
    p.last_identify_ms[shard_id % p.max_concurrency] = now_ms;
    pacer_abandon(p, shard_id);
}

fn shard_for_guild(guild_id: Snowflake, num_shards: i64) -> i64 {
    guard num_shards > 0 else { return 0; }
    return ((guild_id.id >> 22) % (num_shards as u64)) as i64;
}

struct ShardConnection {
    tls: i32 = -1,
    inflater: i32 = -1,
    upgrade_key: FixedStr64 = FixedStr64 { .. },
    handshake_deadline_ms: i64 = 0,
    fragment_opcode: u8 = 0,
    fragment_bytes: i64 = 0,
    pending_text_len: i64 = 0,
    pending_upgrade_len: i64 = 0,
    heartbeat_write_failed: bool = false,
}

// The poll arrays use dense indices, with poll_shards mapping to connections.
struct ShardTable {
    connections: ShardConnection[16] = [ShardConnection { .. }; 16],
    poll_handles: i32[16] = [-1; 16],
    poll_events: i32[16] = [0; 16],
    poll_shards: i64[16] = [0; 16],
}
