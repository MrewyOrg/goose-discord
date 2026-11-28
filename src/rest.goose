// REST v10 client: auth + User-Agent headers, JSON and multipart bodies, the
// rate limiter's pre-request gate and post-response accounting, and bounded
// 429 retries. Runs on the Main thread only (it owns libcurl).
//
// Every attempt runs in its own function frame (`attempt`), so the URL,
// header text and response-header buffer it builds are released on return;
// only the response body persists, appended to the caller's `out`.

import std;
import os;
import json;
import src.types;
import src.native;
import src.ratelimit;

namespace discord;

root struct RestClient {
    token: u8[..128] = [],
    base_url: u8[..128] = [],
    rl: RateLimitTable = ratelimit_table(),
    max_retries: i64 = RL_MAX_RETRIES,
    // Total time a single call may spend waiting on rate limits.
    max_wait_ms: i64 = 60000,
    requests: i64 = 0,
    // When true, nothing goes on the wire: tests inject responses instead.
    offline: bool = false,
}

// The token goes into a header line verbatim, so it stops at the first
// control or space byte: a stray CR/LF (e.g. from a .env file) can neither
// inject headers nor end up inside the Authorization value.
fn rest_init(c: RestClient&, token: const u8[:]) {
    c.token.clear();
    var n = 0;
    while n < token.len && n < 128 && token[n] > ' ' && token[n] != 127 { n++; }
    c.token.append(token[..n]);
    c.base_url.clear();
    c.base_url.append(API_BASE);
}

fn now_ms() -> i64 { clock_ns() / 1000000 }

// Percent-encodes one path segment (RFC 3986 unreserved bytes pass through).
fn append_path_segment(path: u8[>..]&, seg: const u8[:]) {
    let hex = "0123456789ABCDEF";
    for c in seg {
        let unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                         || c == '-' || c == '.' || c == '_' || c == '~';
        if unreserved { path.push(c); }
        else {
            path.push('%');
            path.push(hex[c >> 4]);
            path.push(hex[c & 15]);
        }
    }
}

fn error_for_status(status: i32) -> DiscordError {
    if status < 0 { return DiscordError.Network; }
    if status >= 200 && status < 300 { return DiscordError.Ok; }
    if status == 401 { return DiscordError.Unauthorized; }
    if status == 403 { return DiscordError.Forbidden; }
    if status == 404 { return DiscordError.NotFound; }
    if status == 429 { return DiscordError.RateLimited; }
    return DiscordError.HttpStatus;
}

// One HTTP attempt: returns the status and the 429 retry delay (0 if none).
fn attempt(c: RestClient&, method: const u8[:], route_key: const u8[:], path: const u8[:],
           body: const u8[:], content_type: const u8[:], out: u8[>..]&) -> i32, i64 {
    var url: u8[>..] = [];
    url.append(c.base_url);
    url.append(path);
    var headers: u8[>..] = [];
    format(headers, "Authorization: Bot ", c.token, "\n");
    format(headers, "User-Agent: ", USER_AGENT, "\n");
    if body.len > 0 || method == "POST" || method == "PUT" || method == "PATCH" {
        format(headers, "Content-Type: ", content_type, "\n");
    }
    var resp_headers: u8[>..] = [];
    let start = out.len;
    let debited = rl_on_send(c.rl, method, route_key, now_ms());
    let status = dn_http_request(method, url, headers, body, resp_headers, out);
    c.requests++;
    let retry = rl_on_response(c.rl, method, route_key, status, resp_headers, out[start..], now_ms(), debited);
    return status, retry;
}

// Waits out the limiter; false if that would exceed the call's wait budget.
fn gate(c: RestClient&, method: const u8[:], route_key: const u8[:], waited: i64&) -> bool {
    loop {
        let w = rl_wait_ms(c.rl, method, route_key, now_ms());
        if w <= 0 { return true; }
        if w > c.max_wait_ms - waited { return false; }
        sleep_ms(w);
        waited += w;
    }
}

fn send(c: RestClient&, method: const u8[:], route_key: const u8[:], path: const u8[:],
        body: const u8[:], content_type: const u8[:], out: u8[>..]&) -> RestResult {
    var res = RestResult { .. };
    guard !c.offline else { res.err = DiscordError.Network; return res; }
    var waited = 0;
    let start = out.len;
    loop {
        guard gate(c, method, route_key, waited) else {
            res.err = DiscordError.RateLimited;
            res.retry_after_ms = rl_wait_ms(c.rl, method, route_key, now_ms());
            return res;
        }
        let status, retry = attempt(c, method, route_key, path, body, content_type, out);
        res.status = status;
        res.retry_after_ms = retry;
        if status == 429 && res.retries < c.max_retries as i32 {
            res.retries++;
            out.resize(start);
            continue;     // the limiter now blocks until retry_after has passed
        }
        res.err = error_for_status(status);
        // A transport failure (or an oversized response) may leave a partial
        // body behind; callers only ever see complete bodies.
        if status < 0 { out.resize(start); }
        return res;
    }
}

// A JSON (or bodiless) request. The response body is appended to `out`.
fn request(c: RestClient&, method: const u8[:], route_key: const u8[:], path: const u8[:],
           body: const u8[:], out: u8[>..]&) -> RestResult {
    return send(c, method, route_key, path, body, "application/json", out);
}

// ---- multipart/form-data ------------------------------------------------------

struct MultipartFile {
    filename: const u8[:] = "",
    content_type: const u8[:] = "application/octet-stream",
    data: const u8[:] = "",
}

struct MultipartField {
    name: const u8[:] = "",
    data: const u8[:] = "",
}

fn multipart_boundary() -> u8[32], bool {
    var nonce: u8[16] = [0; 16];
    var boundary: u8[32] = [0; 32];
    guard random_bytes(nonce) else { return boundary, false; }
    let hex = "0123456789abcdef";
    for byte, i in nonce {
        boundary[i * 2] = hex[byte >> 4];
        boundary[i * 2 + 1] = hex[byte & 15];
    }
    return boundary, true;
}

// Returns false if the boundary occurs in any serialized part.
fn build_multipart(out: u8[>..]&, boundary: const u8[:], payload_json: const u8[:],
                   files: const MultipartFile[:], fields: const MultipartField[:] = [],
                   file_field: const u8[:] = "") -> bool {
    if payload_json.len > 0 {
        format(out, "--", boundary, "\r\n");
        let start = out.len;
        out.append("Content-Disposition: form-data; name=\"payload_json\"\r\n");
        out.append("Content-Type: application/json\r\n\r\n");
        out.append(payload_json);
        out.append("\r\n");
        if find(out[start..], boundary) >= 0 { return false; }
    }
    for field in fields {
        format(out, "--", boundary, "\r\n");
        let start = out.len;
        format(out, "Content-Disposition: form-data; name=\"", field.name, "\"\r\n\r\n",
               field.data, "\r\n");
        if find(out[start..], boundary) >= 0 { return false; }
    }
    for f, i in files {
        format(out, "--", boundary, "\r\n");
        let start = out.len;
        out.append("Content-Disposition: form-data; name=\"");
        if file_field.len > 0 { out.append(file_field); }
        else { format(out, "files[", i, "]"); }
        out.append("\"; filename=\"");
        for ch in f.filename { if ch != '"' && ch != '\r' && ch != '\n' { out.push(ch); } }
        out.append("\"\r\n");
        format(out, "Content-Type: ", f.content_type, "\r\n\r\n");
        out.append(f.data);
        out.append("\r\n");
        if find(out[start..], boundary) >= 0 { return false; }
    }
    format(out, "--", boundary, "--\r\n");
    return true;
}

fn request_multipart(c: RestClient&, method: const u8[:], route_key: const u8[:], path: const u8[:],
                     payload_json: const u8[:], files: const MultipartFile[:], out: u8[>..]&,
                     file_field: const u8[:], fields: const MultipartField[:]) -> RestResult {
    guard file_field.len == 0 || files.len == 1 else {
        return RestResult { err: DiscordError.InvalidArgument, .. };
    }
    var body: u8[>..] = [];
    for _ in 8 {
        let boundary, ok = multipart_boundary();
        guard ok else { return RestResult { err: DiscordError.Network, .. }; }
        body.clear();
        if build_multipart(body, boundary, payload_json, files, fields, file_field) {
            var ct: u8[>..] = [];
            format(ct, "multipart/form-data; boundary=", boundary);
            return send(c, method, route_key, path, body, ct, out);
        }
    }
    return RestResult { err: DiscordError.Network, .. };
}

fn request_multipart(c: RestClient&, method: const u8[:], route_key: const u8[:], path: const u8[:],
                     payload_json: const u8[:], files: const MultipartFile[:], out: u8[>..]&,
                     file_field: const u8[:] = "") -> RestResult {
    let fields: MultipartField[0] = [];
    return request_multipart(c, method, route_key, path, payload_json, files, out, file_field, fields);
}

// ---- GET /gateway/bot bootstrap ------------------------------------------------

struct GatewayBotInfo {
    url: FixedStr256 = FixedStr256 { .. },
    shards: i64 = 1,
    max_concurrency: i64 = 1,
    session_total: i64 = 0,
    session_remaining: i64 = 0,
    session_reset_after_ms: i64 = 0,
}

fn parse_gateway_bot(text: const u8[:], info: GatewayBotInfo&) -> bool {
    var r = json::reader(text);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "url" { info.url = fixed256(json::read_string(r, scratch)); }
        else if key == "shards" { info.shards = json::read_int(r); }
        else if key == "session_start_limit" {
            json::each_member(r) { k =>
                if k == "total" { info.session_total = json::read_int(r); }
                else if k == "remaining" { info.session_remaining = json::read_int(r); }
                else if k == "reset_after" { info.session_reset_after_ms = json::read_int(r); }
                else if k == "max_concurrency" { info.max_concurrency = json::read_int(r); }
                else { json::skip(r); }
            };
        }
        else { json::skip(r); }
    };
    return json::finish(r) && info.url.s.len > 0;
}

fn get_gateway_bot(c: RestClient&, info: GatewayBotInfo&) -> RestResult {
    var body: u8[>..] = [];
    var res = request(c, "GET", "GET /gateway/bot", "/gateway/bot", "", body);
    if res.err == DiscordError.Ok && !parse_gateway_bot(body, info) { res.err = DiscordError.JsonParse; }
    return res;
}
