// goose-discord: a Discord API v10 library (Gateway + REST + slash
// interactions) for Goose. Public entry point of package `discord`.
//
//   import discord from "path/to/goose-discord";
//
// The modules below all declare `namespace discord;`, so everything is
// reached as discord::name. See README in HANDOFF.md for the architecture.

import std;
import os;
import json;
import src.types;
import src.native;
import src.ws_client;
import src.ratelimit;
import src.rest;
import src.gen_models;
import src.gen_endpoints;
import src.interactions;
import src.events;
import src.shard;
import src.gateway;
import src.client;

namespace discord;

let VERSION = "0.1.0";

// Known limitations (v0.1):
// - Connection setup (DNS, TCP, TLS) and native writes block the Gateway
//   worker, so with several shards one slow connect can delay the others'
//   heartbeats and command handling.
// - The WireFrame queue is bounded by count (qlimit 1024), not bytes; with
//   payloads up to the 32 MiB message cap a stalled handler can let it hold a
//   lot of memory. After 30 s without room a dispatch is not queued: its shard
//   resumes from the last queued sequence and Discord replays it.
// - Native size caps (32 MiB HTTP body, 64 MiB inflated message) assume the
//   default Goose data-stack reservation; a program built with a much smaller
//   --stack-reserve should lower them or expect an abort on huge responses.
// - Tested on macOS and Linux (CI); Windows is not supported (POSIX sockets and poll()).
