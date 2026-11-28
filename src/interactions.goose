// Slash commands, options, components and interaction responses: small JSON
// builders that append to a caller-owned builder, plus the constants Discord
// defines for them. Nothing here allocates beyond the caller's `out`.

import std;
import json;
import src.types;

namespace discord;

// Interaction types.
let INTERACTION_PING = 1;
let INTERACTION_APPLICATION_COMMAND = 2;
let INTERACTION_MESSAGE_COMPONENT = 3;
let INTERACTION_AUTOCOMPLETE = 4;
let INTERACTION_MODAL_SUBMIT = 5;

// Interaction callback types.
let CALLBACK_PONG = 1;
let CALLBACK_CHANNEL_MESSAGE_WITH_SOURCE = 4;
let CALLBACK_DEFERRED_CHANNEL_MESSAGE_WITH_SOURCE = 5;
let CALLBACK_DEFERRED_UPDATE_MESSAGE = 6;
let CALLBACK_UPDATE_MESSAGE = 7;
let CALLBACK_AUTOCOMPLETE_RESULT = 8;
let CALLBACK_MODAL = 9;

// Application command option types.
let OPTION_SUB_COMMAND = 1;
let OPTION_SUB_COMMAND_GROUP = 2;
let OPTION_STRING = 3;
let OPTION_INTEGER = 4;
let OPTION_BOOLEAN = 5;
let OPTION_USER = 6;
let OPTION_CHANNEL = 7;
let OPTION_ROLE = 8;
let OPTION_MENTIONABLE = 9;
let OPTION_NUMBER = 10;
let OPTION_ATTACHMENT = 11;

// Application command types.
let COMMAND_CHAT_INPUT = 1;
let COMMAND_USER = 2;
let COMMAND_MESSAGE = 3;

// Component types.
let COMPONENT_ACTION_ROW = 1;
let COMPONENT_BUTTON = 2;
let COMPONENT_STRING_SELECT = 3;
let COMPONENT_TEXT_INPUT = 4;

// Button styles.
let BUTTON_PRIMARY = 1;
let BUTTON_SECONDARY = 2;
let BUTTON_SUCCESS = 3;
let BUTTON_DANGER = 4;
let BUTTON_LINK = 5;

// Message flags.
let MESSAGE_FLAG_EPHEMERAL = 1 << 6;

// ---- Commands ------------------------------------------------------------------

// A command option definition, flat so arrays of them are easy to declare.
struct CommandOption {
    kind: i64 = OPTION_STRING,
    name: const u8[:] = "",
    description: const u8[:] = "",
    required: bool = false,
}

fn format_option(out: u8[>..]&, o: CommandOption) {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, o.kind); out.push(',');
    json::format_key(out, "name"); json::format_string(out, o.name); out.push(',');
    json::format_key(out, "description"); json::format_string(out, o.description);
    if o.required { out.push(','); json::format_key(out, "required"); json::format_bool(out, true); }
    out.push('}');
}

// The JSON body for creating a CHAT_INPUT slash command.
fn slash_command_json(out: u8[>..]&, name: const u8[:], description: const u8[:], options: const CommandOption[:]) {
    out.push('{');
    json::format_key(out, "name"); json::format_string(out, name); out.push(',');
    json::format_key(out, "description"); json::format_string(out, description); out.push(',');
    json::format_key(out, "type"); json::format_int(out, COMMAND_CHAT_INPUT);
    if options.len > 0 {
        out.push(',');
        json::format_key(out, "options");
        out.push('[');
        for o, i in options {
            if i > 0 { out.push(','); }
            format_option(out, o);
        }
        out.push(']');
    }
    out.push('}');
}

// A JSON array of several commands, for bulk overwrite.
fn begin_array(out: u8[>..]&) { out.push('['); }
fn array_sep(out: u8[>..]&, index: i64) { if index > 0 { out.push(','); } }
fn end_array(out: u8[>..]&) { out.push(']'); }

// ---- Components ----------------------------------------------------------------

fn button_json(out: u8[>..]&, style: i64, label: const u8[:], custom_id_or_url: const u8[:]) {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, COMPONENT_BUTTON); out.push(',');
    json::format_key(out, "style"); json::format_int(out, style); out.push(',');
    json::format_key(out, "label"); json::format_string(out, label); out.push(',');
    json::format_key(out, if style == BUTTON_LINK { "url" } else { "custom_id" });
    json::format_string(out, custom_id_or_url);
    out.push('}');
}

// An action row around components the caller appends between begin and end.
fn begin_action_row(out: u8[>..]&) {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, COMPONENT_ACTION_ROW); out.push(',');
    json::format_key(out, "components");
    out.push('[');
}
fn end_action_row(out: u8[>..]&) { out.append("]}"); }

// ---- Interaction responses -------------------------------------------------------

fn pong_json(out: u8[>..]&) {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, CALLBACK_PONG);
    out.push('}');
}

// {"type":4,"data":{"content":...,"flags":64?,"components":[...]?}}
// components_json, when not empty, is a ready JSON array of action rows.
fn message_response_json(out: u8[>..]&, content: const u8[:], ephemeral: bool = false,
                         components_json: const u8[:] = "") {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, CALLBACK_CHANNEL_MESSAGE_WITH_SOURCE); out.push(',');
    json::format_key(out, "data");
    out.push('{');
    json::format_key(out, "content"); json::format_string(out, content);
    if ephemeral { out.push(','); json::format_key(out, "flags"); json::format_int(out, MESSAGE_FLAG_EPHEMERAL); }
    if components_json.len > 0 { out.push(','); json::format_key(out, "components"); out.append(components_json); }
    out.append("}}");
}

fn deferred_response_json(out: u8[>..]&, ephemeral: bool = false) {
    out.push('{');
    json::format_key(out, "type"); json::format_int(out, CALLBACK_DEFERRED_CHANNEL_MESSAGE_WITH_SOURCE);
    if ephemeral {
        out.push(',');
        json::format_key(out, "data");
        out.push('{'); json::format_key(out, "flags"); json::format_int(out, MESSAGE_FLAG_EPHEMERAL); out.push('}');
    }
    out.push('}');
}

// A plain message body for POST /channels/{id}/messages or a followup.
fn message_json(out: u8[>..]&, content: const u8[:], reply_to: Snowflake = Snowflake { .. }) {
    out.push('{');
    json::format_key(out, "content"); json::format_string(out, content);
    if reply_to.id != 0 {
        out.push(',');
        json::format_key(out, "message_reference");
        out.push('{'); json::format_key(out, "message_id"); format_json(out, reply_to); out.push('}');
    }
    out.push('}');
}

// ---- Reading an interaction ----------------------------------------------------

// The fields a handler needs to answer an INTERACTION_CREATE, read from its
// "d" object. Strings are views into the event JSON (or `scratch`).
struct InteractionInfo {
    id: Snowflake = Snowflake { .. },
    application_id: Snowflake = Snowflake { .. },
    kind: i64 = 0,
    token: const u8[:] = "",
    guild_id: Snowflake = Snowflake { .. },
    channel_id: Snowflake = Snowflake { .. },
    command_name: const u8[:] = "",
    custom_id: const u8[:] = "",
    user_id: Snowflake = Snowflake { .. },
    options_json: const u8[:] = "",
}

fn read_snowflake(r: json::Reader&, scratch: u8[>..]&) -> Snowflake {
    if json::peek(r) == 'n' { json::skip(r); return Snowflake { .. }; }
    let s = json::read_string(r, scratch);
    let v, ok = parse_snowflake(s);
    return v;
}

fn read_object_id(r: json::Reader&, scratch: u8[>..]&, id: Snowflake&) {
    json::each_member(r) { k =>
        if k == "id" { id = read_snowflake(r, scratch); }
        else { json::skip(r); }
    };
}

// The user id of a `user` object, or of a `member` object's nested `user`.
fn read_user_id(r: json::Reader&, scratch: u8[>..]&, info: InteractionInfo&) {
    json::each_member(r) { k =>
        if k == "id" { info.user_id = read_snowflake(r, scratch); }
        else if k == "user" && json::peek(r) == '{' { read_object_id(r, scratch, info.user_id); }
        else { json::skip(r); }
    };
}

// Reads the interaction object at the reader's cursor into `info`. Strings
// are views of the reader's text (or `scratch`), so `info` lives no longer
// than the reader. Returns whether it read cleanly.
fn parse_interaction(r: json::Reader&, scratch: u8[>..]&, info: InteractionInfo&) -> bool {
    var has_guild_id = false;
    var has_channel_id = false;
    json::each_member(r) { key =>
        if key == "id" { info.id = read_snowflake(r, scratch); }
        else if key == "application_id" { info.application_id = read_snowflake(r, scratch); }
        else if key == "type" { info.kind = json::read_int(r); }
        else if key == "token" { info.token = json::read_string(r, scratch); }
        else if key == "guild_id" {
            info.guild_id = read_snowflake(r, scratch);
            has_guild_id = true;
        }
        else if key == "channel_id" {
            info.channel_id = read_snowflake(r, scratch);
            has_channel_id = true;
        }
        else if key == "guild" && !has_guild_id && json::peek(r) == '{' {
            read_object_id(r, scratch, info.guild_id);
        }
        else if key == "channel" && !has_channel_id && json::peek(r) == '{' {
            read_object_id(r, scratch, info.channel_id);
        }
        else if key == "member" || key == "user" {
            if json::peek(r) == 'n' { json::skip(r); } else { read_user_id(r, scratch, info); }
        }
        else if key == "data" {
            if json::peek(r) == 'n' { json::skip(r); } else {
                json::each_member(r) { dk =>
                    if dk == "name" { info.command_name = json::read_string(r, scratch); }
                    else if dk == "custom_id" { info.custom_id = json::read_string(r, scratch); }
                    else if dk == "options" {
                        json::peek(r);
                        let start = r.pos;
                        json::skip(r);
                        info.options_json = r.text[start..r.pos];
                    }
                    else { json::skip(r); }
                };
            }
        }
        else { json::skip(r); }
    };
    return r.error.len == 0;
}

// The route for answering an interaction: /interactions/{id}/{token}/callback
fn interaction_callback_path(out: u8[>..]&, info: InteractionInfo&) {
    out.append("/interactions/");
    format(out, info.id);
    out.push('/');
    out.append(info.token);
    out.append("/callback");
}
