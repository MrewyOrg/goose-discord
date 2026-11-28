---
name: regenerate-api
description: Update the Discord OpenAPI spec and regenerate the typed models and REST endpoints (tools/codegen.py). Use when Discord's API changes or codegen output is wrong.
---

# Regenerating models and endpoints

1. Replace `spec/openapi.json` with `specs/openapi.json` from
   <https://github.com/discord/discord-api-spec> (note the upstream commit in the PR).
2. `make codegen`, then `make check`. Output must be deterministic (CI runs
   `make check-codegen`, which fails on any diff).
3. Fix generator problems in `tools/codegen.py` only — pure Python 3 stdlib, no pip deps.

## Generator rules (locked design, see HANDOFF.md)

- Nullable unions (`type: [T, "null"]`, `oneOf: [null, X]`) unwrap to `X` with
  `has_<field>` (present with a value) and `<field>_is_null` (explicit null).
  `to_json` writes the value when `has_` is set, `null` when `_is_null` is set or
  a required nullable field has no value.
- Single-ref `allOf` + `enum` wrappers unwrap to the referenced type.
- Arrays, maps, inline objects, polymorphic `oneOf`/`anyOf` and cyclic edges
  (e.g. `ErrorDetails`) become raw JSON slices (`const u8[:]`), parsed lazily.
- Endpoints: one function per operation; route keys substitute the major
  parameters (`channel_id`, `guild_id`, `webhook_id`, `webhook_token`) and keep
  others as `{name}`; multipart-only operations call `request_multipart`.
- Identifiers colliding with Goose keywords get a trailing `_` (e.g. `type_`).
