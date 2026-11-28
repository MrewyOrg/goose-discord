---
name: goose-language
description: Goose language syntax, FFI shapes and the lifetime/stack rules that trip up code in this repo. Read before writing or changing any .goose file.
---

# Goose language notes for goose-discord

Goose (github.com/aardappel/goose) is a heapless, stack-allocated language that
compiles to C. These notes were verified against the compiler sources and docs
while building this library; when in doubt, read `$GOOSE_ROOT/docs/reference.md`
(sections 4, 7, 8, 9, 12, 18, 22, 24) and `$GOOSE_ROOT/stdlib/*.goose`.

## Verified facts (checked against the Goose sources)
- **Package layout** (`src/packages.h:334`): entry is `<root>/discord.goose`; dir name irrelevant. Sidecar `discord.build` keys: `cmake_target`, `cmake_options`, `exclude`, `c_*`. Tests/examples are root files that declare `import discord from "..";` (pattern verified in `test/cli_paths.py`). Inside the package, `import src.types;` resolves from the package root.
- **CMake** (`test/packages/pkgs/cmk`): `cmake_minimum_required(3.20)`, `add_library(discord_net STATIC csrc/discord_net.c)`; compiler wraps it, adds `goose.h` include dir, builds PIC + a JIT shared lib. Link `OpenSSL::SSL OpenSSL::Crypto CURL::libcurl ZLIB::ZLIB Threads::Threads`.
- **FFI** (`reference.md §24`, `goose.h`): `extern fn name(...) -> T = "c_sym";` top-level, non-generic. Crosses: scalars, bool, flat fixed values, `T&`, `T[:]` as `{data,len}`, `u8[>..]&` as `gs_rref` (`gs_bld_append`). Result: one scalar or nothing. `goose.h` defines only `gs_stack/gs_rhdr/gs_rref/gs_bld_append` → define `sl_u8`, `sl_i32` ourselves. Note `gs_bld_append` has no capacity check: C must append ≤ what it read (read into a local buffer, then append).
- **Structs**: packed; ordinary struct ≤1 resizable field, last. `root struct` for multi-buffer owners (local/global only, passed `Client&`, never to workers). Variable-class fields (`u8[]`) allowed anywhere; flat ⇒ `WireFrame { shard_id: u16, kind: u8, data: u8[] }` crosses `qput`/`qget<WireFrame>()` (as `Row` in `samples/23_mandelbrot_threads.goose`).
- **Enums**: `enum E { A { x: i64 }, B }`, literal `E.A { x: 1 }`; `match e { A a => …, B => …, }`; variable mode `E..` required if any payload is variable-size; `&v` binding only in variable mode. `GatewayEvent` will hold only scalars + `const u8[:]` (fixed mode OK).
- **Function values**: `fn run<F: fn(Client&, GatewayEvent)>(c: Client&) { F(c, ev); }`, called `run(client, handler)` / forwarded `tick(client, F)`; trailing-block form `foo(x) { a, b => … }`. Cannot be stored.
- **Results/errors**: multiple returns `-> T, DiscordError`; `let a, err = f();`. `guard c else { … }`.
- **Threads**: `thread_fn gateway_loop(cfg: GatewayConfig)`, `thread_spawn(gateway_loop, cfg) -> i64`, `thread_wait`, `qput(v) -> bool`, `qget<T>()`, `qget<T>(ms) -> T, bool`, `qpoll<T>() -> T, bool`, `qlimit<T>(n)`. Worker args and non-`let` globals it touches must be flat ⇒ `GatewayConfig` uses `u8[..512]`/`u8[..128]` fixed strings. Threads need `goose build`.
- **Memory**: one live resizable per data stack, freed at scope exit ⇒ per-tick helper functions (HANDOFF invariant). Non-fixed values never implicitly copied (`copy(x)`).
- **Stdlib**: `os`: `random_bytes(out: u8[:]) -> bool`, `clock_ns()`, `time_ns()`, `sleep_ms(i64)`, `env(name, out) -> bool`, `write_stderr`. `std`: `parse_int/parse_uint(s, base=10) -> v, bool`, `parse_flt -> f64, bool`, `format_int(out, v, base, width, padc)`, `find(xs, sub) -> i64`, `starts_with`, `ends_with`, `trim`, `split_once(s, sep) -> a, b, bool`, `each_split`, `compare`, `hash(u8[:])`. `base64::encode(out, src)`, `base64::decode(out, src) -> bool`. `binary::u16be/u64be(data, at)`. `json::`: `parse(text, doc: Node[>..]&, decoded: u8[>..]&) -> Node?, u8[>..]`, `member(n, key) -> Node?`, `each(n) { c => … }`, `as_i64/as_f64/as_bool/as_string -> v, bool`; `Reader`: `reader(text)`, `peek`, `each_member(r) { key => … }`, `each_element(r) { … }`, `read_string(r, scratch)`, `read_int`, `read_number`, `read_bool`, `skip`, `finish`; writers `format_key/format_string/format_int/format_bool/format_number`. Raw-JSON slice capture: `let s = r.pos-after-peek; skip(r); r.text[s..r.pos]`. Null: `peek(r) == 'n'` then `skip(r)`.


## More syntax (verified in docs/reference.md)
- `let` immutable binding, `var` mutable; `const x = e` read-only contents. Globals: `let NAME = 16;` named constant (adapts to int types). `type Alias = T;`.
- Integer arithmetic at operand width, no promotion. Literals adapt. Narrowing / sign change needs `x as T` (checked in debug) or `x as! T` (unchecked). Int->float implicit; float->int via cast. `u64` vs signed comparison requires cast unless literal/.len.
- Arrays: `T[k]` fixed, `T[]` variable frozen, `T[..k]` inline limited cap k (fixed-size, flat), `T[>..]` grow-only builder, `T[>..<]` grow-shrink. Members: `.len .cap .push(v) .append(src) .pop() .pop_n(n) .resize(n, v) .resize(n) .clear()`. Slicing `a[x..y]`, `a[^2..]`. Strings are `u8` arrays; literals are `const u8[:]`. `format(out, a, b, ...)`, `str(a, ...) -> u8[>..]`, `print(...)`.
- Only ONE live resizable array per data stack; compiler assigns stacks; a slice of a `T[>..]` cannot survive a `clear` while still used. Non-fixed values are never implicitly copied: use `copy(x)`.
- Structs: `struct S { a: i32, b: u8[..64] = "", c: bool = false }`; literal `S { a: 1, .. }` (rest default) or positional. Ordinary struct: at most one resizable field, and it must be last. `root struct R { a: u8[>..] = [], b: i64[>..] = [], n: i64 = 0 }` — only as local/global, passed `R&`, cannot be passed to thread_fn.
- References: `T&` (no null), `T?` optional (narrow with `if o {}`/`guard o else {}`), rebind with `.=`. Param `x: T&` binds an lvalue without `&`.
- Control: `if/else` expression, `match`, `guard c else { return; }`, `defer`, `for i in n`, `for i in a..b`, `for x in xs`, `for &x in xs`, `for x, i in xs`, `while`, `loop`, `block { break v; }`. Statements end in `;` except after `}`.
- Functions: `fn f(a: i64, b: const u8[:]) -> i64, bool { return 1, true; }`; `let v, ok = f(...)`. Default params `x: i64 = 0`. Overloading by param types. UFCS `x.f(a)`. Nested fns read enclosing locals. Recursion must be `recursive fn` with full signatures; no non-fixed locals live across the recursive call.
- Function values (compile-time only): `fn each<F>(xs: i64[:]) { F(x); }`; `fn run<F: fn(Client&, Ev)>(c: Client&)` called `run(c, my_handler)`; trailing block `each(xs) { v => print(v); };`. A block's `return` returns from the enclosing named fn.
- Namespaces: `namespace discord;` at the top of each package file, BEFORE declarations, after imports is fine (std's own files put `namespace x;` then `import std;`). Other files call `discord::f(...)`, types `discord::Client`, variants `discord::GatewayEvent.Ready { ... }`. UFCS looks in the receiver type's namespace.
- Integer `match` arms: literals, named constants, ranges `a..b`, lists `1, 2 =>`, `_` required.
- `assert(c)`, `abort("msg")`, `exit(code)`.
- Imports: inside the package `import src.types;` (resolves from package root). stdlib: `import std; import os; import json; import base64; import binary;`.
- Tests/examples are root programs: `import discord from "..";` plus `fn main() { ... }`. Build with `$GOOSE build tests/test_x.goose` (creates `tests/test_x` executable) and run it. `goose check file.goose` typechecks only. Threads only work with `goose build`.
- C side (`csrc/discord_net.c`): `#include "goose.h"` (on include path automatically), define `typedef struct { uint8_t *data; int64_t len; } sl_u8;` and `typedef struct { int32_t *data; int64_t len; } sl_i32;`. Goose `const u8[:]`/`u8[:]` -> `sl_u8` by value; `i32[:]` -> `sl_i32`; `u8[>..]&` -> `gs_rref` with `gs_bld_append(out, ptr, n)` (no capacity check, fine for bounded appends); `bool` -> `bool` (stdbool, 1 byte); `u16` -> `uint16_t`; `i32` -> `int32_t`; `i64` -> `int64_t`.
- Reference sources to consult when unsure: `$GOOSE_ROOT/docs/reference.md`, `docs/stdlib.md`, `stdlib/*.goose`, `samples/*.goose`.

## Lifetime rules learned while building (IMPORTANT)
- A string view returned by `json::read_string(r, scratch)` is rooted at BOTH the reader `r` and `scratch`. Consequences:
  - Never return slices read from a Reader that is a LOCAL of the returning function (`var r = json::reader(text); ... return info;` fails: "returning a reference rooted in r"). Instead take `r: json::Reader&` (and `scratch: u8[>..]&`) as parameters and fill an `out: T&` parameter; the caller owns reader + scratch for as long as the values are used.
  - Do NOT re-bind a local slice variable (`var s: const u8[:] = ""; ... s = json::read_string(r, scratch);` fails: "re-binding ... rooted at a different scope depth"). Assign into a STRUCT FIELD instead (`f.name = json::read_string(r, scratch);` where `f` is a local struct or a `T&` param) — that is accepted.
  - To pass a single slice out, wrap it in a struct and pass the struct by reference; a `const u8[:]&` parameter is NOT writable.
- A growable array going into a `u8[]` field of a struct literal needs `copy(buf)` (`qput(WireFrame { shard_id: 0, kind: 0, data: copy(buf) })`); a slice goes in directly (`payload: payload`) and `copy(slice)` is an error.
- Recursion (a function calling itself even through a json::each_member block) requires `recursive fn` and is restrictive; prefer explicit non-recursive helpers.
- Working examples in this repo to imitate: src/events.goose (Reader-based decoding into EvFields), src/interactions.goose (parse_interaction(r, scratch, info&) -> bool).
