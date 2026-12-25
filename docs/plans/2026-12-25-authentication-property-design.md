# Design: a property for a passed authentication check (BET-1)

Status: design accepted 2026-12-25 with option (a) of Decisions 7 to 12. AU-1 is built and
held. AU-2 to AU-4 have no build approval. The live status of each unit is in the
[plan DAG](../plan_dag.md). BET-1 is in the [product bets](../roadmap.md#product-bets).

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
next window. The patch is local, in `handoffs/2026-12-25-au-1-reassigned-check.patch`.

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
`verifyWebhookSignature` returns a boolean. No unit owns the fix. The candidate fix is to
refuse a write to a `fetch` response, or to make the record frozen at run time.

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

The turn budget of each unit is not measured. Each unit starts only after the owner
decides.

| Unit | Work | Acceptance check |
| --- | --- | --- |
| AU-1 | Drop the tie between a call and a name at an assignment; raise the path analysis version | A corpus case refuses the reassigned check, and it fails without the fix; `test-expert-app` replay result recorded |
| AU-2 | Declare the verifiers in the binding metadata, and add the reader of open paths with rules 1 to 3 | Each row of the evidence tables is a corpus case; a mutant that removes each rule fails a case |
| AU-3 | Add rule 4 and the body mark | The header key and the constant payload are refused; the correct handlers hold |
| AU-4 | Add the property name, the help text, the contract field, and the documentation in the re-record window | `test-expert-app` with the new recording; `scripts/verify.sh` |

AU-1 comes first because AU-2 reads the same paths.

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
