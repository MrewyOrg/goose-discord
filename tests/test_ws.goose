import std;
import os;
import discord from "..";

fn test_upgrade() {
    let key = "dGhlIHNhbXBsZSBub25jZQ==";
    var accept: u8[>..] = [];
    discord::ws_accept_for(key, accept);
    assert(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");

    var generated: u8[>..] = [];
    assert(discord::ws_make_key(generated));
    assert(generated.len == 24 && generated[22..] == "==");

    var request: u8[>..] = [];
    discord::ws_build_upgrade(request, "gateway.discord.gg", "/?v=10", key);
    var expected: u8[>..] = [];
    format(expected, "GET /?v=10 HTTP/1.1\r\nHost: gateway.discord.gg\r\n",
           "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ", key,
           "\r\nSec-WebSocket-Version: 13\r\nUser-Agent: ", discord::USER_AGENT, "\r\n\r\n");
    assert(request == expected);

    var response: u8[>..] = [];
    format(response, "HTTP/1.1 101 Switching Protocols\r\nuPgRaDe:\tWebSocket \r\n",
           "Connection: keep-alive\r\ncOnNeCtIoN: close,\tUpGrAdE \t\r\nsEc-WeBsOcKeT-aCcEpT: ", accept, "\r\n\r\n");
    let header_len = response.len;
    response.append("first frame");
    let used, err = discord::ws_parse_upgrade_response(response, key);
    assert(err == discord::DiscordError.Ok && used == header_len);
    for len in header_len {
        let partial_used, partial_err = discord::ws_parse_upgrade_response(response[..len], key);
        assert(partial_err == discord::DiscordError.Ok && partial_used == 0);
    }

    let wrong_used, wrong_err = discord::ws_parse_upgrade_response(response, "different key");
    assert(wrong_err == discord::DiscordError.WsHandshake && wrong_used == 0);
    response[9] = '2';
    let non_upgrade_used, non_upgrade_err = discord::ws_parse_upgrade_response(response, key);
    assert(non_upgrade_err == discord::DiscordError.WsHandshake && non_upgrade_used == 0);
}

fn reject_upgrade(extra_headers: const u8[:]) {
    let response = str("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n",
                       "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n",
                       extra_headers, "\r\n");
    let used, err = discord::ws_parse_upgrade_response(response, "dGhlIHNhbXBsZSBub25jZQ==");
    assert(err == discord::DiscordError.WsHandshake && used == 0);
}

fn test_upgrade_negotiation() {
    reject_upgrade("");
    reject_upgrade("Connection: close\r\n");
    reject_upgrade("Connection: keep-alive, x-upgrade\r\n");
    reject_upgrade("Connection: upgrade\r\nSec-WebSocket-Extensions: permessage-deflate\r\n");
    reject_upgrade("Connection: upgrade\r\nsEc-weBsOcKeT-PrOtOcOl:\r\n");
    // A leading continuation with no field before it stays malformed.
    reject_upgrade("\tConnection: upgrade\r\n");

    // Obsolete folding is unfolded before interpretation (RFC 9112 5.2).
    let folded = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive,\r\n Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    let used, err = discord::ws_parse_upgrade_response(folded, "dGhlIHNhbXBsZSBub25jZQ==");
    assert(err == discord::DiscordError.Ok && used == folded.len);
}

fn test_masking() {
    let mask: u8[4] = [0x37, 0xfa, 0x21, 0x3d];
    let rfc_frame: u8[11] = [0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58];
    var encoded: u8[>..] = [];
    discord::ws_encode_frame(encoded, discord::WS_OP_TEXT, "Hello", mask);
    assert(encoded == rfc_frame);

    let server: u8[7] = [0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f];
    let info, size = discord::ws_parse_frame(server);
    assert(info.fin && !info.masked && info.opcode == discord::WS_OP_TEXT);
    assert(info.header_len == 2 && info.payload_len == 5 && size == server.len);

    var assembler = discord::WsAssembler { .. };
    var frag: u8[>..] = [];
    var pong: u8[>..] = [];
    var messages = 0;
    let used, result = discord::ws_drain(encoded, assembler, frag, pong) { opcode, payload, fin =>
        assert(opcode == discord::WS_OP_TEXT && payload == "Hello" && fin);
        messages += 1;
    };
    assert(used == encoded.len && result.err == discord::DiscordError.Ok && messages == 1);

    encoded.clear();
    discord::ws_encode_frame(encoded, discord::WS_OP_TEXT, "Hel", mask, false);
    let initial, initial_size = discord::ws_parse_frame(encoded);
    assert(!initial.fin && initial.masked && initial_size == encoded.len);
}

fn test_length(len: i64, size_tag: u8, length_bytes: const u8[:]) {
    var payload: u8[>..] = [];
    payload.resize(len, 0x5a);
    let mask: u8[4] = [1, 2, 4, 8];
    var encoded: u8[>..] = [];
    discord::ws_encode_frame(encoded, discord::WS_OP_BINARY, payload, mask);
    let mask_at = 2 + length_bytes.len;
    assert(encoded[0] == 0x82 && encoded[1] == (0x80 | size_tag));
    assert(encoded[2..mask_at] == length_bytes && encoded[mask_at..mask_at + 4] == mask);
    for prefix in mask_at + 4 {
        let _, partial = discord::ws_parse_frame(encoded[..prefix]);
        assert(partial == 0);
    }
    let _, truncated = discord::ws_parse_frame(encoded[..encoded.len - 1]);
    assert(truncated == 0);
    let info, size = discord::ws_parse_frame(encoded);
    assert(info.fin && info.masked && info.opcode == discord::WS_OP_BINARY);
    assert(info.header_len == mask_at + 4 && info.payload_len == len);
    assert(size == encoded.len && size == info.header_len + len);
}

fn test_fragments() {
    let first: u8[5] = [0x01, 3, 'H', 'e', 'l'];
    let rest: u8[12] = [0x89, 2, 'o', 'k', 0x80, 2, 'l', 'o', 0x82, 2, 0, 0xff];
    var assembler = discord::WsAssembler { .. };
    var frag: u8[>..] = [];
    var pong: u8[>..] = [];
    var messages = 0;

    let used_first, result_first = discord::ws_drain(first, assembler, frag, pong) { opcode, payload, fin =>
        messages += 1;
    };
    assert(used_first == first.len && result_first.err == discord::DiscordError.Ok);
    assert(assembler.in_message && assembler.total == 3 && frag == "Hel" && messages == 0);
    let used, result = discord::ws_drain(rest, assembler, frag, pong) { opcode, payload, fin =>
        assert(fin);
        if messages == 0 {
            assert(opcode == discord::WS_OP_TEXT && payload == "Hello");
        } else {
            assert(opcode == discord::WS_OP_BINARY && payload.len == 2 && payload[0] == 0 && payload[1] == 0xff);
        }
        messages += 1;
    };
    assert(used == rest.len && result.err == discord::DiscordError.Ok && messages == 2);
    assert(!assembler.in_message && assembler.total == 0 && frag.len == 0);
    let info, size = discord::ws_parse_frame(pong);
    assert(size == pong.len && info.fin && info.masked && info.opcode == discord::WS_OP_PONG);
    assert(info.payload_len == 2 && info.header_len == 6);
    assert((pong[6] ^ pong[2]) == 'o' && (pong[7] ^ pong[3]) == 'k');
}

fn test_mock_reads(chunk: i32) {
    let header: u8[10] = [0x82, 127, 0, 0, 0, 0, 0, 1, 0x11, 0x70];
    var frame: u8[>..] = [];
    frame.append(header);
    for i in 70000 { frame.push((i % 251) as u8); }

    discord::ws_mock_reset();
    let transport = discord::WsTransport.Mock { id: 0 };
    assert(discord::ws_send(transport, "upgrade") == 7);
    assert(discord::ws_mock_outbox == "upgrade");

    var carry: u8[>..] = [];
    var fragments: u8[>..] = [];
    var pong: u8[>..] = [];
    var assembler = discord::WsAssembler { .. };
    var sent = 0;
    var messages = 0;
    // Feed up to two reads at a time to verify the mock honors max.
    while sent < frame.len {
        let count = min((chunk as i64) * 2, frame.len - sent);
        discord::ws_mock_feed(frame[sent..sent + count]);
        sent += count;
        var remaining = count;
        while remaining > 0 {
            let received = discord::ws_recv(transport, carry, chunk);
            assert(received == min(chunk as i64, remaining));
            remaining -= received;
            let consumed, result = discord::ws_drain(carry, assembler, fragments, pong) { opcode, payload, fin =>
                assert(opcode == discord::WS_OP_BINARY && fin && payload.len == 70000);
                for byte, i in payload { assert(byte == (i % 251) as u8); }
                messages += 1;
            };
            assert(result.err == discord::DiscordError.Ok && result.bytes == consumed);
            if sent == frame.len && remaining == 0 {
                assert(consumed == frame.len && messages == 1);
                carry.clear();
            } else {
                assert(consumed == 0 && messages == 0);
            }
        }
    }
    assert(discord::ws_recv(transport, carry, chunk) == 0);
    assert(carry.len == 0 && pong.len == 0);
}

fn test_close() {
    let close: u8[7] = [0x88, 3, 0x0f, 0xa4, '!', 0x81, 0];
    let empty: u8[2] = [0x88, 0];
    var assembler = discord::WsAssembler { .. };
    var frag: u8[>..] = [];
    var pong: u8[>..] = [];
    let used, result = discord::ws_drain(close, assembler, frag, pong) { opcode, payload, fin =>
        abort("data after Close");
    };
    assert(used == 5 && result.bytes == used && result.err == discord::DiscordError.WsClosed);
    assert(result.close_code == 4004 && discord::ws_close_is_fatal(result.close_code));
    let empty_used, empty_result = discord::ws_drain(empty, assembler, frag, pong) { opcode, payload, fin =>
        abort("Close dispatched as data");
    };
    assert(empty_used == empty.len && empty_result.err == discord::DiscordError.WsClosed);
    assert(empty_result.close_code == 1005);

    var encoded: u8[>..] = [];
    assert(discord::ws_encode_close(encoded, 4004, "bye"));
    let frame, size = discord::ws_parse_frame(encoded);
    assert(frame.fin && frame.masked && frame.opcode == discord::WS_OP_CLOSE && frame.payload_len == 5);
    assert(size == encoded.len);
    assert((encoded[6] ^ encoded[2]) == 0x0f && (encoded[7] ^ encoded[3]) == 0xa4);
    assert((encoded[8] ^ encoded[4]) == 'b' && (encoded[9] ^ encoded[5]) == 'y');
    assert((encoded[10] ^ encoded[2]) == 'e');

    for code in 4010..4015 { assert(discord::ws_close_is_fatal(code as u16)); }
    assert(!discord::ws_close_is_fatal(4003) && !discord::ws_close_is_fatal(4015));
    let resumable: u16[7] = [1000, 1001, 1006, 4000, 4001, 4002, 4008];
    for code in resumable { assert(discord::ws_close_is_resumable(code)); }
    let restart: u16[6] = [4003, 4004, 4007, 4009, 4014, 4999];
    for code in restart { assert(!discord::ws_close_is_resumable(code)); }
}

fn test_invalid_header(frame: const u8[:]) {
    let _, size = discord::ws_parse_frame(frame);
    assert(size == -1);
}

fn test_protocol_errors() {
    test_invalid_header([0xc1, 0]);
    test_invalid_header([0x89, 126, 0, 126]);
    test_invalid_header([0x09, 0]);
    test_invalid_header([0x83, 0]);
    test_invalid_header([0x88, 1, 0]);
    test_invalid_header([0x82, 126, 0, 125]);
    test_invalid_header([0x82, 127, 0x80, 0, 0, 0, 0, 0, 0, 0]);
    let _, incomplete = discord::ws_parse_frame([0x82, 127, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]);
    assert(incomplete == 0);

    let frames: u8[4] = [0x81, 0, 0x80, 0];
    var assembler = discord::WsAssembler { .. };
    var frag: u8[>..] = [];
    var pong: u8[>..] = [];
    var messages = 0;
    let used, result = discord::ws_drain(frames, assembler, frag, pong) { opcode, payload, fin =>
        assert(opcode == discord::WS_OP_TEXT && payload.len == 0 && fin);
        messages += 1;
    };
    assert(used == 2 && result.bytes == used && result.err == discord::DiscordError.WsProtocol);
    assert(messages == 1);
}

fn main() {
    test_upgrade();
    test_upgrade_negotiation();
    test_masking();
    test_length(125, 125, "");
    test_length(126, 126, [0, 126]);
    test_length(65535, 126, [0xff, 0xff]);
    test_length(65536, 127, [0, 0, 0, 0, 0, 1, 0, 0]);
    test_length(70000, 127, [0, 0, 0, 0, 0, 1, 0x11, 0x70]);
    test_fragments();
    test_mock_reads(1);
    test_mock_reads(7);
    test_mock_reads(4096);
    test_close();
    test_protocol_errors();
    print("test_ws: OK");
}
