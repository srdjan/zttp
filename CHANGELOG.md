# Changelog

Changes to zttp. Format:
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). SemVer kicks in at
1.0; until then, minor bumps may include breaking changes (called out in the
release notes).

Entries for released versions keep the identifiers that version shipped. A
release record describes what it shipped, not the repository's current
vocabulary, so the pre-rename names below stay as written.

For releases prior to v0.16 see git tags and
[RELEASE_CHECKLIST.md](RELEASE_CHECKLIST.md).

## [Unreleased]

### Breaking changes

- A query value is always a string, and each name in `req.headers` is lowercase.
  Before, the runtime gave `?a=42` to the handler as a number, changed `007` to
  `7`, and a handler that called a string method on the value got `500`. To get a
  number, use `decodeQuery` with a `number` field, or call `Number()`. Read a
  header with a lowercase name, such as `req.headers["content-type"]`, or with
  `req.headers.get()`. The runtime no longer stores a request header named `get`,
  `set`, `append`, `has`, or `delete`. Before, such a header hid the method, and
  the handler got `500`.
- `zttp check` refuses a handler or a route function that is not
  `(req: Request) => Response`: a handler that returns a `string` or a `number`
  gets ZTS204, and a first parameter that does not accept a `Request`, or a
  further parameter that does not admit `undefined`, gets ZTS203. It also refuses
  a function that returns `undefined` where its declared return type does not admit
  it: a bare `return;` gets ZTS204, a helper body that can end with no return gets
  ZTS302, and a callback with no return now has the type `undefined`. Before, these
  passed and gave `500` at run time. Return a `Response`, or add `undefined` to the
  return type.
- `zttp check` refuses a dispatch `found.handler(...)`, or a call of a route table entry,
  that does not pass the `Request`. A call with no argument gets ZTS202, and an argument
  of another type gets ZTS203. Before, the call passed and gave `500` at run time.
- `zttp check` uses each `return` of a callback body for the return type of the callback.
  Before, it ignored a `return` inside more than three nested `if` blocks, so
  `const names: string[] = sizes.map(...)` could hold a number.
- `zttp check` refuses three more forms. An object literal that names one key
  twice gets ZTS033. A route key that an earlier key of the same route table
  always matches first gets ZTS311. A literal Response status outside 100 to
  599, a negated status, or a float status gets ZTS203, also in
  `Response.redirect`. Remove the duplicate key, remove or move the covered
  route key, and use an integer status from 100 to 599.
- `-m` and `--memory` now limit the memory that one request allocates for JavaScript
  values. A request that reaches the limit gets `500`, and the server log names the
  limit. Before, the server read the option and limited nothing. Raise the value, or
  remove the option, if a correct handler needs more memory.
- `zttp build`, `zttp deploy`, and `zttp compile` refuse a handler that holds a
  `hole()` in any module, and write no binary. The expert veto refuses an edit
  that adds a hole. Fill each hole before you build. `zttp check` and
  `zttp serve` still accept a hole.
- `zttp doctor`, `zttp test`, `zts verify-paths`, the `check` and `verify` operations of
  the agent protocol, the expert check tools, and the expert edit simulation use the
  settings of `zttp check`, including `requiredProperties`.
  A handler that does not prove a listed property now fails them. Make the
  handler hold each listed property, or remove the property from the list.
- A strict const chain of more than 8 links is ZTS602. Bind the literal closer
  to its use.
- `zttp check` refuses a `fetch` or `fetchWithRetry` option that does not
  exist, such as a misspelled `query`, with ZTS203. `fetch` ignored such an
  option before. The options are `method`, `headers`, `body`, `query`, and
  `maxResponseBytes`. Correct or remove each other member, which includes
  `max_response_bytes`, `timeoutMs`, and the removed `durable`. The runtime no
  longer reads `max_response_bytes`.
- The fields `status` and `ok` of a `Response` are read-only, also for the response of
  `fetch` and `fetchWithRetry`. A write to one gets ZTS215. Before, `r.ok = true` after a
  failed `fetch` still proved `fault_covered`. Build a new `Response` with the status that
  you need.
- The fields `method`, `url`, `path`, `body`, and `headers` of a `Request` are read-only.
  A write to one gets ZTS215. Bind the new value to a `const`. A `Request` no longer fits
  a helper parameter with writable fields, such as `{ method: string }`, and the call gets
  ZTS203. Write `{ readonly method: string }`. The fields `params` and
  `query` stay writable.
- `fault_covered` is no longer proven for a handler that assigns a new value to the name
  that holds the result of a check, such as `let ok = verifyWebhookSignature(...); ok = true;`.
  Bind the result to a `const`.
- `fault_covered` is no longer proven for a handler that returns a success under
  `ok || other` when the check failed, also when a later guard tests the check. Test the
  check alone. In the other direction, a refusal guard such as `if (!ok || other)` or
  `if (!(ok && other))` now counts as the failure path of the check, so a correct
  handler that lost `fault_covered` for that reason holds it.
- `fault_covered` is no longer proven for a handler that returns a success before it reads
  the result of an auth or validation call. An `assert` inside `if (!ok)` that lets the
  request continue is the same defect. Read the result, and answer a failure, before the
  success. The ZTS500 text for a success after a failed check now names the line of the
  response and the call.
- The first argument of `h` must be a tag name or a component function, and its result is
  an HTML node. Before, neither had a type, so `h(req, "authorization")` passed the check
  as a string. A wrong first argument, and a node as a `string`, get ZTS203 or another type
  error. Pass a node to `h` or to `renderToString`. Read a request header with
  `req.headers.get("authorization")`.
- The second argument of `h` must be a record of attributes or `null`. `h("p", "text")`
  passed the check and rendered `<p></p>`. It now gets ZTS203. Write `h("p", {}, "text")`.
- `zttp serve --replay` compares the arguments of `fetch`. A handler that called another
  URL, or sent another body, replayed as identical. It is now a divergence, and the
  replay exits 1.
- A trace holds no row for a pure module call, such as `parseJson`. The replay runs the
  call again. The recorder wrote a `Dict` or a `Result` as `{}`, so the replay of such a
  trace failed with `HandlerTypeFault`. The `Result` of `jwtVerify` and `rateCheck` is now
  recorded in full. Record a trace again if it holds a `Dict` or a `Result`.
- `zttp check` refuses a recursive type alias with an unguarded cycle at its declaration,
  with ZTS212. Before, it refused only a variable of such a type, so `type T = T | string`
  passed when nothing used `T`, or when only a parameter named it. A cycle through a
  generic alias, such as `type T<X> = T<X> | X`, passed always. A function type does not
  guard a cycle, so `type Step = (next: Step) => number` is refused too. Put the recursion
  under a record, a tuple, an array, or a `Dict`.
- `zttp check` refuses a raw built-in type inside a capsule of an exported return, such as
  `Proof<string, "total">` or `Effects<number, "clock">`, with ZTS061. Before, it refused
  the raw type only outside a capsule. An alias of the capsule, or a generic alias such as
  `type B<T> = Proof<T, "total">` applied as `B<string>`, hides nothing. Declare a named type
  and return it, such as `type Label = { text: string };`.
- `zttp check` refuses `total` for a function that calls a recursive function, directly or
  through other functions, with ZTS500. Before, it refused only the recursive function itself.
  Remove the recursion, or remove `total` from the capsule.
- `zttp check` refuses an intersection that holds a field of the wrong type, also when the field
  is optional in the target type. Before, `{ a: string } & { b: number }` fit `{ a?: number }`.
  The check gives ZTS200, ZTS203, or ZTS204. Correct the type of the field.
- `zttp check` reads a generic type inside a record, array, tuple, or function type. Before,
  `make: () => Box<number>` had no known result, so `make().v` passed as a `string`. Correct
  the type that the check names.
- `zttp test` and `zttp serve --test` exit 2 for a file that holds no test.
  They exited 0 before. Add a test to the file, or do not run it.
- `zttp check` reads each branch of a conditional expression with the type that its condition
  leaves. `item === undefined ? "" : item.weight` as a `string` gets ZTS204 when `weight` is a
  number. Before, the check accepted it. Return a value of the declared type in each branch.
- `zttp check` gives each read of `req.query` and `req.headers`, such as `req.query.page` or
  `req.headers["x-tenant"]`, the type `string | undefined`. Before, the read had no type, so
  `const page: number = req.query.page` passed. Compare the value with `undefined`, or write
  `?? "none"`, before you use it as a string. A header name with an uppercase letter in
  `req.headers["X-Tenant"]` gets ZTS201, because the runtime stores lowercase names. Write the
  name in lowercase, or call `req.headers.get("X-Tenant")`.
- One rule reads a compound guard in `if`, `?:`, `assert`, `&&`, and `||`. After
  `if (a === undefined || b === undefined) { return ...; }` both names are
  present, `if (x !== undefined && y)` and `!(...)` narrow, and the then branch
  of `typeof x !== "string"` holds the other members of the union. A `typeof`
  test also narrows an optional value: after `typeof x === "string"`, a
  `string | undefined` is a `string`. After `x === "full"`, `x` has the type of
  that literal. After an `if`, a name is present when it is present at the end of
  each branch that reaches that point, so
  `if (x === undefined) { x = "none"; }` and
  `if (x === undefined) { continue; }` leave `x` present. A call keeps the check
  of a local name when a function writes a module-level name. The type checker
  alone now decides where an optional name is present, so ZTS308 follows the same
  rule.
- `zttp check` now refuses programs that it accepted before. ZTS308 reports a
  check on a name annotated `unknown`, a check followed by an assignment of a
  value that may be `undefined`, and a check followed by an assignment in a loop
  body. ZTS309 reports a check of a module-level name that a `match` arm then
  writes. A test with `typeof x === "string"` keeps a type parameter on both
  sides, because its value can be a string. Check the name again after the
  assignment, and remove the `unknown` annotation. A `Dict` and a `Bytes` value
  pass `typeof x === "object"`, so that test no longer excludes them.

### Added

- The `zttp check` card now has a `Deploy` line when a deploy refuses a handler that has no
  check error. The line names each required property that the handler does not hold, and the
  line and cause when the compiler knows them. The refusal of `zttp build`, `zttp deploy`, and
  `zttp compile` names the property too. ZTS500 for `no_secret_leakage` now names the line.
- The proof property `authenticated`. It holds when each request that the handler does not
  refuse passed `jwtVerify` or `verifyWebhookSignature`, with a secret key from `env`, the
  body of the request, and a request header. It refuses a success response, a cache or
  database write, and a `fetch` call that run without a passed check. It is opt-in: name it
  in the `Proof` type of the handler or in `requiredProperties`.
- `zttp init` writes `AGENTS.md`, `CLAUDE.md`, and `.claude/settings.json`. They tell a
  coding agent the rules of the profile, and a Claude Code hook runs `zttp check` after
  each edit. The agent gets each error, and it gets a message when `zttp` is not on `PATH`.
- A handler can set response headers. The init of `Response.json`, `text`,
  `html`, and `rawJson` accepts `headers`, a record of required `string`
  members, for example `{ headers: { "cache-control": "no-store" } }`.
  `zttp check` refuses a reserved name (`content-type`, the framing and
  hop-by-hop names, and the `proxy-`, `zttp-`, and `x-zttp-` prefixes), a
  name that is not an HTTP token, an optional or non-string member, and a
  `Dict` with ZTS203. The flow analysis treats a header value as response
  content, so a secret in a header gets ZTS400.

### Changed

- A value of type `string | undefined` fits a union that holds both members, such as
  `string | number | undefined`. It got a false type error before.
- The value of `requestText(req)` is a `string` after the `ok` check. It was `unknown`, so
  `validateJson(name, body.value)` got a false ZTS203.
- `zttp test` and `zttp serve --test` print a warning when a stub answers a call of another
  function, or a call with other arguments. The result and the exit code stay the same.
- The contract version is 26. `properties` has the new field `authenticated`.
- The contract records the status of a path that returns a call to a function of the same
  file, when a `return` is the only statement of that function. It was null. A refusal
  through a helper such as `unauthorized()` no longer loses `fault_covered`.
- The server drops a reserved handler header, and the response helper refuses
  one at run time with a 500. A handler `Zttp-Attest` header can no longer
  come before the server's own.
- The policy hash moves, because `flow_analyzer_version` is now 12. ZTS401 and
  the response flow messages say "response body or header".
- `zttp serve`, `zttp dev`, `zttp test`, `serve --replay`, and the `--watch`
  start run the entry bytes and the local import bytes that the check read. A
  runtime import that the check did not read refuses the runtime build, and the
  error names the path. A `--watch` reload checks the new handler and its
  imports before it swaps them in. An edit to an import outside the watched
  paths takes effect at the next change to a watched path or at a restart.
- The contract records a const Response status, for example 201 for
  `{ status: CREATED }`, and 200 for an init with no status and no spread. Both
  were null.
- A hole frame reports the type of its position: the declared return type for
  a `return` operand, the annotation for the initializer of an annotated
  `const` or `let`, and `unknown` in every other position. Before, each hole
  reported the return type of its function.
- The codegen corpus has 18 cases. The new cases cover response headers, a
  typed hole, and the policy seeds of the two sibling cases. In
  `docs/evidence.json`, 12 of 18 first drafts pass unchanged, and all 18 reach green
  and pass their intent tests.
- `--watch` no longer reads the directories `.git`, `.zttp`, `.zig-cache`, `zig-out`, and
  `node_modules`, so an edit there does not reload the handler.
- `zttp check` and `zttp compile` take less time and memory on large inputs,
  with the same output. A check of a handler of 7,684 lines and 320 routes
  takes 36 ms, not 2,675 ms, and 50 MB, not 13 GB. A check of a project of 200
  small files takes 45 ms, not 121 ms. The time for a small handler is almost
  the same, because process start is most of it.
- The server builds handler runtimes in parallel. Before, each build waited for one lock. A
  runtime that recycles after a fixed number of requests no longer stops the others. With 8
  connections, a deployed handler of 30 files answers about 50,000 requests per second, not
  17,000. A small handler answers the same number as before.

### Fixed

- `zttp check` follows a `match` callback in an imported file. Before, the flow analysis could
  read a function of the entry file in its place. For some files, the check then proved
  `no_secret_leakage` for a handler that returned a secret, and `zttp build` accepted it. For other
  files, it refused a correct handler. Check again each handler that imports a file with a `match`.
- The contract lists the schema of a renamed decoder under its true kind. With
  `import { decodeQuery as readQuery } from "zttp:decode"`, the fields are query parameters, and
  a renamed `decodeForm` is a form body. Before, the contract listed both as a JSON request body.
- The contract lists the body of `decodeFormMultipart` as `multipart/form-data`. Before, it was
  a JSON request body.
- The contract lists only the header that `req.headers.get("x-client-id")` or
  `req.headers.has("x-client-id")` reads. Before, it added a header parameter with the name of
  the method, `get` or `has`, and it did not list the header that `has` reads.
- `zttp check` proves `authenticated` for a handler that reads an imported constant which a call
  built, when the type of the constant is a scalar or an array, a tuple, a `Dict`, or a union of
  scalars, such as `export const labels: string[] = make("a");`. Before, the check reported "a
  function value hides a call from the analysis". A record or a function still refuses the property.
- The check of a recursive type with many paths now ends in bounded time. Before, `zttp check` gave
  no answer in 20 seconds for a function that converts one recursive type of three kinds to an
  equal one, or for a recursive record type of 16 fields.
- `zttp check` refuses a wrong `Dict` key type (ZTS209) at each depth. Before, it accepted a key
  such as `boolean` below nine nested named types.
- A module can export a type or a function whose type holds a recursive type, such as
  `type List = { value: number; next: List[] }` in `export type Shelf = { list: List };`, and an
  alias such as `export type Numbers = Tree<number>;`. Before, an import of such a type stopped
  the check with `UntypedTypeExport`, and an import of such a function gave ZTS064.
- `zttp check` accepts a value of a type parameter inside a record, array, or union of the same
  parameter, such as `function wrap<T>(value: T): { value: T } { return { value: value }; }`.
  Before, it gave a false ZTS204.
- `zttp check` reads an alias of an optional type, such as `type Name = string | undefined`, as
  an optional type. `person.name ?? ""` is a `string` when the field has the type `Name`.
  Before, the check gave a false ZTS204.
- `zttp check` accepts a conditional expression whose condition makes a branch correct, such as
  `value === undefined ? 0 : value` as a `number`. Before, it gave a false ZTS204.
- `zttp check` proves `authenticated`, `cost_bounded`, `read_only`, and `total` for a function that
  calls a method on the result of a callback, such as `const tags = names.map((n) => n);` and
  then `tags.join(",")`. The result of `match` counts too. Before, the check reported "a function
  value hides a call from the analysis".
- `zttp check` accepts a generic type inside another type where the types agree, such as the
  result of `make: () => Box<Text>` returned as `Box<Text>`. Before, it gave a false ZTS203 or
  ZTS204. A module can export a type that holds another generic type, such as
  `type Shelf<T> = { boxes: Box<T>[] }`. Before, an import of such a type stopped the check.
- `zttp check` accepts a value of type `Proof<Status, "pure">` where the type is `Status`, when
  `Status` is an alias of a record. The same applies to `Effects` and to an intersection of
  named records. Before, the check gave ZTS204 for a helper that returned the result of
  another helper.
- `zttp serve`, `zttp dev`, and `zttp test` read the capability policy of the project when
  they compile a handler. Before, they refused a computed capability, such as a `fetch`
  URL, with ZTS602, although `zttp check` and `zttp build` accepted it. A `--watch` reload
  of such a handler now takes effect.
- `fetch` connects to a host whose first address is an IPv6 address, and to an IPv6
  literal such as `http://[::1]:8080/`. Before, it read the address and port as a host
  name and answered `ConnectFailed`.
- `zttp check` stays fast for a handler with many `if`s that compare the `status` of one
  `fetch` response. Before, the time doubled with each such `if`.
- `zttp check` stays fast for a handler with many `if`s and no final `return`, and for one
  with many `const` declarations whose `match` arms call a module. Before, the time doubled
  with each `if` or declaration.
- `zttp check` stays fast for a chain of type aliases in which each alias names the next one
  more than once. Before, the time doubled with each alias.
- A value narrows after an `if`/`else` whose arms both return, so a later read
  no longer gets a false ZTS309.
- An env name that a const holds, through up to 8 const links, is public when
  the policy lists it, so its read no longer gets a false ZTS400. The contract
  reads such an env name and egress URL too.
- `zttp check` refuses a write to a `readonly` field through a constant key, such as
  `settings[key] = "b"` with `const key: "name" = "name"`, with ZTS215. The checker
  took an unrelated string as the key and accepted the write.
- `decodeJson` and the other schema decoders give the result no schema type when the
  schema name is not a string literal. The checker could use the type of another schema.
- `zts normalize` rewrites a legacy `match` that is nested in a pattern arm when either
  one binds a field. It refused the file before.

### Removed

- The REPL-only expert tools `zts_expert_ast_rewrite` and `workspace_gen_tests`.
  No model turn could reach them.
- The `zig build test-simulator` step. It did not compile, and `test-expert-app`
  already runs every simulator test that it named.

## [0.28.0] - 2026-12-18

### Highlights

`zttp serve` and `zttp dev` now run the check of `zttp check`, so a source
that the check refuses does not run. The type syntax refuses more malformed
generic forms, and several unused commands, flags, and pages are gone. On a
generated handler with 4000 routes, `zttp check` peaked at 498 MB instead of
20-23 GB.

### Breaking changes

- `zttp serve` and `zttp dev` refuse a source that `zttp check` refuses, and
  each `--watch` reload runs the same check. The embedding API refuses parse,
  type, boolean, and strict errors too. Run `zttp check` and fix each error
  before you serve the source.
- `zttp-runtime serve` serves only a self-contained build. Build the handler
  with `zttp build` and run the artifact.
- `requiredProperties` in `zttp.json` now binds `zttp check`, `zttp build`,
  `zttp deploy`, `zttp serve`, and `zttp dev`. Make the handler hold each
  listed property, or remove the property from the list.
- `zttp build` and `zttp deploy` refuse a single-module handler with more than
  64 `Result` bindings or with an unproved `Result` event. Guard each `Result`
  before you read its value. Keep 64 or fewer `Result` bindings in a
  single-module handler.
- The self-extract payload format is now 8, and the runtime refuses an
  artifact built at format 7. Rebuild each artifact with `zttp build`.
- The contract JSON no longer has the `aot` section or the route `aot` flag.
  Remove each read of these keys from a contract consumer.
- The type syntax refuses six more forms: a keyword as a type name or type
  parameter name (ZTS067), a type parameter named like an ambient type
  (ZTS019), a wrong type argument count at a declared type (ZTS210), an empty
  type parameter or type argument list or piece (ZTS001), a type parameter
  that is not a name (ZTS001), and `<<` as an explicit call opener (ZTS001).
  Mutable arrays, record fields, and tuples are now invariant. `any` in a
  generic list reports ZTS041, not ZTS065. Run `zttp check` and rewrite each
  refused form as `docs/ts-restrictions.md` describes.
- `zts prove-behavior`, `zttp prove-behavior`, `zts edit-simulate`,
  `zttp edit-simulate`, `zttp proofs export`, and `zttp proofs badge` are
  gone. `zttp proofs gate` keeps the behavioral diff, and `zts agent` keeps
  the in-memory edit simulation. `proofs export` and `proofs badge` have no
  replacement.
- `zttp expert --goal`, `--max-iters`, and `--handler` are gone with the
  autoloop, and each now exits with an unknown-flag error. Remove these flags
  from each script.
- `zig build zttp-standin`, the convergence and coverage pages, and their
  build steps are gone. Read the evidence record in `docs/evidence.json`.
- `zttp serve` outside a project listens on port 3000, not 8080, when nothing
  names a port. Pass `-p 8080` to keep the old port.
- A `zttp expert` flag error exits 1, not 2. Change each script that reads
  exit 2 as a flag error.
- `zts --version` prints on standard output, not standard error. Read the
  version from standard output.

### Added

- **The evidence record `docs/evidence.json`.** The expert replay now renders the
  record on every headline run and compares its bytes with the committed file.
  A changed number fails the replay with `EvidenceRecordStale`. The command
  `zig build test-expert-app -Devidence-publish=true` writes the record.
- **Ledger symbiosis telemetry and repair provenance (`packages/pi/src/ledger.zig`, `packages/pi/src/loop.zig`, `packages/pi/src/session/events.zig`):**
  `zttp ledger stats` now reports compiler-authored apply counts/share and a
  per-code veto-outcome breakdown (`salvaged`, `compiler_repaired`,
  `model_retry`, `exhausted`) read from optional `session_summary` fields
  (legacy `v4` journals without those fields remain readable under `D-017`).
  Compiler-repaired `receipt.json` files now record `repair_plan_ids` via
  `change_set_receipt.buildWithProvenance`.
- **Verify build-age limit (`packages/runtime/src/verify_cli.zig`, `packages/runtime/src/dev_cli.zig`):**
  `zttp verify <url>` now supports `--max-build-age <duration>` (plain seconds
  or `s`/`m`/`h`/`d` suffix) against attestation `signedAt`, exiting `6` on
  stale, missing, or future timestamps, backed by an automated loopback HTTP
  test suite covering exit codes `0` through `6`.

### Changed

- The successful Sound mode line prints plain `OK` in `zts check`,
  `zttp check`, and the source check in `zttp serve`.
- Fresh compilations use generic bytecode for numeric operations previously
  emitted as eight specialized opcodes. Rebuilding an affected handler can
  change its artifact SHA-256. The runtime reads stored bytecode that uses
  the specialized opcodes.
- **A `zttp expert` flag error exits 1, like every other usage error.** A
  missing or unsupported flag value, or two flags that exclude each other,
  exited 2, which `zttp expert --print` also returns when the compiler veto
  is not satisfied. A script can now tell the two apart.
- **`zttp serve` outside a project listens on port 3000 (`packages/tools/src/project_config.zig`, `packages/runtime/src/server.zig`):**
  `zttp serve` with no `zttp.json` and no `-p` listened on port 8080, while a
  project, `zttp init`, and a deployed binary used 3000. `project_config.default_port`
  is now the one default, and every path listens on 3000 when nothing names a port.
- **`zts --version` prints on standard output (`packages/tools/src/zts_cli.zig`, `build/goldens.zig`):**
  `zts --version` printed the version on standard error, and `zttp version` printed
  it on standard output. Both binaries now print the line on standard output and
  nothing on standard error, so a script reads one stream. `zig build
  test-expert-golden` runs both binaries and checks the exact line.
- **A reference to a declared type with the wrong number of type arguments is refused (`packages/zts/src/type_names.zig`, `packages/zts/src/source_frontend.zig`, `docs/ts-restrictions.md`):**
  A reference to a type that the module declares got no diagnostic or ZTS200
  when it wrote the wrong number of type arguments, for example `Box<number, string>`
  for `type Box<T> = { v: T };`. A bare reference to a generic alias, such as
  `Box`, got the same result. Each such reference now gets one ZTS210 at the
  reference name, with the message `wrong number of type arguments: expected N, got M`.
  The check runs before the type check, in every type position, including an
  unused alias body, a constraint, and an explicit call type argument. A name that
  a type parameter binds, an ambient name, and an imported name are not counted.
  The tests `generic alias: two type arguments for one type parameter in a parameter annotation are refused at the alias name`
  and `type alias: a type argument for an alias without type parameters is refused`,
  and the corpus case `parse/bad/alias_type_argument_count`, pin it.
- **An empty type parameter or type argument list is refused (`packages/zts/src/parser/type_syntax_parser.zig`, `docs/ts-restrictions.md`):**
  An empty list `<>` was accepted with no diagnostic in `function g<>`,
  `type B<> = number;`, `const x: B<> = 1;`, and `id<>(1)`. It could also change
  how the compiler read the source: `id<>(1)` took its type from inference. Each
  empty list now gets ZTS001 at its closing `>`, and a list that holds only a
  comment is empty. A declaration list gets the message of `<1>`, and a type
  reference or call gets the message of `f<number number>(1)`. The tests
  `type parameter: an empty list is refused`,
  `type reference: an empty type argument list is refused`, and
  `explicit call: an empty type argument list is refused`, and the corpus case
  `parse/bad/empty_type_parameter_list`, pin it. An empty piece of a list is also
  refused: a trailing comma such as `B<number,>` and `id<number,>(1)`, a leading
  comma such as `id<,number>(1)`, and a piece that holds only a comment such as
  `function g<T, /* c */>`. Each gets ZTS001. An explicit call of this form got
  ZTS210 before.
- **A type parameter must be a name with an optional `extends` constraint (`packages/zts/src/parser/type_syntax_parser.zig`, `docs/ts-restrictions.md`):**
  A declaration type parameter list took any text. A parameter such as
  `function g<1>`, `<"a">`, `<(T)>`, `<T U>`, `<T extends>`, or `<<T>>`, and a
  call type argument that opens with `<`, such as `id< <string>>("a")`, passed
  with no diagnostic. Each now gets ZTS001 at its first bad token. The same
  change fixes a leading comment before the name: `function f</* c */ T>` gave
  two false ZTS065 errors, because the name readers started at the comment.
  The tests `type parameter: a number is not a name`,
  `type parameter: comments and constraints stay admitted`, and
  `explicit call: a type argument that opens with < is refused`, and the corpus
  case `parse/bad/type_parameter_not_a_name`, pin it.
- **A combined `<<` opener is the bitwise operator in an explicit call (`packages/zts/src/parser/type_syntax_scan.zig`, `docs/ts-restrictions.md`):**
  The call scanner accepted any `<` as the opener of a type argument list, so it
  also accepted the combined token `<<`. The source `id<<string>>(1)` was read as
  `id<string>(1)`. It now gets ZTS001 at the `<<`, the refusal that the profile
  gives every bitwise operator. The tests
  `explicit call: a combined << opener is the bitwise operator ZTS001` and the
  corpus case `parse/bad/explicit_call_combined_opener` pin it.
- **ZTS210 counts every written explicit type argument (`packages/zts/src/type_env.zig`, `packages/zts/src/type_checker.zig`, `docs/ts-restrictions.md`):**
  The checker compared only the first eight type arguments of a call with the
  declared type parameters. A ninth argument to an eight-parameter function,
  as in `id8<A, B, C, D, E, F, G, H>`, passed with no diagnostic. A call with
  nine arguments to a one-parameter function reported "got 8". Both calls now
  report the written count, "got 9".
- **`any` in a generic list is ZTS041 (`packages/zts/src/parser/parse.zig`, `docs/ts-restrictions.md`):**
  `any` as an explicit call type argument, as in `id<any>(seed)`, and as a
  generic constraint, as in `function f<T extends any>`, now gets ZTS041 at the
  `any`. Before this change, both got ZTS065 (`type name any is not declared`).
- **A keyword cannot name a type (`packages/zts/src/type_names.zig`, `docs/ts-restrictions.md`), breaking:**
  a `type` declaration name or a generic parameter name that is a lexer
  keyword now gets ZTS067 at the name, as a value name already did. Before
  this change, `type true = number;` replaced the literal type `true`, and
  `function f<true>(x: true): true` made `true` a type parameter. A keyword
  that names an ambient type keeps ZTS019, so `type null` and `type undefined`
  do not change.
- **A generic parameter cannot be named like an ambient type (`packages/zts/src/type_names.zig`, `docs/ts-restrictions.md`), breaking:**
  a generic parameter of a function or of a `type` alias whose name is an
  ambient type name, such as `string`, `number`, `Request`, or `null`, now gets
  ZTS019 at the name, as a `type` declaration of that name already did. Before
  this change, `type Box<number> = { value: number };` and
  `function f<string>(x: string): string` were accepted, and the body read the
  ambient type, not the parameter. Write a different name, such as `T`.
- **`zttp serve` refuses what `zttp check` refuses (`packages/runtime/src/runtime_cli.zig`, `packages/tools/src/check_context.zig`, `packages/runtime/src/handler_instance.zig`), breaking:**
  `zttp serve` and `zttp dev` now run the check of `zttp check` before they run
  a file, an `-e` source, or inline source, and any error refuses the handler
  (`D-022`). Each `--watch` reload runs the same check. Thus an untyped `-e`
  source gets ZTS601, and `requiredProperties` in `zttp.json` binds serve and
  dev too. The runtime load refuses parse, type, boolean, and strict errors in
  every source, so the embedding API refuses them as well. `zttp-runtime serve`
  serves a self-contained build only and refuses a source handler. A retired
  module now gets the unknown-module diagnostic of `zttp check`, and serve no
  longer prints "Source uses retired runtime authority".
- **Project-wide `requiredProperties` enforcement (`packages/tools/src/project_config.zig`, `packages/tools/src/precompile_check_run.zig`, `packages/runtime/src/build_command.zig`, `packages/runtime/src/deploy_command.zig`):**
  `zttp check`, `zttp build`, and `zttp deploy` now enforce `requiredProperties`
  in `zttp.json` alongside `zttp expert` (`D-021`, superseding `D-020`).
- **Single-module `>64` `Result` certificate refusal (`packages/runtime/src/proof_certificate.zig`, `packages/runtime/src/build_command.zig`):**
  `zttp build` and `zttp deploy` now refuse single-module handlers whose Result
  events are unclassified (`>64` bindings) or unproved rather than emitting a
  passing `.tested` certificate edge under `policy.production`.
- **Container invariance, untyped producers, and `if (r.ok)` narrowing (`packages/zts/src/type_checker.zig`, `packages/zts/src/type_pool.zig`):**
  mutable arrays, mutable record fields, and mutable tuples (`tuple -> tuple`
  and `tuple -> array`) are now invariant while fresh container literals widen
  contextually at declaration, return, assignment, and call positions (keeping
  `readonly` covariance). `dictFromEntries`, `mapError`/`orElse` callbacks, and
  `dictFold` accumulators are now typed, and `if (r.ok)` / `if (!r.ok)` narrow
  named union and record aliases.
- **Proof-swallow and virtual-module immutability gates (`scripts/check-proof-swallow.sh`, `packages/modules/src/security/validate.zig`, `packages/zts/src/builtin_modules.zig`):**
  `scripts/check-proof-swallow.sh` now audits `packages/pi/src/{aggregate_proof,workspace_snapshot,change_transaction}.zig`.
  `validate.coerceValue` uses copy-on-write instead of mutating JS containers in
  place, and a behavioral census verifies zero JS argument mutation across all
  builtin module exports.
- **SQLite journal mode (`packages/zts/src/module_binding/capabilities.zig`):**
  the runtime opens a `--sqlite` database in WAL mode, and keeps the default
  journal when the file, the directory, or a lock prevents the change. On
  macOS, POST writes to `examples/sql/sql-crud.ts` served 1.9 to 3.3 times the
  requests per second of the rollback journal. WAL keeps `-wal` and `-shm`
  files beside the database; see the user guide for backups and read-only
  locations.
- **Dict bulk builders (`packages/zts/src/modules/data/collections.zig`):**
  `dictFromEntries`, `dictMapValues`, and `dictFilter` build their result in
  place. Each entry formerly copied the whole Dict, so the cost grew with the
  square of the entry count. At 1000 entries a request took about 0.1-0.2 ms
  instead of 5-14 ms. Duplicate-key rules and result order are unchanged.
- **Flow analysis memory (`packages/zts/src/flow_interp.zig`):** the analysis
  joins each `return` into one owned state instead of copying the whole state
  per return. Each branch also links its path constraints to the earlier ones
  instead of copying them. On a generated handler with 4000 routes, `zttp check`
  peaked at 498 MB instead of 20-23 GB and took 0.19-0.21 s instead of 2.7-3.1 s.
  The `zttp check --json` output is byte-identical on the tested handlers.
- **Watch reload for a lone handler (`packages/runtime/src/live_reload.zig`):**
  `--watch` and `zttp dev` reload a lone handler only when a `.ts` or `.sql`
  file in its directory changes. A database write, its `-wal` and `-shm`
  files, or a log file in that directory no longer recompiles and swaps the
  handler. A schema change inside a `.sqlite` file needs a handler save to
  reload, as in project mode.
- **Expert SQL guidance (`packages/pi/src/skills/sql-query.md`):** the skill
  tells the model to add a `CREATE INDEX` when a query filters on a column that
  is not the primary key. An unindexed lookup scans the whole table per query.
- **`sqlMany` row limit (`packages/modules/src/data/sql.zig`):** a query that
  returns more than 65535 rows now throws a `SqlError` that names the limit and
  advises `LIMIT` or paging. Before, the handler failed with a bare
  `RuntimeFailure`. The runtime writes the name and message of a thrown module
  error to stderr as `Handler threw ...`. The 500 body stays generic.
- **Own-key listing (`packages/zts/src/object.zig`):** `Object.keys`,
  `Object.values`, `Object.entries`, and `routerMatch` read each property flag
  by its slot instead of searching all names for each key. A `routerMatch`
  request on 1000 routes took 123-140 us instead of 227-239 us.
- **`zttp proofs watch` reads only appended ledger bytes (`packages/runtime/src/proof_ledger.zig`, `packages/runtime/src/proofs_cli.zig`):**
  the watcher reads the bounded history once, then follows the appends. It
  reads the history again when the ledger is replaced or truncated. Before, it
  read the whole ledger at each poll: 0.12 to 0.13 CPU seconds for an idle
  8.2 MB ledger in each 2.5-second probe.
- **Wide string literal unions (`packages/zts/src/type_pool.zig`):** the type
  pool removes a duplicate member of a string literal union by its value and
  keeps the first-appearance order. A ReleaseFast verify probe with 2,048
  literals took 7.1 ms instead of 69.7 ms, with the same diagnostics and proof
  result.
- **Response writer memory (`packages/runtime/src/runtime_pool.zig`, `packages/zts/src/http.zig`):**
  a pooled runtime frees response writer capacity above 64 KiB after each
  request, also when the handler fails. Before, a pooled runtime kept the
  writer capacity of its largest reply.

### Fixed

- `zig build test-analyzer-mutants` stops a baseline or mutant build at its
  900-second limit, counted to process exit. Before, the limit applied to each
  read, so a build that wrote output at intervals, or that closed its output
  streams early, could run past it.
- A ZTS200 message prints a type longer than its buffer as the escaped first
  bytes and `...`. It printed `?` before, for example for a string literal type
  of 32 control bytes.
- `zig build test-expert-app` without `docs/evidence.json` prints the command
  that writes the record. The stale-record report ends at the first line where
  one record ends, so the comparison always stops.
- `zig build test-expert-app` uses the `zttp` executable from its install
  prefix and reruns a cached evidence comparison when that executable changes.
- Expert evidence publication rejects `-Dtest-filter` before the suite runs.
- `zttp serve` and `zttp dev` use the manifest that selected the default
  handler, including after a reload. `serve` resolves a configured SQLite
  path from the manifest directory. An explicit `--sqlite` path takes precedence.
- `zttp serve -e` checks relative TypeScript imports from the working directory
  before it runs the handler.
- `zttp serve` reports each warning or advisory once. Missing handlers get a
  recovery instruction. `zttp-runtime` help describes the embedded handler and
  its options.
- **A `zttp ledger` usage error prints one line, not a Zig error trace.** An
  unknown subcommand or argument prints one line that names the reason and
  `zttp ledger --help`, and exits 1, like the analyzer commands.
- **A host name with one silent address no longer fails `zttp verify` or a
  handler fetch.** std tries every address of a host at once and cancels the
  slower attempts. A connect that waited in `poll` did not see the cancel, so
  the fetch waited for its full deadline and then cut the good connection. The
  wait now checks for a cancel every 50 ms. A connect that passes the deadline
  in `zttp verify` also prints `request timed out after <N> ms`.
- **The `zttp` analyzer commands print the same errors as `zts`.** A usage error
  and a missing `zttp.json` now give the same text in both binaries, apart from
  the binary name. Before, `zttp check` outside a project printed the
  `zttp init` advice, and `zts check` printed a handler-path hint.
- **An empty `HOME` no longer reaches the current directory.** Before this
  change, `zttp auth` and the proof signer built the path `.zttp/...` from an
  empty `HOME`. The signer wrote its key pair into the current directory.
  `zttp auth` stopped with an assertion failure. One reader now builds every
  `$HOME/.zttp` path, and an unset, empty, or relative `HOME` is refused.
  `zttp auth deepseek` and a build that signs a receipt print a message that
  names `HOME`. The session and settings paths treat a blank `HOME` as unset.
- **A whitespace-only `DEEPSEEK_API_KEY` no longer passes the recorder check.**
  The codegen recorder now treats a blank value as unset, the same as
  `zttp expert`, so the check fails there and not later at start-up.
- **A trace line with an out-of-range integer is refused.** The trace reader
  read an `io` `seq` that does not fit `u32` as 0, and a `response` `status`
  that does not fit `u16` as 200. It now fails with `InvalidTraceEntry`
  (`zttp replay` exit code 2). `zttp test` reads its `request` and `io` rows
  with the same reader.
- **`zttp verify` no longer waits forever on a server that does not answer.**
  Each of its two requests now has a deadline of 10 seconds for the connect,
  the TLS handshake, and the exchange, through the same `FetchDeadline` and
  `OutboundIo` that bound a handler's `fetch`. A request that passes the
  deadline ends with exit 5 and `verify: request timed out after 10000 ms`.
- **Literals inside types (`packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/type_syntax_lowering.zig`, `packages/zts/src/type_pool.zig`):**
  A type string literal is now decoded and checked like a value literal. An
  unknown escape reports ZTS013 and a backslash before a newline reports ZTS045.
  The type `"\x41"` now equals `"A"`, so an assignment or a `match` arm that
  uses `"A"` no longer fails. A legacy octal number type such as `017` reports
  ZTS012. The type printer now writes a string literal with escapes, so a
  diagnostic no longer holds a real line break. A template literal type follows
  the same rules: the part `a\x41` equals `aA`, an unknown escape reports
  ZTS013, and `` \` `` and `\$` stay inside the part. The printer writes a
  template part with escapes.

### Removed

- The runtime no longer installs the 13 legacy globals that checked source already
  refuses with `ZTS629`. Module graphs still reserve those names with `ZTS063`.
  `console.log`, `fetchSync`, and `httpRequest` are among the removed globals.
- **The convergence and coverage pages, their publishers, and the provenance check were removed.**
  The record `docs/evidence.json` replaces them. The files `docs/convergence.md`,
  `docs/convergence.json`, `docs/coverage.md`, and `docs/coverage.json` are gone.
  So are `scripts/update-convergence.sh`, `scripts/update-coverage.sh`,
  `scripts/check-convergence-emitter.sh`, and `scripts/test-evidence-marker.sh`.
  The build steps `evidence-publish`, `test-evidence-publish`, `release-provenance`,
  `test-release-provenance`, `coverage-union`, `test-coverage-union`,
  `test-convergence-emitter`, and `test-evidence-marker` are gone too. The old
  pages stay readable at the [v0.27.2 tag](https://github.com/srdjan/zttp/blob/v0.27.2/docs/convergence.md)
  and at earlier tags.
- **`zig build zttp-standin` and the stand-in playbook server (`packages/pi/src/standin/`):**
  The step, the `zttp-standin` executable, the playbook server, its request
  parser, its range, and its prompt and source grammars are gone. The stand-in
  seed tests now drive the real loop and veto with a scripted model client.
  `zig build test-standin` stays and keeps its `[standin-gate]` and
  `[seed-coverage]` output.

- **`proofs export` and `proofs badge` (`packages/runtime/src/proofs_cli.zig`):**
  `zttp proofs export` (markdown, HTML, and SVG renderers) and `zttp proofs
  badge` are gone. Both now exit with the unknown-subcommand error. `proofs
  show`, `proofs diff`, `proofs watch`, and `proofs bundle` stay, with `list`,
  `verify`, and `gate`.

- **Autoloop (`packages/pi/src/autoloop.zig`, `packages/pi/src/app.zig`):**
  `zttp expert --goal`, `--max-iters`, and `--handler` are gone, and the
  autoloop driver with them. The three flags are now unknown flags and exit
  with an error. Session journals that hold `autoloop_outcome` events stay
  readable: the reader keeps the event kind and no writer emits it.

- **AOT fast path (`packages/zts/src/handler_analyzer.zig`, `packages/zts/src/bytecode.zig`, `packages/zts/src/bytecode_cache.zig`, `packages/runtime/src/self_extract.zig`):**
  The compiler no longer writes a pattern table into each function's bytecode.
  The contract JSON no longer has the `aot` section or the route `aot` flag. No
  runtime code read them. The self-extract payload format is now 8, so the
  runtime refuses an artifact built at format 7 and tells you to rebuild it. A
  contract that still carries `aot` parses, and the parser ignores the key.

- **`prove-behavior` command (`packages/tools/src/prove_behavior.zig`):**
  `zts prove-behavior` and `zttp prove-behavior` are gone. `zttp proofs gate`
  and the expert receipt keep the same behavioral diff, because they call
  `contract_diff` and `behavior_canonical`, which stay.

- **`edit-simulate` command (`packages/tools/src/edit_simulate.zig`):**
  `zts edit-simulate` and `zttp edit-simulate` are gone. The pi tools and
  `zts agent` keep the in-memory edit simulation, because they call `simulate`,
  which stays.

## [0.27.2] - 2026-11-26

### Highlights

This release hardens the `zts` type checker, bytecode VM and verifier, runtime
HTTP/pool/self-extract handling, and built-in virtual modules against soundness
gaps, memory leaks, and fail-open edge cases. It also tightens consumer
proof-checker binding and URL normalization, aligns release version checks
across all eight package manifests, and updates repository docs and native
gates.

### Breaking changes

None.

### Fixed

- **Type checker soundness (`packages/zts/src/type_checker.zig`):**
  - `Response.json` now refuses a `Dict` from `let d = dictEmpty()`, a `Dict`
    with an `unknown` key (such as `isDict(u)` on `unknown`), and a `Dict` with
    an unconstrained or non-string-bounded type-parameter key (`ZTS213`), while
    `isDict` on parsed JSON narrows to `Dict<string, unknown>`.
  - Container write tracking (`targetAllowsWriteWidening`) now walks the target
    chain so writes into declared fields, elements, or arrays held inside an
    unannotated literal initializer (`const q = { a: s }; q.a.kind = "c";`) no
    longer widen declared types.
  - Union discriminant narrowing (`extractDiscriminantGuard`) now retains
    structural record and non-primitive union members that omit the tested
    property in both branches instead of excluding them.
- **Engine, bytecode, and built-ins (`packages/zts/src/`):**
  - `http.zig`: `writeJson` / `writeJsonDepth` now return
    `RenderError.NonStringDictKey` instead of `RenderError.OutOfMemory` on
    non-string `Dict` keys, escape object property keys, support `SliceString`
    and floats in `Response` and `renderToString`, and guard reentrant
    `renderToString`; `JSON.stringify` now throws on `error.NonStringDictKey`.
  - `file_io.zig`: `writeFile` now inspects destination metadata without
    following symlinks, refuses symlink targets with `error.SymlinkRefused`
    without modifying the link or target, preserves `0o644`/`0o755` mode bits on
    overwritten regular files, and keeps `0o600` for new files.
  - `builtins/string_builtins.zig`: `String.prototype.repeat` now throws
    `RangeError` on negative counts, `±Infinity`, multiplication overflow, and
    results exceeding `max_built_string_len`, while preserving `""` for `0`,
    `NaN`, and `-0.0` and returning `this` for `1`.
  - `interpreter/ic.zig`, `bytecode_opt.zig`, `parser/codegen.zig`,
    `bytecode_verifier.zig`, `bytecode.zig`, `object.zig`: added property atom
    checks to `PICEntry` to prevent cross-module inline-cache aliasing; removed
    the broken `if_false +0; goto` peephole fusion and fixed `.loop`,
    `.for_of_next_put_loc`, and `.drop_goto` jump handling; fixed `128..255`
    integer sign-wrapping in `emitSmallInt`/`emitIntValue`, Wyhash collision
    checks in `registerShape`, and OOM propagation in `tryEmitMathBuiltin`;
    enforced consistent stack heights at merges and bounds-checked locals,
    constants, `make_function`, `set_slot`, and `tail_call` metadata.
  - `string.zig`, `context.zig`, `gc.zig`, `pool.zig`, `builtins/*`,
    `modules/data/*`, `module_binding/bridge.zig`, `module_binding_adapter.zig`:
    fixed lexicographical string ordering (`"b" < "aa"` is false), sparse and
    overflow array reads, `JSON.parse` RFC 8259 trailing-comma/hex-escape/surrogate
    handling, overflow-safe `parseInt`/`parseFloat`, `LockFreePool` and
    `env_cache` concurrency, unwind exception preservation in `frame.zig`,
    own-property lookups (`getOwnProperty`) and `SQLITE_TRANSIENT` text bindings
    with `c_int` length bounds in the SDK bridge, and unified export capability
    plus cost-meter wrapping.
- **Parser, contracts, and static analysis (`packages/zts/src/`):**
  - Removed unsynchronized global hash caches across registries, validated string
    escapes on quoted object-literal keys in compile mode, removed the
    8-specifier import cap, enforced a 512 nesting-depth cap in `printer.zig`
    and `ir_json_literal.zig`, fixed `unescapeJson` escapes and surrogate pairs,
    hardened tokenizer/trivia scanning, fixed OOM rollbacks in scope and
    type-syntax stores, and replaced cubic `Store.validateParsed` checks.
  - Fixed scope-blind global and parameter lookups across `bool_checker.zig`,
    `strict_checker.zig`, `handler_verifier.zig`, `path_generator.zig`,
    `effect_inference.zig`, and `contract_builder.zig`; recognized
    `zttp:fetch` `fetch`/`fetchWithRetry` egress; closed conditional-return and
    nested `for...of` gaps in `path_generator.zig`; stripped SQL comments in
    `LIMIT` and `firstSqlToken` operation checks; fixed recursive-alias cycle
    detection in `api_schema.zig`, `copyGenericAlias` UAF in
    `import_signatures.zig`, OOM double-frees and contravariant request-schema
    diffs in `contract_diff.zig`, and OOM propagation in
    `property_diagnostics.zig`.
- **Virtual modules and SDK (`packages/modules/src/`, `packages/zttp-sdk/src/`):**
  - `data/cache.zig`: pruned empty namespaces on eviction, TTL expiry, and
    deletion, incremented `misses` before entry removal on expiry, and deferred
    namespace creation past capacity and entry allocation so distinct-namespace
    churn stays bounded without leaks.
  - `http/http_mod.zig` & `security/validate.zig`: guarded empty/comma-only
    `Accept` headers in `negotiate`, defaulted non-finite/invalid `q` weights to
    `0.0`, rejected control characters in CORS options, rejected non-finite
    floats in numeric schema validation, added `errdefer` cleanup in
    `getOrCreateRegistry`, tightened email validation, and expanded the float
    coercion buffer to `[345]u8`.
  - `data/sql.zig`, `security/{auth,decode}.zig`, `data/ratelimit.zig`,
    `net/fetch.zig`, `platform/{time,text}.zig`, `zttp-sdk/src/value.zig`:
    gated `lastInsertRowId` on `changes > 0` for `INSERT`/`REPLACE` statements
    (including comment/CTE prefixes) and checked unused-param binding objects;
    rejected duplicate JWT header fields and non-object/array claims and
    switched to `std.crypto.timing_safe`; tightened multipart closing-boundary
    and quoted-parameter parsing; guarded `JSValue.exception_val` against retries
    in `fetchWithRetry`, saturating arithmetic in `ratelimit`, strict ISO
    timestamp parsing, and UTF-8 continuation-byte handling in `mask`.
- **Runtime, HTTP server, self-extract, and proofs (`packages/runtime/src/`):**
  - `self_extract.zig` & `runtime_cli.zig`: `detectPath` now fails closed with
    `error.UnreadableSelf` on open/stat/pread failures instead of falling back
    to plain runtime mode; `ServeRequest.deinit` and `errdefer`/flag cleanup fix
    leaks of `-e`/`--eval` source buffers and `project` configuration on clean
    shutdown, duplicate `-e`, or argument errors.
  - `server_connection_pool.zig`, `server.zig`, `server_static.zig`,
    `http_parser.zig`, `proof_adapter.zig`: moved `contract_lock.lockShared()`
    in `handleSingleRequestSync` after request parsing so idle keep-alive
    connections do not block `--watch` live reloads; returned `431` on header
    overflow and `400` on malformed framing; required `stat.kind == .file` and
    no symlinks in static file serving; keyed proof cache by `(method, url)`
    and rejected uncacheable responses; fixed keep-alive arena retention,
    ephemeral port wakeup, and `BytecodeCache.getRawAlloc` ownership.
  - `handler_instance.zig`, `runtime_pool.zig`, `live_reload.zig`,
    `proofs/{bundle,pr_gate,guard_report}.zig`, `proofs_cli.zig`, `verify_cli.zig`,
    `cli_auth.zig`, `attest/{envelope,identity}.zig`, `trace_request_recorder.zig`,
    `trace_helpers.zig`, `runtime_http.zig`: reset `cost_meter` on pool release
    and checked `hybrid.arena` for constant-envelope arena ceilings; fixed
    fast-path routing and trace-recorder ownership; failed closed on `--prove`
    live-reload errors; verified bundle SHA-256 digests in memory without
    TOCTOU; fixed trailing-backslash OOB in `trace_helpers`, `guard_report`
    buffer sizing, negative timestamps in `formatTimestampShort`, `verify` client
    reuse and JWK validation, `cli_auth` exclusive file writes and secret
    zeroing, and outbound header validation.
- **Consumer proof-checker (`packages/proof-checker/src/`):**
  - Verified `contract_bytes` and `runtime_policy_bytes` graph member digests and
    failed closed on graph read errors or missing members; charged work budget in
    `anyTotal`/`allTotal`/`anyDerived`/`allDerived` loops; ran rewrite checks
    when translation witnesses are empty; surfaced exact decode error codes;
    rejected disabled capability sections carrying nonzero counts; tightened
    endpoint authority bounds, backslash, bracket, and port checks in
    `residual.zig`.
- **Tools and `zttp expert` (`packages/tools/src/`, `packages/pi/src/`, `zts_main.zig`):**
  - Fixed `import type` handling during proof-evidence emission, removed the
    32-specifier virtual import cap, replaced fixed 256 KiB stack buffers,
    propagated OOM and non-zero exit codes on missing CLI arguments, fixed
    multi-file diagnostic attribution, fixed `module_audit`, `canonicalize`, and
    `edit_simulate` memory/discovery bugs, and tightened `proof_checker_mutants`
    timeout and floor checks.
  - Fixed `Transcript.appendOwned`, `proof_enrichment`, `pi_goal_candidate`, and
    `zts_expert_fill_hole` OOM leaks, unified context SHA-256 hashing, added
    local model client read timeouts, added cycle guards in ledger/tree
    walkers, enforced workspace containment in `gen_tests` and
    `zts_expert_verify_modules`, and JSON-escaped tool output.

### Changed

- Version alignment checks in `scripts/release.sh`, `tooling/release_version.zig`,
  `tooling/release_check.zig`, and `RELEASE_CHECKLIST.md` now cover all eight
  package manifests (`build.zig.zon` and
  `packages/{zts,runtime,modules,pi,proof-checker,tools,zttp-sdk}/build.zig.zon`)
  alongside `VERSION`, `packages/zts/src/root.zig`, and `install.sh`.
- `cacheStats` in `packages/modules/src/data/cache.zig` /
  `packages/modules/module-specs/data/cache.json` now declares
  `cache_namespace` contract extraction so `policy_check` covers both
  store-wide and namespace-scoped calls.
- Updated repository URLs and documentation (`README.md`, `SECURITY.md`,
  `CONTRIBUTING.md`, `install.sh`, `scripts/render-release-notes.sh`,
  `docs/user-guide.md`, `docs/cli.md`, `docs/verification.md`,
  `docs/internals/testing.md`, `docs/roadmap.md`, `examples/README.md`,
  `tests/corpus/README.md`, `advisor-plans/README.md`,
  `docs/examples/proof-gate.yml`, `docs/spec/semantics.spec.ts`) to match
  `srdjan/zttp` and current `0.17.1` / `zts-model-1` behavior, and added four
  parse refusal cases (`const_without_initializer`, `invalid_assignment_target`,
  `invalid_break`, `invalid_continue`) under `tests/corpus/parse/bad/`.
- Consolidated repository gates (`test-script-reachability`, `test-zts-layering`,
  `test-release-workflow`, `production-branch-metric`) into native Zig tooling
  and updated build wiring in `build.zig` and `build/`.

### Removed

- Deleted obsolete shell gates (`scripts/check-script-reachability.sh`,
  `scripts/check-zts-layering.sh`, `scripts/run-production-branch-metric.sh`,
  `scripts/test-release-workflow.sh`, `scripts/zts-import-graph.sh`), unused
  `packages/pi/src/auto_repair.zig`, `packages/zttp-sdk/src/callable.zig`,
  duplicate `examples/handler/handler.test.jsonl`,
  `.agents/skills/zig-expert/zig-expert.skill`, and the redundant `zig build
  release` alias in `build.zig`.

## [0.27.1] - 2026-11-24

### Highlights

Handlers now use standard TypeScript alias declarations and import `nominal`,
`match`, and `assert` from `zttp:core`. The compiler enforces the restricted
profile across check and build paths. In an interactive session, `zttp expert`
shows proof and test results before approval and can hold each change to a
project's required proof properties.

### Breaking changes

- Replace `structural Name = ...` with `type Name = ...`. For scalar brands,
  declare a unique symbol and use `Nominal<Base, typeof brand>` from
  `zttp:core`. Construct a value explicitly with `nominal<Name>(value)`.
- Replace brace matches with `match(value).with(pattern, callback)` chains
  imported from `zttp:core`. End them with `.exhaustive()` or
  `.otherwise(callback)`. The callback receives the narrowed subject.
- Replace `assert predicate;` with a standalone `assert(predicate);` call
  imported from `zttp:core`.
- Run `zts normalize --write src/handler.ts` to migrate legacy forms the tool
  can rewrite, review the diff, and run `zts check`. When normalization cannot
  preserve behavior, it leaves the file unchanged and reports the refusal.
- Code that relies on forms the compiler previously admitted can receive a
  diagnostic. Use the replacement for that diagnostic in `docs/ts-restrictions.md`.

### Added

- `zts check --types` emits TypeScript declarations for `zttp:core` and the
  ambient `Proof` and `Effects` types for editor tooling.
- `zttp:result` exports the `Result` type and `zttp:fetch` exports `FetchError`.
  Use `dictEmpty<K, V>()` to construct a typed empty `Dict<K, V>`.
- `zttp.json` now accepts `"requiredProperties": ["cost_bounded", ...]`.
  `zttp expert` applies no change set whose candidate fails to prove every
  listed property, in every approval mode including `--yes`. The rejection code
  is `required_property_lost`. The rule is absolute: when the workspace already
  lacks a required property, every change set is rejected until a candidate
  proves it or the name leaves the list. An unknown name rejects every change
  set and the message suggests the nearest valid name. Only `zttp expert` reads
  the key. An older zttp ignores it. The REPL command `/contract` prints a card
  of the entry, routes, proven and required properties, env reads, and egress
  hosts. It asks `Require the proven properties? [y/N]`, and `y` adds the proven
  names to `requiredProperties`. `/contract drop <name>` removes one name.

### Changed

- The compiler now refuses each form that `docs/ts-restrictions.md` lists, with
  the listed code, in `zts check` and in every build path. A source that passed
  before can now be refused. The file has no gap table, and
  `zig build test-ts-restrictions` fails when the file and the compiler
  disagree.
- New refusals in statements and declarations: a body that is not a block
  (ZTS070), a function declaration that is not at module level (ZTS071), an
  arrow that is not a direct call argument (ZTS072), a callback that writes a
  binding of an enclosing function (ZTS073), and a top-level statement other
  than a registration call (ZTS074).
- New refusals of names: a second declaration of a name in one scope and a type
  declaration that redefines an ambient or imported type name (ZTS019), an
  assignment to a `const` (ZTS066), a reserved word as a value name (ZTS067), an
  assignment to a parameter (ZTS068), and a name that an enclosing or nested
  scope declares (ZTS069).
- New refusals in syntax: bitwise operators, `**`, `0b`, `0o`, a number that
  starts with a dot, `abstract`, `x!`, `<T>x`, overloads, tagged templates,
  comma expressions, generic defaults, labeled jumps, and a C-style `for`.
  `declare` is admitted for unique-symbol brand declarations.
- New refusals in types: a type name that is not declared, imported, or ambient,
  which includes the utility types (ZTS065), a generic alias argument that
  breaks its parameter's bound (ZTS209), a readonly field, element, or tuple
  write (ZTS215), a declaration that holds a function value (ZTS217), and a
  `for...of` over a value that is not an array, a tuple, or `range(n)` (ZTS218).
- Builtin calls: an argument whose known type the builtin does not take gets
  ZTS203, and an argument count that the builtin does not take gets ZTS202.
  `Response.text`, `Response.html`, `Response.rawJson`, and `Response.redirect`
  need a string first argument. `stringifyJson` refuses a payload that JSON
  cannot carry (ZTS213).
- Removed ambient names and members: `JSON` (use `zttp:json` or `zttp:decode`),
  `Boolean`, `Headers`, `Number.parseInt`, `Number.parseFloat`, `Array.from`,
  `Array.of`, `Object.hasOwn`, and the array and string members `forEach`,
  `pop`, `shift`, `unshift`, `splice`, `toReversed`, `concat`, and `substring`.
- `DictKey` is now an ambient type name. `FetchOptions` is no longer ambient:
  write `import type { FetchOptions } from "zttp:fetch";`. An `import type` of a
  name that a built-in module does not export gets ZTS207.
- A `match` arm that no value reaches is now an error (ZTS216), and a `match`
  that does not cover its type gets ZTS603 in every position.
- Module initialization: ZTS630 refuses a top-level initializer that has an
  effect, passes a callback, or reaches a module declaration at or after it. A
  function body may now call a function or read a `const` that the module
  declares further down, so mutual recursion passes.
- The exact repair of ZTS612 and ZTS621 now binds the condition,
  `const cond = !!(c);`, before the statement and uses a fluent `match(cond)`.
- `zttp expert` now shows a result card before the question "Apply this change
  set? [y/N, d=show files]". The card reports the verdict, failing tests, lost
  and gained proof properties, and contract changes in env variables, egress
  hosts, routes, and capabilities. It shows only in an interactive session with
  the asking policy.
- `zttp expert` now runs `zttp test` on `tests/handler.test.jsonl` against the
  candidate before the approval question. A failing or unrunnable suite never
  refuses the change set. The host stops a run after 30 seconds. `--yes`,
  `--no-edit`, `--print`, and `--goal` run no tests.
- A model turn that ends without a verified change set now prints the line
  `No change to approve.`

### Fixed

- `zig build bench` runs the runtime workloads under the current source
  profile and exits with an error if a workload fails.
- `zttp expert` now rejects every change set with `policy_context_failed` when
  the capability policy file that `zttp.json` names does not parse. The message
  is `capability policy <file> does not parse: <error>`. Before, the expert
  accepted change sets with every allow list (env, egress, cache, and SQL)
  switched off, and printed nothing.
- Deep or unbounded script recursion now fails the request with
  `CallStackOverflow` in a Debug build. Before, the native stack ran out near
  depth 190. `zttp test` ended on a signal, and `zttp serve` stopped. The
  interpreter now refuses a script call when less than 2 MiB of the thread stack
  remains. macOS release archives already stopped at 1024 frames and answered
  status 500. The default proof profile refuses recursion (ZTS500), so only a
  handler with a narrow `Proof` capsule could reach this.

## [0.27.0] - 2026-11-13

### Highlights

`zttp build`, `zttp compile`, and `zttp deploy` now build a handler with file
imports into one binary with one certificate. The type checker closes many false
proofs. A handler that passed `zttp check` and then faulted at runtime now gets
a diagnostic code and a fix. The `Zttp-Proofs` header grades each property by
the proof-checker verdict, and a deployed binary records a soundness incident
when a claimed-safe path faults.

### Breaking changes

- Rebuild and redeploy earlier artifacts. `semanticsHash` moved, so the new
  runtime refuses an artifact from an earlier binary with
  `SemanticsHashMismatch`. A self-extracting binary keeps running.
- The runtime now refuses a contract with no capability matrix or no policy
  hash. A contract with no route arrays no longer gets them from the scalar
  route keys. Rebuild such an artifact with the current `zttp`.
- Handlers that 0.26.0 accepted can now fail `zttp check`. Each entry under
  Fixed names the diagnostic code and the change to make. A handler can also
  lose `deterministic` or a property of the read-only family; see Changed.
- The `Zttp-Proofs` response header and the startup log now grade each property
  by the proof-checker verdict, in the groups `checked=`, `accepted=`, and
  `claimed=`. Before, both listed the compiler's claims as proven. The startup
  line `Proven:` is replaced by `Checked:`, `Accepted:`, and `Claimed:`. The
  signed `property_summary` does not change.
- The `Zttp-Attest` response header now holds `sha256=<hex>`, the SHA-256 of the
  signed attestation, not the attestation itself. The attestation stays in
  `/.well-known/zttp-attest`, which a cache must now revalidate
  (`Cache-Control: no-cache`). The attestation version is `zttp-attest-v5`.
  `zttp verify` refuses an artifact with the old header and asks for a rebuild.
- The 500 body, the `SOUNDNESS INCIDENT` log line, and the incident-log JSON now
  say "claimed" instead of "proven". The JSON key `proven` is now `claimed`. The
  runtime judges a fault against the compiler's claims, which the `Zttp-Proofs`
  header grades as `claimed=`.
- Source builds and release verification now require Zig 0.17.1 exactly.
- A `.ts` import or an `-e` source that admission refuses now fails at start
  with the admission message. Some forms used to run, or to report a second and
  less exact message.
- `HandlerSource.inline_code` now passes admission, so inline source that
  admission refuses fails at load. Type annotations in inline source load
  unchecked. Use a `.ts` file for the type check.
- A handler with a second parameter now reads `undefined` there, not an empty
  object. Remove the parameter.
- The Zig API no longer has `zts.Parser.init`, `Parser.parse`,
  `Parser.parseWithCodegenAllocator`, `parser.parse`, `ParseResult`,
  `ParseOptions`, `zts.pathsMatch`, or `HandlerInstance.loadHandler`, and
  `Runtime.destroy` takes no allocator. Use `JsParser.initAdmission`,
  `routePatternsMatch`, and `loadCode`.
- `zts canonicalize --json` now prints the repair intent names. Update a check
  that matches an old name: `canonicalize_arrow_helper` is
  `replace_arrow_with_function`, `canonicalize_export_function` is
  `replace_export_arrow_with_function`, `canonicalize_let_const` is
  `replace_let_with_const`, `canonicalize_compound_assign` is
  `replace_compound_assign_with_explicit`, and
  `canonicalize_redundant_bool_compare` is `drop_redundant_bool_compare`.
- Contract JSON no longer holds the route keys `responseStatus`,
  `responseContentType`, `responseSchemaRef`, `responseSchema`, and
  `responseSchemaDynamic`, or their version 2 forms. Read `responses`. A
  contract that holds these keys still parses.
- A static route with two or more responses now compares each response. A
  changed status, content type, or response count reports `breaking`, where it
  used to report `unchanged`, so a `dev --prove` hot-swap can stop for that
  route. Review the reported change.
- A session journal no longer stores `body` in a tool result. Read `llm_text`.
  An older journal still loads.
- The expert journal reader refuses a record that predates `llm_text`: a
  `part_index` record, a `body`-only record, or a string display record. Each
  reports `CorruptEventsLog`. Start a new session.
- `zttp proofs gate` no longer accepts `--no-sign`. Remove the flag from
  scripts. Old `kind=perf` and `kind=equivalence` ledger rows still load, and
  the reader does not read their payloads.
- `zttp auth claude` and `zttp auth openai` now report an unknown subcommand.
  `zttp auth revoke claude` and `zttp auth revoke openai` still delete a stored
  key.
- `install.sh` no longer installs releases with `zigttp-*` assets, so
  `ZTTP_VERSION=v0.18.0` or older stops installing. Select `v0.19.0` or later.
- In `zttp`, a flag token in a value position no longer sets that flag.
  `zttp serve handler.ts --sqlite --watch` reads `--watch` as the value of
  `--sqlite` and does not start watch mode. Give `--sqlite` its path, as in
  `--sqlite app.db --watch`.
- The debug environment variables `ZTS_PIC_DISABLE_RECOVERY` and
  `ZTS_TRACE_FUN_DECL` are removed and have no effect. Remove them from scripts.

### Added

- `zttp compile`, `zttp build`, and `zttp deploy` now build a handler with file
  imports into one binary with one certificate. Before, these commands refused
  such a handler. A build exits 1 and writes no binary when a module binds an
  ambiguous top-level name, when a check fails in any module, or when a
  dependency breaks a capsule property. `zttp serve` also refuses an ambiguous
  top-level binding. See
  [Verification](docs/verification.md#handlers-with-file-imports).
- `zttp check` and `zts check` now run the checks of the build on every module
  of a handler with file imports. A refusal carries a code and the file at
  fault. ZTS063 reports a missing, unparsable, or cyclic dependency. ZTS064
  reports a file import that has no type that can cross modules. Before, such a
  handler could pass `check` and fail in `build`. `GraphResultsNotProved` stays
  a build-only refusal.
- The producer states that the proof covers every file of the graph. The
  independent checker binds the dependency bytes through digests, but it does
  not confirm that coverage. A dependency edit makes the built binary refuse to
  start.
- A self-contained binary accepts `--incident-log <FILE>`. A type fault on a
  path that the compiler claims `optional_safe` and `result_safe` now records a
  soundness incident in a deployed binary and in `zttp dev`. Before, the 500
  body reported a possible incident, and nothing was recorded.

### Changed

- When the verifier finds a write to module state, `pure`, `stateless`,
  `read_only`, `retry_safe`, `deterministic`, and `idempotent` are no longer
  proven, in addition to `state_isolated`. Before, a handler that wrote module
  state kept the other six, and the ZTS500 help suggested a capsule that claimed
  them.
- The flow evaluator now follows each request through the handler, its helpers,
  and the imported modules, and it records each write to module state. A write
  that the verifier did not name is a ZTS310 warning at the write, in the file
  that holds it. The ZTS500 and ZTS606 hints name the line of the write and the
  remedy: copy the value into a local, or move the state to `zttp:cache`.
- A control decision on a value that can differ between runs now removes
  `deterministic` when the response follows it. This covers `if`, a ternary, a
  `match` arm, `assert`, `&&`, `||`, `??`, an optional chain, a loop count, a
  selected call target, and a route choice. Before,
  `if (Date.now() % 2 === 0) { return Response.text("even"); }` kept
  `deterministic`. The ZTS500 hint names the branch.
- A helper written as an arrow function, such as
  `const stamp = (): Proof<number, "pure"> => Date.now()`, is now held to its
  declared capsule. A `Proof<...>` or `Effects<...>` on a helper in an imported
  module is now discharged too. Before, both passed `zts check` and `zttp build`
  with no diagnostic.
- Under the default profile, a helper with no capsule that breaks `pure`,
  `read_only`, or `deterministic` now gets a ZTS606 row marked as caused by the
  default profile, with a remedy. The suggested capsule of the ZTS500 row leaves
  out a property that a helper breaks.
- The expert approval prompt now approves a change set only on the whole answer
  `y` or `yes`, in any letter case. Before, any answer that began with `y`
  approved, so typed-ahead text could write the change set before the user saw
  the diff.
- An unannotated array literal binding now widens its elements.
  `const ys = [4, 5]` is `number[]`, `const t = ["a", 1]` is `[string, number]`,
  and `const out = []` is `unknown[]`. The loop variable of `for...of` over a
  tuple is the union of the widened element types. Before, the variable had no
  type, and `s.toUpperCase()` in `for (const s of [1, 2])` passed CHECK and
  answered 500.
- `Object.values(o)` is now `unknown[]`, `Object.entries(o)` is
  `[string, unknown][]`, and `u.length` with `u: string | string[]` is a
  `number`.
- The `zttp:collections` exports now accept a typed Dict and give typed results.
  `const d: Dict<string, number> = dictSet(dictEmpty(), "a", 1);` got ZTS200,
  and `dictFold(d, f, 0)` with that `d` got ZTS203. Both are now accepted.
  `dictGet` is `V | undefined`, so a read on its result needs a check for
  `undefined`. An unannotated `let d = dictEmpty();` is
  `Dict<unknown, unknown>`; annotate it.
- An unannotated callback of `dictFold`, `dictMapValues`, or `dictFilter` over a
  typed Dict takes the key and value types, so
  `dictFold(d, (acc, value, key) => acc + value, 0)` is a `number`. An annotated
  or named callback that refuses those types gets ZTS203. Over a
  `Dict<unknown, unknown>`, a callback annotated
  `(acc: number, v: number, k: string)` also gets ZTS203; annotate the Dict. A
  named `dictFilter` predicate such as
  `function big(v: number, k: string): boolean` is now accepted.
- The `error` of a Result from a virtual module now has the type that the
  runtime stores. Only `jwtVerify` and the `zttp:validate` and `zttp:decode`
  exports store a string message; every other export has an `unknown` error. A
  validate or decode schema failure fills `errors` and leaves `error` absent, so
  their `error` is `string | undefined`. Before, every Result declared
  `error?: string`, so `shout(r.error)` with `shout(s: string)` passed and could
  fault. Check for `undefined`, or use `r.error ?? "fallback"`.
  `zts check --types` prints the same error types.
- The `zttp:result` exports now have value and error types: `ok(21)` has a
  `number` value, `err("x")` a `string` error, and `unwrapOr`, `mapResult`,
  `mapError`, `andThen`, `orElse`, and `collectAll` derive theirs. An
  unannotated combinator callback takes the value or error type, and an
  annotated one must accept it (ZTS203).
- A builtin call now has the type of the value that the runtime returns, when
  its arguments have the types that the runtime reads. This covers `.length`,
  the `Math`, `Number`, `Date`, `String`, `JSON`, `Object`, and `Array`
  builtins, the string and array methods, and `req.headers.get`. Before, such a
  value had no type and passed at every typed position, so
  `const token: string = req.headers.get("x");` passed and the handler could
  fault at runtime. These forms are now refused, because the value can be
  `undefined`: `s.split(",")[0]`, `xs.pop()`, `req.headers.get("x")`, and
  `s.repeat(n)` where a `string` or `number` is required, and `xs.map(f)[0]`
  returned from a `number` function. Add `?? fallback`, or check for `undefined`
  in an `if`. `String(a) + String(b)` now gets ZTS105; write
  `[String(a), String(b)].join("")`.
- An unannotated parameter of an inline array callback now has the type of the
  value in its position: the element, the index (`number`), and the array. A
  `reduce` callback whose return type differs from its seed type now gets
  ZTS200, such as `xs.reduce((acc, v) => String(v), 0)`. Annotate the
  accumulator with a type that holds both.
- A discriminant test such as `v.kind === "a"` now keeps every union member that
  can hold `"a"`, and it narrows a union of `structural` records. Before, it
  took the first member that matched, and a union of named records did not
  narrow.
- An erased type prefix now reports ZTS002, such as `const x = <T>(1);` and
  `const x = <T> { id: 1 };`. Remove the prefix.
- A generic arrow after `return` or after a line comment now reads like the same
  arrow in an assignment. `return <T>(value: T): T => value;` is accepted.
  Update a check that expects ZTS002 there.
- An empty type predicate now reports ZTS003 at the first token after `is`.
  Write the narrowed type after `is`.
- A call on a value with no callable payload now stops with `NotCallable`. No
  tracked program reaches this call. Report a program that stops with this
  error.

### Fixed

- `zttp proofs verify` now checks semantics against the same binary that it
  hashed. Before, it hashed the file at `binary.path` of the manifest and then
  read a file named `binary`. A manifest that listed another file next to a
  valid `binary` printed `Integrity: verified`.
- `zts check` now refuses a Response init that the runtime ignores (ZTS203).
  This covers an init member other than `status`, such as `headers`, an init
  that is not a record, a `status` that is not a number, and a record passed to
  `Response.redirect`. Before, these passed, and the runtime sent status 200 or
  302 and no header. Write `{ status: 201 }`, or `Response.redirect(url, 301)`.
- The checker now reads `Response?.json(...)` and `Response["json"](...)` as the
  constructor call, so the ZTS213 payload check and the return type check run
  for them. `zts check --types` now declares `Response.rawJson`, and
  `ResponseInit` declares `status` only.
- A call to `push`, `pop`, `shift`, `unshift`, or `splice` on a module-scope
  array now raises ZTS310. Before, only an assignment raised ZTS310, so
  `seen.push(1)` kept `state_isolated` proven while the handler returned 2, 3, 4
  for identical requests. Copy the array into a local, or move the state to
  `zttp:cache`.
- A `push` of a request value onto a module array now fails the request with
  `ArenaObjectEscape`. Before, the module array kept a dangling pointer, and the
  next request read the wrong string.
- `padStart` and `padEnd` now throw `RangeError: Invalid string length` for a
  target length above 1 MiB, before any allocation. Before,
  `"a".padStart(2000000000, "xy")` allocated about 2 GB per request, ignored
  `-m`, and panicked.
- A pooled runtime now frees request overflow memory at each request reset.
  Before, that memory stayed until the runtime was recycled.
- The server now sends the standard reason phrase for 34 more status codes.
  Before, a handler that returned 409 sent `HTTP/1.1 409 Unknown`.
- The proof trace of `check --json` and the live-reload Counterexample and Why
  rows now name the dependency file of a branch cause, a guard, and a sink.
  Before, a line in an imported file printed as a line of the checked file.
- `zts check --json` now writes the verifier's `unreachable_code` into the
  contract. Before, CHECK wrote `false`.
- The expert proof read set now holds the schema of the SQLite database that
  `zttp.json` names, not its bytes, and it ignores a database that `zttp.json`
  does not name. Before, a row write during the approval wait failed the commit
  with `ProofReadSetChanged`, and a database above 32 MiB failed capture with
  `FileTooBig`.
- The expert loop moves a change-set record to `.zttp/change-sets-archive/` when
  the user acknowledges its receipt, so the same change can commit again after a
  revert. Before, the repeat commit failed with `TransactionAlreadyExists`, and
  one damaged receipted record blocked every later acquire.
- Expert change sets are safer. A target inside `.zttp` is refused. A target
  that the user edited between prepare and capture fails with
  `ProofReadSetChanged` instead of being overwritten. A `.DS_Store` file no
  longer blocks every acquire, and a leftover stage file no longer blocks the
  same change.
- The expert providers now put a time bound on the TLS handshake, the request
  body write, and the response head read. Before, a peer that never answered
  could block a turn past its deadline. A response body shorter than its
  `Content-Length` is a transport failure (`BodyTruncated`). The local MLX
  client refuses an abnormal `finish_reason`, as the DeepSeek client already
  did.
- The expert REPL refuses an over-long input line whole, and `quit`, `exit`, and
  `help` act only on the whole line. A failed `/resume`, `/new`, or `/fork`
  prints its error and keeps the current session.
- `zttp ledger export` and crash recovery now keep `cost_bounded` and
  `post_only` of a verified change set. Before, both were written as `false`.
- After `if (r.ok)`, a read on a Result `value` whose type admits `undefined`,
  such as `r.value.length` with `r = ok(req.headers.get("x"))`, now gets ZTS309.
  Check the value for `undefined` first.
- An arithmetic operand with no type now gets ZTS104, or ZTS106 in `+`, and a
  member call on a value with no type gets ZTS201. Before,
  `[1, 2].reduce((acc, v) => acc.toFixed(2), "")` and `range(3).map(f)` passed
  CHECK and answered 500. Annotate the value or its source, or narrow it with
  `typeof` or `isDict`. Write `for (const i of range(n))` instead of
  `range(n).map(f)`.
- `Response.json` now refuses a Dict whose key type admits a value that is not a
  string (ZTS213).
  `Response.json(dictSet(dictSet(dictEmpty(), 2, "x"), "k", 1))` passed CHECK
  and answered 500.
- A write into a record field, an array element, or a tuple element must now fit
  the slot type (ZTS200), and each element that `push`, `unshift`, or `splice`
  adds must fit the element type (ZTS203). A tuple refuses `push`, `pop`,
  `shift`, `unshift`, `splice`, and a write to `length`. Before, `p.name = 5`
  with `p: { name: string }` passed CHECK, and `p.name.toUpperCase()`
  answered 500. An unannotated object or array literal binding widens its
  literal slots, so `const o = { n: 0 }; o.n = 1;` stays accepted.
- A member read or call on a `number`, `boolean`, `string`, array, or tuple must
  name a member that the runtime holds. `n.toFixed(2)` and `n.toString()` now
  get ZTS201. Before, such a handler passed and faulted at runtime with
  `NotCallable`. Use `String(n)`. A call of a member on `unknown`, and a call
  through a member that one union member lacks, also get ZTS201. Narrow the
  value first.
- An index read on a string now gets ZTS201, because the runtime gives
  `undefined`. Use `s.charAt(i)` or `s.slice(i, i + 1)`. In a union such as
  `string | string[]`, the string member adds `undefined` to an index read. A
  member that one union member lacks does the same, such as `x.age` with
  `x: P | string`. An unchecked read on such a value gets ZTS309.
- After `if (!r.ok)`, a read on the `error` of a `zttp:validate` or
  `zttp:decode` Result, such as `r.error.length`, now gets ZTS309. A schema
  failure fills `errors` and leaves `error` absent. Check `r.error` for
  `undefined` first.
- An annotated or named callback of an array method must accept the value that
  the method passes. `[1, 2].map((s: string) => s.toUpperCase())`,
  `[1, 2].map(sha256)`, and a `reduce` accumulator that refuses the seed or the
  callback result now get ZTS203. Before, such a handler passed and could fault
  at runtime with `NotCallable`. Correct the annotation, or remove it. A named
  predicate with parameters, such as `[1, 2].filter(isBig)`, is now accepted.
- A Result argument must be a Result that `ok`, `err`, or a module export
  returns. `mapResult({ ok: true, value: 21 }, f)`, `collectAll([1, 2])`, and an
  `andThen` or `orElse` callback that does not return a Result now get ZTS203.
  Before, the runtime returned the value unchanged or `undefined`, and a handler
  could fault. Return `ok(...)` or `err(...)`.
- An arithmetic operand must have a number type. `zts check` now refuses `x + 1`
  with `x: number | undefined` or `number | null`, `b.n - 1` with an optional
  field `n`, `xs[5] * 2`, `v * 2` with `v: unknown`, and `-x` or `-b` with
  `b: boolean` (ZTS104, ZTS106 for `+`). Before, such a handler passed, proved
  `optionals_safe`, and could fault at runtime. Compare with `undefined` or
  `null` in an `if` and compute inside the branch. For a value that may be
  `undefined` but not `null`, `(x ?? 0) + 1` also works. A ternary that selects
  a guarded value and a guarded value captured in a closure are also refused;
  write `x ?? 0` there.
- A function value now has a function type. `zts check` refuses a function where
  the type admits no function: ZTS204 for a `return`, ZTS200 for an annotation,
  an assignment, a record field, or an array or tuple element, ZTS203 for an
  argument, and ZTS213 for a JSON payload. Before, such a handler passed and
  could fault at runtime. Call the function, or correct the type.
- A function value is checked against a declared function type by its
  parameters. `(x: number, y: number) => number` and `(x: string) => number` are
  refused where `(x: number) => number` is declared (ZTS200).
- A type guard narrows only when its test proves the type after `is`.
  `function isStr(x: unknown): x is string { return typeof x === "number"; }`
  now reports ZTS211, and so does `typeof x === "object"` for `x is object`.
  Change the test, or claim the type the test proves.
- A type guard on an arrow function, on a function declared inside another
  function, or on a callback now reports ZTS211. So does a guard whose name
  before `is` is not an annotated parameter. Declare the guard as a function at
  module level.

## [0.26.0] - 2026-10-29

### Highlights

This release makes the expert tools read the analysis that `zts check` runs,
gives every rejection they report a repair plan, and lets the acceptance kernel
re-derive `results_checked`. A flow property now reads as unproven until its
pass proves it.

### Added

- **The acceptance kernel re-derives `results_checked`.** The proof IR now
  carries each Result definition, guard, read, and escape, and the kernel rule
  `result_reads_guarded` checks that every read of a Result is guarded. The
  kernel runs this check for every `results_checked` claim that is not
  `not_established`, and refuses a mismatch, or a check that did not run, as
  `fabricated_property`. `zttp proofs verify` names the properties the kernel
  re-derived on a `Checked:` line, for example
  `Checked:   response_total, results_checked`. A results claim reads `trusted`,
  not `proved`, because the step from IR to bytecode is trusted for every claim;
  a results claim without that opcode edge is refused. Over the 93 tracked
  certificates, the kernel re-derives all 93 results claims with no difference
  from the producer.
- **Every rejection that `pi_repair_plan` reports carries a repair plan.** A
  Result mistake that the check stops early (`r.ok === true`, an unknown member,
  `r.isOk()`, `return r`) gets the typed Result plan that names its subject. A
  diagnostic whose repair intent `pi_apply_repair_plan` can run gets a plan that
  names that intent. Every other error gets a help-text plan with edit kind
  `manual_edit`, which no tool applies. The retry block lists these as advice
  after the compiler-authored fixes.
- **Every error code that the diagnostic corpus produces carries help text.**
  Thirteen codes reported no `suggestion` in `zts check --json`: ZTS002, ZTS012,
  ZTS013, ZTS026, ZTS045, ZTS047, ZTS200, ZTS201, ZTS202, ZTS203, ZTS209,
  ZTS502, and ZTS504. Each now carries a fixed help string, and no help string
  repeats source text.

### Changed

- **The expert tools read the production analysis.** `pi_repair_plan`,
  `pi_goal_check`, and `zts_expert_narrow` used their own single-file checkers,
  which could not see imports and gave no ZTS309 diagnostic. They now read the
  analysis that `zts check` runs. When the check stops before the verifier, the
  tools return the production diagnostics; a file with no handler keeps the
  error "no handler function found in file". `pi_repair_plan` also reports the
  spec, policy, and canonical errors that come after the verifier. Its `ok`
  still answers the requested goals: it is false while a goal is unproven or a
  verifier error remains, and an unrelated error does not change it. A census
  test over the 182 corpus cases holds the tools equal to `zts check`.
- **A flow property is unproven until its pass proves it.** The defaults of
  `no_secret_leakage`, `no_credential_leakage`, `input_validated`,
  `pii_contained`, `injection_safe`, and `state_isolated` are now `false`. A
  handler whose flow pass runs reads exactly as before; over the 263 tracked
  `.ts` files only the `holes[].undischarged` lists of 5 codegen testdata files
  move. A module with no handler now reads the six as unproven, so the
  default-profile ZTS500 for it lists them.

### Fixed

- **A precompiled contract discharges its specs against the final properties.**
  `compileHandler` discharged the handler specs before the flow pass and the
  verifier set their properties, so `contract.json` could omit a ZTS500 for a
  declared `no_secret_leakage` over a leak, and could carry one for a proved
  `result_safe`. It now discharges the specs again after both passes.
- **A colon with no type reports the missing type.** `const value: = 1;`
  reported "const declarations must have an initializer" and a second error,
  "statement is not terminated". It now reports one ZTS002, "expected a type
  after `:`", at the colon, and parses the initializer.

- **An extensionless relative import resolves against its importer.** CHECK
  resolved `./lib` from `src/handler.ts` to the rooted path `/src/lib.ts`
  instead of `src/lib.ts`, which the runtime loads. CHECK read a path under the
  filesystem root: the read failed and the verdict failed closed, and a file at
  that root path would have been analyzed in place of the project file. Now
  CHECK appends `.ts` to the path joined with the importer's directory. The PR
  gate follows such an import, so a changed helper behind `./lib` now gives a
  breaking verdict (exit 1) in place of an unreadable import (exit 2). No
  tracked `.ts` file has an extensionless import, so no tracked verdict moves.
- **A Result or optional reassigned in a `for...of` body is unchecked at the top
  of the next iteration.** The verifier walked the loop body once, so a body
  that read `.value` of a checked Result, or a member of a narrowed optional,
  and then reassigned it proved `results_safe` or `optionals_safe`, although the
  second iteration read an unchecked value. Now the verifier clears the Result
  check, and the optional narrowing when the new value is an optional-producing
  call, for every binding that the body assigns, before it walks the body. This
  adds refusals only, and no tracked `.ts` verdict moves.
- **`zttp proofs verify` requires the bundle's certificate and contract to equal
  the copies inside the binary.** Acceptance read the certificate from the
  binary, and the bundle files were only checked against the manifest digest. A
  bundle whose `certificate` file held garbage, with the digest rewritten to
  match, printed `policy_accepted` and exited 0. Now a difference, or a bundled
  certificate that the binary lacks, exits 1 with a line that names the
  component.
- **A module export runs with only the capabilities it declares.** The runtime
  granted every export its module's whole capability set, while the analysis
  trusts each export's own `required_capabilities`. An export whose native code
  read an undeclared capability could therefore break a proof without a refusal.
  Embedders: an export that declares `required_capabilities` now gets exactly
  that set; an export that declares none still gets the module set.
- **`jwtSign`, `jwtVerify`, and `verifyWebhookSignature` refuse an empty
  secret.** An empty HMAC key signed and verified, so anyone could forge a token
  or a webhook signature. `jwtSign` returns `undefined`, `jwtVerify` returns an
  error Result (`empty secret`), and `verifyWebhookSignature` returns `false`.
- **`zttp proofs gate` gives a behavior verdict for a handler without a
  `Proof<...>` capsule.** Such a handler got ZTS500 on each side, and the gate
  stopped with exit 2. Now the gate compares it when its only errors are the
  implicit default profile, marks it `"capsule": "implicit"` in JSON and "no
  declared capsule" in Markdown, and still exits 2 for a declared capsule that
  fails. The gate also exits 2 when a side's relative imports were not all
  followed, for example behind a helper that fails its type check.
- **`zttp proofs gate` compares the handlers that import a changed helper.** A
  pull request that changed only a helper skipped the helper as `no_contract`
  and exited 0, or exited 2 when the helper failed its own analysis, for example
  with ZTS061. Now the gate parses each tracked `.ts` file on both sides, finds
  every handler that reaches a changed file through relative imports, and
  compares it as if its own file changed. A helper is no longer analyzed as a
  root, and a changed helper that no handler imports is skipped as
  `unreferenced_helper`. The blindness of an edit inside a handler applies: a
  helper that only changes a value it returns is `equivalent`, while a new
  `fetch` or cache write loses `retry_safe`. A renamed or deleted helper that a
  handler still imports, an extensionless import, and a chain deeper than eight
  files give exit 2.
- **A certificate no longer claims `capability_bounded` for a handler without
  `Effects<...>`.** The producer set the property for every handler, though the
  compiler checks a capability ceiling only when the return type declares
  `Effects<...>`. Now a handler with no `Effects<...>` gets `not_established`,
  and a handler with one holds the property at `tested`. An `Effects<...>` with
  an empty ceiling is treated as no declaration. The production floor now
  requires `response_total`, `results_checked`, and `no_secret_leakage`, so
  `capability_bounded` is outside it until the kernel checks the property.
  Artifacts built earlier that claim the property are still accepted.

### Breaking changes

- **`fetchWithRetry` refuses a write that carries a credential header.** A
  request with an `authorization`, `proxy-authorization`, or `cookie` header and
  a method other than GET, HEAD, or OPTIONS gets `CredentialRefused` before any
  request is sent. Before, such a request was resent up to `maxRetries` times,
  so a write whose result was unknown could repeat with the user's authority. A
  credentialed GET is still retried. Migration: send a credentialed write with
  `fetch` and handle a failure in the handler.

### Known limitations

- **`no_secret_leakage` tracks explicit flow only.** A response chosen by a
  comparison with a secret, such as `if (secret === guess)`, proves the property
  and reveals the comparison result. See
  [Verification](docs/verification.md#what-is-not-checked).

## [0.25.0] - 2026-10-27

### Highlights

This release makes proof claims stricter and the build gate match `zttp check`.
Every `env()` name is secret unless the policy lists it, and `mask` declassifies
only a small literal bound. The runtime now stops handlers at the request
deadline inside callbacks and recursion, and one `zttp:ratelimit` store serves
each handler pool.

### Breaking changes

- **`zttp deploy`, `zttp build`, and `zttp compile` refuse a handler that
  `zttp check` refuses.** The build now runs the check analysis and stops on any
  spec error, such as a declared capsule that the handler does not discharge or
  a handler with no capsule that misses a default property. Before this change,
  `zttp test` refused those handlers and the build shipped them. A handler that
  calls a virtual module does not hold `pure`, so it needs a capsule. Migration:
  run `zttp check` on each handler, then correct the code or declare a narrow
  `Proof<T, P>` capsule with only the properties the handler holds. Rebuild and
  redeploy earlier artifacts.
- **A handler with no failable I/O site now proves `fault_covered`.** The path
  analysis version moves to 5 and changes the policy hash. Version 4 refused the
  property for such a handler, so the first handler in the user guide failed
  `zttp check`. Migration: rebuild handlers and regenerate contracts before
  deployment. `zttp proofs gate` grades a lost `fault_covered` as critical, so
  adding the first unchecked failable call to a handler with no I/O now fails
  the gate.
- **`env()` values are secret unless the policy lists the name in
  `env.public`.** The flow analysis used to label `env("NAME")` as configuration
  when `NAME` held none of `SECRET`, `PASSWORD`, `PASSWD`, `KEY`, `TOKEN`,
  `PRIVATE`, `CREDENTIAL`, and `AUTH`. A handler that returned
  `env("DATABASE_URL")` or `env("STRIPE_SK")` therefore proved
  `no_secret_leakage`. Now every literal name is secret, and the match for a
  public name is exact and case sensitive. A computed name stays secret.
  `env.public` needs `env.allow` in the same policy file, so listing a name
  there also turns on runtime allow-list enforcement. It is analysis only: the
  runtime policy does not carry it, and a non-empty list appears in the contract
  `env` object as `public`. The flow analyzer version moves to 8 and changes the
  policy hash. Migration: add each env name that a handler returns to
  `env.public`, or stop returning the value. Rebuild handlers and regenerate
  contracts before deployment. Commands that read no policy keep every name
  secret.
- **`mask` declassifies only a literal bound of 4 or less on an unmodified
  source value.** The flow analysis used to accept any numeric literal bound, so
  `mask(secret, 39)` on a 40-byte secret proved `no_secret_leakage`, and four
  bounded calls over slices of one secret revealed all of it. Now the bound must
  be an integer literal from 0 to 4, an omitted bound is refused, and the text
  must be an `env()` read, the `authorization` header, or a plain copy of one. A
  slice, a concatenation, or any other transformation keeps the secret label.
  The runtime default of 4 bytes does not change. Migration: write
  `mask(value, 4)` on the value itself. This change shares the flow analyzer
  version 8 with the `env.public` change. Rebuild handlers and regenerate
  contracts before deployment.
- **A write through a shared object now breaks `state_isolated` (ZTS310).** The
  verifier used to check only a write to a bare identifier. A member or index
  write on a builtin, a module-scope binding, or a local that starts from one
  now reports `module_scope_mutation`. Earlier versions proved such a handler
  `state_isolated`. Migration: keep per-request state in locals that the handler
  creates, and remove writes to module-scope objects. Rebuild and redeploy
  earlier artifacts.
- **A name longer than 255 bytes is refused with ZTS000.** The type pool used to
  cut a record field or nominal name at 255 bytes, so two distinct types could
  look equal. String values longer than 255 bytes still check as `string`.
  Migration: shorten each record field and type name to 255 bytes or less.
- **A module binding type signature must parse completely.** Trailing text after
  a signature in a `ModuleBinding` now makes the signature invalid. This affects
  embedders only. Migration: remove the trailing text from each signature.

### Added

- **`zttp verify` reports whether the signing key is pinned.** Human output says
  "key not pinned" and names the `--trust-key` option. JSON output carries
  `"keyPinned": false` or `true`. An unpinned result still exits 0, so a script
  that reads only the exit status must also read `keyPinned`.
- **`zts compile --help` and `zttp proofs bundle --help` print usage and exit
  0.**

### Changed

- **`zttp proofs bundle` uses the contract embedded in the deploy output.** The
  `--contract` option is now optional. A `--contract` file that differs from the
  embedded contract fails with `ContractMismatch`. An unreadable input prints
  `zttp proofs bundle: cannot read contract '<path>': <error>` and exits 1.
- **`zttp proofs bundle` and `zttp proofs verify` name a refused path.** The
  path rules did not change: a path with `..`, or under `/etc/` or `/var/`, is
  refused. The command now prints the reason on stderr and exits 1. Before, it
  exited 1 with no output.
- **A busy port refuses a second server.** `zttp serve` and `zttp dev` now bind
  the public listener without `SO_REUSEPORT`. They print
  `Port N is
  already in use. Pass a different port with -p <PORT>.` and
  exit 1.
- **The check report marks skipped stages.** When parsing fails, the proof card
  prints `SKIPPED (parse failed)` for Types, Sound mode, and Strict ZigTS.
- **`zttp serve -e` prints parse diagnostics.** A parse error now shows the ZTS
  code, location, and source line, and exits 1 without a usage hint.
- **`zttp check`, `zttp test`, and `zttp dev` print every counted diagnostic.**
  Flow diagnostics and the failing sections now appear in `test` and `dev`
  output, so the printed errors match the counted errors.
- **SQLite writes wait up to 5000 ms for a busy writer.** Concurrent writes
  through `zttp:sql` used to fail with a 500 reply while another connection held
  the write lock. They now wait and succeed. The runtime does not enable WAL
  mode.
- **One `zttp:ratelimit` store serves each handler pool.** Each runtime used its
  own store, so a limit of 5 admitted about 20 requests in a test of 200. The
  pool now shares one store of integer counters. It admits the stated limit
  across all runtimes in the pool.
- **A recycled runtime is rebuilt at release.** The next request no longer pays
  the rebuild. The release step now takes longer when a recycle happens. A
  failed rebuild logs a warning, and the next request rebuilds the runtime.
- **The review delta tracks dynamic env, egress, and cache sets.** A change from
  a literal set to a dynamic set now reports a property promotion or demotion.
  Ledger rows written before this change read as not proven.
- **`zttp expert` tools refuse secret paths.** Every file-bound tool, search,
  and agent tool refuses a path that matches the secret deny list, as named or
  through a symlink. The deny list applies to each path component. Context
  loading stops at the nearest `.git` root, or at the start directory when no
  `.git` exists.

### Fixed

- **A deep call chain no longer crashes `zts check`.** A chain of about 250
  functions used to overflow the stack. The flow analyzer now stops at 64 nested
  call activations and reports the property as unproven. A long expression that
  the parser admits is still evaluated in full.
- **A failing function component fails the render.** The renderer logged the
  error and drew nothing, so the handler answered with a page that lacked the
  component. The request now fails like any native error.
- **The request deadline fires in callbacks, recursion, and components.** The
  runtime polls the deadline at each call. A deep recursion, a nested `map`, or
  a slow component now ends at `request_timeout_ms`. A timeout inside a `map`
  callback stays a `RequestTimeout`.
- **Callback errors reach the handler.** An error raised inside `map`, `filter`,
  `reduce`, `sort`, `Array.from`, `Result.map`, or a dict helper used to become
  `undefined` or the input element. It now ends the request like any native
  error. Allocation failures in `concat` and default sort also propagate.
- **HEAD replies carry no body.** Status and error replies, such as 404, 408,
  413, 500, 501, and 503, now omit the body for a HEAD request.
- **Schema nesting is bounded at 512.** `schemaCompile` returns `InvalidSchema`
  for a schema nested deeper, which matches the JSON depth limit.
- **`renderToString` refuses nesting deeper than 512.** A handler that nested an
  array 200000 deep crashed the process. The request now fails with a 500 reply.
- **Large radix literals keep their value.** A `0b` or `0o` literal above the
  32-bit integer range used to read as 0. `{ get x: 1 }` and `{ set x: 1 }` are
  now refused at parse time.
- **A header read inside a spread operand reaches the route contract.** The
  header parameter was missing from the contract before.
- **A static key declared inside a callback no longer reports ZTS605.** A
  dynamic key stays refused.
- **A nested function declaration no longer makes its handler `total`.** A
  helper that returns only when called does not return from the handler.
- **`no_unreachable` and `state_isolated` are claimed only after the verifier
  ran.** A file with no handler, or a check with verifier errors, used to print
  them as proven. A contract claims `canonical` only after strict checking ran.
- **A local does not pass as an import.** A local whose slot matched an import
  index had its literals counted as env names and its `fetchSync` call hidden
  from `has_egress`. The analyzer now matches imports by binding.
- **An intersection over an alias no longer reports a false ZTS200.**
- **A chain of 361 or more literal terms no longer exhausts the type pool.**
  `1+1+...+1` grows the pool linearly. A pool that still fills reports ZTS000.
- **`zts check` reports an unmapped analyzer failure as ZTS000.** It used to
  leave `main` with a Zig error trace and no diagnostic. The same report now
  covers `simulate`, `canonicalize`, and repair commands, which refuse the
  source and exit 1.
- **A write to a closed or full stdout fails the command.** About 58 writes
  ignored the result, so a command could exit 0 with partial output.
- **A jump past 32 KB of bytecode fails the compile.** The compiler reports
  `JumpTooFar` instead of writing a bad offset. A string that cannot fit the
  length limit is refused before allocation.
- **Replay refuses an incomplete recording.** A truncated array or object, or
  trailing recorded input, now fails the replay.
- **JSON whitespace in traces and fixture assertions is preserved.** A tab
  between a key and a colon is read correctly.
- **`zttp serve` reads `--_debug-panic-path` as a value flag.** The path after
  it no longer becomes the handler path.
- **The expert aggregate proof refuses a candidate that deletes a handler.**
  This also holds when the check stops before the contract. The proof scratch
  directory is created exclusively, with mode 0700.
- **Goal checks in `zttp expert` use the production check.** A goal with an
  unresolved import or a user input that reaches `fetchSync` now fails.
- **`zttp verify` prints claims of any length.** Output over 4096 bytes used to
  print nothing while the command exited 0.

## [0.24.0] - 2026-10-23

### Highlights

zttp 0.24.0 closes gaps in type checking and behavior path analysis. The
analyzer checks more expression positions and records a path for each returned
`match` arm. Source builds now require Zig 0.17.0.

### Breaking changes

- **Source builds require Zig 0.17.0.** Migration: install Zig 0.17.0 and
  replace `-Doptimize=ReleaseFast` with `-Doptimize=fast` in build commands.
- **Earlier contracts need a rebuild.** The path analysis version moves to 4 and
  changes the policy hash. Migration: rebuild handlers and regenerate contracts
  before deployment.
- **More programs fail type and proof checks.** The analyzer now reads calls,
  assignments, captures, and spread operands that earlier checks missed.
  Persistent reads and unresolved calls can now make a property unproven.
  Migration: run `zttp check` on each handler, correct errors, and remove or
  satisfy unsupported proof claims. Rebuild and redeploy earlier artifacts.
- **SQL statements and validation schemas need static text inside functions.**
  This applies to `sql(name, statement)` and `schemaCompile(name, schema)`.
  Migration: use a literal or static constant, or register at module scope.
- **Nested functions cannot control an outer loop.** The parser now refuses
  `break` and `continue` in these functions. Migration: move loop control to the
  function that owns the loop.
- **Expert reads refuse git-ignored files.** Migration: move required source
  outside ignored paths, or change the ignore rule for that source.
- **Aggregate tests refuse filters.** Migration: use a named suite, such as
  `zig build test-zts -Dtest-filter="name"`, for a filtered development run.
- **The proof gate workflow moved.** Migration: copy
  `docs/examples/proof-gate.yml` to `.github/workflows/proof-gate.yml` in
  projects that need the workflow.

### Changed

- **Building from source requires Zig 0.17.0.** The build uses tracked cache
  outputs and configuration dependencies. Development tools and allocation tests
  use `SafeAllocator`; release allocator selection stays the same.
- **The proof gate workflow is an example.** It moved from
  `.github/workflows/proof-gate.yml` to `docs/examples/proof-gate.yml`, and the
  zttp repository no longer runs it. Copy it to `.github/workflows/` in your
  project, as before.
- **The path analysis version is 4.** A returned `match` now gives one behavior
  path for each arm, and an `assert` gives a failure path. Module calls are
  recorded in every expression position. The policy hash moves, so a contract
  that an older analysis stamped is rebuilt and not trusted.

### Fixed

- **The `stringOps` benchmark regains its throughput under Zig 0.17.** `indexOf`
  reuses the existing first-byte search for two-to-four-byte needles. The
  benchmark baseline and thresholds remain unchanged.
- **Flow checks preserve uncertainty.** Persistent reads, unresolved calls,
  callbacks, recursion, and additional response and egress sinks no longer
  preserve unsupported proof claims. `renderToString` no longer proves that its
  result passed input validation.
- **Missing proof properties remain unproven.** Deploy and review projections no
  longer read an absent property as true.
- **Production acceptance also applies during builds.** Artifact builds now
  refuse certificates that production startup refuses.
- **The type checker reads more of the program.** It now checks calls in member
  bases, computed keys, and spread operands. An assignment inside a branch, a
  loop body, or a `match` arm now ends the narrowing after the join. A captured
  binding has the type of its declaration, so an assignment through a closure or
  to a parameter is checked. In a program where a closure writes an outer
  binding, a call ends every narrowing.

## [0.22.3] - 2026-10-18

### Highlights

zttp 0.22.3 is the first published 0.22 release. It ships everything in 0.22.0
and 0.22.2 and fixes the release build that stopped 0.22.2 from publishing. If
you upgrade from 0.21, read the 0.22.2 and 0.22.0 entries in CHANGELOG.md first.

### Breaking changes

- **No Intel macOS binary.** Migration: build from source, or pin v0.21.0 or
  earlier.

The 0.22.2 and 0.22.0 entries in CHANGELOG.md list the breaking changes that a
0.21 user gets with this release, each with its migration step.

### Fixed

- **Effect facts no longer free an unwritten contract.** When an allocation
  failed while the analyzer built the contract projection, the cleanup path
  freed memory it had never written. On Linux x86_64 this crashed the process.
- **`cli-abuse-check` runs from a relative cache path.** The check could not
  find the `zts` binary when the build cache path was relative, as it is in CI.
- **The instruction counter falls back on a macOS virtual machine.** A macOS VM
  reports zero retired instructions. The counter now uses CPU time there, as it
  does on a Linux runner, and stays strict on a physical Mac.

## [0.22.2] - 2026-10-17

### Highlights

zttp 0.22.2 closes several cases in which the effect and termination analyses
reported a property as proven when it was not. A function value that escapes the
call graph, or a call into a module the analyzer cannot see, no longer proves
`total`, `cost_bounded`, `read_only`, `pure`, or `deterministic`. The CLI also
exits with a plain message on unreadable input. Version 0.22.1 was not
published.

### Breaking changes

- **Proofs can get weaker with no source change.** A handler whose verdict
  rested on one of the gaps under Security now reports the property as unproven,
  and a declared `Proof<T, P>` that names it fails with ZTS500. Migration: run
  `zttp check` on each handler and remove or satisfy the property it names.
- **Rebuild artifacts built by 0.22.0.** The certificate schema (5), the
  self-extract payload format (7), and the policy hash did not change, so the
  runtime still accepts an older artifact. An artifact built by 0.22.0 may carry
  `total`, `cost_bounded`, `read_only`, `pure`, or `deterministic` falsely.
  Migration: rebuild and redeploy every artifact.
- **`zttp help <unknown>` exits non-zero.** It printed the general help and
  exited 0 before. Migration: a script that called it must use a known command
  name.

### Security

- **Termination claims refuse an escaping function value.** A function that
  recursed through a function value proved `total`, and a handler that reached
  it proved `cost_bounded`. The call graph has an edge only for a call by name,
  a function handed to a builtin, and a stable route dispatch. A function value
  that leaves those positions now refuses termination for its owner. A function
  value returned by an escaping sibling module refuses termination for the whole
  importing module.
- **A builtin callback slot closes only for a function with a call-graph edge.**
  A function declared inside another function and handed to `map` or `filter`
  recursed with no detected cycle, and proved `total` and `cost_bounded`.
- **A function value is charged where it is referenced.** A reference to an
  import or a user function outside callee position now adds its effects to the
  owner. An export of a module the analyzer cannot see counts as a write and an
  egress, whether it is called directly, referenced as a value, or handed to a
  callback slot.
- **`read_only` and `pure` refuse a lower-bound effect row.** When the analyzer
  cannot see every effect, it no longer proves either property.
- **Determinism follows what a callee reaches.** A discarded `logInfo` left the
  clock in the effect row, so a later clock read added nothing new and the
  handler stayed `deterministic`.
- **Capsule properties report what holds.** `proofCapsules[].proven` and the
  ZTS611 repair read raw facts, so a recursive, escaping, or lower-bound helper
  reported `total` (and `pure`, `read_only`, `deterministic`) as proven, and the
  repair asked the author to declare properties that then failed ZTS500.

### Changed

- **`zts --version` prints the release version.** It printed the analyzer
  surface identity (0.19.0). The `zts meta` envelope still carries that identity
  as `compiler_version`.
- **Release version drift fails `zig build test`.** `VERSION` is the authority,
  and the three `build.zig.zon` files, `version.string`, the `README.md`
  heading, and the `install.sh` comment must equal it.

### Fixed

- **Plain errors for unreadable or missing input.** `zttp check` names a missing
  handler, a missing project, a wrong extension, and an unreadable file.
  `zttp dev` and `zttp serve` check their flags before analysis and explain a
  bad flag in plain words. `zttp gen-tests`, `zts compile`, `zttp
  serve`, and
  `zttp deploy` exit with the read reason instead of a stack trace.
- **Allocation failures.** Import scans, diagnostic copies, contract copies, and
  module-audit messages free their memory when an allocation fails. A second
  type environment initialization is refused.

## [0.22.0] - 2026-10-13

### Highlights

zttp 0.22.0 is a smaller product. It keeps one path: `zttp expert` drafts a
handler inside the compiler fence, the compiler proves or refuses it, and the
runtime serves only an artifact that the independent kernel accepts. This
release removes orchestration, system linking, tool routes, application
invariants, TSX, `comptime()`, Studio, the edge runtime, and many secondary
commands. It also closes several cases in which the flow and fault-coverage
analyses reported a property as proven when it was not. Rebuild every artifact.

### Breaking changes

- **Every artifact, certificate, and bundle built by 0.21.1 or earlier is
  refused; rebuild and redeploy.** The self-extract payload format moved from
  `6` to `7` and the certificate schema from `4` to `5`. The tool catalog
  (section 9), application invariants (section 8), and consumer declaration
  (section 10) sections are gone. An old binary exits with rebuild guidance
  before it creates a runtime pool.
- **Eight virtual modules are removed:** `zttp:durable`, `zttp:workflow`,
  `zttp:queue`, `zttp:scope`, `zttp:io`, `zttp:service`, `zttp:ledger`, and
  `zttp:tool`. The analyzer refuses an import of any of them with ZTS206, and
  `dev`, `serve`, replay, `--test`, `--watch`, `build`, `deploy`, precompile,
  proof bundles, and live reload all refuse source or contracts that use them.
  Migration: move durable or multi-step work out of the handler, and call other
  services with `zttp:fetch`.
- **Retired project settings are refused.** `zttp.json` keys `invariants`,
  `declaration`, `ledger`, `auth`, `credentials`, `durableDir`, and `system`
  stop project discovery with an error, even when their value is `null`. A
  `system.json` beside the project is refused too. Migration: delete the keys.
- **Removed commands:** `demo`, `studio`, `edge`, `link`, `rollout`,
  `invariant`, `durable dead-runs`, `workflow-queue`, `mock`,
  `extension-status`, `verify-module-manifest`, `gate-report`, `review-patch`,
  `witnesses`, `ratchet`, `prove`, `proofs replay` with proof capsules, and
  `zts-training-export`. Migration: `zttp check` is the proof gate that
  `ratchet check` was, and `prove-behavior` and `edit-simulate` remain.
- **Removed run and expert flags:** `--durable`, `--system`, `--workflow-queue`,
  `--actor-queue`, `--mode rpc`, `--no-perf-receipt`, and
  `--no-equivalence-receipt`. Applied edits no longer sign `kind=perf` or
  `kind=equivalence` receipts.
- **Removed providers:** `--provider claude` and `--provider openai`. The
  supported providers are `deepseek` and `local`.
- **Removed build options:** `-Daot`, `-Ddeclaration`, `-Dedge`,
  `-Dexpect-properties`, `-Dfault-severity`, `-Dgenerate-tests`,
  `-Dgenerator-pack`, `-Dmanifest`, `-Dopenapi`, `-Dprove`, `-Dreplay`,
  `-Dreport`, `-Dsdk`, `-Dstudio`, `-Dsystem`, and `-Dtest-file`. OpenAPI and
  generated TypeScript client output go with them. The interpreter is now the
  only execution path.
- **TSX, `comptime()`, and hypermedia are removed.** A `.tsx` source is refused
  with ZTS052, like `.js` and `.jsx`. `comptime()` folding, the global
  `resource()` affordances, and the HTMX `zttp init` template are gone.
  Migration: build HTML with `h()` and `renderToString()`, and compute constants
  in ordinary module-level code.
- **The analyzer refuses programs that it accepted before.** See Changed:
  surplus call arguments (ZTS202), boolean checks inside function bodies (ZTS100
  to ZTS107), match arm placement (ZTS062), and deeper nesting limits (ZTS044).
- **Proofs can get weaker with no source change.** See Security. A handler whose
  verdict rested on a closed analysis gap now reports the property as unproven
  or refused.

### Security

- **Flow properties now cover route functions dispatched through
  `routerMatch`.** The flow checker walked only the handler, so a route function
  reached through `found.handler(req)` was never checked as a sink, and its
  return value came back with no labels. A routed handler whose route returned
  `env("SECRET_KEY")` was reported `no_secret_leakage` PROVEN. The same gap
  covered `no_credential_leakage`, `input_validated`, `injection_safe`,
  `pii_contained`, and `deterministic`. Every resolvable route function is now a
  root of the flow walk, a dispatched call's value is the union of its routes'
  return labels, and a call to a function value the checker cannot resolve
  carries `unknown`. **Artifacts built by 0.21.1 and earlier from a routed
  handler may carry these six properties falsely; rebuild them.** Two examples
  claimed properties they did not hold: `examples/system/orders.ts` and
  `examples/system/users.ts` return cache reads, whose provenance is unknown,
  and now claim only what they hold. The same route-body gap in the
  `response_total`, `results_safe`, `optional_safe`, `read_only`,
  `state_isolated`, and `fault_covered` analyses is also closed: every property
  analysis now shares one route resolution and fails closed on a dispatch it
  cannot resolve. **Artifacts built by 0.21.1 and earlier from a routed handler
  may carry any of these properties falsely as well.** A module-scope mutation
  now also fails a declared `state_isolated` capsule with ZTS500.
- **The flow checker now reports sinks inside called functions.** A log, egress,
  or response sink in a callee, in a closure passed to `map`, `forEach`, or
  `filter`, on a return path, in a concise arrow body, or in a nested expression
  was not reported. A handler that leaked through a helper could prove
  `no_secret_leakage`, `no_credential_leakage`, `input_validated`,
  `injection_safe`, `pii_contained`, and `deterministic`. A call that the
  checker cannot enter now clears those properties, even when the handler
  discards its result. Recursive summaries widen to a fixpoint. An unresolved
  method, a call through a function value, and a depth or allocation cap all
  fail closed.
- **Imported helpers apply their sinks at each call site.** Only the labels that
  an imported helper returned were kept, so a helper in another file that logged
  or sent its argument proved clean.
- **Captured values resolve lexically.** A closure that returned a captured
  secret proved `no_secret_leakage`, because captures were resolved by slot.
  Labels on module-level declarations and on re-declarations are also correct
  now.
- **Credential reads are labelled on every request binding.** A request passed
  to a helper or aliased (`const r = req`) read its `Authorization` header
  without the credential label.
- **`mask()` declassifies only secret and credential.** It also dropped
  `user_input`, so `fetch(url, { body: mask(req.url, 4) })` proved
  `injection_safe`.
- **Unvalidated HTML is tracked to the response.** `Response.html` of user input
  now carries a fact that follows the value to the response sink.
- **Stored data has unknown provenance.** Values read from the cache or a SQL
  table carry `unknown`, because a separate write put them there.
- **`fault_covered` was claimed falsely in five ways.** A failable call on no
  enumerated path did not block it, and neither did a walk that was not
  exhaustive. `fetch` and `fetchWithRetry` counted as zero failable sites. The
  case "a true, b false" of `if (a && b)` never ran. Failable calls in imported
  files were not scanned. A `res.status !== 200` test did not cover a `fetch`.
  All five now fail closed.
- **Analyzer versions are part of the policy hash.** The flow analyzer is
  version 2 and the path analyzer version 3. A contract stamped by an older
  analyzer no longer matches the runtime policy; rebuild it.
- **The proof kernel keeps runtime safety in release builds.** Its ReleaseSafe
  pin had no effect under a ReleaseFast root. Safety is now set per function and
  checked by a gate.
- **A certificate past the consumer limits is refused** with
  `CertificateExceedsConsumerLimits`. A proof above about 18,700 IR nodes
  reached undefined behavior in ReleaseFast.
- **Match code generation no longer drops a record-pattern key.** When a key
  could not be interned, the bytecode tested fewer fields than the proven IR.

### Changed

- **`zttp proofs gate` now fails on a lost critical proven property.** The gate
  took each handler's verdict from the behavior diff alone, so an edit that
  turned `fault_covered`, `no_secret_leakage`, or another proven property from
  true to false passed as `equivalent`. A handler is now `breaking` when it
  loses `retry_safe`, `injection_safe`, `state_isolated`, `no_secret_leakage`,
  `no_credential_leakage`, `fault_covered`, `result_safe`, or `optional_safe`:
  the same eight that `zttp prove` calls critical, now read from one table in
  `contract_diff`. Every lost monotonic proof is listed under "Lost proofs" in
  the Markdown report and in a new `lostProperties` array in the JSON report
  (`zttp.proof-gate.v1` gains a key and keeps its name). A lost proof outside
  the critical set is listed and leaves the verdict unchanged. When a critical
  proof is lost, the gate writes no signed `kind=equivalence` receipt for that
  handler. **A pull request that passed the gate while losing one of the eight
  properties now fails it.**
- **ZTS408 (warning) refuses a credential in an egress body,** including one
  passed through an opaque `init` object. A value with unknown provenance in an
  egress body also clears `no_credential_leakage`.
- **ZTS202 refuses surplus arguments** to source functions and to `zttp:*`
  exports. Signatures are keyed by source position, so two functions on one line
  no longer merge.
- **ZTS601 fires for an anonymous arrow that annotates only some of its
  parameters.**
- **Boolean checks (ZTS100 to ZTS107) walk function bodies.** `if (5)` inside a
  function now reports ZTS100. Guards after `&&` and `||` narrow the right
  operand, parameters are typed, five false-positive sources are removed, and
  each check stage reports once per node.
- **Match:** a misplaced or second `default` arm reports ZTS062, a type-test
  name below the top level of a pattern reports ZTS001, and an unreachable arm
  reports ZTS216 (warning). The ZTS603 suggestion names the first missing case,
  and a match that is not exhaustive has type `T | undefined`.
- **ZTS044 bounds left-deep operator and call chains** and type-syntax nesting.
  **ZTS031** refuses a constant pool past 65,535 entries. **ZTS046** names the
  character it refuses. One type mistake gives one message, and parser recovery
  reports once per offset.
- **`zttp proofs gate` reports a signed receipt only when it wrote one,** and
  prints the reason to stderr when it did not.
- **`rateCheck` returns an error `Result` for every failure,** tagged
  `invalid_arguments`, `rate_store_capacity`, or `rate_store_unavailable`. Bad
  arguments and store failures returned `undefined` before.
- **The cache and the rate limiter are bounded.** Each store holds at most
  10,000 entries and 16 MiB. The cache rejects an oversized entry and evicts
  older entries on overwrite. A full rate-limit store sweeps expired windows,
  then refuses new keys.
- **A `fetch` body shorter than its `Content-Length` fails** with
  `ResponseReadFailed`. It came back as a complete response before.
- **JSON strings refuse raw control bytes.** `parseJson`, `parseJsonBytes`, and
  `requestJson` answer `invalid-syntax` at the offset of a byte from `0x00` to
  `0x1F` inside a string.
- **`zttp test` fails a scenario whose failure it cannot record.** It passed
  before.

### Added

- **`zttp:sse` with `sseEvents`.** It splits a complete server-sent-events body
  into events under the WHATWG rules. It refuses invalid UTF-8 and an
  unterminated final block, and it ignores `retry`.
- **Generated tests cover more handlers.** Fault-coverage tests now include
  `fetch` handlers and `req.method` and `req.url` guards, and they drop paths
  that no request can reach.

### Fixed

- **Crashes on hostile or very large input.** The analyzer no longer panics on
  256 nested template braces, on a schema literal with a duplicate key, on
  70,000 float constants, or on a left-deep chain of about 200,000 nodes. The
  bytecode cache decoder no longer attempts a 50 GB allocation or overflows its
  stack.
- **Out-of-memory handling.** A parse fails on out-of-memory instead of dropping
  the statement, a type check no longer loses a check on a transient allocation
  failure, and about ten ownership paths free or keep their memory correctly
  after an allocation failure.

## [0.21.1] - 2026-09-26

A maintenance release. The shipped binaries behave as in 0.21.0; artifacts,
certificates, and bundles built by 0.21.0 remain valid.

### Changed

- **The build graph is split across `build/*.zig`.** `build.zig` is now a short
  orchestrator over thirteen files, one per area (package tests, proof gates,
  host test roots, repository gates, tooling, the installed binaries, wasm,
  goldens, runtime tests, bench, smoke, step coverage). Step names,
  descriptions, `-D` options, and the dependency graph are unchanged:
  `zig build -l` and `zig build -h` print the same output as 0.21.0.
  Contributors who format or grep the build must include `build/`;
  `zig fmt --check build.zig build/ packages/` is the CI form.

### Fixed

- **`release-check` reads every build file.** Its release-gate markers are
  searched in `build.zig` and `build/*.zig` together, and its verifier marker
  expects the `zig fmt` line that covers `build/`.

### Breaking changes

- **Every artifact, certificate, and bundle built by 0.20.0 is refused; rebuild
  and redeploy.** The strict artifact chain moved: certificate schema `3` to
  `4`, proof system `zttp_pcc_v2` to `zttp_pcc_v3`, self-extract format `3` to
  `6`, and the handler contract from version `18` to `22`. The payload gained
  sections for the tool catalog and the declaration, and the executable graph
  binds them as members 19 and 20. Older artifacts, attestations, and bundles
  are not upgraded in place; their readers return a rebuild-oriented error.

- **A zero outbound deadline is refused instead of meaning "no deadline".**
  `--outbound-timeout-ms 0` on `dev`, `serve`, and a deployed binary is an
  error, the optional edge rejects `outboundTimeoutMs: 0` at startup, and an
  embedding `RuntimeConfig` with `outbound_timeout_ms = 0` fails
  `HandlerInstance` init with `error.ZeroOutboundTimeout`. A watchdog that
  cannot be armed now fails the fetch with `DeadlineUnavailable` instead of
  letting the exchange run unbounded. The default stays `10000`.

- **`--data-labels`, `-Ddata-labels`, and the `dataLabels` generator-pack key
  are gone.** On 0.20.0 the flag reached a report boolean and enforced nothing.
  The precompile parser now refuses any unknown flag instead of taking it as a
  path, and a generator pack that carries `dataLabels` is refused. The
  declaration file replaces them (see Added).

- **A validation call over a schema `zttp:validate` cannot compile fails the
  build with ZTS514.** `schemaCompile` returns false at runtime for a schema
  with a keyword outside the supported list, and every later `validateJson`,
  `validateObject`, `coerceJson`, or `decodeJson` on it refused every input. A
  handler that built on 0.20.0 with such a schema answered 400 to every valid
  call; on 0.21.0 the build refuses the call and names the keyword. A
  `schemaCompile` literal with such a keyword that nothing reads is refused too,
  unless a tool catalog names it.

- **An effect pass that does not converge no longer reports a clean row.** The
  propagation runs at most 16 passes. A call chain it could not cross in that
  bound used to leave the caller's row without the callee's effects, so a
  handler that reached `Date.now()` twenty calls deep answered `deterministic`.
  Such rows are now `lower_bound` and refuse `total`, `pure`, `read_only`, and
  `deterministic`. A handler whose proof rested on that silence reports a weaker
  verdict after upgrading, with no change to its own source.

### Added

- **Tool routes: `zttp:tool` with `toolCatalog` and `toolInput`.** A handler
  declares its tools once at module scope. Each entry names a `routerMatch`
  route, a description, an input and an output schema registered with
  `schemaCompile`, and `maxInputBytes`. Tool schemas use a closed subset: every
  object carries `"additionalProperties": false`, every string a `maxLength`,
  and every array a `maxItems`. The build refuses a catalog that breaks a rule
  with ZTS513 and names the tool, the line, and the field. Before the handler
  runs, the runtime answers 413 to an input over the byte bound and 400 to one
  the schema refuses, with the reason and byte offset; after it, a 2xx body the
  output schema refuses is answered 500. The tool reads its validated input with
  `toolInput(name, req)`, a `Result` whose value type comes from the schema.
  Each tool may call only the module exports its own route reaches, and the
  build refuses a tool that reads state a separate call wrote: `zttp:cache`
  reads, `zttp:sql`, `queue.receive`, and `durable.waitSignal`. The catalog is
  encoded as canonical `ZTCAT1`, bound into the artifact, and checked by the
  acceptance kernel, so an artifact whose catalog bytes change refuses to start.
  `examples/tools/` is a complete project, and
  `zig build
  test-reference-tools` builds it and drives real requests through
  each boundary. The built-in module surface is 28 specifiers.

- **Verified tool callers with per-tool scope.** `zttp.json` gains
  `"auth": { "keyEnv": ..., "tenantClaim": ... }`. On a tool request the runtime
  requires `Authorization: Bearer` with an HS256 JWT and answers 401 with the
  reason on a missing token, a bad signature, an unexpected `alg`, an expired
  token, or a missing `sub` or tenant claim. The handler receives `req.subject`
  and `req.tenant` and no `authorization` header. A catalog
  `scope: { tenant: "<field>" }` binds an input field to the verified identity,
  and a request whose field differs gets 403. A server with a tool catalog
  refuses to start without the key.

- **Outbound credentials the handler never sees.** `zttp.json` gains a
  `credentials` object. Each reference names the environment variable, one
  endpoint, one header with an optional scheme, and the methods and path
  prefixes the value may go into. A tool names one with
  `fetch(url, { credential: "name" })`, and each tool can use only the
  credentials its own route names. The build refuses a non-literal name, a name
  `zttp.json` does not define, and a call at another endpoint. The server reads
  every value once at startup and does not start when a variable is unset or
  empty. The runtime adds the header only after it checks the exact request it
  is about to send; a refusal is a 599 fetch error with the code
  `CredentialRefused`, and no detail holds the value. Only the synchronous
  `fetch` injects: `fetchWithRetry`, a durable fetch, the `zttp:io` parallel
  path, and `httpRequest` refuse with `path_unsupported`. A response that echoes
  the value is refused with `CredentialReflected`. See
  [docs/contracts-and-sandboxing.md](docs/contracts-and-sandboxing.md).

- **The consumer declaration: declared classifications and a capability
  ceiling.** A JSON file named by the `declaration` key in `zttp.json`, by
  `zttp check --declaration <path>`, or by `-Ddeclaration` on a `-Dhandler`
  build. Version 1 carries `classifications`: each entry names a source
  (`fetch:<host>` or `service:<name>`), a dot-separated path, a label (`secret`
  or `credential`), whether the analysis must see it, and a reason. The flow
  checker tracks where a value came from and applies the declared label by whole
  path, through aliases, member reads, helpers, and imported helpers; a leak
  names the declared entry. A required entry the analysis never saw fails the
  build and the check. Version 2 adds
  `"ceiling": { "profile": ..., "exclude": [...] }` over the `boundary`,
  `adapter`, and `ledger` profiles; a handler outside its ceiling refuses to
  build, the declaration ships in the artifact as `ZTDCL1`, and every module
  call is checked against the ceiling at runtime. The contract carries the
  applied ceiling and a per-entry classifications report.

- **Application invariants over a protected ledger.** `zttp:ledger` exports
  `post`, and `zttp.json` names the specification with `invariants` and the
  store with `ledger` (`--ledger <file>` on the command line). Two kinds are
  supported: `balance_conservation_v1`, which every specification must declare,
  and `declared_accounts_v1`, an optional set of exact and prefix account rules
  matched case-sensitively over bytes. A posting that names an undeclared
  account is refused whole with `undeclared_account` before anything is written,
  and an existing store that holds one does not open. A specification that names
  more than balance conservation uses `"version": 2` and invariant wire
  schema 2. The acceptance kernel verifies that every protected operation the
  handler reaches is covered, and the artifact binds the linked adapter
  manifest, so a serving binary whose adapter differs from the one the artifact
  was built with is refused. The invariant status line states write
  applicability first. See the Application Invariants section of
  [docs/user-guide.md](docs/user-guide.md).

- **`zttp invariant list` and `zttp invariant author`.** `list` prints the
  closed catalog of kinds from the kernel's own table. `author` turns an
  explicit selection into a reviewable candidate: `--kind` is required and
  repeatable, with `--ledger`, `--currency CODE:SCALE`, `--account-exact`, and
  `--account-prefix`; a sentence given with `--statement` is recorded beside the
  candidate, never inside it. `--advise` asks an advisory classifier whether the
  sentence matches the selection, needs `TYPESAFE_API_KEY`, sends only the
  sentence and the catalog's published descriptions, and withholds the candidate
  on a missing, malformed, or disagreeing answer. Listed by `zttp help --all`
  under Proof ledger.

- **The outbound connect and TLS handshake are bounded.** One absolute deadline
  from `--outbound-timeout-ms` now covers the connect, the handshake, and the
  exchange on every outbound backend. Name resolution is not bounded.

### Changed

- **The published convergence and coverage evidence was re-recorded on an
  amended corpus.** Two cases were corrected: `cache-counter-holes` seeded a
  capsule no fill could discharge after `cacheGet` declared `unknown`, and
  `workflow-nested-dispatch-avoidance` stubbed a fetch its prompt never asked
  for. The corpus identity moved from `0012ad8ca6d5` to `e6801afae099`, and the
  tool catalog and ZTS514 moved the policy hash, so the DeepSeek corpus was
  re-recorded. The latest row measures a 73% (14/19) first-draft veto pass and
  100% (18/18) intent pass, against 42% (8/19) and 77% (14/18) at 0.20.0. The
  two rows measure different prompts and a different analyzer and are not a
  difference to subtract. The compiler advertises 61 rules. See
  [docs/convergence.md](https://github.com/srdjan/zttp/blob/v0.27.2/docs/convergence.md) and
  [docs/coverage.md](https://github.com/srdjan/zttp/blob/v0.27.2/docs/coverage.md).

### Fixed

- **Response objects and HTTP wire output use the same status text**, including
  `202 Accepted`, `408 Request Timeout`, `413 Payload Too Large`,
  `502 Bad Gateway`, and `599 Network Connect Timeout Error`. Fetch responses
  retain reason phrases supplied by the upstream server or replay record.

- **Every `zttp:service` call failed, and `fetchWithRetry` crashed.** Both
  modules read their state through the SDK, which unwraps an envelope, while the
  runtime installed a bare pointer, so `serviceCall` read the wrong struct and
  failed with `NativeFunctionError`, and `fetchWithRetry` called a heap address.
  Both are now installed in the envelope, and a test calls each.

- **A `fetch` with `POST`, `PUT`, or `PATCH` and no body panicked the worker.**
  The synchronous fetch, the `zttp:io` parallel worker, and `httpRequest` now
  send an empty body with `Content-Length: 0`.

- **A damaged deployment artifact started as a plain runtime.** A short read, a
  checksum mismatch, or a framed payload over 100 MiB made the binary read as
  "no payload", so it started the plain `zttp-runtime` and, run from a project
  directory, served that project's source with no proof and no ceiling. The
  binary now exits 1 with its own message on every inspection error.
  `zttp proofs bundle` and `zttp proofs verify` exit 1 on a damaged artifact
  instead of writing a hash-only bundle. A plain runtime binary with no trailer
  is unchanged.

- **A recursive helper no longer fails `pure`, `read_only`, and
  `deterministic`.** Recursion refuses `total` alone, and the suggestion to
  remove the recursion appears only there. A recursive impure helper still fails
  `pure` for the impurity.

- **A certificate could disclose a trusted edge at a proof node the IR does not
  have and be accepted.** Every evidence node and inventory node is now bounded
  to the proof IR. The acceptance kernel also keeps its runtime safety checks in
  release builds, so a missed bound on certificate bytes stops the server at
  start instead of being undefined behavior.

- **A partner manifest export refused after construction freed its name twice.**
  An unknown contract category or a bad return label, flag, or law on an export
  crashed the loader instead of reporting the refusal.

### Removed

- The acceptance reason code `rule_family_mismatch` (1503). No path could
  produce it: the evidence shape check already refuses the mismatch as
  `evidence_edge_invalid`. The vocabulary envelope loses one member; the policy
  hash does not move.

## [0.20.0] - 2026-09-09

### Breaking changes

- **Five store reads now report what they cannot know, so a handler that proved
  a property through one may stop proving it.** `cacheGet`, `sqlOne`, `sqlMany`,
  `queue.receive`, and `durable.waitSignal` hand back a value some separate
  write put there, and the reading call holds no reference to that value, so no
  dataflow rule can reach it. Each now declares `unknown` in its return labels.
  A handler that reported `no_secret_leakage: PROVEN` through one of these
  reports a weaker verdict after upgrading, **with no change to its own
  source**. Declaring the property it can still prove, or moving the read behind
  a validator, is the repair.

- **`zttp:scope`'s `using` no longer launders the resource it hands back.** It
  returns its first argument unchanged, and the label propagation was never
  wired to that, so a secret passed through it arrived at the response
  unlabelled. A handler relying on that silence to prove `no_secret_leakage` or
  `no_credential_leakage` now fails the check.

- **A dynamic capability category denies instead of admitting.** Env, cache, and
  SQL capability decisions are made on the normalized identifier, and an egress
  rule names the destination rather than the host string, checked before the
  socket opens. A policy that leaned on the previous looser categorization may
  need its resources spelled out.

- **`mask` is bounded by the argument that decides how much it reveals.** The
  declassification holds only while that argument is a compile-time literal; a
  runtime value puts the magnitude of the declassification in whatever computes
  it. Malformed durable framing is refused rather than parsed.

### Added

- **Artifact-level proof-carrying code, with a consumer-owned checker.** A
  deploy artifact carries a certificate over the whole executable graph, not
  just the entry module, together with canonical proof IR and translation
  witnesses. `packages/proof-checker` is an independent acceptance kernel that
  reconstructs the obligations and checks the evidence before the runtime may
  serve the handler, and runtime authority is granted only after acceptance.

- **The CLI reports the assurance a consumer actually established**, and the
  disclosed trusted boundary is pinned in both directions by
  `zig build test-proof-ratchet` and `test-proof-ratchet-drift`. One of the
  eight properties, `response_total`, is re-derived by the consumer; the other
  seven are disclosed at a weaker grade and are accepted on the producer's word.
  [docs/verification.md](docs/verification.md) says which, in as many words.

- **Residual capability guards.** A computed capability resource is classified
  and guarded rather than refused outright. Guard coverage is reported beside
  the proof and never folded into it, and a denial names the guard that fired
  instead of echoing the request's bytes.

### Changed

- **The published convergence and coverage evidence was re-recorded.** Declaring
  `unknown` on the five store reads changed the module graph hash, which every
  cassette covers, so the DeepSeek corpus was re-recorded. The
  first-attempt-green rate moved from 57% (11/19) to 42% (8/19). Read the
  attribution beside the number rather than the number alone: of the five cases
  that regressed, only `sql-users` and `cache-counter-holes` carry
  spec-discharge codes this change can cause, and one draw per case cannot
  separate a three-case move from noise. See
  [docs/convergence.md](https://github.com/srdjan/zttp/blob/v0.27.2/docs/convergence.md).

### Fixed

- Several artifact-acceptance fail-opens closed, and totality is decided
  exhaustively instead of by an `else` arm that answered true.
- Three dead diagnostic variants removed. They shared their codes with a live
  producer, so a gate keyed on the code could never have found them.
- The `sql-crud` example claims only what a database read can prove.
- The fuzz switch handles `UnknownMethod`; four dead JIT tier-promotion
  constants removed.
- A failing intent check now reports its own output. The pin test used to re-run
  `zttp test` in the same workspace and print that instead, which inherits the
  first run's leftover state and describes a different run.

### Build

- `zig build test` now runs the 56 example handler suites, which previously ran
  only from `scripts/verify.sh`.
- Two gates added: every script under `scripts/` must be invoked by something or
  carry a reason, and every top-level build step's work must be run by
  something. The second walks the real build graph rather than parsing source.

## [0.19.0] - 2026-08-27

### Breaking changes

- **Project rename:** current builds use the `zttp`, `zttp-runtime`, and `zts`
  executables; `zttp:*` virtual modules; `ZTTP_*` environment and installer
  variables; the `Zttp-Attest` header; the `~/.zttp` install directory; and
  `zttp-...` release archives. Releases through v0.18.0 retain the historical
  `zigttp`, `zigttp-runtime`, `zigts`, `zigttp:*`, `ZIGTTP_*`, `Zigttp-Attest`,
  `~/.zigttp`, and `zigttp-...` names. The current installer recognizes those
  archives and exposes their executables under the current command names; their
  runtime interfaces and reported identities remain historical.

- **WebSocket support removed.** The `zttp:websocket` module, its runtime frame
  loop, and its contract capability are gone. Handlers that imported it no
  longer compile. The built-in module surface is 26 specifiers.

- **Three fail-closed tightenings refuse input that 0.18.0 accepted.**
  - A `zttp.json` whose `policy` entry names a missing, unreadable, or malformed
    file is an error at every analyzer boundary, instead of falling back to
    unrestricted analysis. Repair the path or drop the entry.
  - An edge config with `timeoutMs: 0` is rejected at startup. Set a positive
    value, or omit the field for the `30000` default.
  - `zttp proofs verify` rejects a bundle manifest that omits `contract`, names
    a component other than `contract`, `binary`, or `replay`, reuses a path, or
    carries an uppercase sha256. Rebuild with `zttp proofs bundle`.

### Added

- **DeepSeek provider for `zttp expert`.** `--provider deepseek` and
  `zttp auth deepseek` reach `deepseek-v4-flash` and `deepseek-v4-pro` over the
  same non-streaming Chat Completions shape the local provider uses, at
  `DEEPSEEK_BASE_URL` (default `https://api.deepseek.com`). The endpoint policy
  admits only an HTTPS root that carries no credential of its own.

### Changed

- **`zttp expert` defaults to DeepSeek.** A bare `zttp expert` now resolves to
  `deepseek-v4-flash` and needs `DEEPSEEK_API_KEY` or `zttp auth deepseek`.
  Claude, OpenAI, and the developer-managed local MLX-LM server stay available
  through explicit `--provider`. A DeepSeek turn sends handler source to a third
  party; the destination line under the banner states this before the first
  turn.
- **The published convergence and coverage numbers describe DeepSeek.** The
  headline corpus is the 19-case DeepSeek recording, so
  `scripts/update-convergence.sh` and `scripts/update-coverage.sh` measure the
  model a user actually gets. The Claude and OpenAI corpora stay measured but
  are no longer ratcheted.
- **A configured capability policy binds every project-backed command.** Name
  the policy file in `zttp.json` and `check`, `dev`, `studio`, `serve`, `test`,
  `doctor`, `compile`, `build`, `deploy`, `zts check`, edit simulation, expert
  verification, live-reload candidates, and recorded proof capsules all analyze
  against it. A missing, unreadable, or malformed policy is an error at each of
  those boundaries; no command substitutes an unrestricted policy and then
  publishes a clean verdict or artifact. `zttp doctor` prints a `policy` row,
  and live reload watches the policy file and keeps the previous handler when a
  candidate violates it.
- **The edge bounds its accepted connections.** Accepted connections run on a
  fixed worker pool (`cpu_count * 2`, clamped 2 to 128) behind a 4,096-entry
  queue instead of one detached thread each. A newly accepted connection is
  closed when the queue is full, workers are joined before handler state is
  released, and `timeoutMs: 0` is rejected at startup.
- **`zttp proofs verify` refuses an ambiguous bundle.** The manifest must name a
  `contract` component and may add `binary` and `replay`, each with its own
  relative path and a lowercase sha256. Every path segment is opened without
  following symlinks, so a component that resolves outside the bundle is refused
  instead of hashed.
- **`zttp proofs gate` classifies added and deleted TypeScript before it
  judges.** An added file is `additive` only after the analyzer proves it is a
  handler; a changed file the analyzer cannot read exits `2` instead of being
  reported as additive or skipped.
- **`scripts/verify.sh` is the one gate.** CI and the release workflow each run
  it as a single step rather than repeating a partial list, and it now also
  builds the freestanding `wasm` analyzer. `bash scripts/verify.sh --release`,
  which the release workflow uses, adds a release-evidence provenance check that
  requires coverage and convergence to come from a clean source commit the
  release tree still matches. Per-commit CI does not run that check, because
  every ordinary source commit would fail it until the corpus is replayed and
  both pages republished.

### Fixed

- **`zttp proofs verify` hashed a component past its first chunk.** The file
  reader shared one buffer with its read destination, so any component larger
  than 64 KiB panicked instead of producing a digest.
- **Secondary analyzer passes could change a verdict.** Contract extraction and
  the strict, boolean, and verifier passes now query the authoritative type
  session without creating diagnostics, so a type asked for outside the
  statement walk's live narrowing context no longer adds a compiler error.
- **The freestanding analyzer retained runtime module implementations.** The
  wasm build now projects every built-in binding to a stub, so no native
  implementation, state callback, or libc string path reaches the browser
  artifact.
- **TSX handlers lost their declared proof signature.** Type annotations are
  recorded before TSX lowering while IR locations come from the lowered program,
  so a `.tsx` handler resolves its signature by name.
- **The evidence publishers could not run from a clean checkout.** The build
  runs `scripts/*.py` and nothing ignored `scripts/__pycache__/`, so every
  replay stamped its coverage and convergence markers `sourceDirty: true` and
  both publishers refused the run.

## [0.18.0] - 2026-07-16

Security, memory-correctness and expert-agent release. The diagnostic rule
registry and semantics registry are unchanged from 0.17.0 (same policy hash
`3e0ca140...` and semantics hash `f7b6a0fb...`), so no proof obligation moved -
but the engine, runtime and type checker all did. Upgrade if you deploy
self-extracting binaries: this release closes an attestation hole and a
long-standing use-after-free in runtime teardown.

### Security

- The embedded runtime policy is now covered by the signed proof receipt. The
  JWS committed to the contract and bytecode hashes but never to payload section
  4 - the env/egress/cache/sql allowlist the sandbox actually enforces. Two
  claim names looked like they covered it and did not: `policy_sha256` is the
  analyzer's rule-registry hash and `capability_hash` is the clock/crypto/random
  matrix. Section 4's only guard was CRC-32, which the source already described
  as "an accidental-corruption check, not an integrity control", so an attacker
  with write access to the artifact could widen egress, recompute the CRC, and
  keep serving a valid `Zigttp-Attest` envelope while enforcing the widened
  policy. A new `runtime_policy_sha256` claim binds the exact serialized
  section-4 bytes, and startup fails closed on a mismatch. **Artifacts built
  before this release carry an unpinned claim and are refused with a rebuild
  message; rebuild and redeploy them.** Stripping the attestation entirely still
  works and remains honest: no headers, no claim.
- Malformed embedded contracts now fail closed. A contract that would not parse
  was logged and ignored, silently disabling env-var validation, the route
  pre-filter, proof-cache eligibility and attestation setup. An absent contract
  is still legal; only present-but-unparseable is fatal.
- In-process system targets (`--system`) are now sandboxed by their own
  contract-derived policy instead of inheriting the entry handler's. A target
  declaring narrower egress silently ran with the orchestrator's wider
  allowlist; a target whose contract cannot be extracted is now refused rather
  than falling back to inheritance.
- The edge server (`-Dedge`) now bounds the _encoded_ size of a chunked body and
  parses it resumably. It capped only the decoded payload, so many tiny chunks
  carrying large chunk-extension size-lines could drive unbounded buffer growth
  while staying under `max_body_size`, and it reparsed the whole body from byte
  zero on every read. The main server already did both; the cap rule now lives
  in one place and both servers use it. Also closes a bypass in the main server:
  the cap was only checked when parsing was incomplete, so a read that both
  crossed the cap and finished the body was never checked.

### Fixed

- Use-after-free in runtime teardown, the root cause of the Linux glibc heap
  corruption ("double free or corruption (fasttop)", "malloc_consolidate():
  unaligned fastbin chunk") that had 27 tests gated off on Linux with no
  isolated cause. `Context.deinit` freed tracked builtins in registration order,
  but builtins form a _graph_: nine held a `.prototype` pointing at an object
  the same teardown had already freed, and `destroyBuiltin` then dereferenced
  the freed header. Teardown is now two-phase
  - scrub every root's slots, then free - which is allocation-free and
    order-independent. All 27 tests are un-gated. Deployed binaries were latent
    rather than aborting (`runtime_cli` uses `smp_allocator`, never
    `c_allocator`), but it was UB on every teardown.
- Responses with 1xx, 204 or 304 statuses no longer emit a body or a
  `Content-Length`. Framing derived Content-Length from the body for every
  status and suppressed the body only for HEAD, so
  `Response.json(data,
  {status: 204})` shipped a 204 with a JSON body - a
  keep-alive framing hazard per RFC 9112 6.2. 1xx statuses also rendered as
  `HTTP/1.1 100 Unknown`.
- `&&`, `||` and `??` now infer the operand types they actually return (`A | B`,
  and `NonNullable<A> | B`) instead of `boolean` and a discarded fallback. This
  was unsound in both directions: `const s: string = x && y` was falsely
  rejected, while `const b: boolean = x && y` was accepted and held a string at
  runtime. Union construction now flattens and dedupes, and a latent silent
  truncation that dropped union members past a fixed 32-member cap is gone.
- `io.race()` returns each thunk's final fetch instead of an intermediate one. A
  thunk performing two fetches (auth, then the real request) registered two
  descriptors and the intermediate response could win, because the winner was
  chosen by descriptor order rather than by thunk. Declaration-order (not
  wall-clock) selection is unchanged - that determinism is what makes `race()`
  replayable.
- Dead-run quarantine no longer fails open on filesystem errors. The existence
  check reported EACCES/EIO/OOM as "missing", defeating a recovery path that
  documents itself as fail-closed and letting quarantined work re-run. It now
  separates ENOENT from "cannot tell".
- `zigttp queue` replay and discard are serialized with a file lock. Both were
  unlocked read-check-act, and since the queue runs inside the live server while
  the verbs dispatch from separate one-shot processes, an interleaving let both
  "succeed" - re-queueing work the operator had discarded.

### Added

- `zigttp ledger stats`: a subcommand that aggregates every persisted
  `session_summary` for the current workspace into the three cross-session
  metrics STRATEGY.md stakes but never measured - expert success rate (fraction
  of sessions that reached a verified proof), median round-trips to first green
  proof, and median proven-path ratio. Reads the last summary row per session
  (so a `--resume-extended` session reflects its final state), skips sessions
  without one, and is best-effort on unreadable files. (#9, #11)

### Changed

- Contract upgrades now diff every canonical monotonic proof property. Losses
  that were previously omitted can now tighten `zigts prove` and proof-gate
  verdicts according to the existing critical, warning, and informational
  severity policy.
- Expert model selection is now provider-aware across `--model`, `/model`, and
  RPC `model.{list,set}`. Listings show only the active provider, exact model
  IDs cannot switch providers, and rejected startup or in-session choices leave
  the model and request budget unchanged. Anthropic keeps credential precedence
  when both keys are configured. The registry now includes the shipped,
  experimental `gpt-4o-mini` backend with a 128,000-token context window,
  16,384-token output capability, and zigttp's existing 8,192-token request
  policy.
- The expert default model is now Claude Sonnet (`claude-sonnet-4-6`), the
  measured 7/7 first-draft-correct baseline, replacing Haiku. Haiku stays
  reachable via `--model` and the `ZIGTTP_CODEGEN_MODEL` harness knob. (#5)
- The expert per-request output-token budget now tracks the active model's
  registry maximum (Sonnet: 64k) instead of the conservative 8192 default, and
  applies to the default model too, not just a `--model` override - removing the
  silent handler-size ceiling where a whole-file `apply_edit` exceeded 8192
  output tokens. A response that still truncates now maps to a recoverable
  `OutputTruncated` ("split the change") instead of the opaque fatal
  `InvalidEditArgs`; a genuinely malformed args object still returns
  `InvalidEditArgs`. (#3)
- The expert now surfaces the compiler's Cost Contracts: `PropertiesSnapshot`
  mirrors the engine's full `HandlerProperties` boolean surface (adds the
  previously missing `cost_bounded` and `post_only`), the proof card highlights
  a `cost_bounded` chip, the `/ledger` proven-path ratio folds in the new
  dimensions (16/16 -> 18/18), and the persona teaches the loop-bound discharge
  forms. A comptime drift gate now asserts the expert mirrors every engine
  boolean property, so a new engine proof dimension fails the build until the
  expert surfaces it. (#6)
- A `tool_result` body is capped at 32 KB before it enters the transcript, with
  a marker pointing the model at a `workspace_read_file` range re-read, so a
  single large output no longer inflates the input token count of every
  subsequent roundtrip. The RPC surface now auto-compacts after each turn
  (mirroring the interactive REPL) and emits a notification when compaction
  fires, so a long-lived IDE session cannot dead-end on a `PromptTooLong` the
  machine client cannot resolve. (#10, #12)
- The OpenAI expert backend is marked experimental in `zigttp auth` help and the
  credentials help (Anthropic is the measured, supported path), and its
  `contextWindowTokens` now returns gpt-4o-mini's true 128k window instead of
  the Anthropic-sized 200k assumption, so a long OpenAI session compacts before
  the real limit rather than dead-ending. Full OpenAI parity remains deferred.
  (#7)
- The expert retry loop is now information-complete: the `.run_veto` arm records
  the model's draft as an `apply_edit` tool_use closed by the compiler verdict
  as a tool_result, and the compiler-authored repair block persists as a
  follow-up system note, so the whole retry context lives in the transcript
  instead of a transient buffer a mid-repair tool call would erase. The per-turn
  wall-clock timeout is raised 60s -> 300s (recorded convergence for complex
  handlers ran 80-96s), and a rolling cache breakpoint on the last message block
  lets the conversation prefix hit the prompt cache each roundtrip. (#1, #2, #4)

## [0.17.0] - 2026-07-11

### Added

- **Cost Contracts:** the compiler proves each handler's input-relative resource
  complexity as a signed per-route cost envelope. An I/O call inside a
  `for...of` over a request-derived collection now reports a linear bound
  (`1 + 1*|ids|`) instead of the previous `max_io_depth` undercount that walked
  the loop body once. Bounds discharge to a constant by sizing the loop source:
  a literal array, `range(n)`, `Object.keys` of an object literal,
  `.slice(0, k)`, a SQL statement ending in `LIMIT n`, or a `zigttp:validate`
  schema field declaring the newly supported `maxItems` keyword. Surfaced as the
  `cost_bounded` proof chip and `Spec<"cost_bounded">`, a `contract_diff` cost
  lane (widening a bound to `unbounded` is breaking; a bounded widening is
  additive) that feeds `prove`, `prove-behavior`, the expert equivalence
  receipt, and `proofs gate`, deploy manifest tags (`zigttp:costClass` /
  `zigttp:costBound` / `zigttp:costSource` / `zigttp:costWorstCase`), and a
  log-only runtime cost fuse that records a `cost_bounded` soundness incident
  when a request exceeds its proven envelope. The `costEnvelope` is written to
  `contract.json` and covered by the `Zigttp-Attest` JWS signature.

### Changed

- **Breaking:** `zigttp:websocket` no longer exports `roomFromPath`. Upgrade
  handlers now receive the normalized request path as the room key and callbacks
  receive that room explicitly; migrate callers to the callback `room` argument
  or `getWebSockets(room)`. This is an intentional beta cutover with no
  compatibility stub.
- **Breaking:** generic `tools.invoke` RPC access is now limited to in-process
  analysis and workspace reads. Tools that execute processes, persist agent
  state, or write the workspace remain available only on their explicitly
  trusted/model surfaces and are omitted from RPC discovery.
- **Breaking:** durable `run()` no longer trusts an automatic retry or a
  duplicate-response replay by default. Reusing a completed durable response, or
  retrying a run that a crash left incomplete, now requires either a workflow
  proof (`idempotent` for response reuse, `retry_safe` for retries) or a
  client-supplied `Idempotency-Key` header matching the `run()` key, recorded in
  an on-disk ledger keyed by that header. Without one of those, the handler gets
  a soft `599` JSON error (`DurableIdempotencyUnproven` /
  `DurableRetryUnproven`) instead of silently re-running or replaying a side
  effect. Enforcement is on by default for any handler with durable storage
  configured; unproven workflows should either declare
  `Spec<"idempotent" | "retry_safe">` or have callers send `Idempotency-Key`.
- `zigttp link`/`zigttp rollout`: payload-compatibility,
  cross-boundary/injection, and failure-cascade/retry-safety checks now also run
  over HATEOAS affordance links (`resource()`/`follow()`), not just ordinary
  `fetchSync`/`serviceCall` links. An existing `system.json` whose affordance
  links were not previously proof-checked may see `zigttp rollout` report
  `needs_review`/`breaking` after upgrading, with no handler code change.

### Fixed

- Durable crash recovery no longer double-frees nested function bytecode when
  `recoverOne` replays a run to completion. Every non-closure function value
  created at runtime (including the zero-upvalue arrow callbacks passed to
  `run()`/`step()`) shared its underlying bytecode with the enclosing function's
  constant pool, so both were freed independently on teardown; a durable run
  resuming after a crash and finishing successfully could corrupt memory. Fixed
  by deduplicating bytecode teardown against a single per-teardown-pass tracking
  set.
- Durable-run dead-letter quarantine (`durable dead-runs`) now actually survives
  a server restart: the standing dead-run check previously lived only inside the
  scheduler's tracked poll path, so the untracked recovery pass run once at
  every `zigttp serve --durable` startup re-attempted every incomplete oplog
  unconditionally, including ones with a standing `quarantined` or
  operator-`discarded` record. The check now runs unconditionally for every
  recovery pass.
- `zigttp durable dead-runs replay` no longer reports success when the on-disk
  record fails to delete; a failed delete now surfaces as an error instead of
  leaving the run permanently skipped while the operator was told it was
  cleared.
- `zigttp durable dead-runs list` no longer aborts entirely when one record file
  is malformed; the corrupt entry is skipped so other quarantined runs still
  show.
- `zigttp durable --help` now writes to stdout, matching every other help path
  in the CLI (it previously wrote to stderr).
- A dead-run record write that fails to persist (disk full, permission error) no
  longer silently un-quarantines the run on the next poll; the retry tracker now
  tracks whether the write was actually confirmed and retries it instead of
  treating a missing record as an external `replay`.
- `durable dead-runs replay`/`discard` now serialize against each other (and
  against the server's own quarantine writes) for the same run id, so two
  concurrent invocations can no longer interleave and silently reverse each
  other's reported success.

### Added

- Source-mapped runtime traps: the JS engine now carries a per-function line
  table (source `offset -> line:column`) from IR through bytecode generation,
  peephole compaction, and the bytecode cache (format v4), so an
  interpreter-tier type fault (TypeError/NotCallable) records the original
  source line of the faulting instruction. The resolved `line:column` is
  surfaced in the type-fault 500 response body and in the soundness-incident
  record. JIT-tier source maps, filename threading, and per-response-path proof
  attribution are follow-ups.
- Proof-explained failures: a runtime handler fault no longer returns a bare
  `500 Internal Server Error`. The runtime maps the fault to the proof chip that
  guards its class (a type error to `optional_safe`/`result_safe`, a
  non-Response return to `exhaustive_returns`) and attributes it against what
  the handler actually proved: the body names the _unproven_ guarding chip as
  the predicted cause, and a fault on a path where every guarding chip was
  proven is flagged as a (possible) soundness incident. Covers all three runtime
  500 paths (handler-error, pending-exception, non-Response return).
- `--incident-log <FILE>`: opt-in JSONL sink for soundness incidents. Each
  confirmed incident (a runtime fault on a path the compiler proved safe) is
  appended as one JSON line (`{kind, method, path, proven, detail}`) through a
  shared O_APPEND fd, alongside the always-on error log. Off by default.
- `--workflow-queue`: recovery for `.reclaim-*` files left behind by a crashed
  lease-reclaim attempt (a stray reclaim is now surfaced via `zigttp` queue
  tooling and reclaimed automatically once it is older than the lease window,
  instead of being invisible to future claims).
- `--workflow-queue`: a dead-lettered child request is now resolvable via
  `zigttp proof replay`/queue replay instead of returning a terminal error to
  the parent durable step.
- Durable fetch (`zigttp:fetch`'s `fetch()`) now stops its retry/backoff loop as
  soon as the enclosing step's deadline passes, instead of continuing to retry
  past it.
- `--workflow-queue`: lease-reclaim retry time is now jittered so items whose
  leases expire around the same wall-clock moment don't all become re-eligible
  in the same scheduler tick.
- `durable dead-runs list|show|replay|discard`: operator CLI for durable-run
  dead-letter records, mirroring `workflow-queue`'s existing dead-letter surface
  for a permanently-failed crash-recovery run instead of queued child dispatch.
- `ZTS509`: fails the build when `workflow.call`/`saga`/`fanout`/`follow` is
  used inside a `durable.step()` callback instead of silently losing durability
  at runtime.
- `ZTS510`: proves that a statically-constructed `saga([...])` has a
  `compensate` on every step except possibly the last; dynamically-constructed
  sagas remain unproven.

## [0.1.1-beta] - 2026-06-29

### Added

- `zigttp expert`: the agent asks one clarifying question when a request is
  materially ambiguous (which auth scheme, which route, what "safe" means)
  instead of guessing and spending its veto/round-trip budget on a misread.
  Implemented as a persona rule in `packages/pi/src/expert_persona.zig`: the
  question ends the turn as plain text and the answer continues on the next
  line, reusing the existing multi-turn transcript (no turn-machine change).
- `zigttp expert`: per-session metrics. Each session writes a `session_summary`
  event to `events.jsonl` at close with turn count, model round-trips,
  verified-edit count, round-trips to first green proof, and a proven-path ratio
  (discharged proof guarantees over those tracked, read from the final verified
  handler's `PropertiesSnapshot`). `/ledger` prints the live numbers
  mid-session. Metrics key on the `verified_patch` signal, so a plain-text
  clarifying turn counts as a turn without being mistaken for an applied edit.
- `zigttp:queue`: opt-in actor-style messaging (`send`, `request`, `receive`,
  `ack`, `nack`, `reply`) backed by a new in-memory `ActorQueue` with per-actor
  priority mailboxes, lease-based redelivery, and dead-lettering after max
  attempts. Wired through `RuntimeConfig`/server/`runtime_cli` behind
  `--actor-queue`.
- `--workflow-queue`: opt-in persisted durable dispatch queue for
  `zigttp:workflow` call/follow/fanout child requests. Child requests are
  persisted under the durable workflow queue, leased while running, and
  completed response parts are written before the parent durable step result is
  recorded. Requires durable storage and a system bundle; saga dispatch remains
  unsupported in queue mode since its closure-based dispatch does not fit the
  flat queued child boundary.

## [0.1.0-beta] - 2026-06-23

### Added

- v0.1.0-beta polish slice: capability-denial unit tests in
  `packages/zigts/src/module_binding.zig` pin both halves of policy gating (the
  `ctx.capability_policy.allowsXxx` check and the active-module `.policy_check`
  declaration) across env, cache, sql, sql-write, and egress; deterministic
  HTTP-parser fuzz harness in `packages/runtime/src/http_parser.zig` covers
  parseRequestLine, parseQueryString, parseContentLengthValue,
  parseContentLength, and findHeaderEnd across 16k+ seeded iterations and pins
  regression behavior for CR/LF preservation and `..` path traversal
  preservation; studio JSON/ndjson responses are bounded at 1 MiB via the new
  `finishStudioOwnedResponse` helper, returning 413 on overflow instead of
  unbounded `setBodyOwned`.
- `docs/contracts-and-sandboxing.md`: explicit per-request vs startup vs
  hot-swap vs build-time enforcement story, including the
  `routes_dynamic = true` fall-through and the hot-swap pool-policy transition.
- `docs/roadmap.md`: single forward-looking doc naming hosted cloud deploy, the
  evented I/O backend, runtime multipart parsing, and JIT code-cache eviction as
  explicit non-goals for v0.1.0.
- `precompile`: `--build-time` and `--git-commit` CLI flags. `build.zig` now
  captures the short git SHA at configure time and passes it through, so
  `comptime(__BUILD_TIME__)` and `comptime(__GIT_COMMIT__)` substitute real
  values (ISO-8601 UTC timestamp and 12-char SHA) instead of `undefined`. Falls
  back to the wall clock and the sentinel `"unknown"` when neither flag nor git
  is available.
- `SECURITY.md` / `docs/threat-model.md`: explicit statement that only bytecode
  passing `bytecode_verifier.zig` is dispatched into the VM, and a Known
  Footguns section calling out that `multipart/form-data` parsing is
  handler-side, not runtime-side.
- `CLAUDE.md` virtual-modules section: corrected to describe the two-tier
  registry that already exists (`packages/modules/src/root.zig::catalog` +
  `all_bindings` for SDK-pure modules;
  `packages/zigts/src/builtin_modules.zig::builtins` for the engine-coupled
  superset). Previous wording wrongly implied bindings were declared in
  `module_binding.zig`.
- Witness corpus: every flow-property counterexample the compiler discovers
  persists to `.zigttp/witnesses/<short_hash>/<key>.witness.jsonl` so a
  falsifying input does not need to be rediscovered next session.
  Auto-population runs in `precompile.runCheckOnly` so `zigts check`,
  `zig build -Dhandler=...`, `--watch --prove`, and the agent tools
  (`pi_repair_plan`, `pi_goal_check`) all populate the corpus on every analysis
  pass. The format reuses `counterexample.writeJsonl` exactly so persisted
  witnesses feed the runtime witness-replay path without translation; inspect
  and manage them with `zigttp witnesses`.
- `zigttp witnesses` CLI: `list`, `pin`, `unpin`, `prune`, and `synthesize`
  subcommands manage the corpus. `list` with no handler argument summarises
  every corpus directory discovered under `.zigttp/witnesses/`.
  `synthesize <handler> <spec>` seeds a structural witness for one of the
  cause-only specs (`deterministic`, `read_only`, `retry_safe`, `idempotent`,
  `state_isolated`, `fault_covered`) using the per-property `Try:` suggestion
  from `spec_discharge.suggestionFor`.
- `pi_witnesses` agent tool plus `/witnesses <path>` slash command: returns
  total + per-property counts + first 20 entries with property, summary, and
  pinned status. The expert persona's new "Witness corpus awareness" block
  steers the agent to consult coverage before drafting repair (Specs with zero
  witnesses are unprobed; pinned witnesses are load-bearing).
- `zigts check --json` proof envelope grows a `proof.witnesses` block (total +
  by_property breakdown) read from the on-disk corpus per check.
- Proof studio gains a Witnesses tile in the right pane: total, per-property
  counts, and the first 20 entries with key prefix, summary, and pinned status.
  Heading hides itself on empty corpora.
- `--watch --prove` HUD toast: when a build re-fires a previously pinned
  witness, `live_reload` prints `[witnesses] N pinned witness(es) re-fired` so
  authors notice regressions of patterns they explicitly chose to defend.
- Default `Spec<...>` declarations on `examples/handler/handler.ts` and
  `examples/system/users.ts` showing the proof-first authoring style. Both
  discharge cleanly against today's classifier.
- `zigts expert`: full token accounting per session - input, cache-read,
  cache-write, and output tokens tracked cumulatively and displayed after each
  model turn as `[tokens: in=N cache_r=N cache_w=N out=N]`.
- `zigts expert`: session compaction via `/compact` - collapses the current
  transcript into a single system note; the session continues from the summary.
- `zigts expert`: session branching via `/fork` and `--fork <session-id>` -
  opens a new session that continues from the end of an existing session's
  transcript.
- `zigts expert`: `/tree` command lists all sessions for the current workspace
  with creation timestamps.
- `zigts expert`: `--continue` flag as an alias for `--resume`.
- `zigts expert`: `--tools minimal|full` flag selects the tool preset at launch.
  `minimal` loads only workspace read/list/search; `full` loads the complete
  compiler tool set (default).
- `zigts expert`: `/model` shows the active model and lists available IDs;
  `/model <id>` switches mid-session. Unknown IDs print an error.
- `zigts expert`: skills catalog with `/skills` and `/skill:<name>` - lists
  baked-in skill shortcuts and sends the selected skill body as a model prompt.
- `zigts expert`: prompt template catalog with `/templates` and
  `/template:<name> [args...]` - lists baked-in templates and expands positional
  args (`{{1}}`, `{{2}}`, `{{args}}`) before sending.
- `zigts expert`: `/settings`, `/hotkeys`, and `/changelog` informational
  commands.
- `zigts expert`: Route Forge v1 with `/feature route ...` preview,
  `/forge route ...` compiler-proven route candidates, and explicit REPL apply
  through the existing compiler veto.
- Author-declared spec obligations via the built-in `Spec<...>` generic alias
  from `zigttp:types`. Authors write `import type { Spec } from "zigttp:types"`,
  alias the obligations as a normal TS type (e.g.
  `type Guardrails = Spec<"idempotent" | "deterministic">`), and intersect them
  on the handler return type (`Response & Guardrails`). The verifier discharges
  declared specs against `HandlerProperties` and emits ZTS500 (not_discharged),
  ZTS501 (incompatible_with_import), or ZTS502 (unknown_name). The proof HUD,
  proof ledger, `zigts check --json`, and `pi_specs_status` agent tool all
  expose the active set.
- TypeScript intersection types (`A & B`) in the type pool: parser support,
  instantiation substitution, structural assignability, and round-trip
  resolution through `TypeEnv` aliases. Prerequisite for the `Spec<...>`
  annotation form; also unblocks future intersection-typed primitives.
- `zigts expert`: `pi_specs_status` tool returns the active spec set declared on
  the handler return type plus each spec's discharge state. The persona's
  "Spec-driven repair" block routes spec questions through this tool rather than
  the `--goal` flag.
- Root-level `LICENSE` (MIT), `SECURITY.md`, `CONTRIBUTING.md`, and
  `CODEOWNERS`.
- This `CHANGELOG.md`.
- `docs/internals/capabilities.md` - complete capability enforcement map: every
  `ModuleCapability` variant, which virtual modules declare it, and the
  enforcement helpers (`pushActiveModuleContext`, `requireCapability`,
  `wrapNativeFnWithCapabilities`) that gate it. Explains the thread-local
  context model that makes capability enforcement compose with `HandlerPool`.
- `packages/runtime/src/handler_loader.zig` - shared loader that collapses the
  duplicated `HandlerSource` switch in `replay_runner.zig`, `test_runner.zig`,
  and `durable_recovery.zig` into a single `load(allocator, handler, label)`
  helper, plus inline tests covering `inline_code`, `embedded_bytecode`, and
  `appended_payload` branches.
- Linux (`ubuntu-latest`) entry in the CI test matrix.
  `.github/workflows/release.yml` now runs
  `zig build test test-zigts test-zruntime`, the release build,
  `scripts/test-examples.sh`, the policy-hash check, and the expert subsystem
  verification on both macOS and Linux.

### Changed

- `zigttp expert` and `zigts expert` now fail fast when no model backend is
  configured. With neither `ANTHROPIC_API_KEY` nor `OPENAI_API_KEY` set to a
  non-empty value, the CLI prints setup guidance and exits non-zero instead of
  launching the agent UI on the offline stub. This is a v1 semantic change to
  the contract published in `docs/internals/zigts-expert-contract.md`; the prior
  stub fallback for an unset environment is no longer reachable from either CLI,
  including the `--print --mode json` event stream.
- Hosted cloud deploy is deferred from v0.1.0-beta. `zigttp deploy --cloud`,
  `login`, `logout`, `review`, `grants`, and `revoke-grant` are gated at the CLI
  boundary and reject with a "not in this beta" message; they are dropped from
  `zigttp help --all`. The control-plane code stays in
  `packages/runtime/src/deploy/`, ready to re-enable once the path has CI smoke
  coverage.
  - _Correction (as of 0.18.0): only the `deploy --cloud` flag-level rejection
    remains. The account verbs
    (`login`/`logout`/`review`/`grants`/`revoke-grant`) were removed entirely
    and now hit the generic unknown-command path, and
    `packages/runtime/src/deploy/` no longer exists._
- The experimental `assert-intent` command is hidden from `zigttp help --all`;
  it still dispatches for callers that invoke it directly.
  - _Correction (as of 0.18.0): `assert-intent` no longer dispatches at all; a
    guard in `cli_help.zig` keeps it out of `help --all`. Intent assertions are
    extracted into the contract at build time (`-Dcontract`), not via a
    command._
- `AGENTS.md` documentation index now covers the full `docs/` directory.
- `scripts/test-examples.sh` runs `zig build` up-front so CI fails fast on a
  broken runtime rather than emitting N cryptic per-suite errors.
- `replay_runner.zig`, `test_runner.zig`, and `durable_recovery.zig` delegate
  handler-source loading to `handler_loader.zig` instead of each carrying its
  own switch.

### Fixed

- `Runtime.installHttpConstructors` (and the structurally similar `install*`
  siblings in `zruntime.zig`) no longer leak the just-created
  prototype/constructor JSObject when a midway `addDynamicMethod` returns
  `OutOfMemory`. Each object now carries an `_unowned` flag with an
  `errdefer ...destroyBuiltin(...)` guard until it is appended to
  `ctx.builtin_objects`, so a mid-init allocation failure frees the orphan
  instead of leaking it. The previously `SkipZigTest`'d
  `HandlerPool init under FailingAllocator never leaks` test is now active and
  sweeps the regression fail points.
- Removed an unsafe `catch unreachable` on the outbound `fetch` hot path in
  `zruntime.zig`; malformed URI hosts now return a typed `InvalidUrl` fetch
  error instead of panicking the worker.
- `builtins/math.zig:prng` is now `threadlocal`. The `Math.random` PRNG state
  was shared across all pool workers with no synchronization; each worker now
  owns its own stream. Trace recording and replay semantics are unchanged.
- `builtins/json.zig:json_shape_cache` is now `threadlocal`. The comment already
  called it "Thread-local JSON shape cache" but the declaration had drifted to a
  plain global. Per-thread is what the comment promised and what
  `clearJsonShapeCache` (called during per-context setup) assumed.
- `interpreter.zig:call_trace_count` is now `threadlocal`. This is a debug-only
  counter (`ZTS_CALL_TRACE`) that gates how many call-trace lines get printed;
  as a global it could drop increments under concurrent traced calls. The
  semantics are now a per-worker print budget instead of a global one -
  acceptable because the feature is opt-in diagnostic output. The remaining
  env-var caches at `interpreter.zig` are unchanged: their races are benign
  same-value writes.

## [0.16.0-rc2] - 2026

Post-monorepo restructure. Deploy subsystem matured, scope module added, proven
live reload shipped.

### Added

- `zigttp:scope` virtual module for request-scoped lifecycle management with
  documented contract semantics.
- Proven live reload: `--watch --prove` diffs handler contracts on save and only
  hot-swaps when the verdict is `safe` / `safe_with_additions`; `--force-swap`
  overrides.
- Durable admin API and workflow graph extraction for inspecting long-running
  durable runs.
- Proof-driven response cache for handlers proven `deterministic` + `read_only`;
  GET/HEAD responses are served from Zig memory with
  `X-Zigttp-Proof-Cache: hit`.
- `zigttp:service` virtual module for named internal service calls with
  compile-time payload typing and cross-handler contract proofs.
- Self-extracting binaries parse the embedded contract at startup for env-var
  validation and route pre-filtering.
- `zigts` type system enhancements (phases 0-6): generic aliases, structural
  object matching, discriminated union narrowing, type guard functions, distinct
  types, readonly, template literal types.
- `zigts expert` CLI namespace plus PreToolUse / PostToolUse / SessionStart hook
  scripts for Claude Code integration.
- Rule review system with diff-aware analysis and CI policy-hash assertion.
- Build-time capability audit: every virtual module implementation must route
  through the checked helpers in `module_binding.zig`.
- `zigttp deploy` UX: content-addressed OCI refs, env-var config surface,
  region/wait flags, session refresh, progress output; `zigttp login` supports
  both interactive token prompt and stdin modes.
- `zigttp:url` and parallel/race I/O primitives (`zigttp:io.parallel`,
  `zigttp:io.race`).
- Step-by-step deploy tutorial (now part of `docs/user-guide.md`).

### Changed

- Repository restructured into a Zig monorepo under `packages/` (`runtime`,
  `zigts`, `tools`, `zigttp-sdk`, `zigttp-ext-demo`).
- `zigts` module lookups are now scoped by specifier so `zigttp-ext` bindings
  resolve cleanly.
- `--durable-admin` embedded subcommand removed in favor of the standalone
  `zigttp-admin` binary.
- Deploy subsystem refactored: extracted `json_util`, `threadedIo`,
  `stderrLine`; removed dead `plan.zig`, `redact`, `render_adapter`, and unused
  AWS manifest path.
- Docs aligned with restructure: stale paths fixed in `docs/architecture.md`;
  `switch` references removed across all docs (the JS subset has no `switch`).

### Fixed

- CI: run tests on macOS only (Linux CI remains open; see P1.1 in the project
  assessment plan), opt into Node.js 24 for GitHub Actions, consolidate test
  steps and add job timeouts.
- Parser: removed an unreachable branch after for-of handling.
- Stripper / type checker: collapsed duplicated fallback paths; added coverage
  for the exported distinct-type path.

## [0.16.0-rc1] - 2026

### Fixed

- CI: run tests on macOS only and consolidate test steps with explicit job
  timeouts after intermittent runner failures on the previous matrix.

## [0.15.0] and earlier

See git tags and `RELEASE_CHECKLIST.md` for the record of shipped items.
Known-issue notes from that era include:

- Closure data freed as `BytecodeFunctionData` (fixed via destroyFull closure
  discriminator).
- Chunked transfer encoding rejected with 501 rather than mis-parsed.
- Bytecode cache validated after deserialization instead of trusted.
- Static file path traversal via symlinks blocked with check-before-open +
  `follow_symlinks=false`.
- HandlerPool test flake under the build runner (root cause was the closure
  destroyFull bug above).

[Unreleased]: https://github.com/srdjan/zttp/compare/v0.28.0...HEAD
[0.28.0]: https://github.com/srdjan/zttp/compare/v0.27.2...v0.28.0
[0.27.2]: https://github.com/srdjan/zttp/compare/v0.27.1...v0.27.2
[0.27.1]: https://github.com/srdjan/zttp/compare/v0.27.0...v0.27.1
[0.27.0]: https://github.com/srdjan/zttp/compare/v0.26.0...v0.27.0
[0.26.0]: https://github.com/srdjan/zttp/compare/v0.25.0...v0.26.0
[0.25.0]: https://github.com/srdjan/zttp/compare/v0.24.0...v0.25.0
[0.24.0]: https://github.com/srdjan/zttp/compare/v0.22.3...v0.24.0
[0.22.3]: https://github.com/srdjan/zigttp/compare/v0.22.2...v0.22.3
[0.22.2]: https://github.com/srdjan/zigttp/compare/v0.22.0...v0.22.2
[0.22.0]: https://github.com/srdjan/zigttp/compare/v0.21.1...v0.22.0
[0.21.1]: https://github.com/srdjan/zigttp/compare/v0.21.0...v0.21.1
[0.21.0]: https://github.com/srdjan/zigttp/compare/v0.20.0...v0.21.0
[0.20.0]: https://github.com/srdjan/zigttp/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/srdjan/zigttp/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/srdjan/zigttp/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/srdjan/zigttp/compare/v0.1.1-beta...v0.17.0
[0.1.1-beta]: https://github.com/srdjan/zigttp/compare/v0.1.0-beta...v0.1.1-beta
[0.1.0-beta]: https://github.com/srdjan/zigttp/compare/v0.16.0-rc2...v0.1.0-beta
[0.16.0-rc2]: https://github.com/srdjan/zigttp/compare/v0.16.0-rc1...v0.16.0-rc2
[0.16.0-rc1]: https://github.com/srdjan/zigttp/compare/v0.15.0...v0.16.0-rc1
