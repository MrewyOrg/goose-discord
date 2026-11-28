import std;
import os;
import discord from "..";

fn test_route_buckets() {
    var t = discord::ratelimit_table();
    // Requests for message IDs 10 and 20 both use this route template.
    let channel1_message = "/channels/1/messages/{message_id}";
    let channel1_pins = "GET /channels/1/pins/{message_id}";
    let channel2_message = "/channels/2/messages/{message_id}";
    let key = discord::fnv1a("GET", channel1_message);
    assert(key == 0xa1fa1c18b00f52e3);
    assert(key != discord::fnv1a("GET", channel2_message));
    assert(key != discord::fnv1a("PATCH", channel1_message));
    let headers = "x-RaTeLiMiT-bUcKeT: same-hash\r\nX-RateLimit-Limit: 5\r\nX-RateLimit-Remaining: 2\r\nX-RateLimit-Reset: 9999999999\r\nX-RateLimit-Reset-After: 1.234\r\n";
    assert(discord::rl_on_response(t, "GET", channel1_message, 200, headers, "", 100) == 0);
    assert(discord::rl_on_response(t, "GET", channel1_pins, 200, headers, "", 100) == 0);
    assert(discord::rl_on_response(t, "GET", channel2_message, 200, headers, "", 100) == 0);
    discord::rl_on_send(t, "GET", channel1_message, 100); // Message 10.
    assert(discord::rl_wait_ms(t, "GET", channel1_message, 100) == 0);
    discord::rl_on_send(t, "GET", channel1_pins, 100);
    assert(discord::rl_wait_ms(t, "GET", channel1_message, 100) == 1234);
    assert(discord::rl_wait_ms(t, "GET", channel1_pins, 100) == 1234);
    assert(discord::rl_wait_ms(t, "GET", channel2_message, 100) == 0);
    assert(discord::rl_wait_ms(t, "GET", channel1_message, 1333) == 1);
    assert(discord::rl_wait_ms(t, "GET", channel1_message, 1334) == 0);
}

fn test_absolute_reset() {
    var t = discord::ratelimit_table();
    let epoch = time_ns() / 1000000000;
    let wall_clock_headers = str("X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: ", epoch + 10, ".25\r\n");
    assert(discord::rl_on_response(t, "GET", "/channels/3", 200, wall_clock_headers, "", 1334) == 0);
    let wait = discord::rl_wait_ms(t, "GET", "/channels/3", 1334);
    assert(wait >= 9000 && wait <= 10250);
    assert(discord::rl_wait_ms(t, "GET", "/channels/3", 1334 + wait) == 0);

    let past = "X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: 1.25\r\n";
    assert(discord::rl_on_response(t, "GET", "/channels/3", 200, past, "", 1334) == 0);
    assert(discord::rl_wait_ms(t, "GET", "/channels/3", 1334) == 0);
}

fn test_retry_after() {
    var t = discord::ratelimit_table();
    let route = "/channels/1";
    let other = "/channels/2";
    let headers = "X-RateLimit-Remaining: 2\r\nX-RateLimit-Reset-After: 4\r\n";
    assert(discord::rl_on_response(t, "GET", route, 200, headers, "", 1000) == 0);
    let shared = "X-RateLimit-Bucket: learned\r\nX-RateLimit-Scope: shared\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset-After: 60\r\nRetry-After: 10\r\n";
    let debited = discord::rl_on_send(t, "GET", route, 1000);
    assert(debited);
    assert(discord::rl_on_response(t, "GET", route, 429, shared, "{\"retry_after\":0.25}", 1000, debited) == 250);
    assert(discord::rl_wait_ms(t, "GET", route, 1000) == 250);
    assert(discord::rl_wait_ms(t, "GET", other, 1000) == 0);
    assert(discord::rl_on_response(t, "PATCH", route, 200, "X-RateLimit-Bucket: learned\r\n", "", 1000) == 0);
    assert(discord::rl_wait_ms(t, "PATCH", route, 1000) == 0);
    assert(discord::rl_wait_ms(t, "GET", route, 1249) == 1);
    assert(discord::rl_wait_ms(t, "GET", route, 1250) == 0);
    discord::rl_on_send(t, "GET", route, 1250);
    assert(discord::rl_wait_ms(t, "GET", route, 1250) == 0);
    discord::rl_on_send(t, "PATCH", route, 1250);
    assert(discord::rl_wait_ms(t, "GET", route, 1250) == 3750);

    let global = "{\"detail\":{\"ignored\":[1, true]}, \"retry_after\": 0.5, \"global\": true}";
    assert(discord::rl_on_response(t, "GET", route, 429, "", global, 5000) == 500);
    assert(discord::rl_wait_ms(t, "GET", other, 5000) == 500);
    assert(discord::rl_wait_ms(t, "GET", route, 5499) == 1);
    assert(discord::rl_wait_ms(t, "GET", other, 5500) == 0);

    let global_header = "x-ratelimit-global: true\r\nretry-after: 0.125\r\n";
    assert(discord::rl_on_response(t, "GET", route, 429, global_header, "", 5500) == 125);
    assert(discord::rl_wait_ms(t, "GET", other, 5500) == 125);

    let fallback = "Retry-After: 0.2\r\n";
    assert(discord::rl_on_response(t, "GET", route, 429, fallback, "{\"retry_after\":null}", 5600) == 200);
    assert(discord::rl_wait_ms(t, "GET", route, 5600) == 200);
    assert(discord::rl_wait_ms(t, "GET", other, 5600) == 25);
    assert(discord::rl_wait_ms(t, "GET", other, 5625) == 0);
    assert(discord::rl_wait_ms(t, "GET", route, 5800) == 0);
}

fn test_shared_wait_budget() {
    var c = discord::RestClient { max_wait_ms: 20, .. };
    let route = "/channels/1";
    let now = discord::now_ms();
    let headers = "X-RateLimit-Scope: shared\r\nRetry-After: 10\r\n";
    assert(discord::rl_on_response(c.rl, "GET", route, 429, headers, "", now) == 10000);
    var waited = 0;
    assert(!discord::gate(c, "GET", route, waited) && waited == 0);
}

fn test_global_window() {
    var t = discord::ratelimit_table();
    let route = "/channels/1";
    let other = "/channels/2";
    for i in 50 {
        assert(discord::rl_wait_ms(t, "GET", route, i) == 0);
        discord::rl_on_send(t, "GET", route, i);
    }
    assert(discord::rl_wait_ms(t, "GET", other, 49) == 951);
    assert(discord::rl_wait_ms(t, "GET", other, 999) == 1);
    assert(discord::rl_wait_ms(t, "GET", other, 1000) == 0);
    discord::rl_on_send(t, "GET", other, 1000);
    assert(discord::rl_wait_ms(t, "GET", other, 1000) == 1);
    assert(discord::rl_wait_ms(t, "GET", other, 1001) == 0);
}

fn test_lru_eviction() {
    var t = discord::ratelimit_table();
    let oldest = "/channels/54/messages";
    let colliding = "/channels/298/messages";
    let headers = "X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset-After: 2\r\n";
    // The second route wraps into slot zero, behind the first route.
    assert(discord::fnv1a("GET", oldest) % 256 == 255);
    assert(discord::fnv1a("GET", colliding) % 256 == 255);
    assert(discord::rl_on_response(t, "GET", oldest, 200, headers, "", 100) == 0);
    assert(discord::rl_on_response(t, "GET", colliding, 200, headers, "", 100) == 0);
    for i in 1000..1254 {
        assert(discord::rl_on_response(t, "GET", str("/channels/", i, "/messages"), 200, headers, "", 100) == 0);
    }
    assert(t.count == 256);
    assert(discord::rl_wait_ms(t, "GET", colliding, 100) == 2000);
    assert(discord::rl_on_response(t, "GET", "/channels/1254/messages", 200, headers, "", 100) == 0);
    assert(t.count == 256);
    assert(discord::rl_wait_ms(t, "GET", oldest, 100) == 0);
    assert(discord::rl_wait_ms(t, "GET", colliding, 100) == 2000);

    for i in 1255..1298 {
        assert(discord::rl_on_response(t, "GET", str("/channels/", i, "/messages"), 200, headers, "", 100) == 0);
        assert(t.count == 256);
    }
    assert(discord::rl_wait_ms(t, "GET", colliding, 100) == 2000);
    for i in 1000..1298 {
        let wait = discord::rl_wait_ms(t, "GET", str("/channels/", i, "/messages"), 100);
        assert(wait == (if i >= 1043 { 2000 } else { 0 }));
    }
}

fn test_eviction_prefers_expired() {
    var t = discord::ratelimit_table();
    let live = "X-RateLimit-Remaining: 0\r\nX-RateLimit-Reset-After: 30\r\n";
    let idle = "X-RateLimit-Remaining: 4\r\nX-RateLimit-Reset-After: 1\r\n";
    // The oldest entry is throttled; 255 newer ones are not.
    assert(discord::rl_on_response(t, "POST", "POST /channels/1/messages", 200, live, "", 0) == 0);
    for i in 0..255 {
        assert(discord::rl_on_response(t, "GET", str("GET /guilds/", i, "/roles"), 200, idle, "", 10) == 0);
    }
    assert(t.count == 256);
    // A new route evicts an expired-or-unthrottled entry, never the live one.
    assert(discord::rl_on_response(t, "GET", "GET /guilds/999/roles", 200, idle, "", 5000) == 0);
    assert(t.count == 256);
    assert(discord::rl_wait_ms(t, "POST", "POST /channels/1/messages", 5000) == 25000);
}

fn test_alias_fallback() {
    var t = discord::ratelimit_table();
    let a = "POST /channels/7/messages";
    let shared = "X-RateLimit-Bucket: abc\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset-After: 10\r\n";
    assert(discord::rl_on_response(t, "POST", a, 200, shared, "", 0) == 0);
    assert(discord::rl_wait_ms(t, "POST", a, 0) == 10000);
    // Evict the bucket entry itself; the route's mirrored copy still throttles.
    var bucket_slot = -1;
    for j in 256 { if t.slots[j].used && t.slots[j].is_bucket { bucket_slot = j; } }
    assert(bucket_slot >= 0);
    discord::rl_remove(t, bucket_slot);
    assert(discord::rl_wait_ms(t, "POST", a, 0) == 10000);
}

fn test_interactions_exempt_from_global() {
    var t = discord::ratelimit_table();
    let body = "{\"retry_after\": 4.0, \"global\": true}";
    assert(discord::rl_on_response(t, "POST", "POST /channels/1/messages", 429, "", body, 0) == 4000);
    assert(discord::rl_wait_ms(t, "POST", "POST /channels/2/messages", 0) == 4000);
    let callback = "POST /interactions/123/tok/callback";
    let followup = "POST /webhooks/55/tok";
    assert(discord::rl_wait_ms(t, "POST", callback, 0) == 0);
    assert(discord::rl_wait_ms(t, "POST", followup, 0) == 0);
    assert(!discord::rl_exempt_from_global("GET /webhooks/55"));
    // Exempt sends don't consume the bot-wide 50/s window either.
    for _ in 60 { discord::rl_on_send(t, "POST", callback, 5000); }
    assert(discord::rl_wait_ms(t, "GET", "GET /users/@me", 5000) == 0);
}

fn test_header_value() {
    let raw = "HTTP/1.1 103 Early Hints\r\nX-RateLimit-Limit: 1\r\nX-RateLimit-Bucket: early\r\n\r\nHTTP/2 429\r\nX-RateLimit-Limit-Extra: 999\r\nx-rAtElImIt-LiMiT:\t 8 \t\r\nEmpty:\r\nLocation: https://example.test/a\r\n\r\nX-RateLimit-Bucket: trailer\r\n";
    let limit, found = discord::header_value(raw, "X-RateLimit-Limit");
    assert(found && limit == "8");
    let empty, has_empty = discord::header_value(raw, "empty");
    assert(has_empty && empty.len == 0);
    let location, has_location = discord::header_value(raw, "LOCATION");
    assert(has_location && location == "https://example.test/a");
    let missing, has_missing = discord::header_value(raw, "X-RateLimit-Bucket");
    assert(!has_missing && missing.len == 0);
}

fn test_token_sanitized() {
    var c = discord::RestClient { .. };
    discord::rest_init(c, "abc.DEF-ghi_jkl\r\nX-Injected: 1");
    assert(c.token == "abc.DEF-ghi_jkl");
    discord::rest_init(c, "  leading");
    assert(c.token.len == 0);
}

fn test_multipart() {
    let files = [discord::MultipartFile { filename: "a.png", data: "image bytes", .. }];
    let fields = [
        discord::MultipartField { name: "name", data: "Pear" },
        discord::MultipartField { name: "tags", data: "🍐" },
    ];
    var body: u8[>..] = [];
    assert(discord::build_multipart(body, "boundary", "", files, fields, "file"));
    assert(body == "--boundary\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nPear\r\n--boundary\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\n🍐\r\n--boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.png\"\r\nContent-Type: application/octet-stream\r\n\r\nimage bytes\r\n--boundary--\r\n");
    body.clear();
    assert(!discord::build_multipart(body, "image", "", files));
    body.clear();
    assert(!discord::build_multipart(body, "Pear", "", files, fields));
    body.clear();
    assert(!discord::build_multipart(body, "payload", "{\"payload\":1}", []));

    let first, first_ok = discord::multipart_boundary();
    let second, second_ok = discord::multipart_boundary();
    assert(first_ok && second_ok && first != second);
    for ch in first { assert(ascii::is_digit(ch) || (ch >= 'a' && ch <= 'f')); }
    body.clear();
    assert(discord::build_multipart(body, first, "{}", files));
    assert(find(body, "name=\"payload_json\"") >= 0 && find(body, "name=\"files[0]\"") >= 0);
}

fn main() {
    test_route_buckets();
    test_absolute_reset();
    test_retry_after();
    test_shared_wait_budget();
    test_global_window();
    test_lru_eviction();
    test_eviction_prefers_expired();
    test_alias_fallback();
    test_interactions_exempt_from_global();
    test_header_value();
    test_token_sanitized();
    test_multipart();
    print("test_ratelimit: OK");
}
