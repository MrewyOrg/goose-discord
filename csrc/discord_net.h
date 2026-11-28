/* discord_net.h -- flat C FFI for goose-discord (Layer 0).
 *
 * Every function here is bound by an `extern fn` in src/native.goose. Shapes:
 *   const u8[:] / u8[:]  -> sl_u8   { uint8_t *data; int64_t len; } by value
 *   const i32[:] / i32[:] -> sl_i32 { int32_t *data; int64_t len; } by value
 *   u8[>..]&             -> gs_rref (append with gs_bld_append, goose.h)
 *
 * TLS, inflate and wakeup handles are positive, generation-tagged integers
 * into static pools guarded by pthread mutexes. Negative return values are
 * errors.
 */
#ifndef DISCORD_NET_H
#define DISCORD_NET_H

#include <stdint.h>
#include <stdbool.h>
#include "goose.h"

#ifndef DN_SLICE_TYPES
#define DN_SLICE_TYPES
typedef struct { uint8_t *data; int64_t len; } sl_u8;
typedef struct { int32_t *data; int64_t len; } sl_i32;
#endif

#define DN_MAX_CONNS   32
#define DN_MAX_INFLATE 32
#define DN_MAX_WAKEUPS 16

/* dn_tls_poll out_events bits (one i32 per input handle). */
#define DN_EV_READ   1
#define DN_EV_WRITE  2
#define DN_EV_ERROR  4
/* dn_tls_poll return-value bit: the wakeup pipe was signalled. */
#define DN_EV_WAKEUP 0x10000

/* Error codes. */
#define DN_ERR_ARGS     -1
#define DN_ERR_FULL     -2
#define DN_ERR_DNS      -3
#define DN_ERR_CONNECT  -4
#define DN_ERR_TLS      -5
#define DN_ERR_VERIFY   -6
#define DN_ERR_TIMEOUT  -7
#define DN_ERR_IO       -8
#define DN_ERR_ZLIB     -9
#define DN_ERR_TOO_BIG -10

/* ---- TLS stream -------------------------------------------------------- */
/* Resolves, connects non-blocking, TLS handshake with SNI + hostname verify.
   Returns a positive handle or a DN_ERR_*. */
int32_t dn_tls_connect(sl_u8 host, uint16_t port);
/* Polls every handle in `handles` (and the wakeup pipe if wakeup_id >= 0)
   for up to timeout_ms. Writes DN_EV_* bits into out_events[i] (also
   reporting DN_EV_READ when OpenSSL already has buffered plaintext).
   When a TLS read needs write readiness, POLLOUT signals DN_EV_READ.
   Stale or broken TLS handles report DN_EV_ERROR.
   Returns the number of ready handles, OR'd with DN_EV_WAKEUP when the
   wakeup pipe fired; 0 on timeout; negative on error. */
int32_t dn_tls_poll(sl_i32 handles, int32_t wakeup_id, int32_t timeout_ms, sl_i32 out_events);
/* Like dn_tls_poll, but waits for reads/errors/wakeup instead of ordinary
   write readiness. Neither poll variant treats unread bytes as ready. */
int32_t dn_tls_poll_read(sl_i32 handles, int32_t wakeup_id, int32_t timeout_ms, sl_i32 out_events);
/* Appends pending unread bytes first, then reads up to max_bytes more
   plaintext bytes. The returned byte count may exceed max_bytes by the
   pending length. Returns 0 on WANT_READ/WANT_WRITE with no bytes, or -1
   on EOF/error with no bytes. A broken handle always returns -1. Zero
   max_bytes drains just the pending data. */
int32_t dn_tls_read(int32_t handle, gs_rref out, int32_t max_bytes);
/* Copies bytes to the front of the connection's pending data. Returns
   the count or a negative error. Pending data is limited to 64 MiB (-1 on
   overflow) and is freed on close. */
int32_t dn_tls_unread(int32_t handle, sl_u8 data);
/* Writes all of data (looping over partial writes and TLS retries, 5 s cap).
   Returns bytes written or -1. A failed write breaks the connection. Later
   reads and writes fail, polls report DN_EV_ERROR, and the caller must call
   dn_tls_close. */
int32_t dn_tls_write(int32_t handle, sl_u8 data);
void dn_tls_close(int32_t handle);

/* ---- Wakeup pipe (self-pipe) ------------------------------------------- */
int32_t dn_wakeup_create(void);
void dn_wakeup_signal(int32_t id);
void dn_wakeup_drain(int32_t id);
void dn_wakeup_close(int32_t id);

/* ---- HTTP (libcurl) ---------------------------------------------------- */
/* headers_raw: "Name: value\n" lines. Appends the last response's raw header
   block to resp_headers_out and the body to resp_body_out. Returns the HTTP
   status or a negative CURLcode. If the response exceeds 256 KiB of total
   headers or 32 MiB of body, returns -1000 - CURLE_WRITE_ERROR. Thread-safe
   (mutex-guarded shared easy handle, connection reuse, HTTP/2 when available). */
int32_t dn_http_request(sl_u8 method, sl_u8 url, sl_u8 headers_raw, sl_u8 body,
                        gs_rref resp_headers_out, gs_rref resp_body_out);

/* ---- zlib-stream inflater ---------------------------------------------- */
int32_t dn_inflate_init(void);
/* Feeds one WebSocket message's bytes into the persistent stream. When the
   accumulated input ends with 00 00 FF FF it inflates (Z_SYNC_FLUSH),
   appends the complete payload to out and returns its length; returns 0
   if more input is needed; negative on error. Buffered compressed input and
   inflated output per message are each limited to 64 MiB. On overflow,
   returns DN_ERR_TOO_BIG and resets the stream for reconnection. */
int32_t dn_inflate_push(int32_t handle, sl_u8 in_data, gs_rref out);
/* Buffers a non-final fragment of a WebSocket message (no suffix check);
   the message's final fragment then goes through dn_inflate_push. Shares
   the same compressed input limit and DN_ERR_TOO_BIG behavior. */
int32_t dn_inflate_feed(int32_t handle, sl_u8 in_data);
/* Resets the stream for a new connection (also used before Resume). */
void dn_inflate_reset(int32_t handle);
void dn_inflate_free(int32_t handle);
/* One-shot zlib-stream compressor for tests: appends a Z_SYNC_FLUSH chunk
   (ending 00 00 FF FF) of data to out, using a persistent deflater handle
   created on first use per `slot` (0..3). Returns bytes appended. */
int32_t dn_deflate_sync(int32_t slot, sl_u8 data, gs_rref out);
void dn_deflate_reset(int32_t slot);

/* ---- Misc -------------------------------------------------------------- */
bool dn_is_macos(void);
/* SHA-1 of data into out_20 (len must be >= 20). Returns 20 or -1. */
int32_t dn_sha1(sl_u8 data, sl_u8 out_20);
/* Current resident set size in bytes (mach task_info / /proc/self/statm). */
int64_t dn_rss_bytes(void);
/* Peak resident set size in bytes (getrusage). */
int64_t dn_peak_rss_bytes(void);

#endif
