# goose-discord documentation

| Guide | What's inside |
|---|---|
| [Getting started](getting-started.md) | Toolchain, first bot, slash commands, intents, configuration |
| [Architecture](architecture.md) | The two-thread split, queues, Gateway FSM, backpressure, memory model, C shim |
| [REST & rate limits](rest-and-rate-limits.md) | Request pipeline, buckets, 429s, multipart uploads, errors |
| [Generated API](codegen.md) | How `tools/codegen.py` turns the OpenAPI spec into models and endpoints |
| [Testing](testing.md) | The five test programs, the soak test, live checks |
| [API overview](api.md) | Public types and functions at a glance |

The locked design decisions live in [`HANDOFF.md`](../HANDOFF.md).
