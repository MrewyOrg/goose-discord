import std;
import json;
import discord from "..";

let SHARD_ID = 3;
let USER_ID = 1100000000000000001;
let GUILD_ID = 1100000000000000002;
let CHANNEL_ID = 1100000000000000003;
let MESSAGE_ID = 1100000000000000004;
let APP_ID = 1100000000000000005;
let INTERACTION_ID = 1100000000000000006;

let READY = """
    {"op":0,"s":1,"t":"READY","d":{
      "v":10,"user":{"id":"1100000000000000005","username":"orchard-bot","discriminator":"0","avatar":null,"bot":true},
      "guilds":[{"id":"1100000000000000002","unavailable":true},{"id":"1100000000000000007","unavailable":true}],
      "session_id":"fake-session-9b17","resume_gateway_url":"wss://gateway.discord.gg",
      "application":{"id":"1100000000000000005","flags":0},"shard":[3,4]
    }}
    """;

let MESSAGE_CREATE = """
    {"op":0,"s":2,"t":"MESSAGE_CREATE","d":{
      "id":"1100000000000000004","channel_id":"1100000000000000003","guild_id":"1100000000000000002",
      "author":{"id":"1100000000000000001","username":"orchard-guest","discriminator":"0","avatar":null,"global_name":"Ren\u00e9","bot":false,"flags":0,"public_flags":0},
      "member":{"roles":[],"joined_at":"2025-01-01T10:00:00+00:00","nick":null,"deaf":false,"mute":false},
      "content":"She said \"bonjour\"\nCaf\u00e9 \ud83c\udf50 <@1100000000000000008>",
      "mentions":[{"id":"1100000000000000008","username":"pear-friend","discriminator":"0","avatar":null}],
      "embeds":[{"type":"rich","title":"Orchard notes"}],
      "attachments":[{"id":"1100000000000000009","filename":"notes.txt","size":12,"url":"https://example.invalid/notes.txt","proxy_url":"https://example.invalid/notes.txt"}],
      "timestamp":"2025-01-01T12:00:00+00:00","edited_timestamp":null,"type":0,"flags":0,"nonce": "fixture-9b17",
      "mention_roles":[],"mention_everyone":false,"tts":false,"pinned":false,"components":[]
    }}
    """;

let MESSAGE_UPDATE = """
    {"op":0,"s":3,"t":"MESSAGE_UPDATE","d":{
      "id":"1100000000000000004","channel_id":"1100000000000000003","guild_id":"1100000000000000002",
      "content":"Edited: \"pear\"","edited_timestamp":"2025-01-01T12:01:00+00:00"
    }}
    """;

let MESSAGE_DELETE = """
    {"op":0,"s":4,"t":"MESSAGE_DELETE","d":{
      "id":"1100000000000000004","channel_id":"1100000000000000003","guild_id":"1100000000000000002"
    }}
    """;

let INTERACTION_CREATE = """
    {"op":0,"s":5,"t":"INTERACTION_CREATE","d":{
      "id":"1100000000000000006","application_id":"1100000000000000005","type":2,"token":"fake-interaction-token","version":1,
      "guild_id":"1100000000000000002","channel_id":"1100000000000000003","locale":"en-US","guild_locale":"en-US",
      "member":{"user":{"id":"1100000000000000001","username":"orchard-guest","discriminator":"0","avatar":null},"roles":[],"permissions":"3072"},
      "data":{"id":"1100000000000000010","name":"greet","type":1,"options":[{"name":"name","type":3,"value":"Pear"}]}
    }}
    """;

let GUILD_CREATE = """
    {"op":0,"s":6,"t":"GUILD_CREATE","d":{
      "id":"1100000000000000002","name":"The Pear Orchard","member_count":42,"unavailable":false,"large":false,
      "owner_id":"1100000000000000001","icon":null,"joined_at":"2025-01-01T10:00:00+00:00",
      "channels":[{"id":"1100000000000000003","type":0,"name":"general","position":0,"permission_overwrites":[]}],
      "roles":[{"id":"1100000000000000002","name":"@everyone","permissions":"3072","position":0,"color":0,"hoist":false,"managed":false,"mentionable":false}]
    }}
    """;

let TYPING_START = """
    {"op":0,"s":7,"t":"TYPING_START","d":{"channel_id":"1100000000000000003","user_id":"1100000000000000001","timestamp":1735732800}}
    """;
let MALFORMED = """{"op":0,"s":8,"t":"MESSAGE_CREATE","d":{"id":""";
let MESSAGE_CONTENT = "She said \"bonjour\"\nCafé 🍐 <@1100000000000000008>";

fn check_user(user: discord::UserResponse&) {
    assert(user.id.id == USER_ID);
    assert(user.username == "orchard-guest" && user.discriminator == "0");
    assert(user.has_bot && !user.bot);
    assert(user.has_global_name && user.global_name == "René");
    assert(!user.has_avatar && user.avatar_is_null && user.avatar == "");
    assert(!user.has_banner && !user.banner_is_null && user.banner == "");
    assert(user.flags == 0 && user.public_flags == 0);
}

fn test_generated_user() {
    let text = """
        {"id":"1100000000000000001","username":"orchard-guest","discriminator":"0","avatar":null,
         "bot":false,"flags":0,"public_flags":0,"global_name":"Ren\u00e9"}
        """;
    var scratch: u8[>..] = [];
    var user, ok = discord::parse_user_response(text, scratch);
    assert(ok);
    check_user(user);

    var encoded: u8[>..] = [];
    discord::to_json(encoded, user);
    assert(find(encoded, "\"avatar\":null") >= 0 && find(encoded, "\"banner\"") < 0);
    var round_trip_scratch: u8[>..] = [];
    var decoded, decoded_ok = discord::parse_user_response(encoded, round_trip_scratch);
    assert(decoded_ok);
    check_user(decoded);

    encoded.clear();
    var missing = discord::UserResponse { .. };
    assert(!missing.has_avatar && !missing.avatar_is_null);
    discord::to_json(encoded, missing);
    assert(find(encoded, "\"avatar\":null") >= 0);
}

fn check_message_edit(text: const u8[:], has_content: bool, is_null: bool) {
    var scratch: u8[>..] = [];
    var edit, ok = discord::parse_message_edit_request_partial(text, scratch);
    assert(ok && edit.has_content == has_content && edit.content_is_null == is_null);
    var encoded: u8[>..] = [];
    discord::to_json(encoded, edit);
    assert(encoded == text);
    if is_null {
        // Assigning a value after parsing a null wins over the stale null flag.
        edit.content = "updated";
        edit.has_content = true;
        var reencoded: u8[>..] = [];
        discord::to_json(reencoded, edit);
        assert(find(reencoded, "\"content\":\"updated\"") >= 0 && find(reencoded, "null") < 0);
    }
}

fn check_message(message: discord::MessageResponse&) {
    assert(message.id.id == MESSAGE_ID && message.channel_id.id == CHANNEL_ID);
    assert(message.content == MESSAGE_CONTENT);
    check_user(message.author);
    assert(message.attachments == """[{"id":"1100000000000000009","filename":"notes.txt","size":12,"url":"https://example.invalid/notes.txt","proxy_url":"https://example.invalid/notes.txt"}]""");
    assert(message.embeds == """[{"type":"rich","title":"Orchard notes"}]""");
    assert(message.mentions == """[{"id":"1100000000000000008","username":"pear-friend","discriminator":"0","avatar":null}]""");
    assert(message.components == "[]" && message.mention_roles == "[]");
    assert(message.timestamp == "2025-01-01T12:00:00+00:00");
    assert(!message.has_edited_timestamp && message.edited_timestamp == "");
    assert(!message.has_webhook_id && message.webhook_id.id == 0);
    assert(message.has_nonce && message.nonce == "\"fixture-9b17\"");
    assert(!message.mention_everyone && !message.tts && !message.pinned);
    assert(message.type_ == 0 && message.flags == 0);
}

fn test_generated_message(text: const u8[:]) {
    var reader = json::reader(text);
    var scratch: u8[>..] = [];
    var message = discord::MessageResponse { .. };
    discord::from_json(reader, scratch, message);
    assert(json::finish(reader));
    check_message(message);

    var encoded: u8[>..] = [];
    discord::to_json(encoded, message);
    var round_trip_scratch: u8[>..] = [];
    var decoded, ok = discord::parse_message_response(encoded, round_trip_scratch);
    assert(ok);
    check_message(decoded);
}

fn check_interaction(text: const u8[:]) {
    var reader = json::reader(text);
    var scratch: u8[>..] = [];
    var info = discord::InteractionInfo { .. };
    assert(discord::parse_interaction(reader, scratch, info) && json::finish(reader));
    assert(info.id.id == INTERACTION_ID && info.application_id.id == APP_ID);
    assert(info.guild_id.id == GUILD_ID && info.channel_id.id == CHANNEL_ID);
    assert(info.kind == discord::INTERACTION_APPLICATION_COMMAND);
    assert(info.token == "fake-interaction-token" && info.command_name == "greet");
    assert(info.user_id.id == USER_ID && info.custom_id == "");
    assert(info.options_json == """[{"name":"name","type":3,"value":"Pear"}]""");
}

fn check_interaction_ids(text: const u8[:], guild: u64, channel: u64) {
    var reader = json::reader(text);
    var scratch: u8[>..] = [];
    var info = discord::InteractionInfo { .. };
    assert(discord::parse_interaction(reader, scratch, info) && json::finish(reader));
    assert(info.guild_id.id == guild && info.channel_id.id == channel);
}

fn test_nested_interaction_ids() {
    check_interaction_ids("""{"guild":{"id":"42","name":"Pear Orchard"},"channel":{"id":"123"}}""", 42, 123);
    check_interaction_ids("""{"guild":{"id":"42"},"guild_id":"43","channel_id":"124","channel":{"id":"123"}}""", 43, 124);
    check_interaction_ids("""{"guild":null,"channel":{"id":"123"},"channel_id":null}""", 0, 0);
}

struct FixtureCheck {
    name: const u8[:],
    malformed: bool,
    calls: i64 = 0,
}

fn check_event(ctx: FixtureCheck&, event: discord::GatewayEvent) {
    ctx.calls++;
    assert(discord::event_name(event) == ctx.name);
    match event {
        Ready e => {
            assert(e.shard_id == SHARD_ID && e.guild_count == 2);
            assert(e.session_id == "fake-session-9b17" && e.resume_gateway_url == "wss://gateway.discord.gg");
            assert(e.user_id.id == APP_ID && e.username == "orchard-bot" && e.application_id.id == APP_ID);
            assert(starts_with(e.raw, "{") && ends_with(e.raw, "}"));
        },
        MessageCreate e => {
            assert(!ctx.malformed && e.shard_id == SHARD_ID);
            assert(e.id.id == MESSAGE_ID && e.channel_id.id == CHANNEL_ID && e.guild_id.id == GUILD_ID);
            assert(e.author_id.id == USER_ID && e.author_name == "orchard-guest" && !e.author_bot);
            assert(e.content == MESSAGE_CONTENT && starts_with(e.raw, "{"));
            test_generated_message(e.raw);
        },
        MessageUpdate e => {
            assert(e.shard_id == SHARD_ID);
            assert(e.id.id == MESSAGE_ID && e.channel_id.id == CHANNEL_ID && e.guild_id.id == GUILD_ID);
            assert(e.has_content && e.content == "Edited: \"pear\"");
            assert(starts_with(e.raw, "{") && ends_with(e.raw, "}"));
        },
        MessageDelete e => {
            assert(e.shard_id == SHARD_ID);
            assert(e.id.id == MESSAGE_ID && e.channel_id.id == CHANNEL_ID && e.guild_id.id == GUILD_ID);
        },
        InteractionCreate e => {
            assert(e.shard_id == SHARD_ID && e.id.id == INTERACTION_ID);
            assert(e.kind == discord::INTERACTION_APPLICATION_COMMAND);
            assert(e.token == "fake-interaction-token" && e.command_name == "greet");
            assert(starts_with(e.raw, "{"));
            check_interaction(e.raw);
        },
        GuildCreate e => {
            assert(e.shard_id == SHARD_ID && e.id.id == GUILD_ID);
            assert(e.name == "The Pear Orchard" && e.member_count == 42 && !e.unavailable);
            assert(starts_with(e.raw, "{") && ends_with(e.raw, "}"));
        },
        Unknown e => {
            assert(e.shard_id == SHARD_ID);
            if ctx.malformed {
                assert(e.event_name == "MESSAGE_CREATE" && e.raw_json == MALFORMED);
            } else {
                assert(e.event_name == "TYPING_START");
                assert(e.raw_json == """{"channel_id":"1100000000000000003","user_id":"1100000000000000001","timestamp":1735732800}""");
            }
        },
        _ => abort("unexpected Gateway event variant"),
    }
}

fn dispatch_fixture(name: const u8[:], text: const u8[:], malformed: bool = false) {
    var ctx = FixtureCheck { name: name, malformed: malformed, .. };
    discord::dispatch_bytes(ctx, SHARD_ID, discord::FRAME_DISPATCH, text, check_event);
    assert(ctx.calls == 1);
}

fn test_gateway_fixtures() {
    dispatch_fixture("READY", READY);
    var runtime: u8[>..] = [];
    runtime.append(MESSAGE_CREATE);
    dispatch_fixture("MESSAGE_CREATE", runtime);
    dispatch_fixture("MESSAGE_UPDATE", MESSAGE_UPDATE);
    dispatch_fixture("MESSAGE_DELETE", MESSAGE_DELETE);
    dispatch_fixture("INTERACTION_CREATE", INTERACTION_CREATE);
    dispatch_fixture("GUILD_CREATE", GUILD_CREATE);
    dispatch_fixture("TYPING_START", TYPING_START);
    dispatch_fixture("MESSAGE_CREATE", MALFORMED, true);
}

fn check_snowflake(decimal: const u8[:], id: u64) {
    let parsed, ok = discord::parse_snowflake(decimal);
    assert(ok && parsed.id == id);
    var out: u8[>..] = [];
    discord::format(out, parsed);
    assert(out == decimal);
    let decoded, decoded_ok = discord::parse_snowflake(out);
    assert(decoded_ok && decoded.id == id);

    out.clear();
    discord::format_json(out, parsed);
    assert(out.len == decimal.len + 2 && out[0] == '"' && out[out.len - 1] == '"');
    assert(out[1..^1] == decimal);
}

fn reject_snowflake(text: const u8[:]) {
    let unused, ok = discord::parse_snowflake(text);
    assert(!ok);
}

fn test_snowflakes() {
    check_snowflake("0", 0);
    check_snowflake("1", 1);
    check_snowflake("175928847299117063", 175928847299117063);
    check_snowflake("9223372036854775807", 9223372036854775807);
    check_snowflake("18446744073709551615", 18446744073709551615);
    assert(discord::timestamp_ms(discord::snowflake(175928847299117063)) == 1462015105796);
    reject_snowflake("");
    reject_snowflake("-1");
    reject_snowflake("12a");
    reject_snowflake("18446744073709551616");
    reject_snowflake("100000000000000000000");
    reject_snowflake("000000000000000000001");
}

fn test_interaction_json() {
    let options = [discord::CommandOption {
        kind: discord::OPTION_STRING, name: "name", description: "Who to greet", required: true
    }];
    var out: u8[>..] = [];
    discord::slash_command_json(out, "greet", "Send a greeting", options);
    assert(out == """{"name":"greet","description":"Send a greeting","type":1,"options":[{"type":3,"name":"name","description":"Who to greet","required":true}]}""");
    out.clear();
    discord::message_response_json(out, "Hello, \"Pear\"\n🍐", true);
    assert(out == """{"type":4,"data":{"content":"Hello, \"Pear\"\n🍐","flags":64}}""");
    out.clear();
    discord::pong_json(out);
    assert(out == """{"type":1}""");
}

fn main() {
    test_gateway_fixtures();
    test_generated_user();
    check_message_edit("{}", false, false);
    check_message_edit("""{"content":null}""", false, true);
    check_message_edit("""{"content":"Pear"}""", true, false);
    test_nested_interaction_ids();
    test_snowflakes();
    test_interaction_json();
    print("test_models: OK");
}
