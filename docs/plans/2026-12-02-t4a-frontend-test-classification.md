# T4a: classification of typed_frontend_tests.zig and a replacement design

This is the measurement record of unit T4a of the [foundation reset plan](2026-11-28-foundation-reset-plan.md). A research agent wrote it on 2026-12-02. The plan section "T4 design" holds the decisions and the sub-units. Where the two disagree, the plan applies. Line numbers are at commit `a987929e` and move when the file changes. The test names do not move.

Scope: `packages/zts/src/typed_frontend_tests.zig` at commit a987929e (11,032 lines, 177 tests).
Method: an awk pass over every top-level unit. The scripts were local files and are not kept.
The pass counts markers in each test body and in every helper that the test reaches, transitively.
Then I read the fixtures and the assertions of every STORE candidate and of the low-signal MIXED tests.

Labels: "Observed" means that I read or grepped it. "Inferred" means that I expect it and did not run it.
I ran no build and no mutant. Every "kills" claim below is inferred.

## 1. Counts

| Class | Count | Rule that I applied |
|---|---|---|
| SWEEP | 26 | The test injects allocation failure, directly or through a helper. 18 tests run `checkAllAllocationFailures` (22 call sites). 8 tests inject one failure with `FailingAllocator` at one index. |
| VERDICT | 35 | The test asserts a parser error, an admission diagnostic, a checker diagnostic kind, contract bytes, or a front-end accept through `DirectCheckSource`, and reads no `type_store`. 29 by the scan, plus 6 `expectNamesResolve` accept tests. |
| MIXED | 59 | A verdict as above, plus `type_store` content. |
| STORE | 42 | `type_store` content, and no verdict. Parse success and "zero parser errors" do not count as a verdict, because `parse()` returns `.accepted` only on a clean parse (observed in `parser/parse.zig` `parse`). |
| OTHER | 15 | See below. |
| Total | 177 | |

OTHER (15), observed:
- 8 tests assert only `expectParsesClean` (parse plus zero parser errors, no store): lines 5376, 5392, 5397, 5431, 5436, 5482, 5486, 10798. They are parser accepts with no check surface. They are outside the T4 store scope, but they are weak tests.
- 4 tests assert private `TypePool` lowering only, no `type_store`: 5178, 5809, 6030, 6133.
- 1 test (4008 "ignored policy retains syntax without generic declaration lowering") asserts a hand-built synthetic `Store`, not `parser.type_store`.
- 1 test (6095 "compound syntax keeps complete field and parameter spans") asserts a standalone `Store` from `parseTypeText`.
- 1 test (10956 "nominal bases resolve transparent imported scalar aliases") calls `pipeline_mod.extractContract` and asserts nothing. Only the absence of an error is tested.

The plan says "23 allocation-failure sweeps". I find 18 full sweeps plus 8 single-index injections (26). Neither number is 23. The plan author must confirm which set the plan meant. I recommend that T4 keeps all 26 unchanged.

The 8 single-index injection tests are 4927, 4957, 4985, 7276 (through `expectFinalNodeAllocationRollback`), 5036, 5132, 9425, 9477.

The lead's first scan marked 22 candidates. It missed 20 STORE tests that reach `type_store` only through a helper. It also marked 2 tests that are not STORE: 1570 (reaches `expectTypeOnlyModuleCaseRejectedAt`, a refusal) and 9295 (asserts checker diagnostic kinds in `expectDirectDeclarationConsumer`).
Three tests that a T2 row already names (`strict-checker-check-entry`) are MIXED, not STORE: 7629, 7825, 8963. Their helpers assert `StrictChecker` diagnostic kinds.

## 2. Comparisons with zero on private state

Observed: 12 comparisons in 8 assertions on `type_store`. This matches the plan.

| Line | Unit | Exact text |
|---|---|---|
| 500-504 | `fn expectDirectAccepted` (1 assertion, 5 comparisons) | `parser.type_store.annotations.items.len > 0 or ... declarations ... generic_owners ... explicit_call_arguments ... type_only_modules.items.len > 0` |
| 1176 | `fn runHeaderTypeAllocation` | `parser.type_store.nodes.items.len > 0` |
| 1179 | `fn runHeaderTypeAllocation` | `parser.type_store.parameter_annotations.items.len > 0` |
| 1180 | `fn runHeaderTypeAllocation` | `parser.type_store.function_signatures.items.len > 0` |
| 2427 | test 2384 "function signature type allocation failures preserve published seed syntax" | `parser.type_store.nodes.items.len > 0` |
| 2428 | same | `parser.type_store.annotations.items.len > 0` |
| 2429 | same | `parser.type_store.parameter_annotations.items.len > 0` |
| 2430 | same | `parser.type_store.function_signatures.items.len > 0` |

`expectDirectAccepted` is reached by 21 tests: 15 STORE and 6 MIXED (4330, 4501, 4680, 5189, 6285, 6371).
`runHeaderTypeAllocation` has no direct test caller in my call graph. A sweep reaches it by a function pointer (inferred). Test 2384 is a SWEEP.

Other `> 0` checks on private state that the plan did not count (observed):
- Store record fields, 4 assertions: `node_range.count > 0` at 1036 (`expectOrderedTypeValueTags`), 1187 (`runHeaderTypeAllocation`), 2056 (test 2028), 8256 (`expectDirectPredicateConsumerInner`).
- Store checkpoint fields, 3 assertions: 6616-6618 `prior.generic_parameters > 0`, `prior.projected_generic_parameters > 0`, `prior.generic_owners > 0` in SWEEP test 6535.
- Allocation counters of the test `CountingAllocator`, 11 assertions: 719, 845, 1312, 10177, 10178, 10296, 10297, 10431, 10432, 10556, 10557.
- Sweep observation counters: 36 assertions inside SWEEP tests. These are sweep floors. Keep them.

## 3. STORE tests (42)

Mutant rows R1-R10. Each `old` text occurs exactly once in its file (observed with `grep -cF`). The `new` text keeps each local in use, so that the mutant compiles (inferred, not compiled).

| Row | File | Function | old | new |
|---|---|---|---|---|
| R1 | `packages/zts/src/parser/type_syntax_store.zig` | `Store.reserveFunctionSignature` | `.count = param_count_u32,` | `.count = if (true) 0 else param_count_u32,` |
| R2 | `packages/zts/src/parser/type_syntax_parser.zig` | `predicateHeader` | `.target_span = .{ .start = @intCast(target_start), .end = @intCast(target_end) },` | `.target_span = .{ .start = @intCast(target_start), .end = @intCast(target_start) },` |
| R3 | `packages/zts/src/parser/type_syntax_parser.zig` | `predicateHeader` | `const narrowed_end = trimWhitespaceEnd(source, @intCast(pos), raw_span.end);` | `const narrowed_end = raw_span.end;` (the implementer must match the return type of `trimWhitespaceEnd`) |
| R4 | `packages/zts/src/parser/type_syntax_store.zig` | `Store.appendTypeOnlyModule` | `try self.type_only_modules.append(self.allocator, stored);` | the same line, then `_ = self.type_only_modules.pop();` |
| R5 | `packages/zts/src/parser/type_syntax_store.zig` | `Store.reserveExplicitCall` | `try appendProjectedCallFragments(self, options.capture_spans.recorded_span);` | empty |
| R6 | `packages/zts/src/parser/type_syntax_store.zig` | `Store.reserveGenericOwner` | `.count = @intCast(self.generic_parameters.items.len - authored_start),` | `.count = 0,` |
| R7 | `packages/zts/src/parser/type_syntax_parser.zig` | `parseDeclarationAndStoreCore` | `        .body = body,` (8 spaces) | `        .body = if (true) .absent else body,` |
| R8 | `packages/zts/src/parser/type_syntax_store.zig` | `Store.finishAnnotationOwner` | `self.annotations.items[annotation_index].runtime_owner = owner;` | `self.annotations.items[annotation_index].runtime_owner = if (true) null else owner;` |
| R9 | `packages/zts/src/type_syntax_lowering.zig` | `lowerOwnedRange` | `.optional = field.optional,` | `.optional = false,` |
| R10 | `packages/zts/src/parser/parse.zig` | `tryConsumeTypeDeclaration` (inferred from the nearest `fn` above line 1651) | `if (!self.source_only) try self.type_store.brand_declarations.append(` | `if (false) try self.type_store.brand_declarations.append(` |

Mutants that break a store invariant (R1, R5, R6, R8, possibly R4) can make the production validators fail. Observed: production calls `validateRuntimeOwners` in `source_frontend.zig`, `pipeline.zig`, and `tools/src/precompile.zig`, and `Store.validate` in `type_syntax_lowering.zig`. A check-surface test then fails with a front-end error, which still kills the row. Such a mutant is not discriminating: many tests fail. A row only requires that every `killed_by` name fails, so extra failures are permitted.

Replacement kinds: (a) corpus case, (b) literal check-result test, (c) NONE found.
For (b), reuse `expectOneMismatch`, `expectNoTypeDiagnostic`, `expectOneMissingField`, and `withSession` in `packages/zts/src/pipeline_tests.zig` (observed, private `fn`s). `withSession` runs `DirectCheckSource.initInPlace` and `pipeline.resolve` with `strict = true`. It returns type diagnostics with `kind` and `message`. The catalog maps `type_mismatch` to ZTS200, `arg_type_mismatch` to ZTS203, and `return_type_mismatch` to ZTS204 (observed in `diagnostic_catalog.zig`). For front-end accepts and refusals in this file, reuse `expectNamesResolve` and `expectUndeclaredNameAt` (observed, they use `DirectCheckSource.initCompileInPlace`).
I recommend that the (b) tests go into `pipeline_tests.zig` beside those helpers. Then the T2 names are `pipeline_tests.test.<name>`. The other option is to copy `withSession` into this file. That adds a second copy.
Each (b) message text must come from one run and must be checked against the cited rule before commit. I did not run these sources.

| Line | Test | Fixture; store facts asserted | Writer | Row | Replacement | Conf. |
|---|---|---|---|---|---|---|
| 508 | standard type alias reaches direct type checking | `type Label = string; const value: Label = "ok";`; store non-empty, validators, 0 errors | `parseDeclarationAndStoreCore` | R7 | (b) `type Label = string; const value: Label = 1;` gives one ZTS200. (a) already exists: `parse/good/type_alias_declaration` | high |
| 515 | imported Nominal resolves a local unique-symbol brand | `import type { Nominal as N }...; type UserId = N<string, typeof userIdBrand>; const value: UserId = "u1";`; validators, 0 errors | brand parse in `parse.zig` | R10 | (b) `expectNamesResolve` without the last line. The full source must give ZTS200 by ts-restrictions row "A raw initializer assigned to a nominal type" | med-high |
| 1264 | first function signature slice preserves runtime and ordered type lowering | `const seed: number = 1; function identity(value: string): string {...}`; 1 annotation, 1 parameter annotation, 1 signature, lowered tags | `reserveFunctionSignature`, `appendParameterAnnotation` | R1 | (b) add `const r: string = identity(1);` and expect one ZTS203 (corpus `check/bad/call_with_wrong_argument_type` proves the code) | high |
| 1271 | first type-only module slice preserves runtime and direct syntax | `import type { A } from "./a"; const live: number = 1;`; type-only module record, runtime IR equal to the source without the import | `appendTypeOnlyModule` | R4 | (b) `expectNamesResolve` on the import plus `const live: A = 1;`. Under R4, `A` is not bound. Whether the front end binds `A` without reading `./a` needs measurement | medium |
| 1667 | type-only module scanner skips a comment semicolon and retains the exact import | `import type { A } /* ; */ from "./a";` plus handler; raw span of the import | `appendTypeOnlyModule`; scanner in `type_syntax_scan.zig` (not located) | R4 | (b) as 1271 with the comment. The comment-skip fact needs its own scanner mutant (open item O4) | medium |
| 1845 | ordinary typed arrow owns parameter and return roots | `const echo = [""].map((value: string): string => value);`; 1 signature owned by the arrow, 1 parameter annotation, tags string,string | `reserveFunctionSignature` | R1 | (b) the same with `[1]`; expect one argument diagnostic (kind and code to read from the run) | medium |
| 1873 | named and arrow returns retain predicate facets | 8 guards: untyped `candidate`, `missing is string`, `"x is y"`, tab separators; target, narrowed spans, tags | `predicateHeader` | R2 | (b) a valid guard used to narrow gives no diagnostic; `missing is string` gives a refusal (code needs measurement; ts-restrictions ZTS211 row is the likely rule). (a) one `check/good` guard case | medium |
| 1987 | predicates with a keyword-spelled target parse only the narrowing | parameters named `readonly` and `string`; target text, narrowed tag | `predicateHeader` | R2 | (b) or (a) `check/bad`: needs measurement. If `readonly` or `string` is a reserved value name, ts-restrictions row ZTS067 applies (open item O2) | low |
| 2028 | predicate narrowing retains the untrimmed whitespace tail | `value is string   `; raw span keeps the tail, narrowed span is `string` | `predicateHeader` | R3 | (c) probable. I found no output that shows the raw tail. Run R3 against a (b) narrowing test to confirm | low |
| 2097 | nested return function type selects the outer arrow | `const make = [0].map((): (value: string) => string => [""].map(...));`; 2 signatures, outer and inner owners | `reserveFunctionSignature` | R1 | (b) needs measurement: the source keeps function values in an array, and ts-restrictions row ZTS217 may refuse it | low |
| 2291 | generic-only function creates no function signature | `function identity<T>(value) { return value; }`; 1 generic owner, 0 parameter annotations, 0 signatures | `reserveGenericOwner`; signature gate in `parse.zig` | R6 | (b) needs measurement: a call such as `identity(1, 2)` and what the check reports when no signature exists | low |
| 3624 | generic application semantic census observes every case | `application_fixtures`; lowered applications equal expected pool types | generic application lowering in `type_syntax_lowering.zig` (no line chosen) | none yet | (b) one assignment mismatch per case; a mutant is open (O5) | low |
| 3637 | structural generic alias census observes every case | `generic_alias_fixtures`; lowered aliases | as 3624 | none yet | (b) as 3624 (O5) | low |
| 3653 | generic parameter projection census observes every case | `generic_projection_fixtures`; projected counts | `reserveGenericOwner` | R6 | (b) an explicit call with the right count gives no diagnostic; a wrong count gives ZTS210 (ts-restrictions row "A wrong number of explicit type arguments") | medium |
| 3669 | untyped generic function declaration retains its owner before runtime equivalence | `const seed: number = 1; function identity<T>(value) {...}`; 1 annotation, 1 owner, 0 fragments, owner node and `<T>` span | `reserveGenericOwner` | R6 | (b) `identity<number, string>(1)` gives ZTS210 | medium |
| 3726 | generic-only function and explicit call use final runtime owners | `function identity<T>(value) {...} const result: string = identity<string>("ok");`; counts of owners, calls, annotations | `reserveExplicitCall` | R5 | (b) with `value: T` and `identity<string>(1)`, expect one ZTS203 | med-high |
| 3883 | untyped named function comment gaps retain final compatibility owners | 4 comment-gap cases through `expectNamedFunctionCommentCompatibility` | `reserveGenericOwner` (compatibility field) | none yet | (c) probable. I found no output that reads the compatibility owner. Needs a probe (O3) | low |
| 4364 | iterative generic function preflight accepts a nonempty nested body | two generic functions; 2 owners and their list spans | `reserveGenericOwner` | R6 | (b) `outer<number, string>(1)` gives ZTS210; (a) a `parse/good` case with two generic functions | medium |
| 4409 | generic runtime syntax census observes every case | census fixtures; explicit call authored and semantic counts | `reserveExplicitCall` | R5 | (b) as 3726 for one census case | medium |
| 4565 | direct calls retain eight projected arguments without publishing a ninth | `id<number,...8 args>(1)` and a 9-argument call; 8 fragments | `reserveExplicitCall` | R5 | (b) the 8-argument call is accepted; the 9-argument refusal already has `expectTooManyTypeParametersAt` | med-high |
| 4651 | explicit call applications instantiate the completed generic alias namespace | `type Box<T> = { value: T }; ... id<Box<number>>(seed)`; call argument lowers to a record | `reserveExplicitCall` | R5 | (b) `function id<U>(value: U): U`, `const r: Box<string> = id<Box<number>>({ value: 1 });` gives one ZTS200 | medium |
| 5157 | generic parameter projection retains u32 depth arithmetic | a long string constraint; authored and projected count 1 | `reserveGenericOwner` | R6 | (a) a `parse/good` case only if the cost budget permits the long source; otherwise (b) an explicit call with one argument | low |
| 5278 | declaration bodies admit numeric leading and blank-line continuations | `type LeadingUnion = | number;` and 4 more; 1 declaration, body text, lowered tag | `parseDeclarationAndStoreCore` | R7 | (b) per case, assign a wrong literal and expect one ZTS200 | high |
| 5421 | a comma inside a string literal in a generic constraint does not declare a parameter | `function f<T extends "a,b">(a: T): T {...}`; authored and projected count 1 | splitter not located; R6 as proxy | R6 | (b) `f<"a,b">("a,b")` gives no diagnostic; a split gives ZTS210 | medium |
| 5540 | declaration names admit identifier-shaped keyword tokens | `type true/null/undefined/function = number; const value: X = 1;`; store non-empty | `parseDeclarationAndStoreCore` | R7 | (a) `check/bad` cases. ts-restrictions says `type null` and `type undefined` give ZTS019 (open item O1) | medium |
| 5594 | direct primitive and grouped annotations lower to exact builtins | `const value: (((string))) = seed;` for each primitive; lowered builtin | group lowering in `type_syntax_lowering.zig` (no line chosen) | none yet | (b) `const seed: number = 1; const value: ((string)) = seed;` gives one ZTS200 | medium |
| 5677 | simple structural declaration is runtime neutral and lowers directly | `type Alias = number; const value: Alias = 1;`; bytecode equal without the alias, lowered number | `parseDeclarationAndStoreCore` | R7 | (b) `const value: Alias = "x";` gives one ZTS200; (a) a `parse/good` case enters the bytecode identity inputs | high |
| 5682 | simple nominal declaration is runtime neutral and lowers directly | Nominal alias with brand; as 5677 | brand parse, declaration | R10 | (b) a raw initializer gives ZTS200 (ts-restrictions nominal row) | high |
| 5686 | direct compound slice keeps ordered record fields and nested arrays | `{ readonly id?: number; tags: string[][] }`; record fields, optional, nested arrays | `lowerOwnedRange` | R9 | (b) `const v: T = { tags: [["x"]] };` gives no diagnostic; under R9 a missing-field diagnostic | high |
| 5708 | direct compound families and semantic quirks match ordered types | 20 quirk annotations; ordered type equality | `lowerOwnedRange` | R9 | (b) one case per family that R9 or a sibling mutant changes | medium |
| 5785 | direct compound boundaries preserve ordered structure before key comparison | max parameters, deep arrays, redundant unions | capacity paths in lowering | none yet | (a) `parse/good` boundary cases, if the cost budget permits | low |
| 6231 | direct primitive slice binds a grouped annotation | `const text: (((string))) = input;`; binding name atom and scope | var-declaration annotation in `parse.zig` (`.binding = binding,` occurs 4 times) | none yet | (b) `const input: number = 1; const text: (((string))) = input;` gives one ZTS200 (O6) | medium |
| 6416 | direct calls and comparisons retain owners and operators | `f<string>(seed)`, `f<any>(seed)`, `seed < other`; owner tag, operator, call count | `reserveExplicitCall` | R5 | (b) as 3726. The `f<any>` case must give ZTS041 (ts-restrictions row "`any` in any position") | medium |
| 6693 | runtime comparison includes constants locations and complete empty upvalue state | `... make(1.25 + 2 * 3) ...` with `make` undeclared; store non-empty | none specific | none | (c). The test asserts only the accept helper. The full check refuses the undeclared `make` (inferred) | low |
| 6810 | direct compound parsing preserves exact admitted type text | 18 annotations; raw span text equals input | node spans in `type_syntax_parser.zig` | none | (c) probable. Diagnostics print canonical type text, not raw spans (inferred from the message in `expectOneMismatch`) | low |
| 7132 | outer annotation keeps its index across a nested typed initializer | `const outer: number[] = [0].map(() => { const inner: string = "x"; ...});`; 2 annotations and their owners | `finishAnnotationOwner` | R8 | (b) set `inner` to `1`; expect one ZTS200 at the inner initializer | med-high |
| 7309 | annotation owner census covers current syntax kinds | aliases, `let`, generic and predicate functions, explicit call; owner of every record | `finishAnnotationOwner` | R8 | (b) one mismatch per syntax kind | medium |
| 7403 | sibling bindings and closure parameters retain their actual owners | sibling `shared` blocks and a closure parameter; 2 annotations, 2 parameter annotations | `finishAnnotationOwner`, `appendParameterAnnotation` | R8, R1 | (b) give `const shared: number = "x";` in one sibling; expect one ZTS200 at that sibling | medium |
| 9758 | direct source pilot compacts annotated parameters by final owner | `function helper(skip, value: string): number`; param count 1, param type string | `reserveFunctionSignature` | R1 | (b) needs measurement of the argument mapping for `helper(1, 2)` | low |
| 10716 | admission header fallback preserves grouped and raw arrow type construction | `[1].map((value /* ( */) => value);`; runtime IR shape, 0 generic owners | admission fallback in `parse.zig` | none yet | (a) `parse/good` case; the bytecode identity inputs cover the IR | medium |
| 10902 | nominal brand queries admit parsed trivia before the brand | `Nominal<string, /*c*/ typeof idBrand>` variants; validators, 0 errors | brand parse | R10 | (b) `expectNamesResolve` per variant | med-high |
| 10921 | nominal bases resolve transparent local scalar aliases | `type Text = string; type Id = Nominal<Text, typeof idBrand>;`; validators, 0 errors | brand parse | R10 | (b) `expectNamesResolve`; MIXED test 10931 already covers the refusal side | med-high |

Primary replacement kind: (a) 4 tests (5157, 5540, 5785, 10716). (b) 34 tests. (c) 4 tests (2028, 3883, 6693, 6810).
6 tests have no mutant row yet (3624, 3637, 5594, 5785, 6231, 10716). Open item O5 and O6.

Corpus limit (observed): the T2 harness runs `steps = .{"test-zts"}` for the whole table. It reads names from `error: '<name>' failed:` lines. The corpus gate is a separate executable in `test-diagnostic-corpus`. So a corpus case cannot be a `killed_by` name. Each T2 row needs at least one (b) test. A corpus case adds the user-visible record and the bytecode identity input. It cannot replace the (b) test in the row.

## 4. MIXED tests

59 tests. They hold 184 `type_store` references in their own bodies. Their helpers add 221 more references, counted once for each test that reaches the helper.

| Line | Test | Own refs |
|---|---|---|
| 9519 | parsed generic declaration helper validates exact owner before mutation | 14 |
| 1570 | type-only module rich source retains declarations and live binding | 13 (plus 8 in helpers) |
| 4164 | nominal generic scalar matrix retains ignored bounds and declaration order | 11 |
| 2504 | function signature validation rejects reassigned parameter owners | 11 |
| 1755 | typed predicate arrow owns its exact header syntax | 10 (tie with 4501 "nested explicit calls reserve outer records before value arguments") |

## 5. Proposed split for Sonnet implementers

Each unit first adds its T2 rows with the new (b) tests in `killed_by`. Then it runs each row once with the STORE test still present, so that the row is shown to kill. Then it deletes the STORE test and runs each row again. Each row therefore costs 2 runs of about 176 s (the T2 measurement).

| Unit | STORE tests | Rows | Mutant runs | Mutant time |
|---|---|---|---|---|
| T4-1 signatures and annotations | 1264, 1845, 2097, 9758, 7132, 7309, 7403, 6231 | R1, R8, plus 1 for O6 | 6 | about 18 min |
| T4-2 predicates | 1873, 1987, 2028 | R2, R3 | 4 | about 12 min |
| T4-3 explicit calls | 3726, 4409, 4565, 4651, 6416 | R5 | 2 | about 6 min |
| T4-4 generic owners | 2291, 3653, 3669, 3883, 4364, 5157, 5421 | R6, plus 1 if O3 finds a reader | 2-4 | 6-12 min |
| T4-5 declarations and brands | 508, 515, 5278, 5540, 5677, 5682, 10902, 10921 | R7, R10 | 4 | about 12 min |
| T4-6 lowering and runtime | 3624, 3637, 5594, 5686, 5708, 5785, 6810, 1271, 1667, 10716, 6693 | R9, R4, plus 1-2 for O5 | 4-8 | 12-24 min |

T4-6 is the largest. If it passes 60 tool calls, split it into lowering (3624, 3637, 5594, 5686, 5708, 5785, 6810) and modules plus runtime (1271, 1667, 10716, 6693).
The final unit raises `minimum_cases` in `packages/tools/src/diagnostic_corpus_gate.zig` (observed 218) to the count that the gate prints. It also updates `.minimum_tests` in the T2 table if the deletions lower the test count below 3800 (inferred risk, not counted).
Each unit must also delete the `len > 0` assertions of section 2 that its tests own. `expectDirectAccepted` is shared with 6 MIXED tests, so it changes only in the last unit that uses it.

## 6. Open items

- O1 (possible contradiction): test 5540 admits `type null = number;` and `type undefined = number;` at the parser. ts-restrictions says that a `type` declaration of an ambient type name gives ZTS019, and its closed ambient namespace includes `null` and `undefined`. If the full check accepts these sources, the check contradicts ts-restrictions. A one-source run of `zts check` settles it.
- O2: tests 1987 and 1873 use parameters named `readonly`, `string`, and an untyped `candidate`. Whether the full check refuses them (ZTS067 reserved value names, or a strict annotation rule) needs measurement before a corpus case is written.
- O3 (probable dead data): no output that I found reads the generic owner `compatibility` field of 3883, the raw predicate tail of 2028, or the raw type text of 6810. Run R3 and a compatibility mutant against the (b) tests. If no check-surface test fails, report these fields to the owner as data with no observable effect.
- O4: the comment-semicolon scanner fact of 1667 needs its own mutant in `type_syntax_scan.zig`. I did not locate the line.
- O5: tests 3624, 3637, 5594, 5785, 10716 need a mutant line in `type_syntax_lowering.zig` or in the `parse.zig` admission fallback. I did not choose one.
- O6: the annotation binding writer for 6231 is a `.binding = binding,` line in `parse.zig` that occurs 4 times. The row needs 2 or more lines of context to match once.
- O7: fixtures 515 and 5682 assign a raw string to a nominal type. The parser accepts them, but ts-restrictions gives ZTS200 at the check. A replacement must not file these sources as `good` cases.
- O8: fixture 6416 uses `f<any>`. ts-restrictions gives ZTS041 for `any` in any position. A replacement must expect ZTS041.
- O9: the plan count "23 sweeps" does not match the 18 full sweeps or the 26 failure-injection tests (section 1).
- O10: all mutant kills and all (b) diagnostic texts are inferred. I compiled none of the `new` texts.
