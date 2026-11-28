import std;
import json;
import os;

namespace discord;

let RL_SLOTS = 256;
let RL_GLOBAL_PER_SEC = 50;
let RL_MAX_RETRIES = 3;

struct RlSlot {
    used: bool = false,
    key: u64 = 0,
    is_bucket: bool = false,
    has_alias: bool = false,
    bucket_key: u64 = 0,
    shared_until_ms: i64 = 0,
    limit: i64 = -1,
    remaining: i64 = -1,
    reset_at_ms: i64 = 0,
    last_used: i64 = 0,
}

struct RateLimitTable {
    // Route entries hold cooldowns and point to learned bucket entries.
    slots: RlSlot[RL_SLOTS],
    count: i64 = 0,
    clock: i64 = 0,
    window: i64[RL_GLOBAL_PER_SEC],
    window_head: i64 = 0,
    global_blocked_until_ms: i64 = 0,
}

fn ratelimit_table() -> RateLimitTable {
    return RateLimitTable {
        slots: [RlSlot { .. }; RL_SLOTS],
        window: [0; RL_GLOBAL_PER_SEC],
        ..
    };
}

fn rl_fnv_append(seed: u64, bytes: const u8[:]) -> u64 {
    var hash = seed;
    for c in bytes { hash = (hash ^ c) * 1099511628211; }
    return hash;
}

fn fnv1a(method: const u8[:], route_key: const u8[:]) -> u64 {
    let hash = rl_fnv_append(14695981039346656037, method);
    return rl_fnv_append((hash ^ ' ') * 1099511628211, route_key);
}

// A generated route key contains the method, concrete major parameters and
// templated minor parameters. Stage instances are scoped to their channel.
fn rl_bucket_key(bucket: const u8[:], route_key: const u8[:]) -> u64 {
    let hash = fnv1a(bucket, "");
    let _, path, _ = split_once(route_key, '/');
    var rest = path;
    while rest.len > 0 {
        let resource, next, _ = split_once(rest, '/');
        let id, tail, _ = split_once(next, '/');
        if id.len > 0 && (resource == "channels" || resource == "stage-instances") {
            return rl_fnv_append(rl_fnv_append(hash, "channels/"), id);
        }
        if id.len > 0 && resource == "guilds" {
            return rl_fnv_append(rl_fnv_append(hash, "guilds/"), id);
        }
        if id.len > 0 && resource == "webhooks" {
            let token, _, _ = split_once(tail, '/');
            let major_len = if token.len == 0 { id.len } else { id.len + 1 + token.len };
            return rl_fnv_append(rl_fnv_append(hash, "webhooks/"), next[..major_len]);
        }
        rest = next;
    }
    return hash;
}

fn rl_home(key: u64) -> i64 { (key % RL_SLOTS) as i64 }

// A matching slot, the first free slot, or -1 if the key is absent and full.
fn rl_probe(t: const RateLimitTable&, key: u64, is_bucket: bool) -> i64 {
    var i = rl_home(key);
    for _ in RL_SLOTS {
        if !t.slots[i].used || (t.slots[i].key == key && t.slots[i].is_bucket == is_bucket) { return i; }
        i = (i + 1) % RL_SLOTS;
    }
    return -1;
}

fn rl_lookup(t: RateLimitTable&, key: u64, is_bucket: bool = false) -> i64 {
    let i = rl_probe(t, key, is_bucket);
    guard i >= 0 && t.slots[i].used else { return -1; }
    t.clock++;
    t.slots[i].last_used = t.clock;
    return i;
}

fn rl_remove(t: RateLimitTable&, index: i64) {
    var hole = index;
    t.slots[hole].used = false;
    var i = (hole + 1) % RL_SLOTS;
    while t.slots[i].used {
        let home = rl_home(t.slots[i].key);
        let hole_distance = (hole - home + RL_SLOTS) % RL_SLOTS;
        let slot_distance = (i - home + RL_SLOTS) % RL_SLOTS;
        // Shift an entry only if its lookup would hit the hole first.
        if hole_distance < slot_distance {
            t.slots[hole] = t.slots[i];
            t.slots[i].used = false;
            hole = i;
        }
        i = (i + 1) % RL_SLOTS;
    }
    t.count--;
}

// Whether evicting slot j could let a request through early: it holds a live
// cooldown or exhausted window itself, or aliases a bucket that does.
fn rl_slot_live(t: RateLimitTable&, j: i64, now_ms: i64) -> bool {
    let s = t.slots[j];
    if s.shared_until_ms > now_ms { return true; }
    if s.remaining == 0 && s.reset_at_ms > now_ms { return true; }
    if s.has_alias {
        let b = rl_probe(t, s.bucket_key, true);
        if b >= 0 && t.slots[b].used && t.slots[b].remaining == 0 && t.slots[b].reset_at_ms > now_ms { return true; }
    }
    return false;
}

// When the table is full, evict the least recently used slot whose limits
// have all expired; only if every slot is still live, the least recent one.
fn rl_victim(t: RateLimitTable&, now_ms: i64) -> i64 {
    var oldest = -1;
    var oldest_any = 0;
    for j in RL_SLOTS {
        if t.slots[j].last_used < t.slots[oldest_any].last_used { oldest_any = j; }
        if !rl_slot_live(t, j, now_ms) && (oldest < 0 || t.slots[j].last_used < t.slots[oldest].last_used) { oldest = j; }
    }
    return if oldest >= 0 { oldest } else { oldest_any };
}

fn rl_response_slot(t: RateLimitTable&, key: u64, is_bucket: bool = false, now_ms: i64 = 0) -> i64 {
    var i = rl_probe(t, key, is_bucket);
    if i < 0 {
        rl_remove(t, rl_victim(t, now_ms));
        i = rl_probe(t, key, is_bucket);
    }
    if !t.slots[i].used {
        t.slots[i] = RlSlot { used: true, key: key, is_bucket: is_bucket, .. };
        t.count++;
    }
    t.clock++;
    t.slots[i].last_used = t.clock;
    return i;
}

fn rl_deadline(now_ms: i64, delay_ms: i64) -> i64 {
    return min(now_ms, 9223372036854775807 - delay_ms) + delay_ms;
}

// The slot whose counters govern a route: its learned bucket, or the route
// itself before discovery or if the bucket entry was evicted (the route keeps
// a copy of the bucket's last known state for exactly that case).
fn rl_bucket_slot(t: RateLimitTable&, route: i64) -> i64 {
    if route >= 0 && t.slots[route].has_alias {
        let b = rl_lookup(t, t.slots[route].bucket_key, true);
        if b >= 0 { return b; }
    }
    return route;
}

fn rl_response_bucket(t: RateLimitTable&, route: i64, bucket: const u8[:],
                      route_key: const u8[:], now_ms: i64) -> i64 {
    let previous = t.slots[route];
    if bucket.len > 0 {
        t.slots[route].has_alias = true;
        t.slots[route].bucket_key = rl_bucket_key(bucket, route_key);
    }
    if !t.slots[route].has_alias { return route; }
    let key = t.slots[route].bucket_key;
    let existing = rl_lookup(t, key, true);
    if existing >= 0 { return existing; }
    let i = rl_response_slot(t, key, true, now_ms);
    if !previous.has_alias {
        t.slots[i].limit = previous.limit;
        t.slots[i].remaining = previous.remaining;
        t.slots[i].reset_at_ms = previous.reset_at_ms;
    }
    return i;
}

// Interaction callbacks and interaction-token webhooks are exempt from the
// bot-wide global limit (Discord: "Interaction endpoints are not bound to the
// bot's Global Rate Limit"); they keep their own per-route buckets. Without
// this, a global cooldown could outlast the 3 s window to answer a command.
fn rl_exempt_from_global(route_key: const u8[:]) -> bool {
    let _, path, _ = split_once(route_key, ' ');
    if starts_with(path, "/interactions/") { return true; }
    guard starts_with(path, "/webhooks/") else { return false; }
    // /webhooks/{id}/{token}...: token-authenticated, not the bot's quota.
    let rest = path["/webhooks/".len..];
    let _, after_id, has_token = split_once(rest, '/');
    return has_token && after_id.len > 0;
}

fn rl_wait_ms(t: RateLimitTable&, method: const u8[:], route_key: const u8[:],
              now_ms: i64) -> i64 {
    let exempt = rl_exempt_from_global(route_key);
    var deadline = if exempt { now_ms } else { max(now_ms, t.global_blocked_until_ms) };
    if !exempt && t.window_head >= RL_GLOBAL_PER_SEC {
        let oldest = t.window[t.window_head % RL_GLOBAL_PER_SEC];
        deadline = max(deadline, rl_deadline(oldest, 1000));
    }
    let route = rl_lookup(t, fnv1a(method, route_key));
    if route >= 0 { deadline = max(deadline, t.slots[route].shared_until_ms); }
    let i = rl_bucket_slot(t, route);
    if i >= 0 && t.slots[i].remaining == 0 {
        deadline = max(deadline, t.slots[i].reset_at_ms);
    }
    return deadline - now_ms;
}

fn rl_on_send(t: RateLimitTable&, method: const u8[:], route_key: const u8[:], now_ms: i64) -> bool {
    // Keep the send count so a timestamp of zero can occupy a real slot.
    if !rl_exempt_from_global(route_key) {
        t.window[t.window_head % RL_GLOBAL_PER_SEC] = now_ms;
        t.window_head++;
    }
    let route = rl_lookup(t, fnv1a(method, route_key));
    let i = rl_bucket_slot(t, route);
    guard i >= 0 && t.slots[i].remaining > 0 else { return false; }
    t.slots[i].remaining--;
    return true;
}

fn rl_ascii_lower(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + ('a' - 'A') } else { c };
}

fn rl_equal_ascii(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in a.len {
        if rl_ascii_lower(a[i]) != rl_ascii_lower(b[i]) { return false; }
    }
    return true;
}

// Returns the first matching field from the last HTTP response block.
fn header_value(headers_raw: const u8[:], name: const u8[:]) -> const u8[:], bool {
    var start = 0;
    var value_start = -1;
    var value_end = 0;
    var in_headers = true;
    while start < headers_raw.len {
        let newline = find(headers_raw[start..], "\n");
        let end = if newline < 0 { headers_raw.len } else { start + newline };
        let line = headers_raw[start..end];
        if starts_with(line, "HTTP/") {
            value_start = -1;
            in_headers = true;
        } else if line.len == 0 || line == "\r" {
            in_headers = false;
        } else if in_headers && value_start < 0 {
            let colon = find(line, ":");
            if colon > 0 && rl_equal_ascii(line[..colon], name) {
                value_start = start + colon + 1;
                value_end = end;
            }
        }
        start = end + 1;
    }
    if value_start >= 0 { return trim(headers_raw[value_start..value_end]), true; }
    return "", false;
}

// Negative, non-finite, and unrepresentable durations count as missing.
fn rl_seconds_to_ms(seconds: f64) -> i64 {
    let ms = seconds * 1000.0 + 0.5;
    guard seconds >= 0.0 && ms < 9223372036854775808.0 else { return -1; }
    return ms as i64;
}

fn rl_header_ms(headers_raw: const u8[:], name: const u8[:]) -> i64 {
    let value, found = header_value(headers_raw, name);
    guard found else { return -1; }
    let seconds, ok = parse_flt(value);
    return if ok { rl_seconds_to_ms(seconds) } else { -1 };
}

fn rl_reset_ms(headers_raw: const u8[:]) -> i64 {
    let relative, has_relative = header_value(headers_raw, "X-RateLimit-Reset-After");
    if has_relative {
        let seconds, ok = parse_flt(relative);
        return if ok { rl_seconds_to_ms(seconds) } else { -1 };
    }
    let absolute, has_absolute = header_value(headers_raw, "X-RateLimit-Reset");
    guard has_absolute else { return -1; }
    let epoch_seconds, ok = parse_flt(absolute);
    guard ok && epoch_seconds >= 0.0 else { return -1; }
    let wall_ns: f64 = time_ns();
    return rl_seconds_to_ms(max(0.0, epoch_seconds - wall_ns / 1000000000.0));
}

fn rl_read_429(body: const u8[:]) -> i64, bool {
    var reader = json::reader(body);
    var retry_ms = -1;
    var global = false;
    json::each_member(reader) { key =>
        let c = json::peek(reader);
        if key == "retry_after" && (c == '-' || ascii::is_digit(c)) {
            retry_ms = rl_seconds_to_ms(json::read_number(reader));
        } else if key == "global" && (c == 't' || c == 'f') {
            global = json::read_bool(reader);
        } else {
            json::skip(reader);
        }
    };
    guard json::finish(reader) else { return -1, false; }
    return retry_ms, global;
}

fn rl_on_response(t: RateLimitTable&, method: const u8[:], route_key: const u8[:],
                  status: i32, headers_raw: const u8[:], body: const u8[:],
                  now_ms: i64, debited: bool = false) -> i64 {
    let route_hash = fnv1a(method, route_key);
    let route = rl_response_slot(t, route_hash, false, now_ms);
    let scope, _ = header_value(headers_raw, "X-RateLimit-Scope");
    let shared = status == 429 && rl_equal_ascii(scope, "shared");
    if shared && debited {
        // Restore the provisional debit before a response can change its alias.
        let charged = rl_bucket_slot(t, route);
        if charged >= 0 { t.slots[charged].remaining++; }
    }
    let bucket, _ = header_value(headers_raw, "X-RateLimit-Bucket");
    let i = rl_response_bucket(t, route, bucket, route_key, now_ms);
    if !shared {
        let limit_header, _ = header_value(headers_raw, "X-RateLimit-Limit");
        let limit, has_limit = parse_int(limit_header);
        if has_limit && limit >= 0 { t.slots[i].limit = limit; }
        let remaining_header, _ = header_value(headers_raw, "X-RateLimit-Remaining");
        let remaining, has_remaining = parse_int(remaining_header);
        if has_remaining && remaining >= 0 { t.slots[i].remaining = remaining; }
        let reset_ms = rl_reset_ms(headers_raw);
        if reset_ms >= 0 { t.slots[i].reset_at_ms = rl_deadline(now_ms, reset_ms); }
    }
    guard status == 429 else { rl_mirror(t, route_hash, i); return 0; }

    let body_retry_ms, body_global = rl_read_429(body);
    let retry_ms = if body_retry_ms >= 0 { body_retry_ms }
                   else { max(0, rl_header_ms(headers_raw, "Retry-After")) };
    let _, header_global = header_value(headers_raw, "X-RateLimit-Global");
    let deadline = rl_deadline(now_ms, retry_ms);
    if shared {
        // Inserting the learned bucket can shift indices in the probe chain.
        let route_slot = rl_lookup(t, route_hash);
        t.slots[route_slot].shared_until_ms = max(t.slots[route_slot].shared_until_ms, deadline);
    }
    if (body_global || header_global) && !rl_exempt_from_global(route_key) {
        t.global_blocked_until_ms = max(t.global_blocked_until_ms, deadline);
    } else if !shared {
        t.slots[i].remaining = 0;
        t.slots[i].reset_at_ms = deadline;
    }
    rl_mirror(t, route_hash, i);
    return retry_ms;
}

// Copies the governing bucket's counters onto the route entry so the route
// still throttles correctly if the bucket entry is evicted later.
fn rl_mirror(t: RateLimitTable&, route_hash: u64, bucket: i64) {
    let r = rl_probe(t, route_hash, false);
    guard r >= 0 && t.slots[r].used && r != bucket && t.slots[bucket].used else { return; }
    t.slots[r].limit = t.slots[bucket].limit;
    t.slots[r].remaining = t.slots[bucket].remaining;
    t.slots[r].reset_at_ms = t.slots[bucket].reset_at_ms;
}
