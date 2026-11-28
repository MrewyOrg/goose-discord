import std;
import os;
import base64;
import binary;
import src.types;
import src.native;

namespace discord;

let WS_OP_CONT: u8 = 0;
let WS_OP_TEXT: u8 = 1;
let WS_OP_BINARY: u8 = 2;
let WS_OP_CLOSE: u8 = 8;
let WS_OP_PING: u8 = 9;
let WS_OP_PONG: u8 = 10;

fn ws_make_key(out: u8[>..]&) -> bool {
    var nonce: u8[16] = [0; 16];
    guard random_bytes(nonce) else { return false; }
    base64::encode(out, nonce);
    return true;
}

fn ws_accept_for(key: const u8[:], out: u8[>..]&) {
    var input: u8[>..] = [];
    input.append(key);
    input.append("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: u8[20] = [0; 20];
    if dn_sha1(input, digest) == digest.len { base64::encode(out, digest); }
}

fn ws_build_upgrade(out: u8[>..]&, host: const u8[:], path: const u8[:], key: const u8[:]) {
    format(out, "GET ", path, " HTTP/1.1\r\nHost: ", host,
           "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ", key,
           "\r\nSec-WebSocket-Version: 13\r\nUser-Agent: ", USER_AGENT, "\r\n\r\n");
}

// expected must already be lowercase ASCII.
fn ws_ascii_equal(value: const u8[:], expected: const u8[:]) -> bool {
    guard value.len == expected.len else { return false; }
    for c, i in value {
        let lower = if c >= 'A' && c <= 'Z' { c + 32 } else { c };
        guard lower == expected[i] else { return false; }
    }
    return true;
}

fn ws_has_upgrade_token(value: const u8[:]) -> bool {
    var rest = value;
    while rest.len > 0 {
        let token, next, _ = split_once(rest, ',');
        if ws_ascii_equal(trim(token), "upgrade") { return true; }
        rest = next;
    }
    return false;
}

fn ws_parse_upgrade_response(buf: const u8[:], key: const u8[:]) -> i64, DiscordError {
    let end = find(buf, "\r\n\r\n");
    guard end >= 0 else { return 0, DiscordError.Ok; }

    let status, headers, _ = split_once(buf[..end], "\r\n");
    let version, rest, _ = split_once(status, ' ');
    let code, _, _ = split_once(rest, ' ');
    guard version == "HTTP/1.1" && code == "101" else { return 0, DiscordError.WsHandshake; }

    // RFC 9112 section 5.2: a user agent unfolds obsolete line folding
    // (CRLF followed by SP/HTAB) into SP before interpreting fields.
    var unfolded: u8[>..] = [];
    var k = 0;
    while k < headers.len {
        if k + 2 < headers.len && headers[k] == '\r' && headers[k + 1] == '\n' &&
           (headers[k + 2] == ' ' || headers[k + 2] == '\t') {
            unfolded.push(' ');
            k += 3;
            while k < headers.len && (headers[k] == ' ' || headers[k] == '\t') { k++; }
        } else {
            unfolded.push(headers[k]);
            k++;
        }
    }

    var upgrade = false;
    var connection_upgrade = false;
    let view: const u8[:] = unfolded;
    var accept = view[..0];
    var remaining = view;
    while remaining.len > 0 {
        let line, next, _ = split_once(remaining, "\r\n");
        remaining = next;
        // A continuation with no field before it is malformed.
        guard line.len > 0 && line[0] != ' ' && line[0] != '\t' else {
            return 0, DiscordError.WsHandshake;
        }
        let name, raw_value, has_colon = split_once(line, ':');
        guard has_colon && name.len > 0 && name == trim(name) else {
            return 0, DiscordError.WsHandshake;
        }
        if ws_ascii_equal(name, "upgrade") {
            upgrade = upgrade || ws_ascii_equal(trim(raw_value), "websocket");
        } else if ws_ascii_equal(name, "connection") {
            connection_upgrade = connection_upgrade || ws_has_upgrade_token(raw_value);
        } else if ws_ascii_equal(name, "sec-websocket-extensions")
               || ws_ascii_equal(name, "sec-websocket-protocol") {
            return 0, DiscordError.WsHandshake;
        } else if ws_ascii_equal(name, "sec-websocket-accept") {
            let value = trim(raw_value);
            guard accept.len == 0 && value.len == 28 else { return 0, DiscordError.WsHandshake; }
            accept = value;
        }
    }
    guard upgrade && connection_upgrade && accept.len == 28 else { return 0, DiscordError.WsHandshake; }
    var expected: u8[>..] = [];
    ws_accept_for(key, expected);
    guard accept == expected else { return 0, DiscordError.WsHandshake; }
    return end + 4, DiscordError.Ok;
}

fn ws_encode_frame(out: u8[>..]&, opcode: u8, payload: const u8[:], mask: u8[4], fin: bool = true) {
    let fin_bit: u8 = if fin { 0x80 } else { 0 };
    out.push(fin_bit | opcode);
    if payload.len < 126 {
        out.push(0x80 | (payload.len as u8));
    } else if payload.len <= 65535 {
        out.push(0x80 | 126);
        binary::write_u16be(out, payload.len as u16);
    } else {
        out.push(0x80 | 127);
        binary::write_u64be(out, payload.len as u64);
    }
    out.append(mask);
    for byte, i in payload { out.push(byte ^ mask[i % 4]); }
}

fn ws_encode_masked(out: u8[>..]&, opcode: u8, payload: const u8[:]) -> bool {
    var mask: u8[4] = [0; 4];
    guard random_bytes(mask) else { return false; }
    ws_encode_frame(out, opcode, payload, mask);
    return true;
}

// Returns false if the reason exceeds the control-frame limit or masking fails.
fn ws_encode_close(out: u8[>..]&, code: u16, reason: const u8[:]) -> bool {
    guard reason.len <= 123 else { return false; }
    var payload: u8[..125] = [];
    payload.push((code >> 8) as u8);
    payload.push(code as! u8);
    payload.append(reason);
    return ws_encode_masked(out, WS_OP_CLOSE, payload);
}

struct WsFrameInfo {
    fin: bool = false,
    opcode: u8 = 0,
    masked: bool = false,
    header_len: i64 = 0,
    payload_len: i64 = 0,
}

fn ws_parse_frame(buf: const u8[:]) -> WsFrameInfo, i64 {
    var info = WsFrameInfo { .. };
    guard buf.len >= 2 else { return info, 0; }
    info.fin = (buf[0] & 0x80) != 0;
    info.opcode = buf[0] & 0x0f;
    info.masked = (buf[1] & 0x80) != 0;
    let size = buf[1] & 0x7f;
    guard (buf[0] & 0x70) == 0 else { return info, -1; }
    match info.opcode {
        WS_OP_CONT, WS_OP_TEXT, WS_OP_BINARY => {},
        WS_OP_CLOSE, WS_OP_PING, WS_OP_PONG => {
            guard info.fin && size <= 125 else { return info, -1; }
            guard info.opcode != WS_OP_CLOSE || size != 1 else { return info, -1; }
        },
        _ => { return info, -1; },
    }

    info.header_len = 2;
    info.payload_len = size;
    if size == 126 {
        guard buf.len >= 4 else { return info, 0; }
        info.header_len = 4;
        info.payload_len = binary::u16be(buf, 2);
        guard info.payload_len >= 126 else { return info, -1; }
    } else if size == 127 {
        guard buf.len >= 10 else { return info, 0; }
        guard (buf[2] & 0x80) == 0 else { return info, -1; }
        info.header_len = 10;
        info.payload_len = binary::u64be(buf, 2) as i64;
        guard info.payload_len >= 65536 else { return info, -1; }
    }

    if info.masked { info.header_len += 4; }
    // Subtract first so even a maximum-width length can't overflow.
    guard info.payload_len <= buf.len - info.header_len else { return info, 0; }
    return info, info.header_len + info.payload_len;
}

struct WsAssembler {
    in_message: bool = false,
    opcode: u8 = 0,
    total: i64 = 0,
}

fn ws_consume_payload<F: fn(u8, const u8[:], bool)>(
    payload: const u8[:], info: WsFrameInfo, asm: WsAssembler&, frag: u8[>..]&, pong_out: u8[>..]&
) -> WsResult {
    match info.opcode {
        WS_OP_PING => {
            guard ws_encode_masked(pong_out, WS_OP_PONG, payload) else {
                return WsResult { err: DiscordError.Network, .. };
            }
        },
        WS_OP_PONG => {},
        WS_OP_CLOSE => {
            let code: u16 = if payload.len == 0 { 1005 } else { binary::u16be(payload, 0) };
            return WsResult { err: DiscordError.WsClosed, close_code: code, .. };
        },
        WS_OP_CONT => {
            guard asm.in_message else { return WsResult { err: DiscordError.WsProtocol, .. }; }
            frag.append(payload);
            asm.total = frag.len;
            if info.fin {
                F(asm.opcode, frag, true);
                frag.clear();
                asm = WsAssembler { .. };
            }
        },
        _ => {
            guard !asm.in_message else { return WsResult { err: DiscordError.WsProtocol, .. }; }
            if info.fin {
                F(info.opcode, payload, true);
            } else {
                frag.clear();
                frag.append(payload);
                asm = WsAssembler { in_message: true, opcode: info.opcode, total: frag.len };
            }
        },
    }
    return WsResult { .. };
}

fn ws_consume_frame<F: fn(u8, const u8[:], bool)>(
    frame: const u8[:], info: WsFrameInfo, asm: WsAssembler&, frag: u8[>..]&, pong_out: u8[>..]&
) -> WsResult {
    let payload = frame[info.header_len..];
    if !info.masked { return ws_consume_payload(payload, info, asm, frag, pong_out, F); }
    let mask = frame[info.header_len - 4..info.header_len];
    var decoded: u8[>..] = [];
    for byte, i in payload { decoded.push(byte ^ mask[i % 4]); }
    return ws_consume_payload(decoded, info, asm, frag, pong_out, F);
}

// Keep buf[consumed..] as carry. Callback payloads are valid for the call only.
fn ws_drain<F: fn(u8, const u8[:], bool)>(
    buf: const u8[:], asm: WsAssembler&, frag: u8[>..]&, pong_out: u8[>..]&
) -> i64, WsResult {
    var consumed = 0;
    while consumed < buf.len {
        let info, size = ws_parse_frame(buf[consumed..]);
        if size == 0 { break; }
        if size < 0 {
            return consumed, WsResult { err: DiscordError.WsProtocol, bytes: consumed, .. };
        }
        var result = ws_consume_frame(buf[consumed..consumed + size], info, asm, frag, pong_out, F);
        if result.err == DiscordError.Ok || result.err == DiscordError.WsClosed { consumed += size; }
        if result.err != DiscordError.Ok {
            result.bytes = consumed;
            return consumed, result;
        }
    }
    return consumed, WsResult { bytes: consumed, .. };
}

enum WsTransport {
    Tls { handle: i32 },
    Mock { id: i32 },
}

// The offline mock has a single inbox and outbox shared by all mock IDs.
var ws_mock_inbox: u8[>..];
var ws_mock_inbox_pos: i64;
var ws_mock_outbox: u8[>..];

fn ws_mock_reset() {
    ws_mock_inbox.clear();
    ws_mock_inbox_pos = 0;
    ws_mock_outbox.clear();
}

fn ws_mock_feed(bytes: const u8[:]) {
    if ws_mock_inbox_pos == ws_mock_inbox.len {
        ws_mock_inbox.clear();
        ws_mock_inbox_pos = 0;
    }
    ws_mock_inbox.append(bytes);
}

// The mock globals make these dispatchers main-thread-only in Goose.
// Gateway workers can call the native TLS bindings directly.
fn ws_send(t: WsTransport, data: const u8[:]) -> i64 {
    match t {
        Tls tls => { return dn_tls_write(tls.handle, data); },
        Mock => {
            ws_mock_outbox.append(data);
            return data.len;
        },
    }
}

fn ws_recv(t: WsTransport, out: u8[>..]&, max: i32) -> i64 {
    if max <= 0 { return 0; }
    match t {
        Tls tls => { return dn_tls_read(tls.handle, out, max); },
        Mock => {
            let count = min(max as i64, ws_mock_inbox.len - ws_mock_inbox_pos);
            let end = ws_mock_inbox_pos + count;
            out.append(ws_mock_inbox[ws_mock_inbox_pos..end]);
            ws_mock_inbox_pos = end;
            return count;
        },
    }
}

fn ws_close_is_fatal(code: u16) -> bool {
    return code == 4004 || (code >= 4010 && code <= 4014);
}

fn ws_close_is_resumable(code: u16) -> bool {
    return code < 4000 || code >= 5000 || (code >= 4000 && code <= 4002) || code == 4008;
}
