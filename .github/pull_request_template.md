## Summary

<!-- What changes and why. Link the issue: "Fixes #123". -->

## Type

- [ ] Bug fix
- [ ] Feature
- [ ] Discord API / codegen update
- [ ] Docs / CI / tooling
- [ ] Breaking change (describe the migration below)

## Checklist

- [ ] `make check` passes locally (C warnings, codegen drift, all tests, examples)
- [ ] New behaviour is covered by a test in `tests/` (FSM changes in `test_gateway`)
- [ ] `src/gen_*.goose` changed only through `tools/codegen.py`
- [ ] Docs updated (`README.md`, `docs/`, `CHANGELOG.md` under *Unreleased*)
- [ ] No tokens, ids or personal data in code, tests or fixtures

## Notes for reviewers

<!-- Risky areas, follow-ups, anything verified manually (e.g. against a test guild). -->
