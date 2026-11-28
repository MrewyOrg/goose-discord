# Security policy

## Supported versions

goose-discord is pre-1.0. Security fixes land on `main` and in the latest release only.

| Version | Supported |
|---|---|
| latest `0.x` release / `main` | Yes |
| older releases | No |

## Reporting a vulnerability

Please **do not open a public issue**. Report privately through GitHub's
[private vulnerability reporting](https://github.com/MrewyOrg/goose-discord/security/advisories/new).
Include the affected version or commit, a reproduction, and the impact you expect.

You can expect an acknowledgement within 3 working days and a status update at
least weekly until the issue is resolved. We will credit you in the advisory
unless you ask us not to.

## Scope

In scope:

- The C shim (`csrc/`): memory safety, TLS certificate and hostname verification,
  handle lifetime races between threads, size limits on network input.
- Token handling: tokens leaking into logs, URLs, errors or outgoing headers.
- Parsing of Gateway and REST payloads (`src/events.goose`, `src/ws_client.goose`,
  generated models) that can crash, hang or exhaust memory on hostile input.
- Rate-limit handling that could get a bot's token or IP banned.

Out of scope: Discord's own API or infrastructure (report to
[Discord](https://discord.com/security)), and bugs in the Goose compiler itself
(report to [aardappel/goose](https://github.com/aardappel/goose)).

## Handling your bot token

Load tokens from the environment (`DISCORD_TOKEN`) or a secret store, never
from source control. If a token leaks, reset it immediately in the
[Developer Portal](https://discord.com/developers/applications).
