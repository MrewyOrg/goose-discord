# REST and rate limits

All REST traffic runs on the main thread through `RestClient` (`src/rest.goose`),
which wraps libcurl and the rate limiter (`src/ratelimit.goose`).

## Request pipeline

```mermaid
flowchart TD
    A["endpoint fn, e.g. create_message(rest, channel_id, body, out)"] --> B["route_key = METHOD + template<br/>major params substituted"]
    B --> C{"rl_wait_ms"}
    C -- "> 0 and within budget (60 s)" --> D["sleep"] --> C
    C -- "> budget" --> X["RestResult { err: RateLimited }"]
    C -- "0" --> E["rl_on_send (global window, bucket debit)"]
    E --> F["attempt(): URL, headers, dn_http_request<br/>(own function frame)"]
    F --> G["rl_on_response: parse X-RateLimit-* from the final header block"]
    G --> H{"status"}
    H -- "429 and retries < 3" --> C
    H -- "2xx" --> OK["RestResult { err: Ok }"]
    H -- "other" --> ERR["RestResult { err: Unauthorized / Forbidden / NotFound / HttpStatus / Network }"]
```

Every request sends `Authorization: Bot <token>` and
`User-Agent: DiscordBot (https://github.com/MrewyOrg/goose-discord, 0.1.0)`.
The token is cut at the first space or control character, so it can never inject headers.

## Buckets

```mermaid
flowchart LR
    R1["POST /channels/1/messages"] --> A1["route entry"]
    R2["PATCH /channels/1/messages/{message_id}"] --> A2["route entry"]
    A1 -- "X-RateLimit-Bucket: abc" --> B1["bucket entry<br/>hash(abc + channels/1)"]
    A2 -- "X-RateLimit-Bucket: abc" --> B1
    R3["POST /channels/2/messages"] --> A3["route entry"] -- "abc" --> B2["bucket entry<br/>hash(abc + channels/2)"]
```

- Route keys keep the **major parameter** (`channel_id`, `guild_id`, `webhook_id` + token)
  and template the rest, so different channels never share a counter, while different
  message ids in one channel do.
- Once Discord reports `X-RateLimit-Bucket`, routes that share it share one counter per major resource.
- Deadlines prefer `X-RateLimit-Reset-After` (relative, immune to clock skew), converted to the
  monotonic clock; `X-RateLimit-Reset` is used only when it is absent.
- The table holds 256 entries with LRU eviction that prefers entries whose limits have expired;
  routes keep a copy of their bucket's state in case the bucket entry is evicted.

## Global limit and 429s

- A sliding window allows 50 requests per second bot-wide; a global 429 blocks every route
  until `retry_after`.
- **Interaction callbacks** (`/interactions/…`) and interaction-token webhooks are exempt from
  the bot-wide limit, as Discord specifies.
- `X-RateLimit-Scope: shared` 429s wait out `retry_after` on that route without charging the bucket.
- 429s are retried up to `max_retries` (3) within `max_wait_ms` (60 s).

## Multipart uploads

```goose
let files: discord::MultipartFile[1] = [discord::MultipartFile {
    filename: "report.txt", content_type: "text/plain", data: report,
}];
var out: u8[>..] = [];
let res = discord::request_multipart(rest, "POST", route_key, path, payload_json, files, out);
```

Each request gets a random boundary that is checked against every part. The three endpoints whose
spec allows only multipart (attachment upload, sticker creation, invite target users) are generated
with multipart signatures.

## Size limits

Response bodies are capped at 32 MiB and headers at 256 KiB; an oversized response fails with a
`Network` error and no partial body.
