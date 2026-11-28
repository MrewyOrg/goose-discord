# Changelog

All notable changes are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html) (pre-1.0: minor versions may break).

## [Unreleased]

### Changed

- Linux is now a tested platform: the full suite passes on Ubuntu in CI alongside macOS.
- CI actions are pinned to commit SHAs (org policy) and kept current by Dependabot.

## [0.1.0] - 2026-11-28

### Added

- Gateway v10 client on a dedicated thread: TLS, zlib-stream, jittered heartbeats, zombie
  detection, Identify/Resume with `resume_gateway_url`, Invalid Session and close-code policy,
  outbound send limiter, identify pacer (`max_concurrency`, session-start quota, shard-group order),
  queue backpressure with resume-based recovery, up to 16 shards.
- `GatewayEvent` decoding for READY, RESUMED, MESSAGE_CREATE/UPDATE/DELETE, INTERACTION_CREATE,
  GUILD_CREATE, plus `Unknown`, `ShardClosed`, `CommandFailed` and `Shutdown`.
- REST v10 client with per-route buckets keyed by major parameters, learned bucket aliasing,
  50 req/s global window, interaction exemption, 429 retries, JSON and multipart bodies.
- 447 models and 250 endpoints generated from Discord's OpenAPI spec by `tools/codegen.py`.
- Slash command, component and interaction-response builders.
- C shim (OpenSSL, libcurl, zlib) with generation-checked handles and input size caps.
- Examples `ping_bot` and `slash_bot`; five test programs including a 100,000-frame soak test.

[Unreleased]: https://github.com/MrewyOrg/goose-discord/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/MrewyOrg/goose-discord/releases/tag/v0.1.0
