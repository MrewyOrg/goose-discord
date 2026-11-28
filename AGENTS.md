# AGENTS.md

goose-discord is a Discord API v10 library (Gateway + REST + slash interactions)
for the [Goose](https://github.com/aardappel/goose) language, with a small C
shim for TLS, HTTP and zlib. Read `HANDOFF.md` for the locked design and
`docs/architecture.md` for how it fits together.

## Layout

- `discord.goose`: package entry (`namespace discord`), imports every module.
- `src/`: modules imported as `src.<name>` (types, native bindings, ws_client,
  ratelimit, rest, gateway, shard, events, interactions, client, generated models/endpoints).
- `csrc/`: the C shim (`discord_net.{h,c}`), built through `CMakeLists.txt` (`cmake_target = "discord_net"`).
- `tools/codegen.py`: OpenAPI → `src/gen_models.goose`, `src/gen_endpoints.goose`.
- `tests/`, `examples/`: root programs that `import discord from "..";`.

## Working rules

- Verify with `make check` (needs `GOOSE` and `GOOSE_ROOT`; see
  `.agents/skills/build-and-test`). Say so explicitly if you could not run it.
- Before editing `.goose` files read `.agents/skills/goose-language/SKILL.md`;
  most compile errors come from slice lifetimes and the one-growable-per-stack rule.
- Gateway/C changes: follow `.agents/skills/gateway-and-transport/SKILL.md`.
- Never hand-edit `src/gen_*.goose` (see `.agents/skills/regenerate-api`).
- Errors are explicit return values (`DiscordError`, result structs); no hidden
  exceptions, no runtime function pointers (callbacks are compile-time `<F>` values).
- Keep the design decisions in `HANDOFF.md` unless the maintainers agree otherwise.
- Don't commit secrets; bot tokens come from `DISCORD_TOKEN` at runtime only.
- Conventional Commits for commit messages (`feat:`, `fix:`, `docs:`, `test:`, `ci:`, `refactor:`).
