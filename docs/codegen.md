# Generated models and endpoints

`tools/codegen.py` (pure Python 3, no dependencies) reads Discord's official
[OpenAPI 3.1 description](https://github.com/discord/discord-api-spec) in `spec/openapi.json`
and writes two Goose modules. **Never edit them by hand.**

```mermaid
flowchart LR
    S["spec/openapi.json<br/>157 paths · 542 schemas"] --> P["tools/codegen.py"]
    P --> M["src/gen_models.goose<br/>447 structs + constants<br/>from_json / parse_* / to_json"]
    P --> E["src/gen_endpoints.goose<br/>250 typed endpoint functions"]
    M --> APP["your code"]
    E --> REST["src/rest.goose request / request_multipart"]
```

```bash
make codegen        # regenerate
make check-codegen  # CI: fail if the committed files differ
```

The output is deterministic; CI regenerates twice and compares.

## Models

| OpenAPI shape | Goose |
|---|---|
| `string` | `const u8[:]` (view into the parsed text) |
| snowflake (`format: snowflake`) | `Snowflake { id: u64 }` |
| `integer` / `number` / `boolean` | `i64` / `f64` / `bool` |
| `$ref` to an object | embedded struct (by value) |
| arrays, maps, inline objects, polymorphic `oneOf`/`anyOf`, cycles (`ErrorDetails`) | raw JSON slice `const u8[:]`, parse it when needed |
| scalar `oneOf` enums | named constants, e.g. `MESSAGE_TYPE_DEFAULT` |
| optional field | extra `has_<field>: bool` |
| nullable field | extra `<field>_is_null: bool` (explicit `null` vs missing vs value) |

Identifiers that are Goose keywords get a trailing underscore (`type` → `type_`).

```goose
var scratch: u8[>..] = [];
let user, ok = discord::parse_user_response(body, scratch);
if ok && user.has_global_name { print(user.global_name); }

var out: u8[>..] = [];
discord::to_json(out, user);   // writes `null` for explicit nulls, omits missing optionals
```

String fields are views into `body` (or `scratch` for escaped strings): keep both alive while you use the model.

## Endpoints

One function per operation, named after its `operationId` in snake case:

```goose
// POST /channels/{channel_id}/messages
fn create_message(c: RestClient&, channel_id: Snowflake, body: const u8[:], out: u8[>..]&) -> RestResult
```

- Snowflake path parameters take `Snowflake`; other path parameters are percent-encoded.
- Operations with query parameters take a pre-encoded `query` (`"limit=50&before=..."`).
- Operations with a body take JSON `body`; multipart-only operations take `payload_json` and `files`.
- The response body is appended to `out`.

## Updating the spec

1. Copy the new `specs/openapi.json` from `discord/discord-api-spec` into `spec/openapi.json`.
2. `make codegen && make check`, then fix any generator issue in `tools/codegen.py`.
3. Note the upstream commit and API changes in `CHANGELOG.md`.
