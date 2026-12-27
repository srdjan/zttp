# Plan: check the values that cross the request boundary

Status: the owner approved units FE-R1, FE-R3, FE-R2a, FE-R2b, and FE-R2c on 2026-12-27, in this order.
[The plan DAG](../plan_dag.md), ring `FE`, owns the status of each unit.

## 1. Problem

`zttp check` reports 0 errors for three classes of handler that then fail for a user.

1. A function that does not return a value of its declared type. The request gets status 500, and the server
   writes a soundness incident.
2. A handler that `zttp deploy` refuses. The refusal names no property and no line.
3. A read of `req.query.x` or `req.headers.x`. The check gives the read no type, so an absent value reaches
   code that needs a string. The check also refuses some correct guards.

## 2. Limits

No unit adds a diagnostic code or a source restriction. No unit changes the proof checker. The independent
checker still accepts a function that returns `undefined`, because `response_total` covers structure only.
Handlers that return SQL or cache data still cannot deploy (D-007).

Each unit first adds a test through a public surface and shows that the test fails without the change. Each
unit then passes `bash scripts/verify.sh`. A change of text that the expert model reads can make the offline
replay fail. In that case the unit reports the case, and the owner decides on a new recording (D-012).

## 3. FE-R1: returns and the handler signature

The type checker owns three changes.

- A `return;` gives `undefined`. Compare it with the declared return type and report ZTS204.
- A callback body that has a `return;`, or that has no `return`, gives `undefined` in the inferred return
  type.
- The top-level function `handler` and each route function of a `routerMatch` table must accept one `Request`
  and return `Response`, after proof markers are removed. Report a wrong return type with ZTS204 at the
  function, and a wrong parameter with ZTS203 at the parameter. A function with fewer parameters passes. A
  further parameter passes only when it admits `undefined`.

The verifier owns one change. ZTS302 applies to each function whose declared return type does not admit
`undefined`, and not only to the handler and the route functions. A helper gets no `add_trailing_return`
repair, because that repair inserts a `Response`.

A handler that returns `string` is now refused. The runtime still sends a string result that unchecked
bytecode returns. The two tests in `zruntime_tests.zig` that use a missing annotation as proof of a refused
return value will declare `number` and expect ZTS204.

Controls that must pass: a helper declared `string | undefined` or `undefined`, the `Response | undefined`
guards of `examples/routing/guard-flow.ts`, a handler with no parameter, and a handler with a proof alias.

## 4. FE-R3: the deploy verdict on the check card

- The build refusal names the property that the rejection carries.
- When the check has 0 errors and a production requirement is not established, the check card has one more
  line, `Deploy`. The line says `REFUSED` and names the requirement and the line of its first cause. In each
  other case the card does not change. The exit status does not change, because `zttp dev` and `zttp serve`
  refuse what the check refuses (D-022).
- The card and the build read one list, `production_requirements` in `packages/proof-checker/src/policy.zig`.
- `scripts/test-examples.sh` builds each example handler and compares the build result with the card line.

## 5. FE-R2a: compound guards

An `if` branch, the code after an early return, and `assert` use the narrowing that the conditional
expression already uses (`installBranchNarrowing`). A `!` before a compound condition reverses it. A guard
that covers only one side of `||` stays refused. A test compares random guards with a truth table.

## 6. FE-R2b: request values at run time

Each query value is a string. Today a value that looks like a 32-bit integer becomes a number, so `007`
becomes `7`. A header with the name `get` does not replace the `get` method of `req.headers`. A read of a
header member finds the same value as `.get()` with the same name.

## 7. FE-R2c: request values in the check

A member or index read of `req.query` or `req.headers` has the type `string | undefined`. `req.params` does
not change. This is a breaking change: a handler that reads a query value without a guard is refused. The
unit starts with a count of the examples, corpus cases, and tests that the rule refuses.

A read of `req.headers` by a name with an uppercase letter gets ZTS201, because the runtime stores lowercase
names and the read finds no header. `req.headers.get(name)` accepts any case.

The rule also needs one separate correction. A value of type `T | undefined` gets a false type error for a
union that holds both `T` and `undefined`, such as `string | undefined` into `string | number | undefined`.

## 8. Progress

| Unit | Commit | Result |
|---|---|---|
| FE-R2b | `33d3f10c` | `?code=007` stays `007`. A header named `get` does not replace the method |
| FE-R1 | `c9320937` | A function that can return `undefined` against its type is refused (ZTS204, ZTS302). The handler and each route function take a `Request` and return a `Response` |
| FE-R3 | `028319eb` | The check card has a `Deploy` line with the property, the line, and the cause. The build names the same cause |
| FE-R2c | `42270281` | A read of `req.query` or `req.headers` has the type `string \| undefined`. The correction of the union rule is at `4fffd499` |
| Review 1 | `0cf55c10` | The flow analysis follows a `match` arm of an imported file. Before, `zttp build` accepted a handler that returned a secret through such an arm |
| Review 2 | `839238d7` | A dispatch `found.handler()` with no `Request` is refused (ZTS202, ZTS203). A callback `return` counts at any depth |
| Review 3 | `a5bcba09` | The example gate compares the line and the cause of a deploy refusal. The documentation names three refusals that only the build reports |
| Gate corrections | `37e5e94c`, `c64d7a38` | The example gate reads a long refusal without a broken pipe. Three mutant rows prove what they name |
| FE-R2a | this commit | One rule reads a compound guard in each position. A default by assignment, `continue`, and a literal comparison also prove a name. The owner recorded the model corpus again |

A mutant row proves nothing when the mutant does not compile. Two rows of these commits had that defect, and
one row had a stale text. `scripts/verify.sh` does not run the rows. Run a new row before its commit.
