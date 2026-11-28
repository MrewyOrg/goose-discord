# Agent configuration

Instructions for coding agents (Claude Code, Codex, Copilot, Cursor and others).
The entry point is [`AGENTS.md`](../AGENTS.md) at the repository root; the
skills below hold the detail and load on demand.

| Skill | Use it for |
|---|---|
| [`goose-language`](skills/goose-language/SKILL.md) | Goose syntax, FFI shapes, lifetime and stack rules |
| [`build-and-test`](skills/build-and-test/SKILL.md) | Toolchain, `make` targets, what "verified" means |
| [`regenerate-api`](skills/regenerate-api/SKILL.md) | Updating the OpenAPI spec and `tools/codegen.py` |
| [`gateway-and-transport`](skills/gateway-and-transport/SKILL.md) | Gateway thread, queues and C shim invariants |
