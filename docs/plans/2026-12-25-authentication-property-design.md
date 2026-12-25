# Design: a property for a passed authentication check (BET-1)

Status: built on 2026-12-25, with the replay red until the owner records the corpus again. The
owner accepted the design with option (a) of Decisions 7 to 12, and approved the build with
option (a) of Decision 18, for one re-record window. The build specification is at the end of
this document, and it replaces each earlier statement that it contradicts. The live status of
each unit is in the [plan DAG](../plan_dag.md). BET-1 is in the
[product bets](../roadmap.md#product-bets).

"Observed" means that a command ran on 2026-12-25 with the build of `main` at
`ef19632a` plus the fetch option check. "Inferred" means that no check ran. The probes
are in `../ZTTP-evidence/auth-property-2026-12-25/`, outside the repository.

## Goal

The compiler refuses a handler that answers success, or writes, on a path where
no authentication check passed. A correct handler passes with no annotation
other than the property name.

## Correction to the bet

The bet said that no property covers authentication. That is wrong. The property
`fault_covered` covers three failures when a handler calls `jwtVerify` or
`verifyWebhookSignature`. Both exports carry the failure severity `critical`, and
`packages/zts/src/fault_coverage.zig` refuses a success status on the failure path
of a critical call.

Observed, with `verifyWebhookSignature`:

| Handler | `fault_covered` in the `Proof` type | Property absent from the type |
| --- | --- | --- |
| Correct | accepted | accepted |
| Inverted check | refused, ZTS500 | accepted |
| Result ignored | refused, ZTS500 | accepted, with an unused-variable warning |
| 200 on a failed check | refused, ZTS500 | accepted |
| No check at all | accepted, with unused warnings | accepted, with unused warnings |
| Cache write before the check | accepted, with an unused warning | accepted, with an unused warning |
| One route with no check | accepted | accepted |
| Comparison with `hmacSha256`, inverted | accepted | accepted |

The line `"requiredProperties": ["fault_covered"]` in `zttp.json` enforces
the property for a `Proof` type that does not name it. Observed: `zttp check` then
refuses the inverted check, the ignored result, and the 200 on a failed check, and it
accepts the correct handler.

So the property must add the last four rows. It does not replace `fault_covered`.

## Defect: a reassigned check is a false proof today

Observed: this handler proves `fault_covered`, and `zttp serve` answers 200 to a
forged signature.

```ts
let ok = verifyWebhookSignature(body, secret, signature);
ok = true;
if (!ok) {
  return Response.json({ error: "bad" }, { status: 401 });
}
return Response.json({ ok: true });
```

The path generator ties the name `ok` to the call and does not drop the tie at the
assignment. The effect is a false `fault_covered`. The probable fix is to tie a call
only to a name that no assignment targets. The fix changes what fault coverage
proves, so `path_generator.zig` requires a new path analysis version. That version
moves the policy hash. The offline replay must decide whether the fix waits for a
re-record window (D-012).

Result of 2026-12-25: the fix ties a call only to a `const` name. The old build proves the
handler above, and the new build refuses it with ZTS500 at the `return`. The replay in
`test-expert-app` then fails with `ReplayMismatch`. With the fix and the old version number,
the replay holds, so only the policy hash blocks it. Decision 7 (a) holds the commit for the
next window, and Decision 18 (a) opened that window.

## Defect: a changed `fetch` response is a false proof today

Observed: this handler proves `fault_covered`, and it answers 200 after a failed call.

```ts
const r = fetch("https://api.example.com/x");
r.ok = true;
if (!r.ok) {
  return Response.json({ error: "upstream" }, { status: 502 });
}
return Response.json({ ok: true });
```

A write to `r.status`, a write through an alias, and a write in a helper function have the
same effect. AU-1 does not close this defect, because `r` is a `const` name. The defect does
not reach authentication. A write to a `jwtVerify` result has no effect at run time, and
`verifyWebhookSignature` returns a boolean. AU-5 owns the fix (Decision 20): `ok` and `status` of
the response type become read-only, so the type checker refuses the write.

## Proposed rule

A verifier is an export whose binding declares that a passed result authenticates
the caller: `jwtVerify` and `verifyWebhookSignature`. An open path is a path with no
condition that a verifier call passed.

The property `authenticated` holds when all of these are true:

1. The path record of the handler is complete.
2. No open path answers 2xx, 3xx, or a status that the analysis cannot read.
3. No open path records a write to the cache or the database, or a `fetch` call.
4. Each verifier call that opens a path has a trusted key and a request payload.

Rule 3 does not count log calls and the rate limiter, although their bindings declare a
write effect. A correct handler frequently logs a refused request, or limits the rate
before the check. The binding must state this difference, because a list of names in
the analyzer is a second owner.

The rule needs no order between the check and the write. A write before the branch
is also on the path where the check failed, and that path is open.

The path generator already records the conditions, the calls, and the status of each
path. The analyzer change is a second reader of those paths, beside fault coverage.

## Evidence for rules 1 to 3

A `jq` script applied rules 1 to 3 to the `contract.json` of each probe. It did not
apply rule 4.

| Group | Result |
| --- | --- |
| Correct inline checks: direct, stored in a `const`, `jwtVerify`, an `&&` guard, a method split | 5 of 5 hold |
| The seven wrong handlers of the first table | 7 of 7 refused |
| Bypass by `\|\|`, a skip when the header is absent, a write between the check and the branch, a write in a local helper, in a callback, or in a loop, a redirect on failure, a computed failure status, a return in a loop, an inverted `jwtVerify`, a write on the 401 path | 11 of 11 refused |
| Tracked handlers that call a verifier inline and answer with it | 4 of 4 hold |

The rule gave the wrong answer for these shapes:

| Handler | Rules 1 to 3 | Required |
| --- | --- | --- |
| `let ok` reassigned to `true`, always or in a branch | hold | refuse: drop the tie at an assignment |
| A cache write inside an imported function | hold | refuse: an imported function that the walk does not expand makes the record incomplete |
| The key comes from a request header, or the payload is a constant | hold | refuse: rule 4 |
| The check is inside a local function, or its negation is stored in a `const` | refuse | a precision limit, see Decision 9 |
| A loop after the check | refuse, the record is not exhaustive | a precision limit |

`examples/routing/guard-flow.ts` keeps its check in a guard function, so the rule
refuses it. Two tracked fixtures compare an API key with `timingSafeEqual`, and the
rule refuses them too. These refusals cost precision. They are not false proofs.

## Rule 4: the arguments of the verifier

Rule 4 reads the flow labels that exist now. The key must carry the label `secret`
and must not carry `user_input`. The payload of `verifyWebhookSignature` must hold the
unmodified request body. The analyzer has a mark for an unmodified source value,
`source_exact`, for `env` results and the `authorization` header (D-015). The body
needs the same mark. This part is inferred: no prototype ran.

A tracked fixture shows the need. `auth_webhook_logged.ts` in
`packages/tools/tests/fixtures/flow_precision/auth/` calls the export with
`(body, signature, secret)`, but the parameters are `(payload, secret, signature)`.
Observed: the check accepts it with no diagnostic, and `zttp serve` answers 401 to a
valid signature. With the two arguments in the correct order, it answers 200. The three
parameters are strings, so the type checker cannot see the error. AU-3 corrects the
fixture.

## What the property does not say

- It does not say that the caller may do the action. A handler can verify a token of
  one tenant and read the data of another.
- It does not check replay. `verifyWebhookSignature` has no time window.
- It does not check that the key in the environment is the right key.
- It covers only what the exports verify. `verifyWebhookSignature` accepts a hexadecimal
  HMAC-SHA256 of the payload, with or without the prefix `sha256=`.

The help text and the documentation must state these limits.

## Effects

- A new property name is in the profile, the rule help, and the contract. It moves
  the policy hash and the prompt, so the build waits for a re-record window (D-012).
- The kernel takes path facts from the producer. The property has the same trust as
  `fault_covered`, and the deploy output must grade it as claimed, not checked. The
  kernel does not change (D-005).
- The contract gains one field, so its version increases.
- The property must be opt-in. A handler with no explicit `Proof` list has every
  property active, and most handlers have no authentication.

## Units

The build split AU-2 in three parts and added AU-5. Decisions 21 to 24 added AU-6 to AU-9.

| Unit | Work | Acceptance check |
| --- | --- | --- |
| AU-1 | Tie a call only to a `const` name; path analysis version 8 | A corpus case refuses the reassigned check, and it fails without the fix |
| AU-2a | Read the status of a same-file response helper | One corpus case holds, and one refuses a helper that answers 200 |
| AU-2b | Declare the verifiers and the calls that may come before a check | `zig build test-diagnostic-corpus` |
| AU-2c | The reader of the paths, `packages/zts/src/auth_coverage.zig` | Each wrong handler of the evidence and of the reviews is a corpus case |
| AU-3 | Trust a verifier call only with correct arguments | The key, payload, and credential cases of the corpus |
| AU-4 | The property name, the help text, the contract field, and the documentation | `test-expert-app` with the new recording; `scripts/verify.sh` |
| AU-5 | Read-only `ok` and `status` of a response | The corpus case `fetch_response_ok_write` |
| AU-6 | One path for each way a condition is true or false (Decision 22) | The corpus cases `fault_covered_or_before_check`, `fault_covered_nested_or_before_check`, and `fault_covered_or_refusal` |
| AU-7 | Read-only `method`, `url`, `path`, `body`, and `headers` of a request (Decision 21) | A probe for each field in `zig build test-ts-restrictions` |
| AU-8 | `requiredProperties` in `zts verify-paths` and in the `check` operation of the agent protocol (Decision 23) | `zig build test-verify-paths-core` and `zig build test-agent-protocol` |
| AU-9 | `fault_covered` needs the result of each critical call on a path to a success (Decision 24) | The corpus cases `fault_covered_success_before_check` and `fault_covered_assert_in_branch`, and the random-handler test in `packages/zts/src/fault_coverage.zig` |

## Owner decisions

The owner chose option (a) of Decisions 7 to 12 on 2026-12-25. Decision 7 covers the build of
AU-1. Decisions 8 to 12 accept the design and authorize no build.

Decision 7: the reassigned check (AU-1).

- (a) Recommended: fix it now as a defect. If the replay changes, hold the commit for
  the next window.
- (b) Hold it for the window with AU-2 to AU-4.

Decision 8: the shape of the property.

- (a) Recommended: a new opt-in property `authenticated` with rules 1 to 4.
- (b) No new property. Document `requiredProperties` with `fault_covered`, and accept
  the four open rows.
- (c) Make `fault_covered` stricter. Every handler with a public route then loses it.

Decision 9: a check inside a guard function.

- (a) Recommended: refuse it in the first version, with help text that asks for an
  inline check. Measure how frequently agents write a guard function in BET-3.
- (b) Expand local guard functions in the first version. This changes the path
  generator for every property.

Decision 10: a public route in the same handler, such as `GET /health`.

- (a) Recommended: refuse it in the first version. The author puts the public route in
  a different handler.
- (b) Let `zttp.json` name public routes, and disclose the list in the contract.

Decision 11: a static API key that `timingSafeEqual` compares.

- (a) Recommended: not a verifier in the first version, because the export also
  compares values that authenticate nobody.
- (b) Count it when one argument is an exact `env` value and the other comes from the
  request.

Decision 12: the payload that rule 4 accepts.

- (a) Recommended: the unmodified body, or an array `join` that holds the unmodified
  body as one element. Some providers sign a timestamp together with the body.
- (b) Only the unmodified body.

## Build specification

Written on 2026-12-25 for the review that a hard unit needs. "Observed" has the meaning that the
start of this document gives it.

### Facts that change the first design

- The compiler accepts a write to the request. Observed: `req.body = "fixed"`,
  `req.headers["x-sig"] = "x"`, `req.headers.set(...)`, and the same writes through an alias
  pass `zttp check`. The payload rule must account for them.
- A key rule that reads only labels accepts `env("K") ?? "dev-secret"`. The join of the two values
  keeps the label `secret`, and a caller who knows the literal can sign when `K` is not set.
- The type of `requestText(req).value` is `unknown`, and `verifyWebhookSignature` refuses it with
  ZTS203. Handlers read the payload as `req.body ?? ""`.
- Four of the eight handlers that agents wrote for the two JWT tasks answer a refusal through a
  local helper, such as `return unauthorized();`. The path generator records their status as
  unknown. Rule 2 then refuses a correct handler, and `fault_covered` refuses it today.

### AU-1: tie a call only to a `const` name

The held patch, with `path_analyzer_version` 8.

### AU-2a: read the status of a same-file response helper

`extractExprStatus` in `path_generator.zig` resolves a returned call by name to a same-file
function through `namedFunctionBody`, which refuses an ambiguous or reassigned name. The status is
known when a `return` is the only statement of that function and its value has a known status. A
second helper call inside the function resolves in the same way, with a depth limit of 4. Every
other shape stays unknown. The change shares the version increase of AU-1. It also lets
`fault_covered` accept these handlers.

### AU-2b: the binding metadata

`FunctionBinding` gains two fields, in `packages/zts/src/module_binding/types.zig` and in its SDK
twin.

- `verifies: ?Verifier = null`, with `Verifier = struct { key_arg: u8, credential_arg: u8,
  payload_arg: ?u8 }`. `jwtVerify` declares key 1 and credential 0. `verifyWebhookSignature`
  declares payload 0, key 1, and credential 2.
- `before_authentication: bool = false`: a call with the effect `write` that a caller may cause
  before a check passed. The exports `logDebug`, `logInfo`, `logWarn`, `logError`, `rateCheck`,
  `schemaCompile`, and `sql` declare it. An export with the effect `write` and no declaration is a
  guarded effect, so a new export fails closed. `rateReset` and `schemaDrop` stay guarded.

### AU-2c: the reader of the paths

`packages/zts/src/auth_coverage.zig` reads a `PathGenerator` that already ran. It returns null when
the property holds, or the first reason for a refusal with its place. The property holds when all of
these are true:

1. The record is complete: the paths are exhaustive, the handler has no route table, no function
   value hides a call, and the effect row of the handler is not a lower bound.
2. At least one path passed a trusted check. A path passed a check when one of its constraints is
   `result_ok` or `stub_truthy` on the call site of that verifier call.
3. Each guarded effect in the handler file is on a path as an I/O stub. The scan reads the whole
   syntax tree, so a write in a function that no path enters is a refusal.
4. No imported file calls or names a guarded effect, and the analysis can read each imported file.
   The import scan runs only when the handler calls a verifier.
5. No code in the handler file or in an imported file can change the request. Each property
   assignment and each element assignment is a refusal. Each read of a member named `set`, `append`, or `delete` is a refusal too.
6. Each other path has a known status of 400 or more, and it runs no guarded effect.

### AU-3: the trusted verifier call

A verifier call is trusted when all of these are true. Each argument resolves through `const` names,
and a `?? ""` is permitted, because each verifier refuses an empty key and an empty credential.

- Key: a call of `env` with a string literal. Any other fallback is refused. The flow labels of the
  argument are exactly `secret`, so a name in `env.public` is refused.
- Payload, when the binding declares one: the member `body` of the request parameter. It can also be
  `.join` with a string literal on an array literal in the same expression. The array has no spread,
  and one element is the body.
- Credential: a header of the request parameter, with a literal name, and at most one `parseBearer`
  around it. The flow labels hold `user_input` and nothing outside `{user_input, credential}`. So a
  signature that the handler computes with its own key is refused, and so is a token from the cache.

The flow interpreter records the labels: for each call of an export with `verifies`, one entry with
the module, the node, and the joined labels of the key and of the credential. `FlowChecker` exposes
the entries. A run that did not resolve the handler exposes no entry, so no call is trusted. The
verdict of the existing flow properties does not change.

### AU-4: the property

- `authenticated` is a field of `HandlerProperties`, a `PropertyField`, and a row of `v1_specs` with
  `opt_in = true`. The default profile, the collapsed ZTS500 of the default profile, and the
  suggested `Proof` list leave out an opt-in name.
- A handler that names it and does not hold it gets ZTS500 at the capsule. The suggestion names the
  first refusal with its line: the open return or its status, the guarded call, the import, or the
  argument that is not trusted. `requiredProperties` in `zttp.json` accepts the name.
- The deploy output and the attestation grade it as `fault_covered`: a claim of the producer that
  the kernel does not check.
- The contract gains the boolean, and its version is 26.
- A loss of the property between two versions has the severity `warning`, because the property is
  opt-in. A capsule or `requiredProperties` enforces it.
- The review card shows a refusal only when the handler names the property.

### AU-5: read-only `ok` and `status` of a response

The response type of `fetch` and `fetchWithRetry` declares the two fields `readonly`. The ambient type
`Response` declares them `readonly` too. Without that, `return fetch(url)` is refused, because a
record with a read-only field does not fit a type with a writable field. A write to a field of a
`Response` that the handler built is therefore refused as well. The type checker refuses each write
with ZTS215.

### Precision limits of the first version

The property refuses a correct handler with one of these shapes: a check inside a helper function,
a negation of the check in a `const`, a `match` on the result of the check, a loop, recursion, a
`routerMatch` table, a public route beside a protected route, a guarded effect in an imported file, a
`let` key or payload, and an array `join` whose array has a name.

### Limits of the claim

The list "What the property does not say" applies, with one addition. The property reads the status
of a refusal, not its content. A handler that puts stored data in a 401 response holds the
property.

### Results of the two reviews

A Fable subagent looked for false proofs, and a Codex subagent looked for missing parts of the build.
Each review ran on 2026-12-25 on the first specification. The build closes each item of this list,
and a corpus case holds each false proof.

- A `match` callback hid a captured name and a helper call. The generator now enters the callbacks
  and does not resolve a captured name. The captured name was also a false `fault_covered`.
- A write to the request removed a feasible path or changed the credential. Rule 5 closes this.
- A literal fallback for the credential was accepted. The credential rule closes this.
- The default profile, the suggestions, and the review card named the opt-in property. They do not now.

One claim of the first specification was wrong. A new export that declares no effect does not fail
closed, because the default effect is `read`. The author of a new export that writes must declare
`write`.

The build found one more false proof in its own change. The false side of `ok || other` recorded that
the call failed, and fault coverage then read the call as covered, although the true side can answer
200 after a failed call. The generator now records only a success there. The corpus case is
`fault_covered_success_or_other`.

A mutation round changed one rule of the reader or of the generator at a time. The corpus and the
`authenticated` tests of `test-precompile` kill all 17 mutants. The round added the cases
`authenticated_route_table` and `authenticated_branching_helper`. It also showed that one scan, for
calls that the walk did not reach, refused only a correct handler with an unused function. The build
does not contain that scan.

### Results of the review of the build

A Fable subagent and a Codex subagent read the finished change on 2026-12-25. Fable ran about 117
handlers through `zts check`. The lead reproduced each finding below before the fix, and a corpus case
holds each one.

- A write to `req.headers.params` or to `req.headers[0]` passed, and the handler could then read that
  value as the credential. Rule 5 had two exceptions for such writes. It has none now.
- `req.headers?.set(...)` passed, because the scan did not read an optional chain.
- `Proof<Response, "authenticated"> | Response` lost the property with no message. A capsule that the
  compiler cannot read now selects every property, which includes the opt-in one.

Two more changes have no corpus case. The analysis now refuses when the effect record of the handler
is missing; no handler is known to cause that. The review card reports the loss of the property only
when the handler named it.

The review does not cover attacks on the flow labels. A safety filter of the review tool stopped that
part, and nobody continued it.

### Fixed false proof of `fault_covered`: a success under `||`

Observed on 2026-12-25 with the builds `5009758e` and `fafae392`. This handler proved
`fault_covered`, and it answers 200 to a POST request with a bad signature:

```ts
const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
if (ok || req.method === "POST") {
  return Response.json({ ok: true });
}
if (!ok) {
  return Response.json({ error: "no" }, { status: 401 });
}
return Response.json({ ok: true });
```

The true side of an `||` had one path, with no condition. The path did not show that the call can
have failed. The owner chose option (a) of Decision 22 on 2026-12-25. AU-6 gives each side of a
condition one path for each way that the condition takes that value, through `&&`, `||`, and `!`. The
same rule accepts correct guards that the analysis refused before, such as `if (!ok || other)`.

A test with random handlers checked the rule against all input combinations. In 10000 handlers, each
false proof that was left either never read the failed check on that path or held an `assert` (see the
next section). For `authenticated`, 20000 handlers gave 6618 proofs and no false proof.

### A success that never reads the check

The owner chose option (a) of Decision 24 on 2026-12-25. Before AU-9, two shapes without `||`
proved `fault_covered` falsely:

```ts
const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
if (req.method === "PUT") {
  return Response.json({ ok: true });
}
if (!ok) {
  return Response.json({ error: "no" }, { status: 401 });
}
return Response.json({ ok: true });
```

The second shape is `if (!ok) { assert(other); }` before a success. In both, one path to a 2xx holds
the call and no condition on its result. The property `authenticated` refuses both.

AU-9 refuses a path that can answer 2xx when no condition on it reads the result of a critical call.
It takes the property from none of the 169 tracked handlers that held it, 31 of which import a module
with critical calls. In 9000 random handlers (seeds 31 to 33) the build before AU-9 gave 774 proofs,
and 173 were false. AU-9 gave 597 proofs, and none was false. It lost 4 correct proofs.

The rule does not add a warning for a call that has no failure path on any path, or after a loop. The
handler is refused in both cases already, and the code can read the result in a helper, in a `match`,
or in the loop, where the path generator does not see it.

A refusal of this kind, and one for a failure path that answers 2xx, now names the line of the
response and the call. Before, the text said that a call had no failure path, also when it had one.

A test in `packages/zts/src/fault_coverage.zig` makes 1000 random handlers from a fixed seed. For each
handler with a proof it tries all inputs, and it fails when one gives a 200 after a failed check.

### Read-only request fields

The owner chose option (a) of Decision 21 on 2026-12-25. AU-7 makes the fields `method`, `url`,
`path`, `body`, and `headers` read-only. `params` stays writable, because a router handler assigns it.
A write to one header is still accepted, because the type of `headers` does not declare its keys.
Rule 5 still refuses each such write for `authenticated`.
