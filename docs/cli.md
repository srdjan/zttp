# CLI Reference

The build produces three binaries:

- `zttp` is the developer CLI and the local runtime entry point.
- `zttp-runtime` is the internal runtime template that self-contained outputs
  wrap. `zttp` invokes it; users never type its name.
- `zts` is the pi-free engine and compiler CLI, installed for IDE and CI
  integrations that call the analyzer directly.

Every analyzer command exposed by `zts` is also reachable as `zttp <command>`
with identical surface and output. Three commands are the exception. `zts compile
<handler.ts> <out.zig>` precompiles to Zig source, while `zttp compile <handler.ts>
-o <bin>` builds a binary. The interactive `expert` agent and the
session `ledger` commands live only in `zttp`, so the
agent, its provider HTTP clients, and its API-key handling are compiled exactly
once and never linked into `zts` or the deployed `zttp-runtime`. `zts expert`
and `zts ledger` print a one-line pointer to `zttp` and exit non-zero.

Run command-specific help for exact flags:

```bash
zttp --help
zttp help --all
zttp <command> --help
```

`zttp help <name>` with a name that is not a command prints
`zttp help: unknown command '<name>'` on standard error and exits 1.

## Core Commands

The default help shows the day-to-day workflow:

```bash
zttp init <name> [--template basic|api]
zttp dev [handler.ts]
zttp test [tests.jsonl]
zttp expert
zttp deploy
```

Core commands auto-detect `zttp.json` from the current directory or a parent.

| Command | Purpose |
|---|---|
| `init` | Create a project scaffold, with the files that [your own coding agent](user-guide.md#your-own-coding-agent) reads. |
| `dev` | Run locally, watch files, and prove on save. |
| `test` | Run declarative handler tests. |
| `expert` | Start the compiler-in-the-loop coding agent. |
| `deploy` | Build, prove, attest, and emit a local binary. |

`zttp init --extension <name>` scaffolds a partner virtual module instead of a
project:

```bash
zttp init --extension my-partner
```

The command creates `zttp-module.json` (proof metadata), `src/root.zig` (a
native Zig binding against `zttp-sdk`), `build.zig`, `build.zig.zon`,
`handler.ts` (a sample handler that imports `zttp-ext:<name>`), `.gitignore`,
and `README.md`.
To analyze the sample handler against the manifest, see `--module-manifest`
under [Analyzer Commands](#analyzer-commands).

## Run Commands

`zttp serve` runs a handler without the proof-aware watch loop:

```bash
zttp serve src/handler.ts -p 3000
zttp serve -e "function handler(req: Request): Response { return Response.json({ ok: true }); }"
```

`zttp serve` runs the check of `zttp check` before it runs a source handler: a
file, an `-e` source, or inline source. The check reads the same project
settings as `zttp check`. Any error refuses the handler, and the server does
not start. `zttp-runtime serve` serves a self-contained build only and refuses
a source handler.

Common `dev` and `serve` flags:

| Flag | Purpose |
|---|---|
| `-p`, `--port <port>` | Listen port. |
| `-h`, `--host <host>` | Listen host. |
| `-e`, `--eval <code>` | Inline handler source. |
| `-m`, `--memory <size>` | Memory limit for the JavaScript values that one request allocates. Unset or `0` means no limit. A request that reaches the limit gets `500`. The limit does not count the received request bytes, the response bytes, the loaded handler, or module stores such as `zttp:cache`. It applies to each pooled runtime, not to the process: the pool defaults to twice the CPU count, so `-m 128m` on a 14-core host authorizes roughly 3.5 GB in total. Size the value against the pool, or pin the pool with `-n`. |
| `--max-body-size <size>` | Request body limit (default 1m); oversize returns 413. |
| `-n`, `--pool <count>` | Runtime pool size. |
| `-q`, `--quiet` | Disable request access logging. |
| `--watch` | Watch handler files. |
| `--prove` | Diff contracts before hot-swap when watching. |
| `--trace <file>` | Record request/response traces. |
| `--incident-log <file>` | Append runtime soundness incidents as JSONL. Off by default. |
| `--replay <file>` | Replay recorded traces. |
| `--test <file>` | Run JSONL handler tests. |
| `--sqlite <file>` | SQLite database for `zttp:sql`. The runtime opens it in WAL mode and keeps `-wal` and `-shm` files beside it. |
| `--outbound-http` / `--outbound-host <host>` | Enable outbound HTTP. The host allowlist matches on host only, not port. |
| `--outbound-timeout-ms <ms>` | Outbound fetch deadline in milliseconds (default 10000). Must be greater than 0. One budget covers the connect, the TLS handshake, and the exchange; name resolution is not bounded. Implies `--outbound-http`. |
| `--outbound-max-response <size>` | Outbound response body cap (default 1m). Implies `--outbound-http`. |
| `--security-log <file>` | Append security events as JSONL: policy denials, arena audit failures, persistent-string escapes. |
| `--lifecycle <mode>` | Override the proof-gated runtime lifecycle: `ephemeral`, `bounded`, `ttl`, or `reuse`. |
| `--static <dir>` | Serve static files under the `/static/` URL prefix. |
| `--no-env-check` | Skip startup env validation. |

`dev` adds `--no-prove` (watch and reload without contract gating).
`serve --watch` takes `--prove` and `--force-swap` (apply a breaking swap
anyway) instead.

For a handler file with no `zttp.json`, `--watch` watches the handler
directory. It reloads only when a `.ts` file or a `.sql` file in that
directory changes. A write to another file does not reload the handler. This
includes a SQLite database with its `-wal` and `-shm` files, and a log file.
`--watch` does not read `.git`, `.zttp`, `.zig-cache`, `zig-out`, or `node_modules`.
The compile reads only the schema of a `.sqlite` file, so a schema change in
that file does not reload the handler. Save the handler to reload it.

A runtime runs the import bytes that the last accepted check read. An edit to an
imported file outside the watched paths therefore takes effect at the next
change to a watched path or at a restart.

Without `--lifecycle`, only properties promoted from an accepted deployed
certificate can relax the pool's recycling policy: `reuse` requires `read_only`,
`deterministic`, and `state_isolated`; `ttl` requires `read_only` and `state_isolated`;
otherwise the pool is `bounded`. The shipped production policy does not accept
those lifecycle properties, so deployed, development, and hot-swap execution
all stay bounded unless the operator supplies `--lifecycle reuse` (which is still
refused when the handler does not prove `state_isolated`). `bounded` recycles
a runtime after 64 requests, `ttl` after 30 seconds, and `ephemeral` gives each
request a fresh runtime.

`--security-log` writes one JSON object per line. A capability denial from a new
gate site is `{"event":"policy_denied","ts":...,"policyGeneration":...,"service":...,"action":...,"resource":{"kind":...,"id":...},"reason":...}`;
the per-module kinds (`policy_denied_env`, `policy_denied_cache`,
`policy_denied_sql`, `arena_audit_failure`, `persistent_string_escape`) are
`{"kind":...,"ts":...,"module":...,"detail":...,"policyGeneration":...}` for
capability denials; non-policy events omit the generation. A background thread drains
the event queue and flushes it at shutdown.

The runtime logs each request by default: method, path, status, duration, and
request ID. Use `-q` to disable access logging. The runtime pool does not record
latency statistics. The runtime has no `/metrics` endpoint. A later release is
planned to add this endpoint.

## Inspect The Project

`zttp doctor` validates the project discovered from the current directory, a
handler path, or a `zttp.json` path. It checks the manifest, entry, capability
policy, static directory, test fixture, SQLite settings, and outbound HTTP configuration:

```bash
zttp doctor
zttp doctor src/handler.ts
```

`zttp version` (alias `--version`) prints the version and exits.

## Build Commands

Both commands verify the handler first: verification is mandatory, and a
handler that fails a check produces no binary. Each emits a self-contained
binary that wraps the `zttp-runtime` template, which must be installed
alongside `zttp`.

```bash
zttp build [-o <bin>] [--no-attest]
zttp compile <handler.ts> -o <bin> [--no-attest]
```

`build` takes no handler argument: it reads `zttp.json` from the current
directory or a parent and defaults the output to `.zttp/build/<project-name>`.
`compile` is the explicit-path form for scripts that name both sides. Both sign
a proof receipt by default; `--no-attest` skips signing for that build.

`build`, `compile`, and `deploy` build a handler with file imports, such as
`examples/handler/handler-with-imports.ts`. The binary carries one
certificate over a folded proof IR. Each command exits 0 on that example, signed
or with `--no-attest`, and the binary serves `{"message":"Hello, world!"}`.

These commands exit 1 and write no binary when a module binds an ambiguous
top-level name, when a check fails in any module, or when a file import has no
type that can cross modules. They also exit 1 when a dependency breaks a
capsule property or when the proof evidence of the graph does not fold.
`zttp serve` refuses an ambiguous top-level binding too. For the list of
refusals and the limits of the certificate, see
[Handlers with file imports](verification.md#handlers-with-file-imports).

`zttp check` runs the same checks on every module and reports each refusal with
a code and the file at fault. ZTS063 names a module graph refusal, and ZTS064
names a file import with no type that can cross modules. A handler that passes
`zttp check` with no `Deploy` line passes `zttp build`, with the one exception that
[`zttp check` and the build](verification.md#zttp-check-and-the-build) states.

`zttp deploy` is the project-level verb built on the same path; see below.

## Deploy And Proof Receipts

```bash
zttp deploy
./.zttp/deploy/<project-name>
zttp verify http://127.0.0.1:8080
```

`deploy` verifies the current project, writes a local binary, appends a
`kind=deploy` row to `.zttp/proofs.jsonl`, and signs an attestation by
default. `--no-attest` disables signing for that build.

The strict artifact chain is certificate schema `5`, proof system
`zttp_pcc_v3 = 3`, self-extract format `8`, `zttp-attest-v5`, and
`zttp-bundle-3`. The readers check each identity for exact equality.
They refuse older attestation and bundle versions.
They refuse schema 4 and an older payload format with a rebuild-oriented error.
An existing self-contained binary keeps its embedded runtime.

`deploy` takes no arguments: it auto-detects the handler file and the project
name in the current directory and writes `.zttp/deploy/<project-name>`. No
credentials, Docker, or network are involved. `--local` and `--target local`
are explicit aliases for the default. Hosted cloud deploy is deferred from this
beta: `--cloud` still parses and rejects with a "not in this beta" message, and
the related account verbs (`login`, `logout`, `review`, `grants`,
`revoke-grant`) are not dispatched, each answering with the same deferred-feature
message rather than reading as an unknown command.

Proof ledger commands:

```bash
zttp proofs
zttp proofs list
zttp proofs watch
zttp proofs show HEAD
zttp proofs diff HEAD~1 HEAD
zttp proofs gate --base origin/main --head HEAD
```

`zttp proofs` and `zttp proofs list` print the last 10 ledger entries, newest
last.
`zttp proofs watch` prints the existing entries, then prints each new entry
as it lands. It checks the ledger every 500 milliseconds and runs until you
stop it with Ctrl+C.

`zttp proofs gate` compares every changed handler between the base and the head.
It also compares each handler that imports a changed helper, through any chain
of relative imports, as if the handler file changed. A changed helper that no
handler imports is skipped as `unreferenced_helper`, and the gate exits 2 when a
handler reaches a changed file through an import that CHECK cannot follow.
It exits 1 when a response or route is removed or changed, and also when a
critical proven property is lost: `retry_safe`, `injection_safe`,
`state_isolated`, `no_secret_leakage`, `no_credential_leakage`,
`fault_covered`, `result_safe`, or `optional_safe`. The report lists every lost
proof under "Lost proofs". A lost proof outside that set is listed and does
not change the verdict. The JSON report adds `lostProperties` to each handler:
an array of `{"property", "severity"}` objects, empty when nothing was lost.
It also adds `capsule`, which is `"implicit"` for a handler with no `Proof<...>`
return type and `"declared"` otherwise. The gate compares an implicit handler on
its behavior; a failing declared capsule still gives exit 2.
The gate writes no ledger row.
See [Proofs and receipts](proofs-and-receipts.md#proof-gate).

A self-contained binary answers `<binary> attest`. The command prints one
JSON line with `policyHash`, `artifactSha256`, `artifactActual`, and
`capabilityHash`. `artifactActual` is the SHA-256 of the embedded bytecode.
A binary from `zttp compile` holds an all-zero `artifactSha256`, so
`artifactActual` has no stamped value to match. A binary with no embedded
payload prints a JSON `error` line and exits 1. `zttp-runtime attest` is this
command on the template binary, and it fails the same way.

`zttp verify <url>`
verifies a live endpoint's attestation. `zttp proofs verify <bundle-dir>`
checks a local bundle's integrity and, when it contains a binary and
certificate, runs independent semantic acceptance.

`zttp proofs verify` checks the bundle manifest before it hashes anything. The
manifest must declare `"toolVersion": "zttp-bundle-3"` and name a `contract`
component; it may add `binary`, `certificate`, and `replay`. Each component
needs its own relative path inside the bundle and a lowercase sha256. The
verifier opens every path segment without following symlinks, so a component
that points outside the bundle directory is refused rather than hashed. A bundle
in an older format is refused with a rebuild diagnostic rather than read.

Integrity and proof are separate answers and are printed on separate lines.
Matching hashes say the bundle holds the bytes the manifest names, and nothing
more; when the bundle carries an artifact and a certificate, the verifier
rebuilds the executable graph from the artifact and runs consumer acceptance
over the certificate. The bundle's `certificate` and contract files must equal
the certificate and contract that the artifact carries, byte for byte. A
difference, or a bundled certificate that the artifact lacks, is refused with
exit 1 and a line that names the component, even when the manifest digest
matches. `--require-proof` makes "nothing to check" a non-zero exit
for a caller that needs the stronger state.

`zttp verify <url>` checks a signature over a claim an endpoint returns. The
endpoint does not return the artifact, so the command reports provenance only
and says so; its JSON carries `"assurance": "provenance_only"`. Proof and policy
acceptance are established against the artifact, with `zttp proofs verify`.

Each response of a signed server carries `Zttp-Attest: sha256=<hex>`, the
SHA-256 of the compact JWS. The JWS is the `attest` member of
`/.well-known/zttp-attest`. The command reads the digest from the response to
`<url>`. Then it fetches that document from the same scheme, host, and port,
without redirects. It requires `v` to equal `zttp-attest-v5` and the digest of
`attest` to equal the header. Exit 3 reports a mismatch, and also a header that
holds a JWS (the old form). Exit 5 reports a failed document fetch.
Each of the two requests has a deadline of 10 seconds for the connect, the TLS
handshake, and the exchange. A request that passes it ends with exit 5 and
`verify: request timed out after 10000 ms`.

The endpoint also supplies the public key that checks its own signature. Without
`--trust-key <fingerprint>` (the 64-character SHA-256 fingerprint of the expected
key), the command cannot know who signed, so the signer is not authenticated. It
still exits 0, prints `Signature valid against the key the endpoint supplied (key
not pinned)`, and writes `"keyPinned": false` in JSON. Automation that reads only
the exit status sees success for an unpinned result: pass `--trust-key`, or read
`keyPinned`. A fingerprint that differs from the pin exits 4.

`--max-build-age <duration>` checks the receipt's `signedAt` timestamp against
the local clock. It accepts plain non-negative integer seconds (for example
`3600`) or an integer with an `s`, `m`, `h`, or `d` suffix (for example `30m`,
`24h`, `7d`). Malformed values exit 1. When `--max-build-age` is set, a receipt
older than the bound, missing a positive `signedAt` (`<= 0`), or carrying a
future `signedAt` exits 6. `signedAt` remains the signer's own claim and carries
no host binding; binding a receipt to an identity is deferred; see the
[roadmap](roadmap.md).

Expert-session ledgers (`zttp` only; `zts ledger` prints a pointer and exits
non-zero):

```bash
zttp ledger export --session <id> --out <path>
zttp ledger replay --input <path> --onto <git-ref>
zttp ledger stats [--json]
```

`stats` aggregates every session summary for the current workspace into the
staked metrics: expert success rate, median round-trips to a first green proof,
median proven-path ratio, compiler-authored apply share, and per-code veto
outcomes (`salvaged`, `compiler_repaired`, `model_retry`, `exhausted`).

## Tool Contract Gate

`zttp expert --gate-log <path>` appends one JSON line per turn recording how
every model tool call was graded against its declared `input_schema`. The gate
observes only: no call is blocked, retried, or rewritten because of a verdict,
and the schema verdict stays separate from the tool's own execution result.

Pass a path to write the log:

```bash
zttp expert --gate-log /tmp/gate.jsonl
```

A niche is the pair of a task class and a hash over the sorted tool schemas, so
a schema change starts a new niche instead of silently invalidating the history
of the old one. Records carry tool names, counts, enums, hashes, and booleans.
They never carry prompt text, tool-argument text, or paths.

## Spec Ratchet

A handler with no `Proof<T, P>` annotation activates every supported spec
except the opt-in `authenticated`. The
proven set is also written to `contract.json` under `provenSpecs` and rides
inside the signed attestation JWS, with the active set alongside it under
`declaredSpecs`, so cross-build diffs are mechanical and attestable.

`zttp check` is the gate: it compiles the contract and exits 1 on an
undischarged proof (`ZTS500`) and on a non-monotonic declared name. The
former `ratchet` and `witnesses` commands are gone.

## Analyzer Commands

These commands are listed by `zttp help --all` from the shared `zts`
command registry. When `check` finds no error but the handler does not hold a property
that a deploy requires, the card has a `Deploy` line that names the property.

```bash
zttp check [handler.ts] [--json] [--contract] [--types]
zttp gen-tests [handler.ts] [-o output.jsonl]
zttp canonicalize <file> --json
zttp normalize <file> [--write] [--check] [--json] [--sql-schema <path>]
zttp features [--json]
zttp modules [--json]
zttp restrictions [--json] [--by proof|class]
zttp meta [--json]
zttp agent --stdin-json
zttp describe-rule [name|code] [--json] [--hash] [--idioms]
zttp search <keyword> [--json]
zttp spec-check [--json]
zttp spec-hash [--json]
zttp spec-render [--out path] [--check path]
zttp module-spec-render [--check] [--json]
zttp verify-paths <file>... [--json]
zttp verify-modules <file>... [--strict] [--json]
zttp verify-modules --builtins --strict --json
```

`zts compile` precompiles a handler to Zig source. It accepts `--verify`,
`--contract`, `--sql-schema <path>`, `--policy <path>`, and
`--module-manifest <path>`:

```bash
zts compile [--verify] [--contract] [--sql-schema path] [--policy policy.json] [--module-manifest path] <handler.ts> <output.zig>
```

`--module-manifest` registers a partner module manifest, such as the
`zttp-module.json` that `zttp init --extension` writes. Repeat the flag for
more than one manifest. The command reads, parses, and registers each manifest
before it compiles. A manifest that cannot be read or parsed stops the command
with an error that names the path. `zttp compile` and `zttp build` do not
take this flag.

`zts restrictions --markdown` prints the generated restrictions reference.
`--json` and `--markdown` are alternatives.

`zttp canonicalize <file> --json --simulate` applies each rewrite preview in
memory and runs the edit simulation over the result. It never writes the source
file.

With a configured policy, computed env keys, egress endpoints, and cache
namespaces compile as residual guards. The contract records them separately
from proven Properties, and `zttp check <handler.ts> --contract` is the exact
command to inspect the result. Missing policy sections still report `ZTS602`.
Computed SQL names remain `ZTS602` because `sql.allow_queries` cannot express
the read or write distinction enforced by the sink.

Use JSON mode for IDEs, CI, and review-bot integrations.

`zttp agent --stdin-json` is the only version-2 surface. It reads one request
object from standard input and writes one response object to standard output,
with logs on standard error. Every other command listed here is version 1: their
bare arrays and version-1 objects are legacy or human-facing interfaces, and an
agent must not read them as advanced-profile responses. Send `meta` first - its
payload publishes the operation set, the identity hashes each response binds,
and the payload sections this compiler does not yet generate. A request naming
any other `schema_version` gets a frozen three-key negotiation response, so
version discovery is one deterministic round trip.

Exit codes for gating: `check` returns 0 (ok), 1 (errors), or 2 (warnings only, no errors). `spec-check` validates the semantics registry against the IR/bytecode tables and returns 0 (conform), 1 (divergence), or 2 (error); `spec-hash` prints the registry hash for CI assertions, the way `describe-rule --hash` prints the policy hash. `spec-render --check <path>` returns 0 when the committed readable spec matches the registry, or 1 when it is stale. See [Semantics Verification](internals/semantics-verification.md) for the four mechanisms, the soundness boundary, and the generated artifacts these commands own.

### Canonicalize And Normalize

The canonical profile gives common operations one spelling. `zttp check` and
`zttp verify-paths` enforce these rules as ZTS6xx diagnostics. `zttp normalize
<file> --write` rewrites the rules that can be rewritten safely, and `zttp
describe-rule <code>` prints the live rule record.

`zttp describe-rule --idioms` prints the idiom table, which is a separate
surface from the diagnostic rules. An idiom names one operation, its preferred
spelling, the spellings it supersedes, and the precondition under which a
mechanical rewrite preserves meaning. A non-idiomatic spelling is never an
error and never fails a build: it is reported at `advisory` severity, rewritten
where the rewrite is provable, and otherwise left in place. Rows whose
`rewrite_rule` is null are advisory-only.

Parser-level syntax removals report `ZTS001`. In the model-minimal profile,
remove `debugger;` and standalone empty statements, and end a match that
needs a catch-all with `.otherwise(callback)`.

| Code | Rule | Canonical form |
|---|---|---|
| ZTS602 | Dynamic capability access | A configured policy can cover computed env keys, egress endpoints, and cache namespaces as residual guards. The diagnostic names the guard kind, required section, assurance consequence, and `zttp check <handler.ts> --contract`. Computed SQL names, route paths, and unguarded exports remain literal-only. |
| ZTS604 | Avoidable `let` | Use `const` unless the binding is reassigned. |
| ZTS605 | Dynamic computed property access | Read a typed field (`r.a`), or read a `Dict` with `dictGet`. |
| ZTS610 | Public helper effects | Annotate the helper return type with `Effects<T, "...">`. |
| ZTS611 | Public helper proof capsule | Annotate the helper return type with `Proof<T, "...">`. |
| ZTS623 | Internal helper ceiling | Remove the `Effects<...>`: placement is decidable, and the handler budget already bounds an internal helper. |
| ZTS612 | Effectful `?:` arm | A `?:` arm must be a pure value. Bind the effectful call first, or use `match`. |
| ZTS613 | Compound assignment | Write the full assignment. |
| ZTS614 | Non-leading object spread | Use one leading spread, then explicit fields. |
| ZTS616 | Call-site spread | Pass explicit arguments. |
| ZTS054 | Default parameter | Use `T | undefined` and resolve the default at the start of the body. |
| ZTS055 | Optional parameter shorthand | Write `name: T | undefined`. |
| ZTS056 | Default export | Write a statically named export, such as `export function handler(...) { ... }`. |
| ZTS057 | Mutable top-level export | Use `export const`; keep reassignment inside a function activation. |
| ZTS058 | Generic array alias | Write `T[]`. |
| ZTS059 | Generic readonly-array alias | Write `readonly T[]`. |
| ZTS060 | Void type | Write `undefined`; evaluate any required effect as a separate statement. |
| ZTS620 | Boolean compared to boolean literal | Use the boolean expression or negation directly. |
| ZTS621 | Chained conditional arms | Use `match` over one scrutinee, or an if/else chain. |

A `?:` whose arms are values with no call is canonical. An arm with a call
(ZTS612), even a call of a pure method, and a conditional nested inside
another conditional (ZTS621) are diagnosed.

Declaration destructuring is refused at the parser boundary. Bind the source
to one name, then read members or indexed elements with explicit `const`
bindings.

```bash
zttp check --json examples/handler/handler.ts
zttp normalize src/handler.ts --check
zttp normalize src/handler.ts --write
zttp describe-rule ZTS604 --json
zttp describe-rule --hash
```

`normalize --check` exits non-zero when the file is not already canonical. It
is the right CI gate when a project wants canonical form enforced before
review. A handler that queries `zttp:sql` needs `--sql-schema`, the same schema
`check` takes: its queries are type-checked against the schema, so without one
the analysis never runs and every pass refuses.

Canonical form is the rewrite fixed point in canonical layout: 2-space indent,
an 80-column soft target, double quotes, trailing commas in multi-line lists
only, records and arrays on one line when they fit, one `match` arm per line.
Comments keep their own lines and are never reflowed, and a type annotation or
declaration prints as written - the formatter lays out code, not types.

The formatter fails closed. A construct it does not cover leaves the file in
the layout its author wrote, `normalize` says so on stderr, and `--write`
declines rather than write bytes that claim a canonical form they do not have.
`.jsx` and `.tsx` inputs refuse at the source boundary, so `normalize` does not accept them.

Canonical code reduces the number of equivalent shapes the analyzer and the
expert agent must handle. A handler with no ZTS6xx errors carries the
`canonical` proof property, and `Proof<Response, "canonical">` can discharge
against it. An advisory in the same band does not deny it: an idiom row reports
a preference about a program that is already correct, and a row whose
precondition fails emits no rewrite, so there would be nothing to act on.
Advisories are counted and printed apart from warnings for the same reason -
they never change an exit code.

## Exit Codes

This table is the one list of the exit codes of `zttp`, `zts`, and
`zttp-runtime`. Code 0 means success. `zttp-runtime` returns only 0 and 1.

| Command | Code | Meaning |
|---|---:|---|
| Every command | 1 | A usage error: an unknown command or flag, a missing or invalid flag value, or two flags that exclude each other. Every other failure also exits 1, unless this table names another code. |
| `zttp check`, `zts check` | 2 | The check found warnings and no errors. |
| `zttp serve`, `zttp test` | 2 | The `--test` fixture file is invalid, holds no test, or cannot be read. A failed test exits 1, and so does `zttp test` when the fixture file does not exist. |
| `zttp serve --replay` | 2 | The trace file cannot be read or is invalid, or the replay stopped on another error. A replay that does not match exits 1. |
| `zttp proofs gate` | 2 | The gate cannot decide. Examples: no git history, a base ref that does not resolve, a changed file that cannot be read or analyzed, an import that the gate cannot follow, or a failing declared capsule. |
| `zttp verify` | 2 | The endpoint does not return a `Zttp-Attest` header. |
| `zttp verify` | 3 | The signature, the digest, or the attestation document is not valid. |
| `zttp verify` | 4 | The key fingerprint differs from the `--trust-key` pin. |
| `zttp verify` | 5 | An HTTP request failed: a status error, a redirect, a timeout, or a transport failure. |
| `zttp verify` | 6 | The receipt is older than `--max-build-age`, or its `signedAt` is missing or in the future. |
| `zts spec-check`, `zttp spec-check` | 2 | The check failed with an internal error. A divergence exits 1. |
| `zts spec-render --check`, `zttp spec-render --check` | 2 | The command cannot read the spec artifact. A stale artifact exits 1. |
| `zts module-spec-render`, `zttp module-spec-render` | 2 | The generated region markers are missing in `docs/virtual-modules/README.md`. |
| `zttp expert` | 2 | The session cannot start: the model provider, its credential or base URL, the stored session, or the project instructions are not usable. |
| `zttp expert --print` | 2 | The compiler veto was not satisfied within the attempt budget. |
| `zttp expert --print` | 3 | A turn budget ended the turn: round-trips, tool calls, or the time limit. |
| `zttp expert --print` | 4 | The approval prompt rejected a verified edit. |
| `zttp dev` | the child code | `dev` exits with the code of its `serve` child when that code is not 0. A child that a fatal signal stops gives 128 plus the signal number. Ctrl+C exits 0. |

## Expert Mode

The current default is DeepSeek:

```bash
zttp auth deepseek
zttp expert
```

To use local LFM, start the developer-managed server and select it explicitly:

```bash
mlx_lm.server --model LiquidAI/LFM2.5-2.6B-MLX-8bit --host 127.0.0.1 --port 8080
zttp expert --provider local
```

Useful modes:

```bash
zttp expert --resume
zttp expert --yes
zttp expert --no-edit
zttp expert --provider deepseek --model deepseek-v4-pro
zttp expert --print "add a GET /health route"
zttp expert --print "..." --mode json
```

| Flag | Purpose |
|---|---|
| `--resume`, `--continue` | Continue the newest session for the current project. |
| `--session-id <id>` | Resume or create a session under this id. |
| `--fork <id>` | Branch a new session from an existing one. |
| `--yes` | Apply every verified edit without prompting. |
| `--no-edit` | Let the model read and analyze files but block all writes. |
| `--provider <name>` | Select `local` or `deepseek` for this launch. |
| `--model <id>` | Start on a model registered for the active provider. |
| `--tools minimal\|full` | Choose the tool preset. `full` is the default; `minimal` is workspace-read-only. |
| `--no-session` | Do not persist this run to `~/.zttp/sessions`. |
| `--no-persist-tool-output` | Persist the session without tool output bodies. |
| `--no-context-files` | Skip the `AGENTS.md` / `CLAUDE.md` project-context walk. The persona and live snapshots still ship. |
| `--print <text>` | Non-interactive: send one message, print the response, and exit. |
| `--mode json` | Emit JSON-encoded turn events to stdout (pairs with `--print`). |

In an interactive session with the asking policy, each verified change set
shows a result card before the question to apply it. The card reports the
verdict, failing tests, lost and gained proof properties, and contract changes.
Before the question, the host runs `zttp test` on `tests/handler.test.jsonl`
against a temporary copy of the project that holds the proposed files. A
failing suite never refuses the change set. `--yes`, `--no-edit`, and `--print`
run no tests. The card is described in
[the user guide](user-guide.md#how-a-turn-runs).

Interactive context commands:

```text
/compact [instructions]
/settings
/contract
/contract drop <name>
```

`/compact` summarizes safe older context with the active model. Optional
instructions add focus but do not replace the fixed summary contract.
`/settings` shows the resolved compaction policy. Persistent overrides load in
order from `$HOME/.zttp/settings.json` and `<cwd>/.zttp/settings.json`; the
project file wins. Only `compaction.enabled`, `maxInputTokens`, `reserveTokens`,
and `keepRecentTokens` are accepted.

`/contract` prints the contract card and offers to add the proven properties to
`requiredProperties` in `zttp.json`. `/contract drop <name>` removes one name.
See [required properties](user-guide.md#required-properties).

The explicit local provider uses `LiquidAI/LFM2.5-2.6B-MLX-8bit` through
non-streaming Chat Completions at the loopback-only `ZTTP_MLX_BASE_URL`, which defaults to
`http://127.0.0.1:8080`. Zttp checks `/health` and `/v1/models` before creating
session files. It never manages the MLX-LM process or falls back to cloud.
The local adapter was tested with MLX-LM 0.31.3 and model revision
`b372ebbb518c0e81617e25d8824427dd9ee1f08c`.

`--model <id>` accepts an exact ID from the static registry, then checks it
against the resolved provider. A model ID never switches the provider. The
resolution order is explicit launch flags, stored resume or fork identity, then
the current DeepSeek default. `/model` lists only models for the active provider, marks the
current one, and persists a valid change.

The local model has a 131,072-token context and an 8,192-token request output
budget. DeepSeek defaults to `deepseek-v4-flash`.

DeepSeek uses the same non-streaming Chat Completions shape as the local
provider, over HTTPS at `DEEPSEEK_BASE_URL`, which defaults to
`https://api.deepseek.com`. The endpoint policy admits only an HTTPS root that
carries no credential of its own; plain HTTP is refused rather than upgraded.
`deepseek-v4-flash` and `deepseek-v4-pro` both declare a 1,000,000-token context
and a 384,000-token output ceiling; zttp asks for 8,192 output tokens per turn.
A DeepSeek turn sends handler source to a third party, which the destination
line under the banner states before the first turn.

The optional DeepSeek key is stored in `~/.zttp/providers.json` with mode `0600`.
The environment variable `DEEPSEEK_API_KEY` overrides the stored value after
DeepSeek is selected. `zttp auth status` prints one line for the DeepSeek key:
the source (`shell`, `file`, or `none`) and a masked form of the key. It
prints a `zttp auth deepseek` hint when no key is set. A final `File:` line names
the key file. The Claude and OpenAI providers were removed, so `zttp auth
claude` and `zttp auth openai` are refused. `zttp auth revoke claude` and
`zttp auth revoke openai` still delete a key stored for them earlier. A session
stored under either provider fails to resume with the stored-provider error until
you pass `--provider local` or `--provider deepseek`.

See [User Guide](user-guide.md) for the normal project flow.
