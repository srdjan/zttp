# User Guide

zttp runs TypeScript HTTP handlers from a single Zig
binary. The language surface is intentionally restricted so the compiler can
prove handler properties before and during local development.

## Install

Install a release build:

```bash
curl -fsSL https://raw.githubusercontent.com/srdjan/zttp/main/install.sh | sh
zttp --help
```

Build from source with Zig `0.17.1`:

```bash
git clone https://github.com/srdjan/zttp.git
cd zttp
zig build -Doptimize=fast
./zig-out/bin/zttp --help
```

## First Project

```bash
zttp init my-app
cd my-app
zttp dev
```

The scaffold writes `zttp.json`, `src/handler.ts`,
starter tests, and the files for [your own coding agent](#your-own-coding-agent). `zttp dev` reads the project config, starts the local server,
watches the handler, and prints a proof card on every save.

Run tests and build a local deploy artifact:

```bash
zttp test
zttp deploy
./.zttp/deploy/my-app
```

`deploy` verifies the handler, emits a self-contained binary, writes
`.zttp/proofs.jsonl`, and signs a proof receipt unless `--no-attest` is
passed.

For a one-file experiment:

```bash
zttp serve -e "function handler(req: Request): Response { return Response.json({ ok: true }); }"
zttp serve examples/handler/handler.ts -p 3000
```

## Your Own Coding Agent

`zttp init` writes three files for a coding agent that is not `zttp expert`:

| File | Purpose |
|---|---|
| `AGENTS.md` | The instructions: run `zttp check` after each edit, keep the `Proof` type, and avoid the forms that the profile refuses. |
| `CLAUDE.md` | One line that makes Claude Code read `AGENTS.md`. |
| `.claude/settings.json` | A Claude Code hook that runs `zttp check` after each edit. |

Start your agent in the project directory, so that it finds these files. Claude Code asks
you to trust the directory before it runs the hook. The hook gives each error to the agent.
It also reports a `zttp` that is not on `PATH`. An agent with no hook reads the same
instruction in `AGENTS.md`, and then the check depends on the agent.

The hook runs after the write, so a refused draft can stay on disk. `zttp expert` refuses
the draft before the write. In both cases `zttp build` and `zttp deploy` refuse a handler
that has an error.

An agent can also change `zttp.json`, the `Proof` type, or the hook. Review those files in
the diff. To add the files to an existing project, run `zttp init` with a new name in a
different directory and copy them.

## Handler Shape

A handler is a function named `handler` that receives a request and returns a
`Response`.

```ts
function handler(req: Request): Response {
    if (req.path === "/health") {
        return Response.json({ ok: true });
    }
    return Response.text("Not Found", { status: 404 });
}
```

Request fields used by examples:

| Field | Meaning |
|---|---|
| `req.method` | HTTP method, for example `GET` or `POST`. |
| `req.url` | Raw URL path and query as received by the server. |
| `req.path` | Path without query string. |
| `req.query` | Query values by name. Each value is `string \| undefined`. |
| `req.headers` | Header values by lowercase name. Each value is `string \| undefined`. |
| `req.body` | Decoded request body, typed `string \| undefined`: the runtime writes `undefined` when the request carries none, so narrow it (`req.body ?? ""`) before passing it where a `string` is wanted. `Content-Length` and HTTP/1.1 chunked request bodies are accepted. |
| `req.params` | Route parameters, when a router has assigned them. |

Each value in `req.query` is a string. To get a number, decode the query with
`decodeQuery` from `zttp:decode`. Each name in `req.headers` is lowercase, and
`req.headers.get()` accepts a name in any case. The runtime does not store a
request header that has the name of a method of `req.headers`: `get`, `set`,
`append`, `has`, or `delete`.

Response helpers:

```ts
Response.text("ok");
Response.json({ ok: true }, { status: 201 });
Response.html("<h1>Hello</h1>");
```

`Response.text`, `Response.json`, `Response.html`, and `Response.rawJson` take an optional init record as the second argument.
The init supports `status` and `headers`, and `status` is a number.
The check refuses every other init member with ZTS203.
The check also refuses an init that is not a record, such as `Response.text("x", 404)`, and a `status` that is not a number.

`headers` is a record of required `string` members:

```ts
Response.json({ ok: true }, { headers: { "access-control-allow-origin": "https://app.example.com" } });

const noStore = { headers: { "cache-control": "no-store" } };
Response.text("a", noStore);
```

A header name with a hyphen needs a quoted key, and a type annotation cannot hold a quoted key.
Write the init as an object literal, or bind it to a `const` without a type annotation.
The check refuses, with ZTS203, a `headers` value whose names it cannot see, such as a `Dict`, and an optional or non-string member.
It also refuses a name that is not an HTTP token, two names that differ only in case, a value that holds CR, LF, or NUL, and a reserved name.
The reserved names are `content-type`, `content-length`, `connection`, `transfer-encoding`, `keep-alive`, `upgrade`, `te`, `trailer`, and every name that starts with `proxy-`, `zttp-`, or `x-zttp-`.
The helper sets the content type.
The result of `cors()` from `zttp:http` has the type `object`, so it cannot be a `headers` value.

The flow analysis treats a header value as response content.
A secret in a header gets ZTS400, and a credential gets ZTS401.
A value can carry more members than its declared type shows.
At run time the helper refuses a reserved or invalid header that reaches it this way, and the request answers 500.
`Response.redirect` takes a URL and an optional status number, and it takes no init record.
The check refuses `Response.redirect(url, { status: 301 })` with ZTS203.

## Routing

Small handlers can branch directly:

```ts
function handler(req: Request): Response {
    if (req.method === "GET" && req.path === "/todos") {
        return Response.json({ items: [] });
    }
    if (req.method === "POST" && req.path === "/todos") {
        const body = requestJson(req);
        if (!body.ok) {
            return Response.text("Bad Request", { status: 400 });
        }
        return Response.json({ created: true }, { status: 201 });
    }
    return Response.text("Not Found", { status: 404 });
}
```

A handler with no `Proof<T, P>` must prove the full default profile. A handler
that calls a virtual module does not hold `pure`, so the examples that import a
module declare the properties they hold. `zttp check`, `zttp test`, and
`zttp deploy` apply the same rule.
A deploy also requires some properties that a `Proof` can leave out. When the check card has
a `Deploy` line, the deploy refuses the handler. See [Deploy And Verify](#deploy-and-verify).

Use `zttp:router` when you need path parameters:

```ts
import { routerMatch } from "zttp:router";

function getUser(req: Request): Response {
    return Response.json({ id: req.params.id });
}

const routes = { "GET /users/:id": getUser };

function handler(req: Request): Proof<Response, "state_isolated" | "no_secret_leakage" | "injection_safe"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        req.params = found.params;
        return found.handler(req);
    }
    return Response.text("Not Found", { status: 404 });
}
```

## JSON And Validation

Use `parseJson` and `stringifyJson` from `zttp:json`, and `Response.json`, for basic
JSON. Both functions return a `Result`. Use `zttp:validate` or `zttp:decode` when
the handler needs schema-backed
validation.

```ts
import { schemaCompile, validateJson } from "zttp:validate";

schemaCompile("todo", '{"type":"object","required":["title"]}');

function handler(req: Request): Proof<Response, "state_isolated" | "no_secret_leakage" | "injection_safe"> {
    const parsed = validateJson("todo", req.body ?? "");
    if (!parsed.ok) {
        return Response.json({ error: "invalid body" }, { status: 400 });
    }
    return Response.json(parsed.value, { status: 201 });
}
```

Result-producing virtual-module calls must be checked before `.value` access.
Bind each call to a `const` and check it with `if (!parsed.ok)` or
`if (parsed.ok)`. Pass `parsed.value`, not `parsed`. The verifier refuses
`match`, `=== true`, and `isOk()` on a Result.
Optional-producing calls must be narrowed before use. The verifier enforces both
patterns.

A value whose type may be `undefined` must be checked before a field read, index
read, spread, or `for...of`. An index read `xs[0]` is `T | undefined`: bind it to a
`const`, then check `=== undefined`. The verifier refuses the unchecked read as
ZTS309.

Read a request body with a schema. `decodeJson` takes a schema name and the text:

```ts
import { decodeJson } from "zttp:decode";

function handler(req: Request): Proof<Response, "state_isolated" | "no_secret_leakage" | "injection_safe"> {
    const parsed = decodeJson("todo", req.body ?? "");
    if (!parsed.ok) {
        return Response.json({ error: "invalid body" }, { status: 400 });
    }
    const todo = parsed.value;
    return Response.json({ title: todo.title });
}
```

The `.value` of `requestJson`, `parseJson`, and `parseJsonBytes` is a JSON value.
A field read on it, such as `v.name`, is refused as ZTS201. To read without a
schema, check `isDict(v)`, then call `dictGet(v, "name")` from `zttp:collections`.
A Dict member or index read is also ZTS201: use `dictGet`. The same applies to a
fetch response: pass `.text()` to `decodeJson` when its fields matter. A read on a
`.json()` value, on `req.params`, and on a `T | null` value is not checked.

`req.query.page` and `req.headers["x-tenant"]` are `string | undefined`, because the
client decides which names it sends. Compare the value with `undefined`, or write
`?? "none"`, before you use it as a string. Header names are lowercase, so
`req.headers["X-Tenant"]` is refused as ZTS201.

## Buffered SSE

Use `sseEvents(body, bounds)` from `zttp:sse` to frame a buffered event stream.
Set positive `maxBodyBytes`, `maxBlockBytes`, and `maxEvents` bounds.
The success arm contains an array of `{ event, data, id }` records.
The error arm contains a `tag` and byte `offset`.
The `unterminated_event` tag means that the body ends inside an event block.
Check `ok` before reading the events.
The framer is pure and does not read from a socket.

## TypeScript Source Profile

zts supports a practical server-side TypeScript subset and rejects constructs that
weaken analysis. Commonly rejected constructs include `var`, `while`, `class`,
`try/catch`, implicit globals, and unsupported module forms.

Handler files use `.ts`. `.js`, `.jsx`, `.tsx`, and unknown file extensions
are refused with ZTS052. Inline `-e` snippets remain virtual source and do not
claim a file extension.

Use:

- `const` by default, `let` only when reassigned.
- `for...of` loops.
- `if`/`else` and `match` for branching.
- Explicit Result and optional checks.
- Ambient `Proof<T, P>` and `Effects<T, R>` annotations with no import.
- A module-level `function` for each named function. Write an arrow only as a
  direct call argument, such as `xs.map((x: number): number => x + 1)`, and
  keep each function declaration at module level (ZTS071, ZTS072).
- Top-level declarations only. The one top-level statement is a bare
  registration call such as `schemaCompile(...)` with literal arguments. A
  top-level initializer must be pure: it cannot read the clock, random, or
  `env`, and it cannot pass a callback (ZTS074, ZTS630).
- A new name for each binding: a parameter is never reassigned, and a local
  name never reuses the name of an enclosing scope or an import (ZTS068,
  ZTS069).
- `Math.pow(a, b)` and arithmetic, not `**` or bitwise operators, and an
  explicit `type` declaration, not `Partial`, `Pick`, or `Omit`.

### Match Patterns

Import `match` from `zttp:core`. A `.with(pattern, callback)` arm accepts
a literal, a fixed record or array pattern, or a subject type descriptor.
The callback receives the narrowed subject.

```ts
import { match } from "zttp:core";

type Command =
    | { kind: "echo"; text: string }
    | { kind: "ping" };

function run(command: Command): string {
    return match(command)
        .with({ kind: "echo" }, (selected) => selected.text)
        .with({ kind: "ping" }, () => "pong")
        .exhaustive();
}
```

The subject descriptors are `P.boolean`, `P.number`, `P.string`, `P.array`,
`P.Dict` and `P.Bytes`. Import `P` from the same module. Use `P.present`
to test that a record field has a value other than `undefined`, and `P.any`
to match any element in a fixed-length array pattern.

Use `.exhaustive()` when the arms cover the type, and `.otherwise(callback)`
for remaining values. Only the selected callback runs. ZTS603 names an
uncovered case. ZTS216 reports an unreachable arm or fallback.

### `null`

`null` is data, not an absence sentinel. It is admitted only where the declared
type names it, so `const x: string | null = null;` is accepted and
`const x: string | undefined = null;` is not. `undefined` remains the absence
sentinel and the representation of an omitted optional field.

Because `??` and `?.` test both values alike, they are refused (ZTS624) on an
operand whose static type admits `null`, and on a generic parameter or
`unknown`, where a later instantiation could admit it. Compare explicitly with
`=== null` or `=== undefined`, or take the value apart with `match`. On a
concrete type without `null` both operators keep their single meaning and stay
the idiomatic spelling of it.

A recursive type alias must be contractive: every cycle passes through a
record, tuple, array, or `Dict`. `type JsonValue = null | boolean |
number | string | readonly JsonValue[]` is admitted; `type Loop = Loop`
and `type U = number | U` are refused (ZTS212), because a union edge does
not guard recursion. The check reports the declaration, also when nothing
uses the alias.

### Author-Declared Proofs

```ts
type Safe<T> = Proof<T, "deterministic" | "state_isolated">;

function handler(req: Request): Safe<Response> {
    return Response.json({ ok: true });
}
```

References:

- [TypeScript](typescript.md)
- [Feature Detection](feature-detection.md)
- [Restrictions to Proofs](restrictions-to-proofs.md)
- [Caller Authentication](verification.md#caller-authentication)
- [Canonicalize And Normalize](cli.md#canonicalize-and-normalize)
- [Sound Mode](typescript.md#sound-mode)

## HTML Rendering

Use `h` and `renderToString` to build HTML without JSX.

```ts
function handler(req: Request): Response {
    const page = h("h1", {}, "Hello");
    return Response.html(renderToString(page));
}
```

The first argument of `h` is a tag name or a component function. The second is a
record of attributes, or `null`. Each other argument is a child. The check refuses
`h("p", "text")` with ZTS203: write `h("p", {}, "text")`.

The result of `h` is an HTML node, not text. Pass a node to `h` as a child, or to
`renderToString`. The check refuses a node as a `string`, for example
`Response.html(page)`, with ZTS203.

## Virtual Modules

Virtual modules are native Zig APIs exposed through `import { ... } from
"zttp:*"`. The current module list and runtime requirements are in
[Virtual Modules](virtual-modules/README.md).

Common runtime flags:

| Need | Flag |
|---|---|
| SQLite queries | `--sqlite <file>` (WAL journal; concurrent writers wait up to 5 seconds for the lock, then return `500`) |
| Outbound HTTP | `--outbound-http` or `--outbound-host <host>` |
| Skip env startup check in development | `--no-env-check` |

### SQLite journal mode

The runtime asks SQLite for WAL (write-ahead log) mode when it opens the
`--sqlite` file. WAL lets readers and the writer work at the same time. The
runtime keeps the default journal when the file, the directory, or a lock
prevents the change. The `synchronous` setting stays at the SQLite default.

WAL keeps two extra files beside the database: `<file>-wal` and `<file>-shm`.
A backup must copy all three files, or run a checkpoint first. WAL does not
work on a network filesystem. Keep the database on a local disk.

WAL mode stays in the database file. A WAL database needs its `-shm` file or
write access to its directory, even for reads. Before you copy a database to a read-only location,
run `PRAGMA journal_mode=DELETE` on it.

Each pooled runtime holds its own connection to the database. Concurrent
writers still wait up to 5 seconds for the lock.

### Row limit of `sqlMany`

`sqlMany` returns the rows of a query as one array. A JS array holds at most
65535 elements. A query that returns more rows makes `sqlMany` throw a
`SqlError` with this message:

```
sqlMany returned more than 65535 rows; add a LIMIT or page the query
```

The handler then fails with `500 Internal Server Error`. The response body stays
generic. The runtime writes the `SqlError` name and message to stderr as
`Handler threw SqlError: ...`.

Add a `LIMIT` clause to the query. To read more rows, page the query with
`LIMIT` and `OFFSET`, or with a key filter such as `WHERE id > :after`, and call
`sqlMany` once for each page.

The todo example returns up to 100 rows in `items`. Use the last item's `id`
as `?after=<id>` to request the next page. An empty page means there are no more
rows. The example returns HTTP 400 for a cursor that cannot round-trip as an
exact decimal integer.

## Compile-Time Proofs

`zttp dev`, `zttp test`, `zttp check`, and build-time precompile paths run
the analyzer. It checks:

- every path returns a `Response`;
- Result and optional values are checked before access;
- unreachable code and unused values are reported;
- module-scope mutations that can leak request state are rejected;
- declared `Proof<T, P>` obligations are discharged;
- virtual-module imports derive a least-privilege runtime policy;
- a capability policy named by the `policy` entry in `zttp.json` is enforced
  against the handler, and a policy that cannot be read stops the command
  instead of producing an unrestricted verdict;
- computed environment keys, egress endpoints, and cache namespaces are
  admitted only when that policy declares the matching section. They become
  residual guards, not proven Properties. Computed SQL names remain rejected
  because the policy cannot distinguish reads from writes;
- flow checks treat every `env("NAME")` value as secret unless the same
  policy lists the literal `NAME` in `env.public`. A handler that returns a
  configuration value needs that row, and `env.public` needs `env.allow`;
- flow checks catch secret, credential, validation, injection, and PII issues
  where enough structure is visible.

Use the property `authenticated` for a handler that must refuse each request
without a valid signature or token:

```ts
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";

export function handler(req: Request): Proof<Response, "authenticated"> {
    const secret = env("WEBHOOK_SECRET");
    if (secret === undefined) {
        return Response.json({ error: "not configured" }, { status: 500 });
    }
    const signature = req.headers.get("x-signature") ?? "";
    const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
    if (!ok) {
        return Response.json({ error: "bad signature" }, { status: 401 });
    }
    const count = cacheIncr("webhooks", "accepted");
    return Response.json({ count: count });
}
```

`zttp check` refuses the handler when a request can get a success response, or can
reach `fetch` or a write to the cache or the database, before the check passed. The property is opt-in: a handler with no
`Proof` type does not need it. To demand it from a handler that does not name it,
add it to `requiredProperties` in `zttp.json`. The rules and the limits are in
[Caller Authentication](verification.md#caller-authentication).

The proof card shows the current verdict and the property chips. See
[Proofs and Receipts](proofs-and-receipts.md#reading-the-proof-card),
[Verification](verification.md), and
[Contracts and Auto-Sandboxing](contracts-and-sandboxing.md).

## Handlers With File Imports

A handler can import functions and values from other `.ts` files. `zttp compile`, `zttp build`, and `zttp deploy` build such a handler into one binary with one certificate. `examples/handler/handler-with-imports.ts` is a working example.

```ts
import { greet } from "./utils.ts";
```

The imported file needs an export that can cross a file. Export a non-generic function, or export a value with a declared type. Import a type with `import type`, because a value import of a type leaves the binding undefined at run time.

The build checks each file as it checks the handler. A check that fails in any file stops the build with exit 1 and no binary. ZTS061 is the one exception: a dependency may export a raw built-in type.

| Cause | Fix |
|---|---|
| Two files bind one top-level value name, a file binds a built-in name, or a dependency binds `handler` | Rename one binding. An import local name counts, unless it names the identical export. Type names do not count |
| A named import has no matching export | Export the name from the file, or correct the import |
| A file import has no type that can cross modules | Export a non-generic function, or a value with a declared type |
| A file holds a top-level `assert` | Move the `assert` into a function. The parser refuses it with ZTS074 in every file |
| Two files register one schema name with different JSON | Use one schema definition, or rename one schema |
| `GraphResultLimit` or `ModuleNotClassified` | Reduce the Result bindings. The limit is 64 in total across all files |

A capsule applies to every file. If a dependency breaks a property that the capsule demands, the build fails with ZTS500. A handler with no capsule answers for every file under the default profile. A capsule that does not demand the broken property still compiles.

A dependency runs its top-level code at load, once for each pooled runtime. No request deadline applies to that code. `zttp serve` refuses an ambiguous top-level binding too.

`zttp check` reports these refusals too. A diagnostic in a dependency names that file. ZTS063 names a module graph refusal, and ZTS064 names a file import with no type that can cross modules. See [Handlers with file imports](verification.md#handlers-with-file-imports) for the limits of the certificate.

## Tests And Replay

Declarative tests are JSONL files. A scaffolded project writes a starter file
under `tests/`.

```bash
zttp test
zttp serve --test tests/handler.test.jsonl src/handler.ts
```

Ordinary fixtures use `test`, `request`, optional `io`, and `expect` rows.
The summary reads `Results: P passed, F failed, U unchecked, T total`. A test
whose `expect` row holds no assertion runs the handler and checks nothing, so it
counts as `unchecked`. An unchecked test does not fail the run, except when it
reaches a `hole()`: then the handler is not finished, and the test fails.
`zttp gen-tests` writes such a row for a path whose status the compiler cannot
read, such as a route dispatch, a helper that returns the response, or a `hole()`.
Fill the hole, or add an assertion to the row.

An `io` row is a stub: it answers one call of the handler to a module function.
The run prints a warning below the test when the row names another function than
the call, or when its `args` are not the arguments of the call:

```text
  PASS  region
        warning: the handler called env.env with ["REGION"], but the stub has ["ZONE"]
```

The run compares the JSON values, so spaces and the order of keys do not count. It
does not compare a row with no `args`. The warning does not change the result of the
test or the exit code.

Record and replay handler I/O:

```bash
zttp serve --trace traces.jsonl src/handler.ts
zttp serve --replay traces.jsonl src/handler.ts
```

The replay exits 1 when a response differs, or when the handler calls a module
function or `fetch` in another order or with other arguments. A trace holds no row
for a pure call, such as `parseJson` or `validateJson`, because the replay runs it again.

## Deploy And Verify

```bash
zttp deploy
./.zttp/deploy/my-app -p 8080
zttp verify http://127.0.0.1:8080
```

The running server emits `Zttp-Proofs` and `Zttp-Attest` headers and serves
`/.well-known/zttp-attest`. The `Zttp-Attest` header is `sha256=<hex>`, the
SHA-256 of the signed receipt. The receipt is the `attest` member of the
well-known document. The `Zttp-Proofs` header grades each property by the
verdict of the proof checker: `checked=`, `accepted=`, and `claimed=`. See
[The Zttp-Proofs Header](proofs-and-receipts.md#the-zttp-proofs-header).
`zttp verify <url>` runs from another machine. It fetches the receipt from the
well-known path, checks it against the header digest, and validates the
signature.
Use `zttp proofs` to inspect local ledger
entries and `zttp proofs gate` for pull-request checks.

The check card shows `Deploy ... REFUSED` when a handler has no errors but does not hold a
property that a deploy requires. The line names the property, and the line and cause when the
compiler knows them. `zttp build`, `zttp deploy`, and `zttp compile` refuse such a handler, but
`zttp dev`, `zttp serve`, and `zttp test` still run it.

A deployed artifact carries a proof certificate, and the server checks it with
an independent kernel before it accepts a request. If the certificate is
missing, does not describe the bytes that were loaded, or does not meet the
production policy, the process refuses to serve and says at which stage and for
what reason. That check happens before any runtime is warmed, so a refused
artifact never has a handler ready.

Production artifacts use certificate schema `5`, proof system
`zttp_pcc_v3 = 3`, self-extract format `8`, attestation
`zttp-attest-v5`, and bundle format `zttp-bundle-3`. Readers require an exact
match for each identity. Schema 4 and an older payload format are refused with a rebuild instruction.
Existing self-contained binaries keep their embedded runtime.
The payload requires bytecode and a complete policy section.
The reader refuses truncated dependency records and bytes after the declared records.
A guarded artifact must have exact residual-plan and runtime-policy coverage before startup.
Guarded generations cannot use the certificate-free live-swap path.

Two commands answer two different questions:

```bash
# Provenance: who signed a claim about this deployment.
zttp verify http://127.0.0.1:8080

# Proof: does this exact artifact satisfy the required properties.
zttp proofs bundle --binary .zttp/deploy/my-app --out bundle
zttp proofs verify bundle --require-proof
```

`zttp verify` reads a signed claim from a live endpoint. The endpoint returns
the claim, not the artifact, so that command reports provenance only. The
endpoint also supplies the public key that checks its own signature. Without
`--trust-key <fingerprint>`, the signer is not authenticated: the command exits
0, prints `key not pinned`, and writes `"keyPinned": false` in JSON. Pass the
64-character SHA-256 key fingerprint to authenticate the signer. A claim carries
no host binding and no checked time. `zttp proofs verify` establishes proof and
policy acceptance against the artifact itself. It prints integrity and proof as
separate lines: matching hashes show only that the bundle holds the bytes the
manifest names.

Proof acceptance also enables the proof response cache and unbounded runtime
reuse. A dev server has no artifact and no certificate, so it runs without them.
See [docs/verification.md](verification.md) for what each assurance grade means
and for the list of edges the consumer discloses rather than checks.

## Expert Mode

`zttp expert` is the compiler-in-the-loop coding agent. It proposes edits and
routes every one through the same compiler checks before they land. DeepSeek is
the current default. The developer-managed local MLX-LM provider is available
through explicit `--provider local` selection.

### What a turn sends

Expert mode is a coding agent, so it reads your code to work on it. Nothing is
sent when the session starts: the first request carries your prompt, the agent
persona, and the tool schemas.

Source goes to the provider when the model calls a tool that carries it. Three
do: `workspace_read_file` returns a file's contents, `workspace_search_text`
returns matching lines, and `propose_change_set` carries the complete source
candidates the model wrote. The compiler's veto verdict comes back as a tool
result and can quote diagnostics with source spans.

`workspace_search_text` treats its query as literal text. It searches one named
file when ripgrep is unavailable or its output limit is reached. It refuses a
recursive fallback because that path cannot apply ripgrep's ignore rules.

Each result is appended to the raw session journal. The provider sees a bounded
active projection: file reads are UTF-8-safe pages with an explicit range and
completeness flag, searches and file lists carry deterministic continuation
metadata, and process output is a bounded head/tail digest with omitted-byte
counts. Raw tool output remains available to the host and journal. It is never
cut into an ambiguous partial value before entering model context.

Every request is measured before transport, including the system prompt, tool
schemas, active history, transient retry text, provider framing, response
reserve, and exact wire bytes. The default soft input target is 40,000 tokens.
The hard limit is the active model's context window minus the configured
reserve. Output tokens are clamped to the capacity left after input.

Files the model never asks for are never sent. There is no repository scan and
no upfront upload, and the examples baked into the persona are this repository's
own, not yours.

The interactive banner states the resolved destination before your first turn.
To keep requests on the machine, start MLX-LM separately and select local:

```bash
mlx_lm.server --model LiquidAI/LFM2.5-2.6B-MLX-8bit --host 127.0.0.1 --port 8080
zttp expert --provider local
```

`ZTTP_MLX_BASE_URL` defaults to `http://127.0.0.1:8080`. It accepts only a
credential-free HTTP loopback root: `localhost`, `127.0.0.1`, or `::1`, with no
path, query, or fragment. Zttp checks `/health` and `/v1/models` before creating
a session, but it never starts, stops, or replaces the server. It does not retry
through another provider after a local failure.

The parked local recordings are historical. They do not establish current
replay compatibility or current model quality.

### How a turn runs

1. You state a goal in plain English.
2. The agent gathers compiler facts through the strict `zts_expert_query`
   operation union and uses separate proof tools where a verdict is required.
3. It authors complete source for one or more files and submits one ordered
   `propose_change_set` proposal.
4. The host acquires the recovered workspace owner and its lock. Before any
   write, it normalizes the whole source overlay, proves it once, and records
   every proof input in a read set. For a configured SQLite database, the read
   set holds the schema and not the rows, so a row write does not fail the
   commit. A draft that introduces a violation is rejected and the agent
   retries.
5. In an interactive session with the asking policy, you see a result card
   before the question "Apply this change set? [y/N, d=show files]". The
   normalized diffs follow the card. You approve or reject once. `--yes`
   approves every verified change set and `--no-edit` blocks writes entirely.
   Neither flag shows the card or runs tests.
6. The host rechecks the full read set and commits under that lock and its
   crash-recovery journal. The agent never writes source files itself.

The result card follows the header line of the approval prompt. Each line
appears only when it has content:

```text
Verdict: no new diagnostics
Test failed: <name>
No longer proven: <property>
Contract: + env NAME
Newly proven: <property>
Tests: <p> passed, <f> failed, <u> unchecked, <t> total (tests/handler.test.jsonl)
```

The `Verdict:` line reads `no new diagnostics, N carried over from the baseline`
when the baseline already held N diagnostics. The card lists at most 20
`Test failed:` lines, then `Test failed: N more`. A `Contract:` line starts with
`+` or `-` and names an env variable, an egress host, a route, or a capability.
When the baseline or the candidate has no contract or no proof properties, the
card shows `Contract: not compared` or `Properties: not compared` instead of
the changes. A new entry handler shows both lines. The `Tests:` line also reads
`Tests: none` when the project has no suite. It reads
`Tests: could not run: <reason>` when the suite cannot run, when the run does
not finish in 30 seconds, when it prints more than 256 KiB, or when it ends on a
signal. The host stops a run that does not finish.

Before the question, the host runs `zttp test` on `tests/handler.test.jsonl`
against the candidate. The candidate is a temporary copy of the project with the
proposed files and a SQLite database rebuilt from the schema without rows. A
failing or unrunnable suite never refuses the change set and never reaches the
model. You decide. Tests run only in the interactive session with the asking
policy. `--yes`, `--no-edit`, and `--print` run no tests.

The card has two limits. Contract route lines cover routes that the handler
registers through `zttp:router`. A route that the handler matches with
`req.path` in its own code does not appear. A suite is also only as strong as
its rows. `zttp gen-tests` writes rows that check the status code of each
proven path, and `zttp init` writes a starter suite at
`tests/handler.test.jsonl`. A model turn that ends without a verified change set
prints the line `No change to approve.` The `--print` exit codes do not change.

The discovery views and focused compiler projections share the
`zts_expert_query` operation union. Normalization, proof, repair, and change-set
application remain distinct authorities. Tests pin the exact provider serialization.

### Required properties

A project can pin proof properties that every change set must keep. List the
names in `zttp.json`:

```json
{ "entry": "src/handler.ts", "requiredProperties": ["state_isolated", "cost_bounded"] }
```

Each name is a property that a `Proof<>` capsule accepts, such as
`state_isolated` or `cost_bounded`. The list of names is in
`packages/zts/src/spec_discharge.zig`, in `v1_spec_names`.

The host refuses a change set whose candidate does not prove every listed
property. The rule holds in every approval mode, including `--yes`. The rule
needs no card and no question, because the host refuses the change set before
either. The model sees the refusal text, which names each missing property.
It cannot edit `zttp.json`, because a change set holds `.ts` files only.

The rule is absolute. It tests the candidate and never compares it with the
baseline. When the baseline already lacks a required property, the host
refuses every change set until a candidate proves that property again. To end
the refusals, remove the name from `requiredProperties`.

A name that is not a property is also refused, with the nearest valid name.
`zttp expert`, `zttp check`, `zttp build`, and `zttp deploy` enforce
`requiredProperties` (`D-021`). `zttp serve` and `zttp dev` refuse a handler that
does not prove them, because they run the same check. `zts verify-paths` and the
`check` operation of the agent protocol refuse it too. Older zttp versions
ignore it.

The REPL command `/contract` pins properties without a manual edit. It prints
a card and then asks a question:

```text
Contract of src/handler.ts
Routes: GET /, POST /items
Proven: deterministic, state_isolated, cost_bounded
Required: state_isolated
Env: APP_NAME
Egress: https://api.example.com:443
Require the proven properties? [y/N]
```

The card shows `Required, not proven:` after the `Required:` line when a
required property is not proven. The question appears only when a proven
property is not yet required. Answer `y` or `yes` to add every proven name to
`requiredProperties`. Any other answer changes nothing. The command adds names
and never removes one.

The command `/contract drop <name>` removes one name from the list. It prints
`<name> is not required.` when the name is not listed. Both commands keep every
other key of `zttp.json` in order and write the file atomically. They refuse
when another zttp session holds the workspace lock or when `zttp.json` does not
parse. `/contract` also refuses when the capability policy that `zttp.json`
names does not parse. The commands add nothing to the model transcript.

The writer rewrites `zttp.json` with two-space indentation. Number text can
change form, for example `1.0` becomes `1`. A `zttp.json` in a subdirectory
starts a separate project, so the outer pin does not hold an edit to a file
inside that subdirectory.

### Context compaction

When a normal request crosses the soft target, expert mode summarizes safe
older turns before making that request. It prefers whole user turns, never cuts
between a tool call and its result, and preserves an oversized or unresolved
current turn exactly. If protected input cannot fit the model's hard limit, the
request fails before network I/O.

The summary call uses the active provider and model in isolation: one user
message, a fixed summary prompt, no tools, no normal transcript, bounded output,
and no prompt-cache write. The returned Markdown must contain Goal,
Constraints & Preferences, Progress with Done/In Progress/Blocked, Key
Decisions, Next Steps, and Critical Context. The host derives read and modified
file blocks from typed tool calls rather than trusting model-authored file facts.

Raw session entries remain append-only for proof reconstruction and ledger
export. A successful summary is stored as a checksummed v4 compaction
checkpoint, then installed as the provider-visible projection. Resume and fork
preserve both the raw ancestry and the active projection. A provider
`PromptTooLong` response can compact and retry that exact pending model call
once; the turn is not restarted and effects are not repeated.

Run `/compact` manually, or add an optional focus that cannot replace the fixed
summary contract:

```text
/compact
/compact retain the deployment decision and pending verification commands
```

Compaction settings use built-in defaults, then
`$HOME/.zttp/settings.json`, then `<cwd>/.zttp/settings.json`:

```json
{
  "compaction": {
    "enabled": true,
    "maxInputTokens": 40000,
    "reserveTokens": 16384,
    "keepRecentTokens": 20000
  }
}
```

Disabling automatic compaction leaves manual `/compact` available and keeps
hard request admission enabled. Unknown keys, invalid values, and malformed
JSON reject the named file. Settings files cannot contain provider credentials.

```bash
zttp expert                                      # current DeepSeek default
zttp expert --provider local                     # local LFM
zttp expert --provider deepseek                  # explicit DeepSeek
zttp expert --yes                                # apply edits without prompting
zttp expert --no-edit                            # read-only analysis, no writes
zttp expert --resume                             # continue last session
zttp expert --provider deepseek --model deepseek-v4-pro
zttp expert --print "add a GET /health route"
```

Provider resolution is explicit launch flags, then stored resume or fork
identity, then the current DeepSeek default. Cloud keys never select a provider. A new
session stores its provider and model; resume restores both, fork inherits both,
and `/new` keeps the process provider and current model. An explicit launch
override is disclosed and persisted. To resume a session from another provider,
restart with `--provider` and optional `--model`.

Sessions also bind the stable expert persona, schema-v2 compiler registries,
and the exact ordered model tool catalog. If any of those authorities changes,
resume and fork refuse the stale session and leave its files untouched. Start a
new session instead; old model reasoning is never silently restamped under the
new protocol.

`--model <id>` selects only within the active provider. It never infers or
changes the provider. `/model` follows the same rule and persists the choice atomically. DeepSeek defaults to `deepseek-v4-flash`.

Pass `--yes` to apply every verified edit without a confirmation prompt; the
approval policy is persisted through `--resume`.
Pass `--no-edit` to allow analysis and file reads while blocking all writes.

`--print` runs one non-interactive turn and encodes the outcome in its exit
code, so a CI job can branch on `$?` without parsing output: `0` an edit was
applied or a clean text answer was returned, `1` a hard error, `2` the compiler
veto was not satisfied within the attempt budget, `3` a turn budget was
exhausted (round-trips, tool calls, or the wall-clock limit), `4` an edit was
verified but the approval prompt rejected it.

`zttp auth deepseek` stores the DeepSeek key in `~/.zttp/providers.json` with
mode `0600`. A shell-set `DEEPSEEK_API_KEY` overrides the stored value, and the
key is validated only after DeepSeek is resolved. The Claude and OpenAI
providers were removed: `zttp auth claude` and `zttp auth openai` are refused,
`zttp auth revoke claude` and `zttp auth revoke openai` delete a key stored for
them earlier, and a session stored under either provider needs
`--provider local` or `--provider deepseek` to resume. `DEEPSEEK_BASE_URL`
points DeepSeek at another HTTPS root; plain HTTP is refused.

When your request is ambiguous - the right edit depends on a choice you have not
made - the agent asks one clarifying question instead of guessing. Answer it on
the next line and it proceeds with your choice. Type `/ledger` at any point to
see the session metrics: turns, model round-trips, verified edits, round-trips
to the first proven edit, and the share of proof guarantees the final handler
discharges.

## Troubleshooting

**The server says no handler was provided.**

Run inside a project with `zttp.json`, pass a handler path, or use `-e`:

```bash
zttp serve src/handler.ts
zttp serve -e "function handler(req: Request): Response { return Response.text('ok'); }"
```

**An env var check fails at startup.**

Set the required variable, remove the literal `env("NAME")` use, or pass
`--no-env-check` for local development.

**A Result or optional access fails verification.**

Check `.ok` before `.value`, or narrow the optional before use:

```ts
import { parseBearer } from "zttp:auth";

function handler(req: Request): Proof<Response, "state_isolated" | "no_secret_leakage" | "injection_safe"> {
    const token = parseBearer(req.headers.authorization ?? "");
    if (token === undefined) {
        return Response.text("Unauthorized", { status: 401 });
    }
    return Response.text("ok");
}
```

**A language feature is rejected.**

Run `zttp restrictions` or see [Restrictions to Proofs](restrictions-to-proofs.md)
for the reason and supported replacement.

**A request returns 500.**

The process stays up. Read the response body first: a type fault or a
non-Response return names the proof chip that guards it and, when the
interpreter resolved one, the faulting `line:column`. If no chip is named, check
stderr, memory limits, stack depth, and any virtual-module runtime requirements.
See [Reliability](reliability.md#proof-explained-500s).

**A port is already in use.**

Choose another port:

```bash
zttp dev -p 3001
zttp serve -p 8081 src/handler.ts
```
