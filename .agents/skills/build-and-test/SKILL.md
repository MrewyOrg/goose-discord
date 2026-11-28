---
name: build-and-test
description: How to build, test and verify goose-discord changes (Goose compiler setup, make targets, what CI checks). Use before claiming any change works.
---

# Build and test goose-discord

## Toolchain

- Goose compiler built from `aardappel/goose` at the commit pinned in
  `.github/workflows/ci.yml` (`GOOSE_REF`). Export `GOOSE=/path/to/goose/build/goose`
  and `GOOSE_ROOT=/path/to/goose` (used for `goose.h` when compiling the C shim alone).
- CMake ≥ 3.20, a C11 compiler, OpenSSL 3+, libcurl, zlib, Python 3.10+ (stdlib only; `uvx ruff check tools` for lint).
  macOS: `brew install openssl cmake`; Debian/Ubuntu: `libssl-dev libcurl4-openssl-dev zlib1g-dev cmake`.

## Commands

| Command | What it does |
|---|---|
| `make check` | Everything CI runs: `cc`, `check-codegen`, `test`, `examples` |
| `make test` | `goose build` + run each `tests/test_*.goose` (threads need `goose build`, never `goose run`) |
| `make test_gateway` | One test |
| `make examples` | Compile-check `examples/*.goose` |
| `make cc` | Compile `csrc/discord_net.c` alone with `-Wall -Wextra -Werror` |
| `make codegen` / `make check-codegen` | Regenerate / verify `src/gen_*.goose` |

Tests are root programs that `import discord from "..";`; the first build of a
session prints `building the package discord's C with CMake`.

## Rules

- A change is verified only when `make check` passes. Report failures with output.
- `tests/test_soak.goose` asserts flat RSS over 100,000 frames: if it fails, look
  for allocations that escape a per-tick function frame (see `goose-language`).
- Never hand-edit `src/gen_*.goose`; change `tools/codegen.py` and regenerate.
- No test talks to Discord. A manual live check with a deliberately invalid token
  (expect HTTP 401 and Gateway close 4004) is documented in `docs/testing.md`.
