# TypeScript Support

zttp supports a restricted TypeScript profile. The parser reads annotations
and runtime syntax directly from the original source.

Strict ZigTS is the default profile. Named functions must carry explicit
parameter and return annotations, `any` is rejected, capability access
must use compiler-visible literal keys, dynamic computed property access
is rejected unless the key is a literal or const literal alias, and a
`let` binding is only allowed when the binding is actually reassigned.

[TypeScript Patterns In The zts Subset](#typescript-patterns-in-the-zts-subset)
below maps the common TypeScript-tips canon onto this subset.
[Sound Mode](#sound-mode) below describes the type-directed analysis of
conditions, arithmetic, and comparisons.

---

## Typed Parser

The parser (`packages/zts/src/parser/parse.zig`) records type syntax in a
parser-owned store alongside runtime IR. `source_frontend.zig` owns source
admission and keeps that store alive for analysis. Diagnostics use positions in
the original source.

### Supported Subset

**Type declarations** (recorded for analysis, absent at runtime):
- Transparent `type` aliases, including discriminated unions
- Scalar brands declared with `Nominal<Base, typeof brand>` from `zttp:core`
- `export type ...`, `import type ...` and `export type { ... }`

**Type annotations** (recorded for analysis, absent at runtime):
- Variable annotations: `const x: T = ...` or reassigned `let x: T = ...`
- Parameter annotations: `function f(x: T) { ... }`
- Return annotations: `function f(): T { ... }`

**Assertions** (rejected):
- `as` assertions: `value as T`
- `satisfies` assertions: `value satisfies T`

**Basic generics** (recorded for analysis, absent at runtime):
- Generic params on an alias: `type Box<T> = ...`
- Generic params on functions: `function id<T>(x: T): T { ... }`
- A generic arrow is refused (ZTS001), and so is a bound arrow (ZTS072). Write `function id<T>(x: T): T { ... }` at module level.

**Generic type aliases** (recorded and type-checked):

Generic type aliases like `type Result<T> = { ok: boolean; value: T }` are recorded by the parser and resolved by the type checker. When the alias is used in an annotation (`const x: Result<string>`), the type checker instantiates the body by substituting the type parameters with the provided arguments, producing a concrete record type for structural checking.

```typescript
type Result<T> = { ok: boolean; value: T; error: string };
type Pair<A, B> = { first: A; second: B };

const auth: Result<string> = { ok: true, value: "id", error: "" };  // checked as { ok: boolean; value: string; error: string }
const pair: Pair<string, number> = { first: "a", second: 1 };
```

Up to 8 type parameters per alias are supported. A ninth is refused with ZTS028.

**Ambient `Proof<T, P>` for proof obligations:**

`Proof<T, P>` is an ambient generic type. It preserves `T` as the value type
and carries `P` as the compiler-proven property set. When no proof capsule is
present, every supported v1 property is active by default, except the opt-in
property `authenticated`. An explicit capsule
narrows the active set to the named properties. No import is required.

```typescript
type Guardrails<T> = Proof<T,
    | "idempotent"
    | "deterministic"
    | "no_secret_leakage"
    | "injection_safe"
>;

function handler(req: Request): Guardrails<Response> {
    return Response.json({ ok: true });
}
```

The verifier follows the return capsule to its proof-property payload and
emits ZTS500 / ZTS501 / ZTS502 diagnostics if
any active spec is not discharged, contradicts an import, or names a
property outside the v1 set. The proof HUD, proof ledger, and
`pi_specs_status` agent tool all read from this annotation.

**Helper capsules with `Proof<T, P>`:**

The same capsule annotates helpers. It resolves to `T` for type checking while
carrying `P` as a proof obligation discharged against the helper's own body:

```typescript
function fullName(u: User): Proof<string, "pure" | "total"> {
    return [u.first, " ", u.last].join("");
}
```

The v1 capsule properties are `total` (every path returns a value, and no
call leads to a recursive function), `pure`, `read_only`, and
`deterministic`. A helper that declares a
capsule it cannot satisfy fails with ZTS500; an unknown name fails with
ZTS502. Proven and trivially-clean helpers compose into the caller's
proof; an effectful helper with no capsule that breaks a property the
handler's `Proof<T, P>` demands fails with ZTS606.

**Capability capsules with `Effects<T, S>`:**

`Effects<T, S>` is the capability dual of `Proof<T, S>`. Where a proof
property is a guarantee the compiler discharges, an `Effects<...>`
annotation declares a *ceiling*: the function's inferred effect row may
be no wider than `S`. It resolves to `T` for type checking and carries
`S` - a union of capability names - as the ceiling:

```typescript
type Region = { name: string };

export function loadRegion(): Proof<Effects<Region, "env" | "policy_check">, "read_only"> {
    return { name: env("REGION") ?? "" };
}
```

Placement is a decidable rule, not a style choice: an **exported** function
with a nonempty inferred row must declare a ceiling (ZTS610 when it does
not), and a **module-internal** function must not (ZTS623 when it does).
`loadRegion` is exported above, which is why it carries one. An internal
helper needs no ceiling because the compiler infers its row and the
handler's budget already bounds it.

The capability vocabulary is the runtime capability set: `env`, `clock`,
`random`, `crypto`, `stderr`, `runtime_callback`, `sqlite`,
`filesystem`, `network`, `policy_check`. The check is `inferred ⊆
declared`: a function that reaches a capability outside its ceiling
fails with ZTS503; an unknown capability name fails with ZTS504; a
declared capability the function never reaches is the warning ZTS505.

The same annotation on the handler's return type is a **budget** that
also bounds every helper the handler reaches. A capability the handler
reaches directly outside its budget fails with ZTS506; one a reachable
helper introduces fails with ZTS607, attributed to that helper:

```typescript
function handler(req: Request): Proof<Effects<Response, "env" | "policy_check">, "read_only"> {
    if (loadRegion().name === "") {
        return Response.text("no region", { status: 503 });
    }
    return Response.text("ok");
}
```

The effect marker is distinct from the proof marker, so the two capsules compose,
as in both functions above. Another helper that carries both:

```typescript
type Token = { value: string };

export function makeToken(u: User): Proof<Effects<Token, "crypto">, "total"> {
    return { value: sign(u.id) };
}
```

`Effects<...>` declares an explicit contract; `Proof<...>` rides
inference. Both are checked only against facts inferred from real
function bodies - an annotation never substitutes for a proof.

**Docs mode (`--require-export-capsules`):**

`zts check --require-export-capsules` is an opt-in, warning-only mode
that asks every *exported* helper to carry an explicit `Proof<...>`
capsule (ZTS508). It is off by default, never touches non-exported
helpers, and never changes the exit code - it documents a package's
public API surface.

There is no `Effects<...>` counterpart in this mode. ZTS610 refuses an
exported helper with a nonempty inferred row unconditionally and as an
error, so a warning behind a flag would have covered the same helpers.

### Examples

```typescript
// Accepted source
type User = { id: number; name: string };
const u: User = { id: 1, name: "a" };
function add(a: number, b: number): number { return a + b; }
const x: number = add(u.id, 1);

// Conceptual runtime shape (no rewritten source file is produced)
const u = { id: 1, name: "a" };
function add(a, b) { return a + b; }
const x = add(u.id, 1);
```

### Unsupported TypeScript Features

These produce clear errors during parsing:

| Feature | Error Location | Suggested Alternative |
|---------|---------------|----------------------|
| `any` type | Parser | Use specific types or union types |
| `enum` / `const enum` | Parser | Use object literals or discriminated unions |
| `namespace` / `module` | Parser | Use ES6 modules |
| `implements` | Parser | Use duck typing or runtime checks |
| `@decorator` syntax | Parser | Use function composition |
| Access modifiers (`public`, `private`, `protected`) | Parser | Use naming conventions |

## Type Checking

The type checker (`packages/zts/src/type_checker.zig`) validates annotations recorded by the parser before bytecode generation.

### Checked Properties

- Variable declaration types match initializer types
- Function argument types match declared parameter types
- Return values match declared return types
- Property access on known record types (including `readonly` enforcement)
- Argument count of a call to a function you declare (ZTS202): too few or too many, counted against the declared parameter list
- Virtual module function signatures use ZTS203 for incompatible arguments and ZTS202 for unsupported argument counts
- Discriminated union narrowing in `match` expressions and `if` conditions
- Nominal type safety for `Nominal` aliases
- Template literal type pattern matching
- Type guard narrowing (`x is T`) in `if` branches and standalone `assert(...)` calls

### Structural Matching

Object literals are structurally matched against declared alias types. A `{ message: string, count: number }` literal passes as a `ResponseData` alias if the fields match.

A record alias is transparent. Use `Nominal` with a unique-symbol brand for scalar identity over `string`, `number`, or `boolean`.

### Optional Narrowing

The type checker narrows nullable types through explicit absence checks.
Functions like `env()`, `cacheGet()`, and `parseBearer()` return optional values
(`T | undefined`). These guard patterns trigger narrowing:

```typescript
const val = env("KEY");

if (val !== undefined) {
    // val is string here (narrowed from string | undefined)
    sha256(val);
}

if (val === undefined) {
  return Response.text("missing");
}
// val is string here (early return pattern)
```

One rule combines the tests in `if`, `?:`, `assert`, and the right side of `&&` and `||`:

- `!` asks for the other result of its operand.
- `a && b` that is true proves both tests. `a || b` that is false disproves both.
- `a && b` that is false, and `a || b` that is true, prove a name only when each of the two ways to that result proves it.

```typescript
if (a === undefined || b === undefined) {
    return Response.text("missing");
}
// a and b are both strings here
```

`typeof x === "string"` narrows `x` to `string` where the test is true, and to the other members of its type where the test is false. It also narrows `string | undefined`. An array, a tuple, a record, a `Dict`, a `Bytes` value, and `null` pass `typeof x === "object"`.

`x === "full"` narrows `x` to that literal where the test is true. So `if (mode !== "full" && mode !== "short") { return ...; }` leaves `mode` with the type `"full" | "short"`.

After an `if`, a name is present when it is present at the end of each branch that reaches that point. A branch that ends with `return`, `continue`, or `break` does not reach it:

```typescript
let label = item.label;
if (label === undefined) {
    label = "none";
}
// label is a string here
```

A loop body that assigns the name removes the check for the code after the loop. When a function writes a module-level name, each call and each `match` removes the earlier checks of that name.

### Discriminated Union Narrowing

Discriminated unions narrow through `if` conditions on tag fields:

```typescript
type Result = { kind: "ok"; value: string } | { kind: "err"; error: string };

if (r.kind === "err") {
    return Response.json({ error: r.error }, { status: 400 });
}
// r is narrowed to { kind: "ok", value: string } from here
r.value.toUpperCase();
```

`match` handles exhaustive branching. `if` handles control flow with early returns. Different tools for different jobs.

### Type Guards and Assert

Type guard functions narrow in `if` branches. The imported `assert` intrinsic narrows the value on the successful path.

```typescript
import { assert } from "zttp:core";

function isString(x: unknown): x is string {
    return typeof x === "string";
}

if (isString(val)) {
    val.toUpperCase();   // narrowed in then-branch
}

assert(isString(val));
val.toUpperCase();       // narrowed from here forward
```

Call `assert(predicate);` as a standalone statement. A false predicate halts the handler. Use an explicit `if` and `return` when the caller can handle the failure.

The checker reads the body of a type guard before it uses the guard. A guard narrows only when all of these are true:

- The guard is a named function declaration at module level.
- The name before `is` is an annotated parameter.
- The body is one `return` of narrowing tests over that parameter, combined with `&&`, `||`, and `!`.
- The type that the test proves is assignable to the type after `is`.

Any other guard gets ZTS211 and narrows nothing. For example, `return typeof x === "number";` does not prove `x is string`.

### Nominal Types

A nominal alias gives scalar data a declaration-specific identity.

```ts
import { nominal } from "zttp:core";
import type { Nominal } from "zttp:core";

declare const userIdBrand: unique symbol;
declare const sessionIdBrand: unique symbol;
type UserId = Nominal<string, typeof userIdBrand>;
type SessionId = Nominal<string, typeof sessionIdBrand>;

const uid: UserId = nominal<UserId>("usr_123");
const sid: SessionId = nominal<SessionId>("sess");

function lookup(id: UserId): UserId {
    return id;
}

function displayUser(): string {
    return lookup(uid).toUpperCase();
}
```

Passing `sid` or an unbranded string to `lookup` fails with ZTS203.

The base must be the unbranded type `string`, `number`, or `boolean`.
Use a transparent `type` alias for records, unions, tuples, and functions.

Run `zts check handler.ts --types` to generate `zttp.d.ts` for your editor.
Include that file in your TypeScript project and set its library list to
`["ES2022"]` so the handler uses the zttp `Request` and `Response`
declarations. Use `zts check` to check the restricted profile and proofs.

For an existing handler that uses retired declarations or brace matches,
run `zts normalize handler.ts` to preview the migration and
`zts normalize handler.ts --write` to apply it.

### Readonly Fields

The `readonly` modifier prevents assignment to record fields:

```typescript
type Config = { readonly port: number; host: string };
const cfg: Config = { port: 3000, host: "localhost" };
cfg.host = "other";  // OK
cfg.port = 8080;     // ERROR: cannot assign to readonly property
```

The profile has no `Readonly<T>`. Mark each field `readonly`, or write
`readonly T[]` for an array.

The fields `status` and `ok` of a `Response` are read-only. This includes the
response of `fetch` and `fetchWithRetry`. A write to one gets ZTS215.

The fields `method`, `url`, `path`, `body`, and `headers` of a `Request` are also
read-only. The field `params` stays writable, because a router handler assigns the
matched parameters to it. The field `query` also stays writable. A write to one header is
still accepted, because the type of `headers` does not declare its keys. To pass a `Request` to a helper that takes a
record, mark the fields of the parameter type, as in `{ readonly method: string }`.
Without the modifier, the helper could change the request, and the call gets ZTS203.

### No Utility Types

The profile has no utility types. `Pick`, `Omit`, `Partial`, `Required`, and
`Readonly` are refused with ZTS065. Declare each shape with `type`:

```typescript
type User = { id: number; name: string; email: string };
type Summary = { id: number; name: string };
type UserPatch = { id?: number; name?: string; email?: string };
```

### Ambient Type Names

The ambient type names are `boolean`, `Bytes`, `never`, `null`, `number`,
`string`, `undefined`, `unknown`, `Dict`, `DictKey`, `Effects`, `Proof`,
`Request`, and `Response`. The `meta` operation of `zttp agent --stdin-json`
publishes the list as `payload.ambient_names.types`. `DictKey` is the bound of
every `Dict` key: `string`, `number`, or a branded type over one of them.

`Result`, `JsonValue`, and `HtmlNode` are not ambient. A handler that names
`JsonValue` declares it with `type`. A module type, such as
`FetchOptions`, `FetchError`, or `Result`, is imported with `import type {
FetchOptions } from "zttp:fetch";` or `import type { Result } from
"zttp:result";`, and an unimported one gets ZTS065. A `type` declaration cannot redefine an ambient type name or a name that an
`import type` binds: `type Request = number;` gets ZTS019.

### Template Literal Types

Template literal types validate string patterns at build time:

```typescript
type ApiRoute = `/api/${string}`;
const good: ApiRoute = "/api/users";   // OK
const bad: ApiRoute = "/other";        // ERROR
```

### Literal Types and Annotation Semantics

`const` bindings preserve their literal type (`const x = 200` has type `200`). Use `let` only for bindings that are reassigned; strict ZigTS rejects an avoidable `let` with ZTS604.

When a `const` binding has a base primitive annotation, the compiler validates assignability but keeps the narrower literal type:

```typescript
const port: number = 3000;  // type is 3000, validated against number
const bad: number = "oops"; // ERROR: string not assignable to number
```

For union annotations, the declared type is preserved to support exhaustiveness checking in `match` expressions.

A number literal type is an integer in -32768..32767, such as `404` or `"a" | -1`. A fraction, an exponent, or a larger integer in a type, such as `1.5`, `1e3`, or `40000`, gets ZTS001: write `number`. A number literal value that is not an integer in that range has the type `number`.

### Generic Type Aliases

Generic type aliases (`type Result<T> = { ok: boolean; value: T }`) are instantiated when used in annotations. `Result<string>` resolves to `{ ok: boolean; value: string }` for structural checking. Up to 8 type parameters per alias.

### Builtin Result Types

A call of a builtin has the type of the value that the runtime returns. The types follow the runtime, not TypeScript. `packages/zts/src/builtin_results.zig` holds one row for each builtin, and a census test fails when an installed builtin has no row and no reason.

A result has a type only when each argument has the type that the runtime reads. `Math.floor(n)` with `n: number` is a `number`. `Math.floor(s)` with `s: string` has no type, because the runtime returns `undefined` there. The checker refuses that call with ZTS203.

| Form | Type |
|---|---|
| `xs.length`, `s.length`, `u.length` with `u: string \| string[]`, `Math.PI`, the 8 `Number` constants | `number` |
| `Math.floor(n)` and the other `Math` methods, with number arguments | `number` |
| `parseInt(s, 10)`, `Number(s)` with `s: string`, `Date.now()` | `number` |
| `String(x)`, `s.toUpperCase()`, `s.slice(1)`, `xs.join(",")` | `string` |
| `s.split(",")` with a string separator | `string[]` |
| `s.repeat(n)`, `req.headers.get("x")`, `req.headers["x"]`, `req.query.page` | `string \| undefined` |
| `xs.slice(0, 1)`, `xs.map(f)` | an array |
| `xs.reduce(f, seed)` | the seed type or the callback's return type |
| `JSON.parse(s)`, `JSON.tryParse(s)`, `JSON.stringify(v)` | refused with ZTS629; use `parseJson` and `stringifyJson` from `zttp:json` |
| `Object.keys(o)` | `string[]` |
| `Object.values(o)` | `unknown[]`: a record can hold a field that its type does not name |
| `Object.entries(o)` | `[string, unknown][]` |

An unannotated parameter of an inline array callback takes the type of the value in its position: the element and the index (`number`). A `reduce` callback gets the accumulator first, and a `toSorted` comparator gets two elements. The loop variable of `for (const i of range(n))` is a `number`.

An unannotated `const` or `let` binding of an array literal widens each element type. `const ys = [4, 5]` is `number[]`, `const t = ["a", 1]` is `[string, number]`, and `const out = []` is `unknown[]`. The loop variable of `for...of` over a tuple is the union of the widened element types: over `[1, 2, 3]` it is a `number`, and over `["a", 1]` it is `string | number`. Over a union of arrays and tuples, it is the union of the element types of each member. A `for...of` over any other type, such as a record, a number, a string, or a `Dict`, a value with no type, or an array that may be `null`, is refused with ZTS218.

An annotated or named callback of `map`, `filter`, `find`, `findIndex`, `some`, `every`, `toSorted`, or `reduce` must accept the value that the method passes in each position. Otherwise the call gets ZTS203:

```javascript
[1, 2].map((s: string) => s.toUpperCase());      // ZTS203: callback parameter 's' is 'string', but map passes 'number'
[1, 2].map(sha256);                              // ZTS203: callback parameter '#1' is 'string', but map passes 'number'
[1, 2].reduce((acc: string, n: number) => n, ""); // ZTS203: callback parameter 'acc' is 'string', but reduce passes 'number'
```

A callback with a parameter past those values gets ZTS202, as does a call with an argument count that spec 6.5 does not give, such as `xs.slice(1)` or `xs.reduce(f)`. A `join` over elements that are not strings gets ZTS203.

A named predicate whose parameters accept the element is accepted: `[1, 2].filter(isBig)` with `function isBig(n: number): boolean`.

A `reduce` accumulator gets the seed type only when the callback returns a value of that type. Otherwise the callback gets ZTS200: `reduce callback returns 'string', but its accumulator is 'number'`. Annotate the accumulator with a type that holds both, or return a value of the seed type.

These programs are now refused, because the value can be `undefined`:

```javascript
const first: string = s.split(",")[0];          // write s.split(",")[0] ?? ""
const token: string = req.headers.get("x");     // write req.headers.get("x") ?? ""
const r: string = s.repeat(n);                  // write s.repeat(n) ?? ""
return xs.map(f)[0];                            // in a number function: write xs.map(f)[0] ?? 0
```

`String(a) + String(b)` is now refused with ZTS105, because both operands are strings. Write `[String(a), String(b)].join("")`.

### Result Types

A Result has the type `{ ok: boolean; value?: V; error?: E; errors?: S }`. The types follow what the runtime stores.

| Form | `value` | `error` | `errors` |
|---|---|---|---|
| `ok(x)` | the type of `x` | `never` | `never` |
| `err(e)` | `never` | the type of `e` | `never` |
| `mapResult(r, f)` | the return type of `f` | the `error` of `r` | the `errors` of `r` |
| `mapError(r, f)` | the `value` of `r` | the return type of `f` | `never`, or the return type of `f` when `r` can fill `errors` |
| `andThen(r, f)`, `orElse(r, f)` | the join of `r` and the Result that `f` returns | the join | the join |
| `collectAll(rs)` | an array of the joined values | the joined errors | the joined `errors` |
| `jwtVerify(...)` | `unknown` | `string` | `never` |
| `validateJson`, `validateObject`, `coerceJson`, the four `zttp:decode` exports | `unknown`, or the schema type | `string \| undefined` | `unknown` |
| every other module export that returns a Result | `unknown` (a JSON value for `parseJson` and `parseJsonBytes`) | `unknown` | `never` |

`unwrapOr(r, d)` is the join of the `value` of `r` and the type of `d`. A schema failure of `zttp:validate` or `zttp:decode` fills `errors` and leaves `error` absent, so their `error` admits `undefined`. After `if (!r.ok)`, a read on that `error`, such as `r.error.length`, gets ZTS309 until the code checks it for `undefined`. The rule also holds for a Result that `mapResult` derives from such a Result. After `if (r.ok)`, a read on a `value` whose type admits `undefined` also gets ZTS309, such as `r.value.length` with `r = ok(req.headers.get("x"))`. `packages/zts/src/module_result_errors.zig` holds one row for each module export, and a census test fails when an export has no row.

An unannotated callback of `mapResult` or `andThen` takes the `value` type, and of `mapError` or `orElse` the error payload type, when that type is known and is not `unknown`. An annotated or named callback must accept that type (ZTS203).

A Result argument must be a Result that `ok`, `err`, or a module export returns. The runtime returns any other value unchanged, so a record literal is refused:

```javascript
mapResult({ ok: true, value: 21 }, f);   // ZTS203: mapResult argument 1 must be a Result
collectAll([1, 2]);                      // ZTS203: collectAll argument 1 must be an array of Results
andThen(ok(1), (n) => n + 1);            // ZTS203: andThen callback must return a Result, got 'number'
```

The runtime also accepts a record literal shaped like a Result as the return of an `andThen` or `orElse` callback and as a `collectAll` element. The checker refuses that form too. Return `ok(...)` or `err(...)`.

### Member Access

A member read or call must name a member that the runtime holds on the receiver. `number` and `boolean` have no members. A `string` and an array hold `length` and the methods that the engine installs. Another member gets ZTS201:

```javascript
const n = 3;
n.toFixed(2);       // ZTS201: member does not exist on this type at runtime
const s: string = "ab";
const c = s[0];     // ZTS201: an index read on a string yields undefined
```

Use `String(n)` to convert a number. Use `s.charAt(i)` or `s.slice(i, i + 1)` to read one character.

A call of a member on a value of type `unknown` gets ZTS201: "a member read on an unknown value; narrow it first". A read of a member on `unknown` passes and has no type. Narrow the value with `typeof` or `isDict` first.

A call of a member on a value with no type gets ZTS201 too: "a member call on a value with no known type; give it a type or narrow it first". A member read on `unknown` has no type. `range(n)` has no array members, so `range(n).map(f)` is refused: write `for (const i of range(n))`. Four receivers are left alone: a builtin namespace such as `Math`, a read that gets ZTS309, a parameter of a function that ZTS601 refuses, and an array literal when every array has the member.

In a union, a member that one union member does not hold adds `undefined` to the read type. So `x.age` with `x: P | string` is `number | undefined`, and `x[0]` with `x: string | string[]` is `string | undefined`. An unchecked read on such a value gets ZTS309. A call through such a member gets ZTS201: narrow the union first.

### Writes Into Containers

A write into a record field, an array element, or a tuple element must fit the type of that slot. `p.name = 5` with `p: { name: string }`, and `xs[0] = "a"` with `xs: number[]`, get ZTS200. Each argument of `push` must fit the element type (ZTS203). On a union receiver, the value must fit the slot of each member that has one. A write to a field that the type does not declare, such as `o.z = 1` with `o: { a: number }`, gets ZTS201: the write would add the field at run time.

A tuple type names its length. So `push` and a write to `length` on a tuple get ZTS200. Annotate the binding as an array, such as `string[]`, when the length must change.

A `const` or `let` with no annotation widens the literal types of the slot when its initializer is an object or array literal, or a name bound to one. So `const o = { n: 0 }; o.n = 1;` is accepted. A write through any other binding keeps the declared type. `alias.kind = "c"` with `const alias = s` and `s: { kind: "a" | "b" }` gets ZTS200. A write of a value with no type passes.

Mutable arrays (`T[]`), mutable record fields, and mutable tuples (`tuple -> tuple` and `tuple -> array`) are invariant so a wider alias cannot write a value that violates a narrower binding's type (ZTS200). `readonly` arrays, `readonly` record fields, `readonly` tuples, and immutable `Result` records remain covariant. Fresh container literals (`{ ... }`, `[...]`, and ternaries over them) widen contextually at `const`/`let`, `return`, assignment, and call positions without creating an unsound alias.

### Response Init

`Response.json`, `Response.text`, `Response.html`, and `Response.rawJson` take an optional init record as the second argument. The init supports `status` and `headers`, and `status` is a number. The check refuses every other member with ZTS203. It also refuses, with ZTS203, an init that is not a record and a `status` that is not a number. The runtime sends the default status for those values.

```ts
Response.json({ ok: true }, { status: 201 });                             // accepted
Response.json({ ok: true }, { status: 201, headers: { "x-id": "1" } });   // accepted
Response.json({ ok: true }, { statusText: "Created" });                   // ZTS203: Response.json does not support the init member 'statusText'
Response.json({ ok: true }, { status: "201" });                           // ZTS203: Response.json init member 'status' must be a number, got 'string'
Response.text("not found", 404);                                          // ZTS203: Response.text init must be a record, got 'number'
Response.json({ ok: true }, { headers: { "transfer-encoding": "x" } });   // ZTS203: Response.json header 'transfer-encoding' is set by the response helper or the server
Response.json({ ok: true }, { headers: { "x a": "1" } });                 // ZTS203: Response.json header name 'x a' is not an HTTP token
```

The type of `headers` must resolve to a record of required `string` members. The check refuses, with ZTS203, a type that it cannot resolve, a `Dict`, an optional or non-string member, two names that differ only in case, a literal value that holds CR, LF, or NUL, and a reserved name. The reserved names are `content-type`, `content-length`, `connection`, `transfer-encoding`, `keep-alive`, `upgrade`, `te`, `trailer`, and every name that starts with `proxy-`, `zttp-`, or `x-zttp-`. A quoted key in a type literal is ZTS001, so a hyphenated header name cannot appear in an annotation. Write the init as an object literal, or bind it to a `const` without an annotation.

The check reads an init literal member by member, and it reads the record type of a spread operand. For every other init, it reads the type of the value. The check does not refuse an init or a status when it cannot find the type, but it refuses a `headers` member whose type it cannot resolve. A call through `Response?.json` follows the same rule.

Record assignability is width subtyping, so a value can carry a header member that its declared type does not show. The flow analysis reads every member of the `headers` value, so a secret in a hidden member still gets ZTS400. At run time the helper copies each string member and refuses a reserved name or an invalid header with an error, and the request answers 500.

`Response.redirect` takes a URL and an optional status number. It takes no init record. The check refuses a second argument that is not a number with ZTS203.

```ts
Response.redirect("/next", 301);             // accepted
Response.redirect("/next", { status: 301 }); // ZTS203: Response.redirect status must be a number, got '{ status: 301 }'
```

### Dict Types

A `Dict<K, V>` is immutable, and a key that it does not hold reads `undefined`. When the first argument is one Dict type, the `zttp:collections` exports have these types:

| Call | Type |
|---|---|
| `dictEmpty()` | `Dict<never, never>` |
| `dictFromEntries(entries)` | `Result<Dict<K, V>, unknown>` for typed pair lists (`Dict<never, never>` for `[]`, `Dict<unknown, unknown>` otherwise) |
| `dictSet(d, k, v)` | `Dict<K \| k, V \| v>`, with the widened types of `k` and `v` |
| `dictGet(d, k)` | `V \| undefined` |
| `dictHas(d, k)` | `boolean` |
| `dictRemove(d, k)`, `dictFilter(d, f)` | `Dict<K, V>` |
| `dictEntries(d)` | `[K, V][]` |
| `dictMapValues(d, f)` | `Dict<K, R>`, where `R` is the return type of `f` |
| `dictFold(d, f, init)` | the widened type of `init` when `f` returns that type; reports ZTS200 when `f` returns another type and binds the accumulator to `seed \| returned` |

`Dict<never, never>` holds no entry, so it is assignable to every Dict type. A Dict is also assignable to a Dict whose key type is `unknown` when its values fit. For every other key type, the key types must be equal. An unannotated `let d = dictEmpty();` widens to `Dict<string | number, unknown>`. Annotate it instead: `let d: Dict<string, number> = dictEmpty();`. An annotation cannot name the key type `unknown`: ZTS209 refuses a key type that is not assignable to `string | number`, as spec 6.2 requires.

`Response.json` refuses a Dict whose key type admits a value that is not a string, such as `Dict<number, string>` or the `Dict<number | string, string | number>` of `dictSet(dictSet(dictEmpty(), 2, "x"), "k", 1)`. It reports ZTS213, because the JSON encoder fails on such a key. A key type of `string`, a string literal, a template literal, or `never` is accepted. The widened type of an unannotated `dictEmpty()` binding is refused: annotate the key type.

An unannotated callback of `dictFold` takes `(accumulator, value, key)`. An unannotated callback of `dictMapValues` or `dictFilter` takes `(value, key)`. The accumulator follows the rule of a seeded `reduce`. An annotated or named callback must accept these types (ZTS203):

```javascript
dictFold(d, (acc, value, key) => acc + value, 0);                    // number, with d: Dict<string, number>
dictFold(d, (acc: number, v: string, k: string): number => acc, 0);  // ZTS203: callback parameter 'v' is 'string', but dictFold passes 'number'
```

The value of a `Dict<unknown, unknown>`, such as a Dict from `isDict`, is `unknown`, so arithmetic on it is refused.

---

## Sound Mode

Sound mode uses compile-time type inference to catch bugs across all
operators. The compiler enforces boolean-only control flow, arithmetic type
safety, and tautological comparison detection.

### Boolean-Only Control Flow

Conditions in `if`, `assert`, and `?:` must have type `boolean`. The operands
of `!`, `&&`, and `||` must also be boolean, as must predicate callback results
for array and dictionary operations. There is no general truthiness conversion.

| Value type | In a boolean context | Write instead |
|---|---|---|
| `boolean` | accepted | the value itself |
| optional value | rejected | compare with `undefined` |
| `number` | rejected | compare with `0` |
| `string` | rejected | compare with `""` |
| `undefined` | rejected | remove the dead condition |
| `object` | rejected | test a boolean field or explicit property condition |
| `function` | rejected | call it and use a boolean result |
| `unknown` | rejected | narrow or validate it first |

### What Works

#### Optional existence checks

Every `env()`, `cacheGet()`, `parseBearer()`, and `routerMatch()` call returns
an optional type. Compare the result with `undefined`:

```javascript
import { env } from "zttp:env";
import { parseBearer } from "zttp:auth";
import { routerMatch } from "zttp:router";

const token = parseBearer(auth);
if (token !== undefined) { use(token); }

const match = routerMatch(routes, req);
if (match !== undefined) {
    req.params = match.params;
    return match.handler(req);
}

const secret = env("SECRET");
if (secret === undefined) {
    return Response.json({ error: "missing secret" }, { status: 500 });
}
// secret is string here after the early return
```

#### Number and string conditions

```javascript
if (count !== 0) { ... }
if (name !== "") { ... }
if (count === 0) { ... }
```

#### Logical operators

`&&` and `||` combine boolean operands and produce a boolean.

```javascript
if (count !== 0 && name !== "") { ... }
const val = x ?? fallback;         // use ?? for value defaults (unchanged)
```

#### Result discriminants

```javascript
const parsed = validateJson("input", body);
if (!parsed.ok) { return error; }
// parsed.ok is boolean, and parsed.value is available after the guard
```

### What Is Rejected

#### Non-boolean values

```javascript
if ({}) { ... }                    // ERROR: object is not boolean
if (result) { ... }                // ERROR: record is not boolean
if (() => true) { ... }            // ERROR: function is not boolean
if (undefined) { ... }             // ERROR: undefined is not boolean
if (count) { ... }                 // ERROR: number is not boolean
```

### Narrowing

Optional narrowing requires an explicit `=== undefined` or `!== undefined`
comparison. Narrowing applies in `if` and `?:` branches, after an early return,
after `assert`, and to the right side of an admitted boolean `&&` or `||` test.
Tests combine with `!`, `&&`, and `||`. `typeof`, literal discriminants, and
validated type predicates keep their specified narrowing behavior. Outside the
narrowed branch, a value reverts to its optional type.
[Optional Narrowing](#optional-narrowing) shows the guard patterns with
examples.

### Nullish coalescing ?? warnings

When the left side of `??` is provably non-nullable, a warning is emitted:

```javascript
42 ?? 0                            // WARNING: LHS is never undefined
env("KEY") ?? "default"            // No warning: env() is optional
```

### == and != are globally banned

The parser rejects `==` and `!=` with a helpful error message suggesting `===` and `!==`.

### Unknown Values Fail Closed

An `unknown` value cannot enter a boolean context. Narrow it with an admitted
type test or validate it before branching. Unchecked bytecode and native
predicate callbacks face the same rule at runtime.

### Type Inference Rules

| Expression | Inferred Type |
|---|---|
| `true`, `false` | boolean |
| `42`, `3.14` | number |
| `"hello"`, `` `template` `` | string |
| `undefined` | undefined |
| `{}`, `[]` | object |
| `() => ...` as a direct call argument | function |
| `===`, `!==`, `<`, `>`, `<=`, `>=` | boolean |
| `A && B`, `A \|\| B` | boolean |
| non-nullable `A ?? B` | `A` |
| `(T \| undefined) ?? B` | `T \| B` |
| `undefined ?? B` | `B` |
| `+` (number + number) | number |
| `-`, `*`, `/`, `%` | number |
| `!` | boolean |
| `-x` | number |
| `typeof` | string |
| `const x = expr; ... x` | same as expr |
| reassigned `let x = expr; ... x` | same as expr until reassignment invalidates it |
| `cond ? a : b` | unified type of a and b |
| `match(value).with(...).exhaustive()` | unified arm type (if compatible) |
| `function f(x: number): boolean { return x > 0; } f(1)` | return type of f (boolean) |
| imported virtual-module call | known return type when modeled |
| optional virtual-module return | optional string/object |
| Result property access (`result.ok`) | known property type when modeled |
| Generic alias application (`Result<string>`) | instantiated record type |
| `x !== undefined` where x is optional | narrows to non-optional on the true branch |
| `typeof x === "T"` guard (then-branch) | T (narrowed) |
| `typeof x !== "T"` guard (else-branch) | T (narrowed) |

### Type-Directed Arithmetic Safety

Arithmetic operators (`-`, `*`, `/`, `%`) and the unary `-` require numeric operands. An operand whose type is not assignable to `number` gets ZTS104. The compiler reads the type with the narrowing that reaches the operand, so a value that a guard proves to be a number is accepted.

An operand that the type checker does not type is refused too: ZTS104, or ZTS106 in `+`, says "operand has no known type". A member read on `unknown`, such as `u.n` with `u: unknown`, has no type. Annotate the value or its source, or narrow it with `typeof` first. Two operands are left to another rule: a read that gets ZTS309, such as `ps[0].age` on an empty array, and a parameter of a function that ZTS601 refuses.

Builtin calls such as `xs.length`, `Math.floor(n)`, and `parseInt(s, 10)` have types (see [Builtin Result Types](#builtin-result-types)). The callback parameter of `mapResult` or `andThen` over a Result with a known value type also has a type (see [Result Types](#result-types)). So does the callback of `dictFold` over a typed Dict (see [Dict Types](#dict-types)). A value with no type still passes at an assignment, a container write, an argument, and a `return`. [Roadmap](roadmap.md) lists the remaining sources.

#### Rejected arithmetic

```javascript
"hello" - 1                        // ERROR: 'string' operand in '-'; arithmetic requires numbers
true * 5                           // ERROR: 'boolean' operand in '*'; use (b ? 1 : 0)
undefined / 2                     // ERROR: 'undefined' operand in '/'; result is always NaN
env("TTL") * 1000                 // ERROR: 'optional string' operand in '*'; unwrap with ?? first
{} - 1                            // ERROR: 'object' operand in '-'; objects cannot be used in arithmetic
x * 2                              // ERROR when x: number | undefined: compare with undefined in an if first, or write (x ?? 0) * 2
box.n - 1                          // ERROR when n?: number: the field may be absent
xs[5] * 2                          // ERROR: an index read may be undefined
v * 2                              // ERROR when v: unknown: narrow it with typeof in an if first
-flag                              // ERROR when flag: boolean
```

#### Accepted arithmetic

```javascript
5 - 3                              // OK: number - number
count * 2                          // OK: tracked const number
cacheIncr("ns", "key") * 2        // OK: cacheIncr returns number
parseInt(env("TTL") ?? "60") * 1000  // OK: parseInt returns a number; ?? unwraps the optional
(x ?? 0) * 2                       // OK: ?? removes undefined
if (x !== undefined) { x * 2 }     // OK: the guard narrows x to number
```

### Type-Directed `+` Safety

The `+` operator accepts only `number + number`. Build text with a string
array and `.join("")`, converting non-string values explicitly with
`String(value)`.

#### Rejected `+` forms

```javascript
42 + "px"                          // ERROR: string addition is excluded
"count: " + 5                     // ERROR: use ["count: ", String(5)].join("")
"a" + "b"                         // ERROR: use ["a", "b"].join("")
true + 1                          // ERROR: 'boolean' operand in '+'
env("X") + "suffix"               // ERROR: 'optional string' operand in '+'
x + 1                             // ERROR (ZTS106) when x: number | undefined or number | null
```

#### Accepted `+` forms

```javascript
1 + 2                              // OK: number + number
["a", "b"].join("")               // OK: explicit text construction
["count: ", String(n)].join("")    // OK: explicit conversion
[(env("X") ?? ""), "suffix"].join("") // OK: optional is resolved first
```

### Tautological Comparison Detection

The compiler warns when a comparison is always true or always false based on known types.

#### typeof tautologies

```javascript
const x = 42;
typeof x === "number"              // WARNING: always true; typeof check unnecessary
typeof x === "string"              // WARNING: always false; this branch is dead code
typeof x !== "number"              // WARNING: always false
```

#### undefined tautologies

```javascript
const x = 42;
x === undefined                    // WARNING: always false; value is never undefined
sha256("data") !== undefined       // WARNING: always true; remove the check
env("KEY") === undefined           // No warning: env() returns optional
```

### Diagnostic Reference

**Errors (block compilation):**
- `boolean context requires a value of type boolean` - compare or narrow the value explicitly
- `'<type>' operand in '<op>' operator; arithmetic requires numbers` - non-numeric value in arithmetic
- `string addition is not supported` - a string operand in addition
- `'<type>' operand in '+' operator` - non-addable type in addition

**Warnings (do not block compilation):**
- `left side of '??' is never undefined` - remove the '??' fallback; it is unreachable
- `tautological typeof comparison: result is always true/false` - typeof check on known type
- `comparison with undefined is always true/false` - undefined check on non-optional value

### Runtime Enforcement

The VM applies the boolean-only contract at the conditional jump and logical
NOT opcodes. Array predicates and `dictFilter` apply it at their callback
boundary. Any non-boolean value raises a type error such as
`boolean context requires boolean, got number`. This prevents unchecked
bytecode or native callbacks from recovering JavaScript truthiness behind the
compiler.

---

A declared function named `comptime` behaves like any other function. An unbound `comptime` call reports the normal unresolved-name diagnostic.

## TypeScript Patterns In The zts Subset

The community list ["TypeScript Tips Everyone Should
Know"](https://github.com/AllThingsSmitty/typescript-tips-everyone-should-know)
is good advice for plain TypeScript. This section maps that canon onto the
zts subset and shows what changes when the advice meets a compiler that
enforces it. It assumes the type-system mechanics covered above.

The subset turns several tips from advice into compiler guarantees: `any` and
`enum` are hard errors, `undefined` is the single absent-value sentinel (`null`
is data that the type must name), and `match` checks exhaustiveness. It adapts a
few tips because the underlying construct works differently here: zts rejects
both `as` and `satisfies`, so a conformance check lives on the declaration
instead. And it leaves one construct out by design: `typeof`-type extraction
would derive a type from a value, the inverse of the contract-first direction
the rest of this runtime depends on.

For the full allow and reject list see
[Feature Detection](feature-detection.md). For why each cut exists and what
proof it buys, see [Restrictions to Proofs](restrictions-to-proofs.md).

### Mapping Table

| # | Canon tip | Verdict | zts idiom |
|---|-----------|---------|-------------|
| 1 | Prefer `unknown` over `any` | Enforced | `any` is a hard error; `unknown` plus a type guard is the only path -> [unknown-and-guards.ts](../examples/patterns/unknown-and-guards.ts) |
| 2 | Let type inference do the work | Direct fit | annotate boundaries, infer internals -> [infer-and-generics.ts](../examples/patterns/infer-and-generics.ts) |
| 3 | Prefer `satisfies` over `as` | Adapted | both rejected; annotate the declaration -> [annotate-not-assert.ts](../examples/patterns/annotate-not-assert.ts) |
| 4 | Derive types from values | Partial | `typeof`-extraction absent by design; declare the alias, `const` keeps literals -> [annotate-not-assert.ts](../examples/patterns/annotate-not-assert.ts) |
| 5 | Discriminated unions for impossible states | Direct fit (core) | tagged unions plus `match` narrowing; `undefined`-only sentinel -> [discriminated-union-match.ts](../examples/patterns/discriminated-union-match.ts) |
| 6 | Exhaustive checks with `never` | Adapted (native) | `match` exhaustiveness is native; use `.exhaustive()` for complete coverage and `.otherwise(callback)` for remaining cases; the `never`-helper is unneeded -> [discriminated-union-match.ts](../examples/patterns/discriminated-union-match.ts) |
| 7 | `as const` for config and constants | Adapted | `const` bindings preserve literals automatically; no `as const` -> [literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts) |
| 8 | Type predicates for reusable narrowing | Direct fit | `x is T` guards; pairs with `assert` -> [unknown-and-guards.ts](../examples/patterns/unknown-and-guards.ts) |
| 9 | Build new types from existing (`Pick`/`Omit`/`Partial`) | Adapted | the profile has no utility types (ZTS065); declare each shape with `type` -> [derive-types.ts](../examples/patterns/derive-types.ts) |
| 10 | Validate external data at runtime | Direct fit (built-in) | `zttp:validate` plus `zttp:decode` replace Zod -> [validate-external.ts](../examples/patterns/validate-external.ts) |
| 11 | Avoid `enum` | Enforced | `enum` is a hard error; literal unions only -> [literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts) |
| 12 | Generics that infer automatically | Direct fit | generics plus inference (up to 8 params) -> [infer-and-generics.ts](../examples/patterns/infer-and-generics.ts) |
| 13 | Strict compiler options | Adapted | no tsconfig; sound mode plus the canonical profile plus the analyzer are strict by construction ([Sound Mode](#sound-mode), [canonicalize and normalize](cli.md#canonicalize-and-normalize)) |
| 14 | Template literal types | Direct fit | template literal types supported -> [literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts) |
| 15 | Type-safe is not runtime-safe | Direct fit (thesis) | proof receipts, contracts, and runtime validation; the restrictions-to-proofs story ([restrictions-to-proofs.md](restrictions-to-proofs.md), the proof-receipt section of [user-guide.md](user-guide.md)) |

A note on the examples. Every tip with a code companion links to a handler under
`examples/patterns/`, and all seven are on disk and compile: each passes
`zttp check --types`, and three (`validate-external`,
`discriminated-union-match`, and `derive-types`) also run as behavioral
suites under `scripts/test-examples.sh`. A few snippets
below are shortened excerpts of those files, or of the matching sections in
[TypeScript](typescript.md) and [User Guide](user-guide.md) that exercise the
same constructs. Every snippet in this document compiles in the subset.

### Enforced

These tips are not advice in zts. The compiler rejects the alternative.

#### 1. Prefer `unknown` over `any`

Idiom: `any` is a hard error, so a value of unknown shape is typed `unknown` and
narrowed with a reusable `x is T` predicate before use.

The parser rejects the `any` type outright (see the unsupported-features table
in [TypeScript](typescript.md)). That removes the escape hatch the canon warns
about. The only way to use a value of unknown shape is to narrow it. A
type-guard function plus an `assert` statement installs that narrowing:

```typescript
import { assert } from "zttp:core";

function isString(x: unknown): x is string {
    return typeof x === "string";
}

assert(isString(val));
val.toUpperCase();       // narrowed from here forward
```

See [unknown-and-guards.ts](../examples/patterns/unknown-and-guards.ts) and the
"Type Guards and Assert" section of [TypeScript](typescript.md).

#### 11. Avoid `enum`

Idiom: `enum` is a hard error; model the finite set as a string literal union.

The canon lists "avoid enum" as a discipline. zts makes it a parse error: a
finite set of values is a union of string literals joined with `|`, which the
compiler can check for exhaustiveness in a `match`.

```typescript
type Method = "GET" | "POST" | "DELETE";

const defaultMethod: Method = "GET";
```

Excerpted from [literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts).
The `enum` restriction and the failure class it removes are in
[Restrictions to Proofs](restrictions-to-proofs.md).

### Direct Fit

These tips translate one-to-one. The construct exists and behaves as the canon
describes.

#### 2. Let type inference do the work

Idiom: annotate the boundaries (parameters and return), let inference handle the
internals.

zts requires explicit parameter and return annotations on named functions
(strict ZigTS), which is exactly the canon's "annotate the boundary" advice made
mandatory. Inside the body, locals infer from their initializers, so redundant
local annotations are unnecessary.
See [infer-and-generics.ts](../examples/patterns/infer-and-generics.ts).

#### 5. Discriminated unions for impossible states

Idiom: tag each variant, dispatch with `match`, and let the tag make impossible
states unrepresentable. There is one absent-value sentinel, `undefined`, never
`null`.

```typescript
type Result = { kind: "ok"; value: string } | { kind: "err"; error: string };

if (r.kind === "err") {
    return Response.json({ error: r.error }, { status: 400 });
}
// r is narrowed to { kind: "ok", value: string } from here
r.value.toUpperCase();
```

`null` is not an absence value (see
[Restrictions to Proofs](restrictions-to-proofs.md)), so a discriminated union
is the single way to carry "either this or that." Excerpted from the
"Discriminated Union Narrowing" section of [TypeScript](typescript.md); the
companion example is
[discriminated-union-match.ts](../examples/patterns/discriminated-union-match.ts).

#### 8. Type predicates for reusable narrowing

Idiom: a `x is T` predicate is a reusable narrowing function; it pairs with
`assert` for forward narrowing or with `if` for branch narrowing.

```typescript
function isString(x: unknown): x is string {
    return typeof x === "string";
}

if (isString(val)) {
    val.toUpperCase();   // narrowed in then-branch
}
```

The same predicate drives tip 1. See the "Type Guards and Assert" section of
[TypeScript](typescript.md) and
[unknown-and-guards.ts](../examples/patterns/unknown-and-guards.ts).

#### 10. Validate external data at runtime

Idiom: there is no Zod step. Compile a schema by name at the top level with
`zttp:validate`, then gate the handler on the `.ok` of the result before
touching `.value`.

```typescript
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

The verifier enforces the `.ok`-before-`.value` discipline at build time:
`validateJson` is a Result-producing call, so accessing `.value` on an
unchecked result is a compile error (see [Verification](verification.md)). The
built-in modules `zttp:validate` and `zttp:decode` cover the runtime
validation the canon reaches for a library to do. Excerpted from the "JSON And
Validation" section of [User Guide](user-guide.md); the companion example is
[validate-external.ts](../examples/patterns/validate-external.ts).

Testing note: `zttp:validate` and `zttp:decode` are pure (their result is a
function of their arguments and the compiled schema), so a handler test under
`serve --test` runs them for real without an `io` mock. The
`validate-external.test.jsonl` suite posts a body and asserts the 201/400 path
against the real validator. Effectful modules (`fetch`, `cache`, `sql`, `env`,
random-backed `id`) still need recorded `io` entries to stay deterministic.

#### 12. Generics that infer automatically

Idiom: write one generic helper and reuse it across element types by naming the
type argument at the call site.

A helper such as `first<T>(xs: T[]): T | undefined` is reused as
`first<string>(items)`, and the result type flows into the handler. zts supports
module-level generic function declarations, with up to 8 type parameters per
alias (see "Generic Type Aliases" in [TypeScript](typescript.md)). The companion
example is [infer-and-generics.ts](../examples/patterns/infer-and-generics.ts).

#### 14. Template literal types

Idiom: constrain a string to a pattern with a template literal type, checked at
build time.

```typescript
type ApiRoute = `/api/${string}`;

const defaultRoute: ApiRoute = "/api/health";
```

A value that does not match the pattern is a compile error (the canon's
intent, enforced). Excerpted from
[literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts); see
also "Template Literal Types" in [TypeScript](typescript.md).

### Adapted

These tips map to a different construct, because the canonical TypeScript
mechanism is absent or replaced.

#### 3. Prefer `satisfies` over `as`

Idiom: zts rejects both `as` and `satisfies`, so the conformance check moves
onto the declaration. An explicit annotation on a `const` binding is the
assertion-free `satisfies`.

The canon recommends `satisfies` because it checks conformance without widening
the type. zts rejects both assertion forms. The replacement is to annotate the
binding directly: `const config: Config = {...}` checks the literal against
`Config` and keeps its narrow type, which is what `satisfies` was for.

```typescript
type Config = { port: number; host: string; readonly version: string };
const config: Config = { port: 8080, host: "0.0.0.0", version: "1.0" };
```

See [annotate-not-assert.ts](../examples/patterns/annotate-not-assert.ts). The
rejection of `as` and `satisfies` is covered in the unsupported-features table
of [TypeScript](typescript.md).

#### 4. Derive types from values

Idiom: `typeof`-type extraction is left out by design, so the type alias is the
declared contract the value is checked against; a `const` binding keeps its
literal type from the annotation without `as const`.

In plain TypeScript you can write `type Config = typeof config` to derive a type
from a value. That direction is not available here. The alias is declared first
and the value is checked against it, so the type stays an independent contract.
A type derived from the value it describes would have nothing left to check. The
same [annotate-not-assert.ts](../examples/patterns/annotate-not-assert.ts)
example shows the declared-alias form, and the rationale is under Deliberately
Absent below.

#### 6. Exhaustive checks with `never`

Import `match` from `zttp:core`. Add each arm with
`.with(pattern, callback)`, then finish with `.exhaustive()` if the
arms cover every value. Several arms may split one case. For example,
`{ x: true, y: true }`, `{ x: true, y: false }`, and `{ x: false }`
cover a record with two boolean fields.

End with `.otherwise(callback)` when cases remain. For example, literal
arms leave cases open on `string`, `number`, and arrays of unbounded length.
Use `P.array` to cover arrays of any length.

The strict check reports an uncovered case as ZTS603 and the type checker
reports ZTS205. The help can name a missing pattern such as `{ kind: "c" }`.
ZTS216 reports an unreachable arm or an `.otherwise()` after full coverage.

The companion
[discriminated-union-match.ts](../examples/patterns/discriminated-union-match.ts)
example covers a closed union with `.exhaustive()`.

#### 7. `as const` for config and constants

Idiom: a `const` binding preserves its literal type from the annotation on its
own. No `as const`.

```typescript
// No `as const` here. The annotation pins the literal type on its own.
const defaultMethod: Method = "GET";
const defaultRoute: ApiRoute = "/api/health";
```

`const x = 200` already has type `200`, not `number` (see "Literal Types and
Annotation Semantics" in [TypeScript](typescript.md)), so the `as const`
assertion has nothing to add and is rejected along with the other assertions.
Excerpted from
[literal-types-no-enum.ts](../examples/patterns/literal-types-no-enum.ts).

#### 9. Build new types from existing (`Pick`/`Omit`/`Partial`/`Required`)

Idiom: the utility-type family derives a related shape from one source type, so
each field stays declared in a single place.

The profile has no utility types. `Pick`, `Omit`, `Partial`, `Required`, and
`Readonly` are refused with ZTS065. Declare each shape with `type`, so
that each type that a reader sees is written out in full:

```typescript
type User = { id: number; name: string; email: string; age: number };
type Summary = { id: number; name: string };
type UserPatch = { id?: number; name?: string; email?: string; age?: number };
```

See [derive-types.ts](../examples/patterns/derive-types.ts). Intersection (`&`)
composes a narrower type: `type WithMeta = Base & { createdAt: string }`.

#### 13. Strict compiler options

This tip has no snippet. zts has no `tsconfig.json` and no opt-in strictness
setting. Strict ZigTS is the default profile: `any` is rejected, named functions
must carry parameter and return annotations, capability access must use literal
keys, and an avoidable `let` is an error. Layered on top are sound mode
(boolean-only control flow, arithmetic, and comparison diagnostics) and the
canonical profile, both strict by construction rather than by flag. See
[Sound Mode](#sound-mode) and
[Canonicalize And Normalize](cli.md#canonicalize-and-normalize).

### Type-Safe Is Not Runtime-Safe (Tip 15)

A passing type check proves shape, not behavior at the boundary. At the
boundary, runtime validation through `zttp:validate` and `zttp:decode` (tip 10)
checks the data that types alone cannot. Above the type system, the language
restrictions support compiler claims (exhaustive returns, state isolation, no
secret leakage, and the rest). A signed receipt lets a third party verify the
claim's provenance. It does not establish the claim. Deployed artifact
certificates cross the separate semantic boundary through the independent proof
checker. See [Restrictions to Proofs](restrictions-to-proofs.md) for the
cut-to-proof table and [Verification](verification.md) for the certificate
boundary.

### Deliberately Absent

Two constructs that a TypeScript author might expect are absent on purpose.

`typeof`-type extraction (`type Config = typeof config`) derives a type from a
value. That inverts the relationship the rest of this runtime depends on: a type
is the independent contract a value is checked against, and a contract derived
from the value it describes cannot be violated by that value. The declared-alias
direction (tip 4) keeps the type as the spec and checks the value against it.

The subset also refuses `satisfies`. `as` and `satisfies` are both assertions, and
without them an annotated `const` is the single source of truth (tip 3). A
`satisfies` that checks without widening would return a shape narrower than the
declared one: a second type that can drift. The ergonomic saving is too small to
justify that.

---

## Implementation Details

### Files

- `packages/zts/src/parser/parse.zig` - TypeScript and runtime parsing.
- `packages/zts/src/source_frontend.zig` - Source admission and parser-result ownership.
- `packages/zts/src/type_env.zig` - Semantic types from parser-owned syntax.

### Build-Time Integration

The parser reads `.ts` source directly. Type-only syntax is absent from runtime
IR; the type environment lowers it from the parser-owned store for analysis.
