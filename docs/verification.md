# Compile-Time Handler Verification

zttp can statically prove your handler function is correct at compile time. Enabled via `-Dverify` at build time, zero cost when disabled.

## Usage

```bash
# Build with verification
zig build -Dhandler=handler.ts -Dverify

# Combine with other flags
zig build -Dhandler=handler.ts -Dverify -Doptimize=fast
```

Verification runs after parsing and before bytecode generation. If any error-severity diagnostic is found, the build fails with a non-zero exit code. Warnings are reported but do not fail the build.

## Why This Works

zttp's `zts-model-1` TypeScript subset bans most sources of non-trivial control flow:

- No `while`/`do-while` (no back-edges)
- No `try`/`catch` (no exceptional paths)
- No `goto`, no labeled statements

`break` and `continue` are allowed within `for-of` loops. Both are forward jumps only (break jumps past the loop end, continue jumps to the next iteration) and do not introduce back-edges, so the verification invariant holds.

The only control flow is: `if`/`else` (forward branching), `match` (exhaustive forward branching), `for-of` (bounded iteration with `break`/`continue`), `assert` (guard with early return), and `return` (function exit). The IR tree IS the control flow graph. Verification is a recursive tree walk, not a fixpoint dataflow analysis.

## Checks

### 1. Exhaustive Response Returns

Every code path through the handler must return a Response. A helper whose declared return type does not admit `undefined` must also return on every path. A bare `return;` in such a function is ZTS204. The handler and each route function must accept one `Request` and return a `Response` (ZTS203 and ZTS204). A dispatch `found.handler(...)` must pass the `Request`: a call with no argument is ZTS202, and an argument of another type is ZTS203. The verifier recursively determines whether each statement always, never, or sometimes returns:

- `return` - always returns
- `if` without `else` - sometimes (even if the then-branch returns)
- `if`/`else` where both branches return - always returns
- `for-of` - never (iterable could be empty)
- `var_decl`, `expr_stmt` - never returns

**Triggers when:** the body of a handler or of such a helper does not return on every code path.

```
verify error[ZTS302]: not all code paths return a Response
  --> handler.ts:2:17
   |
  2 | function handler(req: Request): Response {
   |                 ^
   = help: end every branch of the handler with a return statement
```

**Fix:** add `else` clauses, `match(...).otherwise(...)` / `.exhaustive()` arms, or trailing return statements.

### 2. Result Checking

Values from Result-producing virtual module calls (`jwtVerify`, `validateJson`, `validateObject`, `coerceJson`, `decodeJson`, `decodeForm`, `decodeQuery`, `decodeFormMultipart`) must have `.ok` checked before `.value` is accessed.

The verifier tracks result bindings through the control flow tree:

```typescript
import { validateJson } from "zttp:validate";

function handler(req: Request): Response {
    const result = validateJson("user", req.body ?? "");

    // ERROR: accessing result.value without checking result.ok
    return Response.json(result.value);
}
```

```
verify error[ZTS303]: result.value accessed without checking result.ok first
  --> handler.ts:7:32
   |
  7 |     return Response.json(result.value);
   |                                ^
   = help: check result.ok before accessing result.value:
           if (result.ok) { ... result.value ... }
```

**Recognized checks.** The verifier recognizes two `if` conditions on a `const` that holds a Result call: `result.ok` and `!result.ok`. It recognizes no other form. `result.ok === true`, `result.isOk()`, and `result.isErr()` are refused.

- In the arm where `result.ok` is true, `.value` can be read.
- In the arm where `result.ok` is false, `.error` and `.errors` can be read.
- When the then arm always returns, the opposite polarity holds for the rest of the block. After `if (!result.ok) { return ...; }`, `.value` can be read.
- `.error` can also be read as the left operand of `??` or as the object of `?.`, because those forms give a fallback when the Result holds no error.

**Refused uses.** The verifier refuses each use of a Result that it does not model, with ZTS303. These uses are refused:

- an alias (`const other = result`) or a reassignment of the binding;
- a Result passed to a function, returned, put in an object or array, or spread;
- a method call on the binding, and a computed key that is not a string literal;
- a member read on a Result call that is not bound to a `const`;
- a `match` on the Result itself.

Each refusal names its shape in the ZTS303 message. An unguarded `.value` read keeps the message `result.value accessed without checking result.ok first`. Other shapes have their own message and help: an `.error` read, an `.error` read on the ok path, a check that the proof does not recognize, a closure read, a read inside `assert`, an unknown member, a computed key, a method call, an alias, a function alias, an argument, a returned Result, an object or array member, a spread, a `match`, an unbound call, an ambiguous captured name, a deep expression, and any other use. The source of the messages is `packages/zts/src/result_use.zig#ResultShape`. The shape changes the text and the repair plan only. It never changes which programs the verifier refuses.

A Result can be passed to a `zttp:result` export that takes a Result, such as `unwrapOr(result, fallback)`. `collectAll` takes an array literal of Results. `andThen` and `orElse` take an arrow function whose expression body returns a Result. A closure starts with no checks: a closure that reads `.value` checks `.ok` itself. The verifier checks every function of the file, not only the handler.

### 3. Unreachable Code

Statements after an unconditional return in a block. Severity: warning.

```
verify warning[ZTS304]: unreachable code after return statement
  --> handler.ts:4:5
   |
  4 |     const x = 42;
   |     ^
   = help: remove the unreachable code, or restructure the control flow
```

### 4. Unused Variables

Declared variables that are never referenced. Severity: warning. Suppress by prefixing the name with `_`.

The check is scope-aware: a variable used only in a nested scope that shadows an outer declaration does not count as a use of the outer binding.

```
verify warning[ZTS305]: declared variable is never used
  --> handler.ts:3:5
   |
  3 |     const temp = computeValue();
   |     ^^^^^
   = help: remove the unused variable, or prefix with '_' to suppress this warning
```

### 5. Non-Exhaustive Match

End a match with `.exhaustive()` after covering every value of the matched type.
Several arms may split one case. Use `.otherwise(callback)` for remaining values.

```
strict error[ZTS603]: match expression must be exhaustive in strict ZigTS
   = help: missing pattern: { kind: "c" }. Add a .with(pattern, callback) arm, or end the match with .otherwise(callback).
```

The type checker reports ZTS205 for the same missing case when the strict
check is absent. ZTS216 reports the first unreachable arm, including an
`.otherwise()` after the preceding arms cover every value.

### 6. Exhaustive Optional Handling

These virtual module functions return optional values (`T | undefined`):

- `env("KEY")` - returns `string | undefined`
- `cacheGet("ns", "key")` - returns `string | undefined`
- `parseBearer(header)` - returns `string | undefined`
- `routerMatch(routes, req)` - returns `object | undefined`
- `negotiate(acceptHeader, supported)` - returns `string | undefined`
- `sqlOne(name, params)` - returns `object | undefined`

The verifier tracks these optional bindings and requires them to be narrowed
before use. Using an optional value as a function argument, object property
value, numeric operand, or string-array element without first checking for
`undefined` is an error.

```typescript
import { env } from "zttp:env";

function handler(req: Request): Response {
    const appName = env("APP_NAME");

    // ERROR: optional value used without checking for undefined
    return Response.json({ app: appName });
}
```

```
verify error[ZTS308]: optional value used without checking for undefined
  --> handler.ts:6:30
   |
  6 |     return Response.json({ app: appName });
   |                              ^
   = help: check before use: if (val !== undefined) { ... }
           or provide a default: val ?? "fallback"
```

A field read, index read, spread, or `for...of` on a value whose type may be `undefined` is refused as ZTS309, in every function of the file:

```
verify error[ZTS309]: read on a value that may be undefined, without checking for undefined
```

The type checker gives each such value its `undefined`. An index read `xs[0]` is `T | undefined`. So are an optional field, a `p?.q` result, an array callback parameter, and a member that one union member lacks, such as `x.age` with `x: P | string`. So is the `error` of a `zttp:validate` or `zttp:decode` Result after `!r.ok`, because a schema failure leaves it absent. So is a Result `value` whose type admits `undefined`, after `r.ok`. A read of `ps[0].age` on an empty array is refused until the code binds `ps[0]` to a `const` and checks it.

At run time, a member read of `undefined` gives `undefined`, so the response drops or misreports the field. A call on `undefined` fails with NotCallable and HTTP 500.

**Recognized narrowing patterns:**

The type checker decides where a name is present, so ZTS308 and ZTS309 accept the same guards as the type rules. [Optional Narrowing](typescript.md#optional-narrowing) gives the rule.

- `if (val !== undefined) { ... }` - explicit check narrows in then-branch
- `if (val === undefined) { return ...; }` - explicit check with early return
- `if (a === undefined || b === undefined) { return ...; }` - both names are present after the `if`
- `if (val !== undefined && ready) { ... }`, `!(...)`, and `assert(a !== undefined && b !== undefined)` - compound checks
- `const x = env("KEY") ?? "default"` - nullish coalesce resolves at declaration
- `val = "override"` - an assignment of a value that is never `undefined` makes the name present. After an `if`, the name is present when it is present at the end of each branch that reaches that point. An assignment in a loop body removes the check for the code after the loop
- `val?.prop` - optional chaining is safe (not flagged)

**What `optionals_safe` does not check.** Each item below passes the property without a check:

- A read on a value of type `unknown`. This includes a fetch `.json()` value and any value that the source annotates `unknown`.
- A read on `req.params`.
- A value of type `T | null`.
- A use that is not a read, call, index, spread, or iteration: arithmetic, a comparison, or a value placed in a response payload.
- A read on an expression that the type checker cannot type, such as `u.a.b` with `u: unknown`. A call on such an expression is refused as ZTS201. A string index such as `s[5]` is refused as ZTS201.

A Dict member or index read is refused as ZTS201: use `dictGet`. The `.value` of `requestJson`, `parseJson`, and `parseJsonBytes` is a JSON value. A field read on it is refused as ZTS201. Decode the value with `decodeJson` and a schema, or check `isDict(v)` and read with `dictGet(v, key)`.

### 7. State Isolation (Cross-Request Safety)

The verifier detects module-scope variable mutations inside the handler body. Since handlers are re-invoked per request with fresh scope, mutating a module-level `let` binding would leak state between requests.

The check walks all assignment nodes in the handler body, and all calls to `push`, the one mutating array method of the profile. If the target is an identifier whose binding has a scope_id less than the handler's scope_id (meaning it's declared at module level), the verifier emits a `module_scope_mutation` error.

```typescript
// ERROR: handler mutates module-scope variable
let counter = 0;

function handler(req: Request): Response {
    counter = counter + 1;  // verify error: module_scope_mutation
    return Response.json({ count: counter });
}
```

Fix: use `const` for module-level declarations, or move mutable state to `zttp:cache`.

A member or index write gets the same error when its base is a builtin such as `Math` or `parseInt`, a module-scope binding, or a local initialized from one of them. The check follows one level of alias. It does not follow an alias through a call or a member chain.

A mutating array method writes through its receiver, so the same rule applies to the receiver: `seen.push(1)`, `store.items.push(1)`, and `const a = seen; a.push(1)` all get the error. A copy such as `const xs = [...seen]; xs.push(1)` does not. The verifier does not test a receiver that is a call result, such as `getStore().items.push(1)`. The flow evaluator below covers that shape.

The verifier also visits every other function of the program: a helper declared before or after the handler, a top-level arrow, a function in an object literal, and a function nested in any of them. A write or a mutating array method call in such a function, on a module-scope binding, a builtin object, or an alias of one, sets `state_isolated` to false. The write is a `module_scope_mutation` warning that names a helper. It is not an error. A capsule that demands none of `state_isolated`, `pure`, `stateless`, `read_only`, `retry_safe`, `deterministic`, and `idempotent` still compiles. A capsule that demands one of them, and a handler with no capsule, stop at ZTS500.

The helper sweep does not follow calls. A helper that only module initialization calls therefore also clears `state_isolated`. That result is conservative. Code at the top level outside a function is module initialization and is not tested. The verifier does not model a write through a function parameter, such as `p.hits = 1` or `p.push(1)` where `p` is an argument. The flow evaluator below covers that shape.

The runtime does not freeze builtin objects. A handler with no accepted certificate runs on `.reuse_bounded_by_count`: one runtime serves up to a fixed count of requests. State that such a handler writes, in a module-scope binding or in a builtin object, can cross requests within that count. The check above keeps that handler from proving `state_isolated`, which is the property that allows wider reuse.

The result feeds into `HandlerProperties.state_isolated`. When no module-scope mutations are detected, `state_isolated` is proven true, enabling safe multi-tenant handler sharing. A contract built without `precompile --verify` leaves `state_isolated` false. `false` on any property means unproven, not violated.

A write to shared state also removes six other properties. When the verifier ran and found a module-scope mutation or an unresolved route dispatch, `pure`, `stateless`, `read_only`, `retry_safe`, `deterministic`, and `idempotent` are not proven. A response can then depend on state that earlier requests wrote. The virtual-module effect row does not see a write to module state, so `clearSharedStateProperties` in `packages/tools/src/precompile_check_run.zig` applies the verifier fact. A contract built without verification keeps these properties.

The flow evaluator supplies a second fact that removes the same seven properties. It follows each request through the handler, the helpers that it calls, and the modules that it imports. It records each write that the request makes to state that outlives the request: a module binding, a builtin object, a capture of module initialization, or an object that one of them reaches. This covers what the verifier does not name: a write through a helper's parameter, through a call result, through an element read, or through an alias that the verifier does not follow. Calls to `push`, the one admitted mutating array method, count too. A write during module initialization does not count. An evaluation that cannot follow the handler, for example after an unknown callee or at the step budget, also counts, because it proves nothing about state. `flowSharesState` in `packages/tools/src/precompile_check_run.zig` holds this rule. CHECK, the single-module compile, and the graph compile each read it. One evaluation of the entry handler covers the whole module graph, so a dependency needs no separate evaluation.

A write that only the flow evaluator finds is a ZTS310 warning at the write, in the file that holds it. A write that the verifier names is not reported twice. The ZTS500 hint of a property that a write removed names the line of the first write in the entry file. A property that another cause removed, such as `Date.now()` for `deterministic` or a `zttp:cache` write for `read_only`, keeps its own cause and hint. When the entry file has no write, the hint names the file and the line of the earliest write in the dependency that runs first, for example "demoted at dep.ts:4:12". The remedy then asks to remove every write that a ZTS310 row names, because the hint names only the first write. A property that a dependency removes for another reason gets no write in its hint, because removing the write does not restore it. CHECK, the single-module compile, and the graph compile choose the write with the same rule (`firstWriteCause` in `packages/tools/src/precompile_check_run.zig`).

The flow evaluator follows a function export and an `export const` with an initializer. One copy of a `const` binding after the exporting module initializes is exact. The copy keeps its origins, so a write through an imported array reaches the exporting module's site. Admission refuses `export let` and `export var`, and the parser refuses re-exports and export lists.

The fact covers the JavaScript heap only. A native store stays with the effect row: `zttp:cache`, SQL, and the per-pool `zttp:ratelimit` store. One allocation site stands for every object that it creates. Module initialization and a request use different sites, so a request-local object from a shared factory does not count as module state. Two request allocations behind the same call, and a closure capture, can still share a site. The result can then remove a property that holds. It cannot prove one that does not hold.

### 8. Author-Declared Proof Discharge

The verifier resolves the handler's active spec set and discharges each
name against the classified `HandlerProperties`. When the handler declares
no `Proof<T, P>`, every supported v1 spec is active by default, except the
opt-in name `authenticated`. A `Proof<T, P>` on the handler return type narrows the active set to exactly
the names in the annotation. The machinery lives in `spec_discharge.zig`
and runs after the analyzer pipeline so it has access to the full property
set plus the imported module list.

```typescript
type Guardrails<T> = Proof<T, "idempotent" | "deterministic">;

function handler(req: Request): Guardrails<Response> {
    return Response.json({ now: Date.now() });
}
```

Three diagnostic codes:

- **ZTS500 - spec_not_discharged**: the corresponding property field is
  false. Cause-only specs (`deterministic`, `read_only`, `retry_safe`,
  `idempotent`, `state_isolated`, `fault_covered`, `authenticated`, `pure`, `stateless`,
  `result_safe`, `optional_safe`, `canonical`, `cost_bounded`) include a
  per-property `Try:` suggestion. Counterexample-rich specs
  (`no_secret_leakage`, `no_credential_leakage`, `input_validated`,
  `pii_contained`, `injection_safe`) include a falsifying request body.
  `cost_bounded` discharges when the worst-path module-call count has a
  finite envelope; its suggestion points at literal arrays, `range(n)`,
  `.slice(0, k)`, SQL `LIMIT n`, or schema `maxItems`.
- **ZTS501 - spec_incompatible_with_import**: the spec contradicts an
  imported module. v1 fires for `Proof<Response, "read_only">` against
  `zttp:cache` or `zttp:sql`. ZTS500 is suppressed for the same
  name so the agent does not enter repair against a contradiction.
- **ZTS502 - spec_unknown_name**: the declared name is not in the v1
  set. A helper function that declares a handler property also gets ZTS502.

Diagnostics are stored on `HandlerContract.spec_diagnostics`. Surfaces:
the live HUD, the proof ledger
(`declaredSpecs: [{name, discharged, diagnosticCode?,
diagnosticMessage?, sourceLine?, sourceColumn?, sourceSnippet?}]` per
swap event; the diagnostic fields appear only on failed specs),
`zts check --json` (`declared_specs` as the effective active set and
`spec_diagnostics` arrays), and the `pi_specs_status` agent tool. See
[user-guide.md](user-guide.md#author-declared-proofs) for the author-side
view.

### 9. Proof-Carrying Functions

Spec discharge also runs per helper. A `Proof<T, "...">` annotation on a
helper's return type is discharged against the facts effect inference
and path-return analysis prove about that function (`function_specs.zig`),
for the v1 capsule set `total`, `pure`, `read_only`, `deterministic`.
Helper failures reuse ZTS500 / ZTS502, each carrying a `function`
attribution. A helper in the entry file that the handler reaches, and that
breaks a property the handler's `Proof<T, P>` demands while carrying no capsule
for it, gets **ZTS606 - missing_capsule**: the proof cannot compose across that
call boundary. A function in an imported module gets no ZTS606.
When the handler declares no capsule, the demanded set is the default profile.
The ZTS606 row then carries the `implicit_default` mark, and its text names the
default profile. Its remedy points at the capsule that the ZTS500 row of the
handler suggests.
A helper that writes state that outlives a request does not prove `pure`,
`read_only`, or `deterministic`, with or without a capsule. The flow
evaluator decides this for a helper that a request runs, from the
helpers on the stack of each write (section 7). For a helper that no
handler runs, the verifier decides it from a ZTS310 write in its body or
in a function that it calls. A helper that a `const` binds to an arrow
function or a function expression is held to its capsule as a `function`
declaration is.
The same discharge runs on each helper of a dependency module, for its
`Proof<...>` and its `Effects<...>` ceiling, after the flow evaluation of
the whole graph. CHECK, the graph compile, and `zttp build` refuse a
helper capsule that does not hold, whether a module calls the helper or
not. A call to a file import clears `pure` and `deterministic`, so only
`read_only` composes across files. A helper that calls or holds a
function of another file that writes module state does not prove
`read_only` either, whether a request runs the helper or not: each module
marks each export that reaches a write the verifier named, including an
object that holds a writer, and the mark crosses each import. The
finding names the import when the helper reaches it directly. A write
that only the flow evaluator finds, such as a push through a parameter,
marks no export, and without `--verify` no write marks one.
ZTS606, the public-helper rules
ZTS610 and ZTS611, and the `proofCapsules` and `effectCapsules` arrays
cover the entry module only.
Each helper finding (ZTS500, ZTS502, ZTS503 to ZTS505, ZTS606, ZTS607)
names its location as the file, line, and column of the helper's
declaration. A handler-level finding names the handler's location.
`computeProperties` intersects the handler's classified properties with
its call-graph-composed effect row, so a property the handler claims
also accounts for every helper it transitively calls. `zts check
--json` adds a `proofCapsules` array; see
[zts-expert-contract.md](internals/zts-expert-contract.md).

For relative imports, effect analysis uses the sibling's exported value and its transitive effects.
Writes can block `read_only` and `retry_safe`. Cache reads can block `stateless`.
Egress includes outbound calls that a sibling makes.
Missing files, missing exports, parse failures, cycles, and depth limits leave effects incomplete.
Incomplete effects cannot establish an absence of writes or egress.
With incomplete effects, `has_egress` reports possible egress. The proof trace identifies the incomplete analysis.

CHECK computes these effects when building the imported module graph for flow analysis (reusing the compiled modules when a graph check already built them).
CHECK retains a separate fault traversal, with its existing read order and stopping rules (D-006 in [decisions.md](decisions.md)).
Graph extraction uses the loaded compilation parsers and makes no additional reads for effect summaries.
The entry contract receives these facts before merging. The build of a handler with file imports merges each dependency into the entry contract, and the merged contract keeps real aggregate properties. See [Handlers with file imports](#handlers-with-file-imports).
Legacy capability and purity charging remains conservative for relative imports.

A witness drives each `fetch` that a
branch tests to the response the branch needs: status 503 behind `!res.ok`
or `res.status !== 200`, status 200 on the success side, and a status that
takes the branch for any other status comparison.

### 10. Capability Capsules

`Effects<T, "...">` is the capability dual of `Proof<T, "...">`. Where a
proof property declares a guarantee, an `Effects<...>` annotation
declares a *ceiling*: the function's inferred capability row may be no
wider than the named set. Discharge is the inverse direction of proof
discharge - checked `inferred ⊆ declared` against the row
`effect_inference.zig` computes from real call sites. A reached
capability outside the ceiling is **ZTS503**, an unknown capability name
is **ZTS504**, and a declared-but-unreached capability is the warning
**ZTS505**. The vocabulary is the runtime capability set (`env`,
`clock`, `crypto`, `network`, ...).

The same annotation on the handler's return type is a **budget** that
bounds every reachable helper. A capability the handler reaches directly
outside the budget is **ZTS506**; one a reachable helper introduces is
**ZTS607**, attributed to that helper by `contract_builder.zig`.
The declared budget is recorded in `contract.json` under
`sandbox.declaredBudget`. `zts check --json` adds an `effectCapsules`
array alongside `proofCapsules`.

Where a ceiling goes is decidable rather than optional: an exported function
with a nonempty inferred row must declare one (ZTS610), and a module-internal
function must not (ZTS623), because the compiler infers the internal row and
the handler's budget already bounds it.
The budget and every ceiling are discharged only against inferred facts
from real function bodies, never an assumed claim. The opt-in
`zts check --require-export-capsules` docs mode additionally warns
(**ZTS508**) when an exported helper carries no `Proof<...>` capsule.

### Runtime Optimizations from Verification

Some verified facts control runtime behavior, but they cross different trust
boundaries:

- **Route pre-filtering**: integrity-validated, statically enumerated routes reject non-matching requests at the HTTP layer before entering JS (`contract_runtime.zig`).
- **Response memoization**: only an accepted deployed certificate can promote `deterministic` and `read_only` for this purpose. The shipped production policy accepts neither property, so this cache remains off today. A future policy must also require a contract showing that the handler reads no request headers or body. The cache key is method plus URL, so header/body-dependent handlers are excluded. Cached responses include an `X-Zttp-Proof-Cache: hit` header (`proof_adapter.zig`). Development, live reload, and `-Dhandler` execution carry no accepted artifact certificate and do not activate this cache.

Both rely on the same property that makes verification tractable: the IR tree is the control flow graph, with no back-edges and no exceptions.

## Exhaustive Path Analysis

A contract build (`-Dcontract`) runs compile-time exhaustive path enumeration and fault coverage analysis.

### Path Generator

The `PathGenerator` (`packages/zts/src/path_generator.zig`) walks the handler's IR tree, forking at every branch point (`if`/`match`) and I/O success/failure boundary. Each fork produces a test case representing one complete execution path through the handler. This exploits the same property that makes verification tractable: the IR tree IS the control flow graph (no back-edges).

For Result-producing calls (`jwtVerify`, `validateJson`, `decodeJson`, etc.), the generator forks into both the `ok: true` and `ok: false` paths. For optional-producing calls (`env`, `cacheGet`, etc.), it forks into defined and `undefined` paths. For `fetch` and `fetchWithRetry`, `res.ok` forks the same way: the generator reads the export's declared return type, and a record with a required `ok: boolean` field, on an export that has a failure severity, makes `res.ok` a success or failure fork. The generated test stubs the failing fetch with a 503 response and the succeeding fetch with a 200. A comparison of `res.status` with a number literal (`!== 200`, `=== 200`, or the same with the literal on the left) forks the same way, because it is the complement of `ok` (`ok` is a status from 200 to 299, and `fetch` does not follow redirects, so a 3xx reaches the handler). A comparison that leaves some non-2xx status on the success side, such as `>= 300`, `>= 400`, or `=== 404`, is an ordinary branch and is not a fork: the generated test stubs the call with a status that takes the branch, and the failure path still needs a `res.ok` check. A status first read into a `const` is not recognized.

### Fault Coverage Analysis

The `FaultCoverageChecker` (`packages/zts/src/fault_coverage.zig`) analyzes the generated paths against `FailureSeverity` annotations on each virtual module function:

| Severity | Functions | Meaning |
|----------|-----------|---------|
| `critical` | `jwtVerify`, `validateJson`, `validateObject`, `coerceJson`, `decodeJson`, `decodeForm`, `decodeQuery`, `decodeFormMultipart`, `verifyWebhookSignature`, `rateCheck`, `sseEvents` | Auth, validation, signature, rate-limit, and SSE stream parsing failures must not produce 2xx |
| `expected` | `cacheGet`, `cacheSet`, `env`, `sqlOne`, `negotiate`, `routerMatch`, `parseIso`, `parseBearer` | Cache misses, missing env vars, absent query/match/parse results, and unmet negotiation are normal degradation. A failed `cacheSet` can leave an earlier value in place. |
| `upstream` | `fetch`, `fetchWithRetry` | An external service failure. These calls return the fetch response record. The `res.ok` and status forks cover them. A 2xx answer can be an intended fallback. |

The checker warns when a critical I/O failure path (e.g., `jwtVerify` returning `{ok: false}`) produces a 2xx response. This is a structural pattern overwhelmingly correlated with bugs. Cache misses returning 200 are correctly classified as graceful degradation and do not trigger warnings.

A function with severity `none` is not counted. That is not a claim that the
function cannot fail. `severity_census.zig` lists each exception with its
reason. For example, validation calls count a missing schema where the schema
is used.

Every call to a failable function counts as its own site, keyed by call site. Two calls to `jwtVerify` are two sites, and a failure path for one does not cover the other. `fault_covered` is proven only when all of these hold:

- every counted site has a failure path (a branch on its failure, or a `??` fallback on an optional export);
- no failable call sits where the walk cannot see it: inside a nested function or callback, inside a helper, inline in an expression, as a call argument, as a `match` scrutinee, or in a branch that does not return. The analysis fails closed on such a call: the property is unproven, and the trace names the first call;
- every import that is not a builtin module was scanned and holds no failable call. A sibling file imported with `./` or `../` is scanned whole, with its own imports in turn. An unreadable or unparsable file, a chain deeper than eight files, a bare package specifier, and a partner module each block the property, because no failure model reaches them. The trace names the import line and the file;
- the enumerated paths are exhaustive (a loop walked once, recursion, a path limit, or a condition with more than 256 ways to take its value makes them a summary, which blocks the property);
- a condition counts every way it can be true and every way it can be false, through `&&`, `||`, and `!`. `if (!auth.ok && req.method === "POST") { return 401; }` falls through when the check fails on a GET too, so that path is enumerated, and a 2xx on it is a critical warning. `if (auth.ok || req.method === "POST") { return 200; }` returns 200 when the check fails on a POST, and that path is a critical warning too. A failable call tested by a later operand can have failed even when short-circuit evaluation skips the test, so that case is enumerated as well;
- no critical failure path returns 2xx;
- no path returns 2xx, or a status that the analysis cannot read, without reading the result of each critical call that it made. A handler that calls `verifyWebhookSignature`, answers 200 to a PUT request, and only then reads the result does not hold the property.

A refusal for one of the last two reasons names the line of the response and the critical call.

A handler with no failable I/O site holds `fault_covered` when the other conditions hold: the path set is exhaustive and no import holds a failable call. There is no site to cover. The proof trace says the property holds because the handler has no failable site. Path analysis version 4 refused this case, so the first example in the user guide failed `zttp check`.

A 2xx fallback on an upstream failure does not block the property. It is reported in `upstreamFallbackSites` and the proof trace summary.

A handler that proved `fault_covered` under an earlier analysis can lose it
when a `fetch` moves into a callback. Path analysis version 8 also refuses a handler that
assigns a new value to the name that holds the result of a check, a handler that returns 2xx
under `ok || other` when the check failed, and a handler that returns 2xx on a path that never
reads the check. The upgrade verifier
(`packages/tools/src/upgrade_verifier.zig`) classifies a lost `fault_covered` as a critical
regression. The policy hash includes the path analysis version. An older
contract no longer matches and is rebuilt.

Results appear in:
- `contract.json` under the `faultCoverage` section
- `HandlerProperties.fault_covered` flag
- Deployment manifest tags (`zttp:faultCovered`)

### Caller Authentication

The property `authenticated` says that each request that the handler does not refuse
passed a check of its caller. It is opt-in: name it in the `Proof` type of the handler, or
in `requiredProperties` in `zttp.json`. `packages/zts/src/auth_coverage.zig` reads the same
paths as the fault coverage analysis.

Two exports are a check: `jwtVerify` and `verifyWebhookSignature`. Each request path must
end in one of these two ways:

- a check that the analysis trusts passed on the path;
- the path returns a known status of 400 or more, and it runs no guarded effect.

A guarded effect is a write to the cache or the database, a `fetch` call, `rateReset`, or
`schemaDrop`. A log call and `rateCheck` are not guarded, so a handler can log or limit a request
before the check.

The analysis trusts a check only when its arguments are correct:

- The key is `env("NAME")` with a literal name. The policy must not list the name in
  `env.public`. A fallback other than `""` is refused, because a caller can know a literal key.
- The payload of `verifyWebhookSignature` is `req.body ?? ""`, or an array `join` that has the
  body as one element. Some services sign a time and the body together.
- The signature or token is a header of the request. A bearer header can go through `parseBearer`.

ZTS500 names the first reason for a refusal, with its line. The property also refuses these
correct handlers, because the analysis cannot read them:

- a check inside a helper function;
- a loop, recursion, or a `routerMatch` table in the handler;
- a public route beside a protected route, such as `GET /health`;
- a comparison with `timingSafeEqual`;
- a write in an imported file, or an imported file that the analysis cannot read;
- a write to a property of the request, or to a property of a value that can hold the request.

The property does not say that the caller has the right to do the action. It does not find a
replayed request, a wrong key in the environment, or a wrong `aud` or `iss` claim. It reads
the status of a refusal, not its content. The deploy output grades the property as claimed,
as it does for `fault_covered`: the acceptance kernel does not check it.

### Cost Envelope (Multiplicity)

The banned back-edge constructs (`while`, `do...while`, `for(;;)`, recursion)
buy more than termination: they make the worst-path resource cost of a handler
statically computable. `PathGenerator.buildCostEnvelope` folds the multiplicity
of every module call along the enumerated paths into a per-module `CostEnvelope`
(`packages/zts/src/contract_types.zig`). Each bound is a symbolic `Bound`:

- `constant` - exactly `n` calls on the worst path.
- `linear` - `base + coefficient * |source|` calls, where `|source|` is the
  length of one request-derived collection an I/O call loops over. The bound
  carries the loop's source location and the collection name, so a handler that
  calls `sqlOne` inside `for (const id of ids)` reports `1 + 1*|ids|` rather than
  the old `max_io_depth` undercount of `2` (which walked the loop body once).
- `unbounded` - no expressible bound (an unidentifiable iterable, or two dynamic
  collections on one path), carrying the offending loop's location.

The envelope is written to `contract.json` under `costEnvelope` and covered by
the attestation JWS signature. `HandlerProperties.max_io_depth` is set
only when the total bound is constant, else `null`.

A `linear` or `unbounded` bound is dischargeable to `constant` by sizing the
loop source: iterate a literal array, a `range(n)` literal, `Object.keys` of an
object literal, a `.slice(0, k)`, a SQL statement ending in `LIMIT n`, or a
field of a `zttp:validate` schema that declares `maxItems`. When the total
bound is constant or linear with exhaustive path enumeration, the
`cost_bounded` property holds and `Proof<Response, "cost_bounded">` discharges against it;
otherwise the proof card's counterexample names the loop and the discharge
lever.

Two things make the total unbounded whatever the loops say. A function value
that is used as a value anywhere in the module - stored in a record or an
array, returned, assigned to a `let`, bound to a second name, or passed to a
user function or to an unlisted import - can be called with no edge in the
call graph, so recursion through it is invisible. The module then proves no
`total` capsule and no `cost_bounded`, and the diagnostic names the first such
site. A reference to a relative import counts as such a site when the
imported module has one of its own, or when its result is unknown. A function value is not an escape when it is declared once and called by
name, passed as the first argument of `map`, `filter`, `forEach`, `reduce`,
`some`, `every`, `find`, `findIndex`, `flatMap`, or `sort`, passed as the
callback argument of `mapResult`, `andThen`, `mapError`, or `orElse`, or held
as a value of a route table that only `routerMatch` reads. A callback argument
is closed only when it is an inline function, an import, or a module-level
function: a function declared inside another function has no call-graph edge,
so passing it to `map` is an escape. The handler also loses `cost_bounded` when
its effect row is a lower bound, for example when it calls a closure declared
in its own body.

Results appear in:
- `contract.json` under `costEnvelope`, plus `properties.maxIoDepth`
- The `cost_bounded` proof chip and `Proof<Response, "cost_bounded">` discharge
- The `contract_diff` cost lane: widening a bound to `unbounded` is breaking, a
  bounded widening (`constant` to `linear`) is additive; this reaches
  `proofs gate`
- Deployment manifest tags (`zttp:costClass`, `zttp:costBound`,
  `zttp:costSource`, `zttp:costWorstCase` evaluated at `--max-body-size`)
  and the `kind=deploy` receipt
- A runtime cost fuse, for a caller that sets `cost_ceilings` in `RuntimeConfig`.
  With that field set, the interpreter counts module calls per request at the
  capability-enforcement chokepoint and, on an excess over the proven envelope,
  records a `cost_bounded` soundness incident (log-only, with the arena
  high-water as evidence; it never alters the response). The server, the CLI,
  and the build do not set the field, so `zttp` and `zttp-runtime` never record
  this incident. Only tests in `packages/runtime/src/zruntime_tests.zig` set it
  today.

## Artifact-Level Proof-Carrying Code

Everything above is what the compiler establishes about a handler. This section
is about what a consumer establishes about the artifact that ships.

The difference matters because the compiler is the producer. It can be wrong,
it can be an older build than the one that ran, and it can be replaced. A
runtime that reads its verdict and believes it has checked nothing. So a
deployed artifact now carries a certificate, and the runtime checks it with an
independent kernel before it serves a request.

### Five separate answers

These are reported as distinct states, never collapsed into one word:

| State | What it means |
|---|---|
| `parsed` | The certificate decoded within its resource bounds. Nothing about the artifact is established. |
| `integrity_verified` | Every member of the executable graph the consumer recomputed matches the certificate, the complete certificate commitment matches its graph member, and the root over them matches too. |
| `proof_checked` | The reconstructed obligations equal the supplied ones, and every obligation carries evidence the consumer checked or explicitly graded. |
| `policy_accepted` | The checked result meets this consumer's required properties, epochs, and minimum grades. |
| Provenance | Orthogonal: `absent`, `unchecked`, `signature_verified`, or `trusted_origin`. It never raises or lowers a semantic state. |

The Zig `Assessment.outcome` is either `accepted` or `rejected`. An accepted
outcome has a grade and the certificate's development flag. A rejected outcome
has a rejection, the stage it reached, and an optional development flag. The
flag is absent when certificate decoding did not return an identity. A rejection
at `proof_checked` can have a grade or no grade. A rejection at an earlier stage
has no grade. Provenance, work spent, property verdicts, disclosed edge count,
and guard verdicts remain on `Assessment`. A rejection can report completed
work.

Each property verdict is one of `none`, `graded`, or `accepted`. The latter two
carry a grade. An accepted property therefore always has a grade. The public
`gradeFor` and `accepted` methods report these values.

A signature says who signed. It does not say what was signed is safe. An
unsigned artifact whose certificate this consumer accepts is accepted; a signed
artifact whose certificate fails is not.

### The executable graph

The artifact commitment covers every byte and identity that can affect what runs:
the entry module's bytecode, each dependency module in load order, every
function in every module, every constant pool, the module specifiers in declared
order, the native-module binding identities, the contract, the runtime policy,
the core source profile, the grammar, the semantics registry, the capability matrix,
the proof IR, and every authority-bearing certificate section. Order is part of
the commitment. The certificate fold normalizes only its executable-root slot
and its own graph-member digest, which makes the cycle finite without excluding
evidence, translation witnesses, trusted edges, or solver queries.

A native-module identity uses a canonical serialization of the complete binding
surface. Module and per-export capabilities, declared signatures,
trace and replay flags, return labels, contract extraction rules, state model,
and algebraic laws all move the executable root when they change.

The producer builds this inventory from the section bytes it is about to embed.
The consumer rebuilds it from the section bytes it just loaded. Neither reads
the other's list, so the two derivations are independent.

### Assurance grades

Every obligation is graded by the weakest edge that establishes it, and the
artifact's grade is the weakest across the properties the policy required:

| Grade | Meaning |
|---|---|
| `proved` | A small-kernel rule the consumer re-ran itself over the proof IR. |
| `translation_validated` | The consumer also re-related the proof IR to the final bytecode: emissions nest without partially overlapping, and every jump lands on the start of the member it names. |
| `solver_assumed` | An isolated solver, run outside the kernel, discharged a reconstructed query. No answer means inconclusive, and inconclusive is a rejection. |
| `tested` | A finite corpus exercised it. Disclosed by the producer, not checked by the consumer. |
| `trusted` | Declared, with a reason. Disclosed, not checked. |

A grade describes the check that ran. It does not describe what the chain still
rests on, so every result also reports how many edges the certificate disclosed
rather than the consumer checked. The runtime's acceptance line and
`zttp proofs verify` both print the count next to the grade.

### What is not checked

- **The bytes at the witness offsets.** The consumer checks that the translation
  witnesses hold together - ranges nest, jumps land on member starts, rewrite
  spans add up - not that the bytes at those offsets decode to the instructions
  the witnesses describe. That edge is disclosed as `trusted` in every
  certificate's own inventory and is counted in every result. Closing it means
  giving the kernel the opcode encoding, which couples the kernel to engine data
  that can drift without a failure.
- **One of the three production-floor properties.** The floor requires
  `response_total`, `results_checked`, and `no_secret_leakage`. The consumer
  re-derives `response_total` and `results_checked`. `no_secret_leakage` is
  disclosed as `tested`: the compiler discharged it and the repository's corpus
  exercises the analysis that does so, but this consumer does not re-run it. A
  `results_checked` claim reads `trusted` even when the consumer re-derives it,
  because the step from IR to bytecode is trusted for every claim; `zttp proofs
  verify` names it on its `Checked:` line. Reducing the disclosed list one family
  at a time is the ratchet's job.
- **`capability_bounded` is outside the floor.** The producer establishes it
  only for a handler that declares `Effects<...>`, because that declaration is
  the only capability ceiling the compiler checks. The certificate discloses it
  at `tested`. A handler with no `Effects<...>` gets `not_established`, and
  production still accepts it. An `Effects<...>` with an empty ceiling cannot be
  told apart from no declaration, so it also gets `not_established`. The
  property returns to the floor when the kernel checks it.
- **Nodes declared total.** A `trusted` evidence entry on `response_total`
  declares its node total without a rule. The consumer does not re-derive such a
  node: it counts the entry in the disclosed inventory, and the production floor
  accepts it, because `response_total` requires only `trusted` today. A
  certificate that declares a node this way reports `trusted` as its weakest
  edge.
- **Implicit flow.** `no_secret_leakage` tracks explicit flow only (decision D9
  of the flow redesign). A branch chosen by a secret, such as
  `if (secret === guess)` with two different responses, is not a leak to the
  analysis, so the response can reveal one bit of the secret for each request.
  Comparing a token is the common case, and refusing it would refuse most
  authentication handlers.
- **Which env names are public.** `no_secret_leakage` also rests on the
  `env.public` list in the author's capability policy. The analyzer treats a
  literal `env("NAME")` value as non-secret only when the list holds `NAME`,
  and it does not check the claim: a wrong entry costs the guarantee for that
  name. The list needs `env.allow`, so it also turns on runtime allow-list
  enforcement. A contract that carries a non-empty list discloses it in its
  `env` object.

### The residual boundary, in full

Which properties the consumer re-derives, and which it accepts on the producer's
word. `scripts/check-proof-ratchet.sh` compares this list against
`Property.consumerChecked` in the acceptance kernel and fails in both
directions, so it cannot drift from what shipped.

<!-- proof-ratchet: consumer-checked -->
- `response_total`
- `results_checked`
<!-- proof-ratchet: disclosed -->
- `no_secret_leakage`
- `state_isolated`
- `deterministic`
- `read_only`
- `retry_safe`
- `capability_bounded`
<!-- proof-ratchet: end -->

Promoting one is the unit of work that shrinks this list: it means adding the
property's members to the proof IR and its rule to the kernel, not relabelling
the edge. `results_checked` was promoted this way: the proof IR carries each
Result definition, guard, read, and escape, and the kernel rule
`result_reads_guarded` checks that every read is guarded.

### Residual runtime guard boundary

A computed environment key, egress endpoint, or cache namespace can compile
only when the configured capability policy declares its section. The compiler
records a residual obligation. The consumer reconstructs the obligation from
its own catalog, binds the exact serialized policy bytes, and requires exact
coverage before activation. SQL remains literal-only because
`sql.allow_queries` cannot distinguish a read from a write.

Guard coverage is not a Property. Producer property facts, consumer guard
coverage, and live allow or deny decisions are three separate channels. A
covered operation must leave the proven Property set unchanged. At runtime, the
actual resource is checked at the authoritative sink against the installed
policy generation.

The machine-marked boundary below is checked by
`scripts/check-residual-guards.sh`. Catalog order is significant because the
proof IR carries the row index. The same gate checks the compiler mirror, the
enabled families, and the stand-in conversions in both directions.

<!-- residual-guards: catalog -->
- `zttp:env|env|0|env_key|identifier_exact_v1|env|env_read|env_read_v1=1`
- `zttp:fetch|fetch|0|egress_endpoint|endpoint_v1|egress|egress_connect|egress_connect_v1=1`
- `zttp:fetch|fetchWithRetry|0|egress_endpoint|endpoint_v1|egress|egress_connect|egress_connect_v1=1`
- `zttp:cache|cacheGet|0|cache_namespace|identifier_exact_v1|cache|cache_operation|cache_operation_v1=1`
- `zttp:cache|cacheSet|0|cache_namespace|identifier_exact_v1|cache|cache_operation|cache_operation_v1=1`
- `zttp:cache|cacheDelete|0|cache_namespace|identifier_exact_v1|cache|cache_operation|cache_operation_v1=1`
- `zttp:cache|cacheIncr|0|cache_namespace|identifier_exact_v1|cache|cache_operation|cache_operation_v1=1`
- `zttp:cache|cacheStats|0|cache_namespace|identifier_exact_v1|cache|cache_operation|cache_operation_v1=1`
- `zttp:sql|sqlOne|0|sql_read|identifier_exact_v1|sql|sql_execute|sql_execute_v1=1`
- `zttp:sql|sqlMany|0|sql_read|identifier_exact_v1|sql|sql_execute|sql_execute_v1=1`
- `zttp:sql|sqlExec|0|sql_write|identifier_exact_v1|sql|sql_execute|sql_execute_v1=1`
<!-- residual-guards: enabled -->
- `env`
- `egress`
- `cache`
<!-- residual-guards: evidence -->
- `env|dynamic-capability`
- `egress|dynamic-capability-egress`
- `cache|dynamic-capability-cache`
<!-- residual-guards: end -->

Each policy category accepts at most 256 entries. Exact membership lookup uses
an immutable sorted index and takes at most nine comparisons at that maximum.
The serialized policy is capped at 256 KiB. Non-endpoint identifiers are capped
at 255 bytes and normalized endpoints at 512 bytes.

### What proof acceptance enables

Only a proof-checked contract drives behavior that is unsound if a claim is
wrong: the proof response cache and unbounded runtime reuse. An artifact
whose certificate is missing or refused does not serve at all.

A development server, a live-reload swap, and a `-Dhandler` build carry no
artifact and no certificate, so they get neither. No consumer checked them,
so nothing is promoted.

A guarded installed generation is not eligible for the certificate-free live
swap path. A candidate that would add or strand a residual guard is refused and
the previous generation stays active.

Nothing about acceptance relaxes a runtime control. Bytecode structural
verification, capability enforcement, request isolation, authorization, limits,
leases, and live policy checks are mandatory before and after. A certificate is
a reason to run a handler, not a reason to stop checking it.

### Checking an artifact yourself

```bash
zttp proofs bundle --binary ./my-service --out bundle
zttp proofs verify bundle --require-proof
```

The bundle carries the certificate as its own component. `verify` reports
integrity and proof as separate lines, and `--require-proof` turns "nothing to
check" into a non-zero exit for a caller that needs the stronger state.

`zttp verify <url>` is a different command with a different answer: it checks a
signature over a claim an endpoint returns. The endpoint does not return the
artifact, so that command reports provenance and says so.

### Format cutover

Production accepts certificate schema `5` and proof system `zttp_pcc_v3 = 3`
only. The self-extract payload is format 8, the attestation envelope is
`zttp-attest-v5`, and the proof bundle is `zttp-bundle-3`. Every identity is
checked for equality rather than a lower bound. Schema 4 and an older payload
format are refused with a rebuild diagnostic. The runtime does not reinterpret them.

The `Zttp-Attest` response header changed with `zttp-attest-v5`. It holds
`sha256=<hex>`, the SHA-256 of the compact JWS, and no longer holds the JWS.
The JWS is the `attest` member of `/.well-known/zttp-attest`. A reader refuses
a `zttp-attest-v4` receipt.

## Handlers with file imports

`zttp compile`, `zttp build`, and `zttp deploy` build a handler with file imports, such as `examples/handler/handler-with-imports.ts`. The build produces one certificate. The decision is D-018 in [decisions.md](decisions.md).

The certificate covers one proof IR. The build folds the proof evidence of every module into that IR. The entry root stays node 0, and each dependency root becomes a `function` node. `packages/proof-checker` did not change for this fold.

A build of such a handler passes the checks that a single-module build passes. The table states what each property covers and where it stops.

| Property | Established by | Covers | Limit |
|---|---|---|---|
| `response_total` | Kernel | Every path of the handler reaches a return | Structural. A module load failure and a trap in a callee stay outside it |
| Return type | Producer, type check | The returned value of the handler | A file import needs a type that can cross modules. The build refuses any other file import |
| `results_checked` | Kernel | Every module in the folded IR | The build refuses a graph that it cannot classify, past the limit of 64 Result bindings in total, and a graph whose Result events the producer cannot prove |
| Guard coverage | Kernel | Every capability call in the folded IR | The kernel node and work limits fail closed |
| `no_secret_leakage` | Producer, flow pass | The module graph, in load order | Fails closed on an incomplete graph |
| `state_isolated`, `result_safe` | Producer, verifier | Each top-level function of each module | The verifier does not model parameter aliasing across modules |
| `capability_bounded` | Producer | A claim only when no module has a budget error | The claim derives from the budget of the merged contract |
| Dependency bytes | Kernel | Each module, through `dep_bytecode` members | Digest only |

### What the certificate does not establish

The certificate does not establish that the IR covers every module. That coverage is the word of the producer. The kernel reads no bytecode and binds the artifact through digests. A single-module certificate has the same exposure.

`response_total` is structural. A callee can still trap at run time, so a request can end in a 500. A trap in a callee is outside the property.

A dependency runs its top-level code at load, once for each pooled runtime, and no request deadline applies. The entry module behaves the same way. The flow pass reads the modules in load order.

The verifier does not model parameter aliasing across modules. Two nominal types with one name in two modules read as one type across a file import. No certificate property reads a nominal name.

### Cost and purity

`pure` reads false for an entry that calls a file import, because the call counts as a call. `cost_bounded`, `max_io_depth`, and `cost_envelope` stand only when every dependency is `pure`. The bound counts module calls on the entry paths. Any other dependency clears all three fields.

The analysis walks a helper in the same file. It does not walk a call across files. A chain of pure helpers keeps `cost_bounded` true and `max_io_depth` at 0.

The `behaviors` and `fault_coverage` records describe the entry paths only. The `fault_covered` field fails closed across import levels. The build discharges each declared capsule of a dependency helper (section 9). The `proofCapsules` and `effectCapsules` arrays list the entry's helpers only.

### What the build refuses

Each refusal exits 1 and writes no binary.

| Cause | Refusal |
|---|---|
| Two modules bind one top-level value name | The build names the identifier and the files. An import local binding counts, unless it names the identical export. Type names do not count |
| A module binds a built-in name, or a dependency binds `handler` | The build names the identifier |
| A named import has no matching export | The build refuses the import |
| A check fails in any module | The build runs the boolean, type, strict, verifier, virtual import, and bytecode checks on each module. ZTS061 is exempt on a dependency |
| A file import has no type that can cross modules | `FileImportUntyped`. Export a non-generic function or a value with a declared type |
| Two modules register one `api.schemas` name with different JSON | The build refuses the graph |
| A dependency breaks a property of the entry's capsule | ZTS500 |
| A dependency helper does not hold its own `Proof` or `Effects` capsule | ZTS500, ZTS502, ZTS503, or ZTS504 at the helper in the dependency file |
| The proof evidence does not fold | `ModuleNotClassified`, `GraphResultLimit`, or `GraphResultsNotProved` |

The ZTS061 exemption lets `examples/handler/utils.ts` and the corpus seeds compile. A handler with no capsule answers for every module under the default profile on the merged contract. A capsule that does not demand the broken property still compiles.

An uncalled function in a dependency that calls a module fails the default profile. The same function in one file passes. The default profile is stricter here, because a dependency contract counts every function of the module.

A capsule that demands `cost_bounded` stays refused when a dependency calls `env`, because the graph cannot establish the property. The corpus case `sibling-helper-holes` dropped that spec on 2026-11-01 for this reason.

### Tampering and bundles

A dependency edit on a built binary exits 1 at boot. So does a dependency section that someone grafts onto a single-module binary. On a signed binary, attestation stops the start with `ExecutableGraphMismatch`. Without a signature, proof acceptance stops it with `artifact_binding` and `graph_member_digest_mismatch` or `graph_member_extra`. These results come from Debug binaries on macOS.

`zttp proofs verify <dir> --require-proof` exits 0 on a multi-module bundle and reports `policy_accepted`.

A computed capability call in a dependency appears in the residual plan. The call obeys the policy at run time: a key outside the policy gives HTTP 500.

### `zttp check` and the build

`zttp check` runs the checks and the contract merge of the build on every module of a handler with file imports. A handler that passes `zttp check` with no `Deploy` line passes `zttp build`, with three exceptions that only the build reports:

- a `hole()`, which `zttp check` and `zttp serve` accept;
- more than 64 Result bindings in a handler with no file imports (`ModuleNotClassified`);
- a guarded Result read that the certificate check cannot follow, such as a read inside 130 nested `if` blocks (`GraphResultsNotProved`).

A diagnostic in a dependency keeps its code and names the dependency in `file`. Two codes cover the refusals that no checker reports:

| Code | Name | Cause |
|---|---|---|
| ZTS063 | `module_link_refused` | The modules cannot run as one program: a file that cannot be read, an import cycle, a binding refusal, an API schema conflict, or proof evidence that does not fold |
| ZTS064 | `file_import_untyped` | A file import has no type that can cross modules |

The proof card shows a `Module graph` line only when one of these refusals occurs. A single-module handler keeps its output. Every top-level function is a root for the state checks, so a same-file helper that mutates module state clears `state_isolated`.

## Running Tests

```bash
zig build test-diagnostic-corpus
```

The golden diagnostic corpus in `tests/corpus/` pins the diagnostics and the
analysis stages for each handler file. `zig build test` runs it. The format is
in `tests/corpus/README.md`.
