// A minimal Gateway + REST bot: answers "!ping" with "Pong!".
//
//   cd examples && goose build ping_bot.goose && DISCORD_TOKEN=... ./ping_bot
//
// Needs the MESSAGE CONTENT privileged intent enabled for the application.

import std;
import os;
import discord from "..";

fn on_event(c: discord::Client&, e: discord::GatewayEvent) {
    match e {
        Ready r => print("ready as ", r.username, " (", r.user_id, "), ", r.guild_count, " guilds"),
        MessageCreate m => {
            if !m.author_bot && m.content == "!ping" {
                let res = discord::send_message(c, m.channel_id, "Pong!", m.id);
                if res.err != discord::DiscordError.Ok {
                    print("send failed: ", discord::error_name(res.err), " (HTTP ", res.status, ")");
                }
            } else if !m.author_bot && m.content == "!quit" {
                discord::shutdown(c);
            }
        },
        ShardClosed s => print("shard ", s.shard_id, " closed with ", s.code, if s.fatal { " (fatal)" } else { "" }),
        CommandFailed f => print("shard ", f.shard_id, ": ", f.reason),
        _ => {},
    }
}

fn main() {
    var token: u8[>..] = [];
    guard env("DISCORD_TOKEN", token) && token.len > 0 else {
        write_stderr("set DISCORD_TOKEN to the bot token\n");
        exit(2);
    }
    var rest = discord::RestClient { .. };
    discord::rest_init(rest, token);
    var bot = discord::client(rest, discord::INTENT_GUILDS | discord::INTENT_GUILD_MESSAGES
                                    | discord::INTENT_DIRECT_MESSAGES | discord::INTENT_MESSAGE_CONTENT);
    let err = discord::connect(bot);
    guard err == discord::DiscordError.Ok else {
        print("connect failed: ", discord::error_name(err));
        exit(1);
    }
    discord::run_loop(bot, on_event);
    print("bye after ", bot.events, " events");
}
