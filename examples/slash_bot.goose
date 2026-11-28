// Registers a guild slash command /ping and answers it with "Pong!".
//
//   cd examples && goose build slash_bot.goose
//   DISCORD_TOKEN=... DISCORD_GUILD_ID=... ./slash_bot

import std;
import os;
import discord from "..";

fn on_event(c: discord::Client&, e: discord::GatewayEvent) {
    match e {
        Ready r => print("ready as ", r.username, "; try /ping"),
        InteractionCreate i => {
            if i.kind == discord::INTERACTION_APPLICATION_COMMAND && i.command_name == "ping" {
                let res = discord::respond_message(c, i.id, i.token, "Pong!", true);
                if res.err != discord::DiscordError.Ok {
                    print("response failed: ", discord::error_name(res.err), " (HTTP ", res.status, ")");
                }
            }
        },
        ShardClosed s => print("shard ", s.shard_id, " closed with ", s.code),
        CommandFailed f => print("shard ", f.shard_id, ": ", f.reason),
        _ => {},
    }
}

fn register_commands(c: discord::Client&, guild_id: discord::Snowflake) -> bool {
    let opts: discord::CommandOption[0] = [];
    var body: u8[>..] = [];
    discord::slash_command_json(body, "ping", "Replies with Pong!", opts);
    var out: u8[>..] = [];
    let res = discord::create_guild_application_command(c.rest, c.application_id, guild_id, body, out);
    if res.err != discord::DiscordError.Ok {
        print("registering /ping failed: ", discord::error_name(res.err), " (HTTP ", res.status, "): ", out);
        return false;
    }
    print("registered /ping in guild ", guild_id);
    return true;
}

fn main() {
    var token: u8[>..] = [];
    var guild_text: u8[>..] = [];
    guard env("DISCORD_TOKEN", token) && token.len > 0 && env("DISCORD_GUILD_ID", guild_text) else {
        write_stderr("set DISCORD_TOKEN and DISCORD_GUILD_ID\n");
        exit(2);
    }
    let guild_id, gok = discord::parse_snowflake(guild_text);
    guard gok else { write_stderr("DISCORD_GUILD_ID is not a snowflake\n"); exit(2); }

    var rest = discord::RestClient { .. };
    discord::rest_init(rest, token);
    var bot = discord::client(rest, discord::INTENT_GUILDS);
    guard discord::fetch_application_id(bot) == discord::DiscordError.Ok else {
        print("could not read the application id (bad token?)");
        exit(1);
    }
    guard register_commands(bot, guild_id) else { exit(1); }
    let err = discord::connect(bot);
    guard err == discord::DiscordError.Ok else {
        print("connect failed: ", discord::error_name(err));
        exit(1);
    }
    discord::run_loop(bot, on_event);
}
