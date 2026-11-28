# Performance repair plan

The Astra-reviewed chat plan is recorded here for execution. The ZTTP baseline is
`01eac5c9`. The website baseline is `f95eef9`. Commit each accepted unit on local
`main` in its own repository. Record the result of each conditional unit here.

## U1. Read appended proof ledger rows

The files are `packages/runtime/src/proof_ledger.zig`, `packages/runtime/src/proofs_cli.zig`,
and CLI documentation if needed. The idle 316-row watcher used 1.65 to 1.68 CPU
seconds over four seconds. Read the initial bounded history once. Poll by file
identity and byte offset. Keep the previous event for comparison. Reset on
replacement or observed truncation. Preserve valid initial rows at end of file
without a newline. Wait for the newline on a split append and bound partial rows.

Run `zig build test-cli`. Check initial output, split appends,
replacement, truncation, and rollover beyond the history window. Compare idle CPU
and append delay on matching workloads. Worker turn budget is ten minutes.

On an 8.2 MB ledger, two ReleaseFast baseline polls used 0.12 and 0.13
CPU seconds per 2.5-second window. The candidate used zero at `ps` precision.
Both printed 10,112 initial rows. A split append appeared once in a ledger
already past the 16 MiB history window. It appeared 291 ms after the final write.

## U2. Deduplicate string-literal unions by value

The files are `packages/zts/src/type_pool.zig` and a compiler benchmark fixture if needed.
The 2,048-member median was 879.4 ms. A CPU sample identified the pairwise
comparison loop. Use a hash set for homogeneous string literals. Preserve first
appearance order, mixed-union normalization, and allocation failure behavior.

Run `zig build test-zts` and `zig build test-diagnostic-corpus`.
Compare verification at the same widths and check the existing compiler fixtures
for regressions. Worker turn budget is eight minutes.

Four paired ReleaseFast runs at 2,048 members measured an upper median
of 69.7 ms before and 7.1 ms after. Retired instructions fell from 1.83 billion to
43.3 million. The proof grades and diagnostics matched at every measured width.

## U3. Bound retained response buffers

The files are `packages/zts/src/http.zig`, `packages/zts/src/pool.zig`, and the test in
`packages/runtime/src/runtime_pool.zig`. An 8 MiB
response left about 15.3 MiB of additional process RSS in a reused runtime. Keep
small reusable writers. Release oversized writers after the result copy and on
error exits. Keep nested rendering independent of the outer writer.

Compare one-slot and eight-slot traffic. Include small and repeated
large responses. Assert exact output. Run `zig build test-zruntime`,
`zig build test-server`, and `zig build bench-check`.

After an 8 MiB response and 100 small requests, the one-slot ReleaseFast
process retained 15.1 MiB before the fix and no measurable increase after it.
Eight-slot JSON and HTML probes fell from 124.6 and 125.0 MiB to 4.3 and 3.2 MiB.
Small-request medians stayed within 0.1 ms. Repeated large responses added
0.4 to 1.3 ms at the median in this probe. The 64 KiB limit uses the existing
connection buffer retention limit as its starting point.

## U4. Page the todo example

The files are `examples/sql/sql-crud.ts`, `packages/runtime/src/example_census_test.zig`,
and the SQL guide as needed. The example requests every row and exceeds the
`sqlMany` limit at 65,536 rows. Keep the `items` envelope and signed IDs. Use a
100-row first page and a separate indexed query with a named `:after` parameter.
Reject invalid or rounded cursors before calling SQLite.

Assert ordered pages, an empty final page, invalid cursors, a 65,536-row
fixture, and the existing POST response. Run `zig build test-examples`,
`zig build test-server`, and `zig build test-zruntime`. Worker turn budget is ten minutes.

The baseline handler returned HTTP 500 with 65,536 rows. The revised
handler returned IDs 1 to 100 and 101 to 200 in order. The last page was empty,
the rounded cursor returned 400, and the POST returned 201.

## U5. Stop continuous hero rendering work

The files in `../ZTTP-WEBSITE` are `static/style.css`, `static/index.html`, and
`static/404.html`. An idle
mobile Chromium trace showed 568 paints in each baseline sample. Removing the
status animation removed the paints. Removing the background animation also
removed continuous draws. Keep the static gradient and dot. Bump the CSS cache key.

Repeat the idle trace. Check mobile and desktop navigation, clipboard,
keyboard focus, and reduced motion. Run `deno task verify` in the website.

Two paired 3.2-second Chromium windows recorded 566 and 570 baseline
paints. Both candidate windows recorded zero paints and zero frame draws.
Playwright passed the mobile and desktop homepage checks and the 404 route.

## U6. Measure route resolver scans

The candidate files are `packages/zts/src/route_resolution.zig` and compiler
benchmark fixtures. Profile a scaled `routerMatch` workload before changing the
resolver. Change only the scans that account for material time. Preserve captured
aliases and conservative handling of unclassified assignments.

Compare proof verdicts, diagnostics, contracts, and scaling. Run
`zig build test-zts` and `zig build test-contract-golden` if source changes.

A 2,048-route ReleaseFast verification passed both requested properties.
The one-second profile showed six samples in the route resolver branch and 391 in
the flow execution branch. This workload does not justify indexing the resolver.

## U7. Measure scroll indicator updates

The candidate file is `../ZTTP-WEBSITE/static/script.js`. The mobile
Proof-to-Install flow had five class mutations. Updating only changed links had
three. Compare browser traces before keeping a change. Preserve section priority,
clearing the indicator, and mobile menu behavior.

Keep the change only if interaction work improves beyond baseline
variation. Run `deno task verify` if source changes.

Two passes per variant used six real clicks per pass. Both variants
recorded 26 paints and 54 style updates per pass. Click timings overlapped.
The site keeps the current indicator code.

## Integration

Run `bash scripts/verify.sh` for the integrated Zig changes. Keep benchmark runs
serial and record their limits. Review the combined changes before local handoff.

`zig build bench-check` missed its stored integer-arithmetic threshold on the
untouched baseline and the candidate. The longer paired integer probe measured
27.60 million operations per second before and 27.99 million after. The matched
request-path benchmark kept its median at 666 ns. Its p99 moved from 1,083 ns
to 1,125 ns. These checks use local ReleaseFast binaries. The Linux arm64
cross-build passed. Runtime checks use macOS.
