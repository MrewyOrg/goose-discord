// Bindings to the C shim (csrc/discord_net.h). Handles are positive integers
// with a slot and generation. Negative results are errors.

namespace discord;

// dn_tls_poll event bits.
let DN_EV_READ: i32 = 1;
let DN_EV_WRITE: i32 = 2;
let DN_EV_ERROR: i32 = 4;
let DN_EV_WAKEUP: i32 = 0x10000;

let DN_MAX_CONNS = 32;
let DN_ERR_TOO_BIG: i32 = -10;

// TLS stream
extern fn dn_tls_connect(host: const u8[:], port: u16) -> i32 = "dn_tls_connect";
extern fn dn_tls_poll(handles: const i32[:], wakeup_id: i32, timeout_ms: i32, out_events: i32[:]) -> i32 = "dn_tls_poll";
extern fn dn_tls_poll_read(handles: const i32[:], wakeup_id: i32, timeout_ms: i32, out_events: i32[:]) -> i32 = "dn_tls_poll_read";
extern fn dn_tls_read(handle: i32, out: u8[>..]&, max_bytes: i32) -> i32 = "dn_tls_read";
extern fn dn_tls_unread(handle: i32, data: const u8[:]) -> i32 = "dn_tls_unread";
extern fn dn_tls_write(handle: i32, data: const u8[:]) -> i32 = "dn_tls_write";
extern fn dn_tls_close(handle: i32) = "dn_tls_close";

// Wakeup pipe
extern fn dn_wakeup_create() -> i32 = "dn_wakeup_create";
extern fn dn_wakeup_signal(id: i32) = "dn_wakeup_signal";
extern fn dn_wakeup_drain(id: i32) = "dn_wakeup_drain";
extern fn dn_wakeup_close(id: i32) = "dn_wakeup_close";

// HTTP (libcurl)
extern fn dn_http_request(method: const u8[:], url: const u8[:], headers_raw: const u8[:], body: const u8[:],
                          resp_headers_out: u8[>..]&, resp_body_out: u8[>..]&) -> i32 = "dn_http_request";

// zlib-stream
extern fn dn_inflate_init() -> i32 = "dn_inflate_init";
extern fn dn_inflate_push(handle: i32, in_data: const u8[:], out: u8[>..]&) -> i32 = "dn_inflate_push";
extern fn dn_inflate_feed(handle: i32, in_data: const u8[:]) -> i32 = "dn_inflate_feed";
extern fn dn_inflate_reset(handle: i32) = "dn_inflate_reset";
extern fn dn_inflate_free(handle: i32) = "dn_inflate_free";
extern fn dn_deflate_sync(slot: i32, data: const u8[:], out: u8[>..]&) -> i32 = "dn_deflate_sync";
extern fn dn_deflate_reset(slot: i32) = "dn_deflate_reset";

// Misc
extern fn dn_is_macos() -> bool = "dn_is_macos";
extern fn dn_sha1(data: const u8[:], out_20: u8[:]) -> i32 = "dn_sha1";
extern fn dn_rss_bytes() -> i64 = "dn_rss_bytes";
extern fn dn_peak_rss_bytes() -> i64 = "dn_peak_rss_bytes";
