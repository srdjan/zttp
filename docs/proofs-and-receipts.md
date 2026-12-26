# Proofs and Receipts

This is the single reference for the proof surfaces: the card you read on
every save, the counterexample block that explains a regression, and the
merge gate that carries the verdict into a pull request.

- [Reading the Proof Card](#reading-the-proof-card)
- [Counterexamples in the Live HUD](#counterexamples-in-the-live-hud)
- [The Zttp-Proofs Header](#the-zttp-proofs-header)
- [Proof Gate](#proof-gate)

## Reading the Proof Card

Every time you save a handler, zttp re-runs its analyzers and prints a proof
card: a verdict, the proven surface, and - when something fails - the exact
construct that broke a proof. It is the screen you read on every save. This
guide explains how to read it.

The card comes from one analysis, shown in two places:

- `zttp dev` redraws it on every save, above the live-reload HUD, and
  `zttp test` prints it as the pre-test check.
- `zttp check` prints it once to the terminal for a one-shot run.

### The Stages

The top of the card is a sequence of pass/fail gates. Each must pass before
the next runs:

- `Parse` - the handler is valid ZigTS syntax.
- `Types` - TypeScript annotations check (TypeScript handlers only).
- `Sound mode` - type-directed analysis across operators: no non-numeric
  arithmetic, no mixed-type `+`, no tautological comparisons.
- `Strict ZigTS` - the strict profile, on by default.

A `FAIL` here names the error count. The diagnostics print above the card
with a ZTS code, a source location, and a suggested fix. Fix the first one
and re-save; later stages often clear on their own.

### The Proven Surface

Below the stages, the card lists the properties the compiler proved. Each is
a pill: `[+]` proven, `[-]` not proven. They are grouped. `[-]` means the compiler did not prove the property. It does not mean the compiler found a violation.

**Verification** - structural guarantees about control flow:

| Chip | Proven when |
|---|---|
| `exhaustive_returns` | every path returns a Response |
| `results_safe` | every `Result.ok` is guarded before the value is used |
| `optionals_safe` | every read of a value whose type admits `undefined` is checked first |
| `state_isolated` | no module-scope variable is mutated in the handler body |
| `no_unreachable` | the handler has no dead code |

The `optionals_safe` chip, and the `optional_safe` property in a `Proof` capsule, check a field read, index read, spread, or `for...of` on a value whose type admits `undefined`. A Dict member or index read, and a field read on the `.value` of `requestJson`, `parseJson`, or `parseJsonBytes`, are refused as ZTS201. The chip does not check these cases:

- a read on a value of type `unknown`, which includes a fetch `.json()` value and any value that the source annotates `unknown`;
- a read on `req.headers`, `req.query`, or `req.params`;
- a value of type `T | null`;
- a use that is not a read, call, index, spread, or iteration, such as arithmetic, a comparison, or a value placed in a response payload;
- an expression that the type checker cannot type, such as a string index `s[5].length`.

An unchecked read has a runtime effect. A member read of `undefined` gives `undefined`, so the response drops or misreports the field. A call on it fails with NotCallable and HTTP 500.

**Properties** - behavioral guarantees:

| Chip | Proven when |
|---|---|
| `pure` | the handler calls no virtual modules and makes no call the compiler cannot resolve: it is a pure function of the request |
| `read_only` | every virtual-module call is read-classified and every call resolves to a known function: no state is mutated |
| `deterministic` | no value that can differ between runs, such as a clock read, a random draw, a network response, or stored data, reaches the response, and no control decision on such a value leads to the response |
| `retry_safe` | the same condition as `read_only` |
| `idempotent` | deterministic and retry-safe: safe under at-least-once delivery |

The analyzer decides from module binding metadata whether an export returns a varying value. An export varies when its capabilities include `clock`, `random`, `network`, `sqlite`, or `filesystem`. It also varies when it reads a stateful module, or when it declares `unknown` or `nondeterministic` in its return labels. So the result of `fetch` or `fetchWithRetry`, a cache read, a SQL read, and a rate-limit call count as varying. The rule is `exportVaries` in `packages/zts/src/module_binding.zig`. The flow analysis and the effect rows of helper capsules both use it. A fetch whose result the handler discards does not demote the property. `flow_analyzer_version` 9 introduced this rule.

A control decision on a varying value also demotes `deterministic` when the response follows it. The decisions are an `if`, a ternary, a `match` arm test, an `assert`, `&&`, `||`, `??`, an optional chain, the count of a loop or a callback loop, a callback result that a builtin tests, a selected call target, and a route choice. The mark goes through joins, calls, and module initialization, so a branch whose result the response does not use also demotes the property. The mark is not a data label: `no_secret_leakage` and the other flow properties do not read it. The ZTS500 row names the first such decision, with the text "a branch on a value that varies between requests". A value that reaches the response is named before a branch. `flow_analyzer_version` 10 introduced this rule.

**Security** - data-flow guarantees:

| Chip | Proven when |
|---|---|
| `injection_safe` | no unvalidated user input reaches a SQL or HTML sink |
| `no_secret_leakage` | no secret-labelled value reaches a response body or header, a log, or an egress call (URL, headers, or body). A value from `env("NAME")` with a literal name is secret unless the project policy lists `NAME` in `env.public` |
| `no_credential_leak` | no credential-labelled value reaches a response body or header, a log, or an egress call (URL, headers, or body) |
| `input_validated` | all user input passes a validation step before any egress call |

A write to the cache or SQL is not a sink for these chips. The read side
defends stored data instead. `cacheGet`, `sqlOne`, and `sqlMany` carry the
label that means "could not follow". A handler that returns stored data is
not proven.

A `[-]` pill is not an error. It means the compiler could not prove that
property for this handler, often because the handler legitimately does the
thing the property forbids. A handler that writes to a cache will not be
`read_only`, and that is correct.

A call through a value the compiler cannot resolve, such as
`const f = cacheSet; f(...)`, also leaves `pure`, `read_only`, and
`retry_safe` unproven. The compiler cannot see what
that call reaches, so it does not claim that the call is safe.

A handler with no `Proof<...>` capsule must prove every default property, so a
`[-]` pill on a default property is a ZTS500 error for such a handler. A handler that calls a virtual
module never proves `pure`, so it declares a narrow capsule. `zttp deploy`,
`zttp build`, and `zttp compile` refuse a handler when `zttp check` reports a
spec error, the same rule that `zttp check` and `zttp test` apply.

### Known Limits of the Security Chips

The security chips are not sound proofs in v0.22.3 and earlier. On
2026-10-18, the analyzer accepted a declared capsule for each handler shape
below, and the handler leaked when it ran under `zttp serve`, or the shape
uses the same mechanism as one that leaked. In v0.22.3 and earlier, do not
rely on a security chip for a handler that contains one of these shapes.
v0.24.0 closes every row.

| Shape | Chip that v0.22.3 proved falsely |
|---|---|
| A `let` that is reassigned in an `if` or `else` branch, where one branch holds raw input | `injection_safe` |
| A `let` that carries a value from one `for...of` iteration to the next | `injection_safe` |
| A `push`, `unshift`, or `splice` that is not a statement of its own, for example in an initializer or an `if` condition | `injection_safe` |
| A write through an alias of an array: another variable, an object field, or the array parameter of a callback | `injection_safe` |
| A write into a later element of the array that a `forEach`, `some`, `every`, `findIndex`, or `reduce` callback iterates | `injection_safe`, `no_secret_leakage` |
| A `reduce` callback that logs its accumulator, where the initial value is a secret | `no_secret_leakage` |
| A callback passed to `dictMapValues` or `dictFold` that logs a value from a dict that holds a secret | `no_secret_leakage` |
| A helper that is called in an `if` condition and logs a secret | `no_secret_leakage` |
| A request that is selected by a ternary, such as `cond ? req : req`, before its `authorization` header is read | `no_credential_leak` |
| A secret stored with `cacheSet` and read back with `cacheIncr` | `no_secret_leakage` |
| A callback that is selected by an expression, such as `forEach(cond ? f : g)` | `no_secret_leakage` |
| An `assert` whose message is a secret, in the handler or in a helper it calls: a failed assert returns the message, which becomes the response body | `no_secret_leakage` |
| `unescapeHtml(escapeHtml(req.url))` sent with `Response.html` | `injection_safe` |
| `Array.from(secret, f)`, where `f` logs each character | `no_secret_leakage` |
| A request taken back out of an array, for example `[req].pop()`, before its `authorization` header is read | `no_credential_leak` |
| `Response.json(req.headers)`, which sends every request header, `Authorization` included | `no_credential_leak` |
| A response status computed from a secret, such as `Response.json(data, { status: 200 + secret.length })` | `no_secret_leakage` |
| A request value rendered by `renderToString` as a tag name, as in `h(input, {})`, or as a child of `script` or `style`: the output is not escaped there | `injection_safe` |
| A failed `assert cond;` without a message: the runtime answered with the last value on the stack, such as a local that holds a secret | `no_secret_leakage` |
| `let b;` without an initializer in a block after another block that held a secret: `b` read the secret from the reused slot | `no_secret_leakage` |

The `cacheIncr`, response-status, and `renderToString` rows are fixed after
v0.22.3. The change that fixed `cacheIncr` also marks the results of
`cacheDelete`, `cacheStats`, `rateReset`, and `sqlExec` as unknown.
The two runtime rows are fixed after v0.22.3 in code generation: the analysis
was right about the program, and the runtime did not run it as written.
`packages/runtime/src/server_test.zig` holds their regression tests. Each
other row has a permanent fixture in `packages/tools/src/flow_false_proofs.zig`,
and v0.24.0 refuses each fixture or leaves its property unproven.

The structural chips (`pure`, `read_only`, `deterministic`, `retry_safe`,
`idempotent`) were not part of this check. Treat that as unmeasured, not as
proven.

The env name row is fixed after v0.24.0 (D-014 in [decisions](decisions.md)).
Earlier versions labelled `env("DATABASE_URL")`, `env("SESSION_COOKIE")`, and
`env("STRIPE_SK")` as `config` because the name held none of eight substrings,
so a response that carried the value passed `no_secret_leakage`. Now every
literal `env("NAME")` value is secret unless the project policy lists `NAME` in
`env.public`. A computed name stays secret. The match is exact and case
sensitive. The list is the author's claim: the analyzer does not check it, so a
wrong entry costs the guarantee for that name, and a missing entry costs
precision. Migration: add the names a handler may return to `env.public`.
`env.public` needs `env.allow`, so listing a name there also turns on runtime
allow-list enforcement for the handler. Rebuild contracts, because the flow
analyzer version moved to 8.

The `mask` bound row is fixed after v0.24.0 (D-015 in [decisions](decisions.md)).
Earlier versions treated every numeric literal bound as declassifying. `mask`
reveals the trailing `n` bytes of an input longer than `n`, so `mask(secret, 39)`
on a 40-byte secret revealed 39 bytes and still proved `no_secret_leakage`. A
chain of four calls over slices of one secret revealed all of it. Now the
analyzer accepts only an integer literal bound from 0 to 4 and refuses an
omitted bound. It also requires the text to be an unmodified source value: an
`env()` read, the `authorization` header, or a plain copy of one. A slice, a
concatenation, `trim`, `truncate`, `slugify`, or any other transformation keeps
the secret label. The runtime still reveals 4 bytes when the bound is omitted,
but the analyzer does not rely on that default. Migration: write
`mask(value, 4)` or a smaller literal on the value itself. A handler that
relied on the old rule can lose `no_secret_leakage`, so run `zttp check` again.

`no_secret_leakage` tracks explicit flow only. A branch chosen by a secret is
not a leak to the analysis: `if (secret === guess)` with two different
responses proves the chip, and each response reveals whether the guess was
right. Decision D9 of the flow redesign chose this, because refusing it would
refuse every handler that compares a token. Treat a response that depends on a
secret comparison as a disclosure of that comparison.

### Reading A Failing Chip

When a save demotes a property that was proven on the previous save, the card
adds a `Why:` row naming the regression:

```
Why: -deterministic at src/handler.ts:14: Date.now()
```

It reads as: the `deterministic` property was lost (`-`), the construct that
broke it is at `src/handler.ts`, and that construct is `Date.now()`. Remove
or relocate it and the property returns on the next save. When the construct
is a branch in an imported file, the row and the Counterexample block name
that file, and the line is a line of that file.

### Counterexamples

For properties backed by path or flow analysis, a `[-]` comes with a
counterexample: the concrete input that breaks the proof. It takes one of two
shapes.

An **offending node** is a single source location: the line and column, a
snippet of the breaking construct, and a one-line fix. This is what you get
for `deterministic` and similar path properties. In `check --json`, the
`location` object has a `file` member only when the construct is in an
imported file. A location with no `file` is a place in the checked file.

A **flow chain** is an ordered walk of a tainted value from the call that
produced it to the sink that leaked it, plus the request method and URL that
drives that path. This is what you get for the security properties
(`no_secret_leakage`, `injection_safe`, and the rest).

The live HUD renders a full Counterexample block when a property regresses;
see [Counterexamples in the Live HUD](#counterexamples-in-the-live-hud) for that
block in detail.

### The Proof Trace

Each property carries a proof trace: not just whether it holds, but how the
compiler decided. Read the auto-rendered block in the terminal HUD to see:

- A `summary` in one plain sentence: what was checked and what was found.
- The `kind` of proof. `structural` is a single-pass scan of the IR.
  `path-enumeration` is exhaustive symbolic enumeration of execution paths.
  `flow-trace` is a source-to-sink data-flow taint trace.
- The `counterexample`, when the property does not hold.
- The `resisted` evidence, when a data-flow property *does* hold. This is the
  green-proof mirror of the counterexample: a representative attack the prover
  considered (`attackInput`), the source -> guard -> sink `chain` that defeats
  it, and a one-line `conclusion`. For example, a held `injection_safe` shows
  the SQL/HTML payload it tried, the validator that cleared it (e.g.
  `escapeHtml()`), and the sink it safely reached. A contained secret shows
  that it was read but never reached a response, log, or egress sink. The
  evidence is derived from what the prover observed, never invented: a named
  guard appears only when the validator binding is recovered from the source.
  A chain step gives a place in the checked file as `L<line>`. It gives a
  guard or a sink in an imported file as `<file>:<line>`, and that line is a
  line of the imported file.

The trace is the same data on every surface. `zttp check --json` emits it as
a `proof.proofTrace` object keyed by property name, so agents and CI read the
exact reasoning the HUD shows.

## Counterexamples in the Live HUD

When `zttp dev --watch --prove` recompiles your handler and a proven
property regresses between the previous build and the new one, the proof
card surfaces a Counterexample block. The block is the compiler's way of
saying not just "you broke it" but "here is the construct that broke it,
here is what to do, and here is what fails."

Counterexamples land in the terminal HUD, which writes them into the proof
card frame that stderr already streams.

### What the block looks like

For the `deterministic` property today:

```
|Counterexample: -deterministic at src/handler.ts:14: Date.now()                       |
|  why: remove Date.now(), Math.random(), and performance.now() from the response path.|
```

Two sources fold into one frame: the per-property cause that the
verifier records on `HandlerContract.property_provenance`, and the
actionable hint from the spec discharge catalog. Cause and hint are always
present when a Counterexample renders.

### When the block does not render

The Counterexample block stays empty in three cases that read like a no
news / good news boundary: a save that broke nothing leaves `delta`
without demoted properties; a save that demoted a property without a captured
cause renders a Why row but no block; a fresh `seedInitialProof` pass has no
baseline to diff against, so demotions require another frame. The block is
opt-in by silence; nothing is forced
on a clean session.

### Cause-only versus flow-driven properties

Two classes of property feed Counterexamples differently:

The cause-only set (`deterministic`, `read_only`, `retry_safe`,
`idempotent`, `state_isolated`, `fault_covered`, `authenticated`) is structural. The
verifier classifies the property from the IR and, when it demotes the
property, records a `PropertyCause` with the file line, column, and
snippet that produced the demotion. The Counterexample frame pairs that
cause with the hint catalog in `spec_discharge.suggestionFor` and
renders. A `deterministic` cause that names a branch or a module export
gets its own hint instead of the catalog row. No witness, no replay, no request: the snippet is the
counterexample.

The flow-driven set (`no_secret_leakage`, `no_credential_leakage`,
`input_validated`, `pii_contained`, `injection_safe`) has executable
witnesses. The witness solver in `zts.counterexample.solve` turns a
flow violation's constraint chain into a concrete `Request` plus the
virtual-module stub sequence needed to drive the handler down the
witnessing path. The Counterexample frame does not show the witness. The
expert tools `pi_goal_check` and `pi_repair_plan` return each witness in their
JSON output. The analyzer does not write witnesses to disk.

### Where it lives in the code

- `packages/runtime/src/counterexample_pipeline.zig` builds the preview
  from the contract and the diff. Single-file orchestrator. Owns
  nothing; borrows from contract, label table, and suggestion catalog.
- `packages/runtime/src/proofs/review.zig` defines
  `CounterexamplePreview` and the optional `counterexample` field on
  `ProofCard`.
- `packages/runtime/src/proof_card_tui.zig` renders the block under the
  Why row using the same full-width primitive. One or two rows tall,
  depending on whether a hint is present.
- `packages/runtime/src/live_reload.zig` calls `buildFromDelta` after the
  upgrade verifier produces a verdict, before the swap decision.

### Related reading

[`verification.md`](verification.md) describes the property classifier
that produces the demotions in the first place.
[Sound Mode](typescript.md#sound-mode) covers the type-directed analyses that
sit upstream of the flow-driven property set.

## The Zttp-Proofs Header

The running server sends the `Zttp-Proofs` header. The header grades each
property by the verdict of the proof checker. The server does not print a
compiler claim as a proof.

The value has up to three groups. A semicolon and a space separate the groups.
A comma and a space separate the names in a group. The server leaves out an
empty group.

- `checked=` lists the properties that the checker accepted and derived again
  from the artifact. The names are the property names of `zttp proofs verify`.
- `accepted=` lists the other properties that the checker accepted. The
  checker accepted the grade that the producer stated.
- `claimed=` lists the compiler claims that the checker did not accept. The
  names are the chip names of the proof card.

A property is in the highest group that it reaches. The server orders the first
two groups as the checker orders its properties. The server orders the
`claimed=` group as the proof card orders its chips.

The production policy requires `response_total`, `results_checked`, and
`no_secret_leakage`. The checker accepts only a property that the policy
requires. Other claims, such as `read_only` and `deterministic`, stay in
`claimed=`. A binary that `zttp deploy` builds from the `zttp init` template
sends this value:

```
Zttp-Proofs: checked=response_total, results_checked; accepted=no_secret_leakage; claimed=pure, read_only, stateless, retry_safe, deterministic, no_credential_leakage, input_validated, pii_contained, injection_safe, idempotent, state_isolated, fault_covered, optional_safe
```

The server sends the header only with a verified attestation, so `zttp serve`
and `zttp dev` do not send it. If the server has no group to list, it does not
send the header. The startup log of a deployed binary prints the same three
groups on the lines `Checked:`, `Accepted:`, and `Claimed:`.

The `property_summary` in the signed attestation receipt is different. It is
the claim list of the producer. The producer signs it before any checker
verdict exists, so it does not change. The header grade is a statement of the
running binary.

## Proof Gate

`zttp proofs gate` carries the proof to where review happens: the pull
request. The [compile-time proof flow](user-guide.md#compile-time-proofs)
shows the proof story for one scripted edit; the gate runs the same analysis
across every handler a real branch changed and turns the result into a
merge-decision signal.

### The verdict is the answer to "is this safe to merge?"

For each changed handler the gate compiles the base and head versions and runs
the same `contract_diff` the expert loop uses, then
aggregates one repo-level verdict:

| Verdict | Meaning | Merge signal |
|---|---|---|
| `equivalent` | Surfaces and every response path are identical. | Mechanically safe. A proven no-op. |
| `equivalent_modulo_laws` | Identical after the algebraic laws declared on virtual modules. | Safe. The report lists which laws the proof used. |
| `additive` | New routes/capabilities, nothing removed or changed. | Backward-compatible. |
| `breaking` | A route/capability was removed, a response on an existing path changed, or a critical proven property was lost. | Needs review. The gate fails the check. |

The repo verdict is the worst single handler: one `breaking` handler makes the
whole pull request `breaking`.

A law applies only to two calls whose arguments are all known. The compiler
records a dynamic argument, and a string literal that holds `|`, as the token
`?`. A call with a `?` argument is never collapsed with another call, because
two dynamic arguments may hold different values. Two writes to different
dynamic keys stay two writes.

The same rule applies when the gate compares two paths. A path whose module call
receives a `?` argument is not equal to its twin, because the contract cannot
tell two dynamic values apart. Changing `cacheSet("items", a, ...)` to
`cacheSet("items", b, ...)` is `breaking`. One case stays `equivalent`. The
gate parses the handler source on both sides, and the two syntax trees must be the
same after the gate ignores comments, whitespace, and positions. The handler
must also import only built-in `zttp:` modules. An identical program is then a
no-op, so each `?` is the same expression.

A handler that imports a local file does not qualify. The tree of the handler
is the same whatever the imported file holds, and the imported file may compute
the dynamic argument. Such a handler with a `?` argument is `breaking` against
itself. This is the cost of the rule.

The same rule covers the response status of a path. The compiler reads a status
only where it can prove the runtime answer: `Response.json`, `text`, `html`, and
`rawJson` with no options or an init with no `status` (200), a `status` that is a
literal or a `const` bound to one, `Response.redirect` (302, or its literal second
argument), an integer literal outside 100 to 599 (500), and
a bare `return;` (500). A call by name to a function of the same file has the status
of its value when a `return` is the only statement of that function, such as
`unauthorized()`. Any other returned value has an unknown status: another helper
call, a returned name, a computed or ternary status, a spread, an options value
held in a name, `hole()`, and a `routerMatch` dispatch. The compiler resolves a
returned name in one case only: a `const` bound to a `match` whose arm
returns a `Response`, when every reference to the name is a `return` of it. Any
other reference, such as a closure, an alias, or a helper argument, can change the
response before the return, so the status is then unknown.
An unknown status equals no known status. It equals another unknown status only
for an identical program, under the rule above. Two handlers whose status is
unknown and whose trees differ are `breaking`. The contract writes an unknown
status as `"status": null` (since `path_analyzer_version` 6 and contract `version` 25).
`zts gen-tests` writes no status for such a path, and `zttp test` counts a test
with no assertion as `unchecked`, not `passed`. An unchecked test fails the run
only when it reaches a `hole()`. A critical failure path with an
unknown status keeps `fault_covered` refused. The source is
`packages/zts/src/path_generator.zig#PathGenerator.extractExprStatus`.

The module calls of a path include the calls inside a same-file function that
the handler calls by name, or passes by name as an argument. They include the
calls of an `if` branch that does not return: that branch forks the rest of the
handler, so the path that took the branch carries the calls. Inside a loop body
nothing forks; the calls of such a branch are recorded under the loop, as if
they ran. A `match` arm pattern on the request method or URL constrains its path
as the equal `if` does. These cases stay blind, and a change there can read
`equivalent`:

- a module call in a function reached through an alias (`const h = g; h()`), a
  `let`, a structure, or an imported file, or under a name that the file
  declares twice;
- two `match` arms with the same status whose bodies swap, and any change in a
  value that a pure computation produces;
- a handler with no `return`, which has no behavior path.

When the walk reaches 1024 paths it stops, and the coverage reads `limit
reached`. The behavior set is then not exhaustive, and no property that needs
every path is proven.

### A lost proof

The gate also compares the proven properties of each handler. A property that
was proven at the base and is not proven at the head is a lost proof. A gained
proof never changes the verdict.

Only a critical lost proof makes the handler `breaking`. The critical set is
`retry_safe`, `injection_safe`, `state_isolated`, `no_secret_leakage`,
`no_credential_leakage`, `fault_covered`, `result_safe`, and `optional_safe`.
The live-reload upgrade verifier classifies the same eight as critical. Both
paths read `contract_diff.propertyLossSeverity`.
Every other lost proof, for example `pure`, `read_only`, or `stateless`, is
listed in the report and leaves the verdict as it was. A first log call or
cache read removes several of these properties, and failing the gate on them
would turn ordinary additive edits into failures.

The report lists each lost proof under **Lost proofs** with its severity, and
the summary table shows `N proofs lost` in the "Δ behavior" column. When a
critical proof is lost, the handler is `breaking` whatever its behavior diff
says.

The gate acts on a lost proof only when the handler still analyzes. A handler
that declares the lost property in a `Proof<...>` capsule fails its own
analysis at the head, and the gate stops with exit 2 and names the file.

### A handler with no declared capsule

A handler without a `Proof<...>` return type must prove the whole default
profile. When it misses a default property, the compiler reports ZTS500, and
ZTS501 when it imports `zttp:cache` or `zttp:sql`. Those diagnostics carry the
`implicit_default` mark. The gate accepts a side whose only errors have that
mark, except a ZTS606 row as the next paragraph states, and it compares the
two contracts as for any other handler. The behavior
verdict, the lost proofs, and the critical-loss rule apply unchanged. An added
handler of this kind is `additive`, and a deleted one is `breaking`.

The gate reads the mark. For a ZTS606 row it also reads the code. A ZTS606 row
under the default profile carries the mark, and the gate accepts that row only when its
property is one that the ZTS500 row of the handler names as not held, or the
property of a marked ZTS501 row (`read_only` under a `zttp:cache` or `zttp:sql`
import). The handler already fails that property, so the ZTS606 row adds no
error. A ZTS606
row for a property that the handler still holds stops the gate with exit 2.
When the handler branches on the clock value of a helper, the handler itself
loses `deterministic` and `idempotent`, so its ZTS500 row names them and the
gate accepts the ZTS606 row. When the handler drops that value, the handler
holds both, and only the ZTS606 row shows that the helper breaks them. With no
ZTS500 row for the handler, the ZTS606 row also stops the gate. A declared
capsule that fails, a helper capsule that fails, a ZTS606 under a declared
capsule, the Effects errors (ZTS504 and ZTS506), and every analysis error
still stop the gate with exit 2. The ZTS505 Effects warning does not stop it.
The JSON report gives each handler a `capsule` field, `"implicit"`
or `"declared"`. The Markdown report adds a "no declared capsule" note for an
implicit handler.

### A changed helper

A pull request can change only a helper file, a `.ts` file that exposes no
routes. The gate finds the handlers that import it. It parses every tracked
`.ts` file on the base side and on the head side, without a type check, and it
lists the relative imports with the rule that CHECK uses. It then follows those
imports backward from each changed file, through any number of files. Each
handler found joins the compared set, and the gate compares it as if its own
file changed, with each side reading the helper at its own revision. The
report lists that handler under its own path.

The gate does not analyze a changed helper as a root. A helper that fails its
own analysis, for example with ZTS061, no longer stops the gate. A changed
helper that no handler imports is skipped with the reason
`unreferenced_helper`. A renamed file is listed under both paths, so a handler
that still imports the old path reaches a changed file.

The blindness is the one that applies to an edit inside a handler. The contract
diff compares behavior paths, status, and effects. It does not compare a value
that a helper computes. A helper that gains `fetch` or a cache write changes
the effects of its importer, and the handler loses `retry_safe` or
`fault_covered`. A helper that only changes a returned string is `equivalent`.

The gate exits 2 when it cannot follow a path to a changed file. A handler that
reaches a changed file must have all its relative imports followed on both
sides. A deleted or renamed helper that the handler still imports, an
extensionless import specifier, a chain deeper than eight files, and a helper
that fails its type check each give exit 2. A tracked file that does not parse
also gives exit 2 when it is a handler candidate and its text names a changed
file, because its imports are unknown.

### Local use

```bash
# Compare the working tree against the default base (origin/main, then main).
zttp proofs gate

# Pick the range explicitly, and emit the machine verdict for scripting.
zttp proofs gate --base origin/main --head HEAD --format json
```

Exit code: `0` safe (equivalent / additive), `1` breaking or a usage error, `2`
a git error, or a changed `.ts` file the analyzer could not read. A file that
fails to analyze is never classified: calling it additive or skipping it would
hide a route the branch removed, so the gate names the file and stops. The
Markdown form is a ready-to-paste PR comment; the JSON form
(`zttp.proof-gate.v1`) carries the per-handler verdict, behavior delta,
surface delta, counterexamples, and `lostProperties`: an array of
`{"property", "severity"}` objects, empty when no proof was lost. The key is
an addition, so the schema name does not change. A counterexample carries the
`status` of the path, and `null` when the status is unknown or the change is a
route-level change that has none (this was `0` for a route-level change before
contract version 25).

Flags:

- `--base <ref>` before side. Default `origin/main`, falling back to `main`.
- `--head <ref>` after side. Default: the working tree.
- `--format md|json` default `md`.
- `--out <path>` write the report to a file instead of stdout.

Files that are not handlers (a changed `.ts` with no routes and no
behavior paths, i.e. a config or library module) and files under `tests/`,
`fixtures/`, or matching `*.test.*`/`*.spec.*` are skipped, and listed as such
in the report. An added file is skipped for the same reason: it counts as
`additive` only after the analyzer proves it is a handler.

### GitHub Actions

The example workflow posts a sticky proof comment on every pull request and
fails the check on `breaking`. Copy
[`docs/examples/proof-gate.yml`](examples/proof-gate.yml) to
`.github/workflows/proof-gate.yml` in your project, and copy
`scripts/proof-gate.sh` too. The zttp repository does not run this workflow.

```yaml
on: pull_request
permissions:
  contents: read
  pull-requests: write
# checkout with fetch-depth: 0 so `git show <base>:<path>` can read the
# before side, build zttp, run scripts/proof-gate.sh, post the comment,
# then exit 1 when the verdict is `breaking`.
```

To merge a deliberate breaking change, add the `proof-override` label to the
pull request; the gate still posts the comment but does not fail the check.

### Relationship to other proof surfaces

- `zttp dev --prove` and the terminal HUD show the verdict to the author on
  save. The gate shows it to a reviewer at merge time.
- `zttp proofs show` / `diff` re-render a single ledger entry. The gate
  aggregates across a git range.
