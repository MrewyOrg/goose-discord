# Contributing to goose-discord

Thanks for helping! By participating you agree to the [Code of Conduct](CODE_OF_CONDUCT.md).

## Development setup

1. Build the Goose compiler at the commit pinned in [`ci.yml`](workflows/ci.yml) (`GOOSE_REF`):

   ```bash
   git clone https://github.com/aardappel/goose && cd goose
   git checkout <GOOSE_REF>
   cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build --parallel
   ```

2. Install CMake ≥ 3.20, OpenSSL 3+, libcurl, zlib and Python 3.
3. Point the Makefile at the compiler and run the full check:

   ```bash
   export GOOSE=/path/to/goose/build/goose GOOSE_ROOT=/path/to/goose
   make check
   ```

## Making changes

- Read [`AGENTS.md`](../AGENTS.md) and the skills in [`.agents/skills`](../.agents/skills):
  they document the Goose lifetime rules and the Gateway/C invariants the tests enforce.
- Keep the locked design decisions in [`HANDOFF.md`](../HANDOFF.md) unless an issue agrees on a change.
- Add or update tests. Protocol behaviour belongs in the pure `gateway_step` FSM and
  `tests/test_gateway.goose`; rate-limit behaviour in `tests/test_ratelimit.goose`.
- Don't hand-edit `src/gen_*.goose`: change `tools/codegen.py` and run `make codegen`.
- Update `CHANGELOG.md` under **Unreleased**.

## Commits and pull requests

- Use [Conventional Commits](https://www.conventionalcommits.org/): `feat:`, `fix:`, `docs:`, `test:`, `ci:`, `refactor:`, `chore:`.
- One logical change per PR; fill in the PR template checklist.
- CI must be green (macOS + Linux tests, codegen drift, lint, CodeQL).

## Licensing

Contributions are accepted under the [Apache License 2.0](../LICENSE). By opening
a pull request you confirm you have the right to submit the work under it.
