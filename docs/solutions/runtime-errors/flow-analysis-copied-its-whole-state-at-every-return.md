---
title: Flow analysis copied its whole state at every return
date: 2026-11-28
category: runtime-errors
module: packages/zts/src/flow_interp.zig (completion folds)
problem_type: performance_issue
component: compiler
symptoms:
  - "`zttp check` on a generated handler with 1000 sequential returning routes peaked at 1.63 GB RSS; 4000 routes peaked at 24 GB."
  - Peak memory grew about 3.8 times for each doubling of the route count.
  - "`zttp serve --watch --prove` on the 1000-route handler reached a 1513 MB footprint at start."
  - The repository examples (155 lines or fewer) peaked at 28 MB, so the growth did not show in ordinary handlers.
root_cause: logic_error
resolution_type: code_fix
severity: medium
related_components:
  - flow_checker
  - path_generator
tags:
  - zts
  - flow-analysis
  - memory-measurement
  - quadratic
  - profiling
  - ru-maxrss
---

# Flow analysis copied its whole state at every return

## Problem

`FlowInterp` folded the completions of a function with `flow_value.joinStates`, one call per `return`. Each call cloned the accumulator's `env` and `heap` maps into the analysis arena. The accumulator absorbs the heap sites of every return, so it grows with the return count, and the arena keeps every copy until the analysis ends. Total memory was therefore about returns times state size.

## Symptoms

Generated handlers had N sequential `if (req.path === "/rN") { return Response.text("MARK N"); }` routes. `/usr/bin/time -l zttp check` gave, at load 1.7 to 2.6:

| Routes | Real time | Peak RSS |
|---|---|---|
| 250 | 0.01 s | 131 MB |
| 500 | 0.05 s | 443 MB |
| 1000 | 0.21 s | 1.63 GB |
| 2000 | 0.62 s | 6.17 GB |
| 4000 | 2.15-2.33 s | 24.06 GB |

## What Didn't Work

- A 5000-route point looked like a slowdown of the growth (time grew 10x, then only 8x). That run reached the flow step budget (`default_max_steps` in `flow_interp.zig`): every flow property printed `---`, and the check failed with ZTS500. A budget-limited run does less work than a smaller run, so it is not a valid scaling point. Check that the properties are still decided before you use a run as evidence.
- A `sample` attached to that run 0.55 s after launch. Its sample shares did not describe the whole run. To profile a short process from the start, copy the binary to a unique name, start `sample <name> -wait 3 1 -file <out>` in the background, and then launch the copy.
- After the fix, a time profile pointed at `path_generator` and `fault_coverage`. That was wrong for memory. A per-phase `ru_maxrss` probe showed that flow analysis still held 97% of the peak at 4000 routes, while `PathGenerator` stopped growing at `MAX_PATHS` (1024 paths). A time profile does not attribute memory. Attribute memory by phase or by allocation site.

## Solution

The commit "flow: join completions into one owned accumulator" adds `flow_value.joinInto`. It joins a completion into an accumulator that the caller cloned once and owns. Every completion fold uses it: the handler pass loop, `FlowInterp.finish`, and the module-level fold. Completion states share their maps by reference with `all_completions`, so `joinInto` reads its second argument and never writes it.

```zig
var exit = if (self.completions.items.len > 0) try cloneState(self.mem(), entry) else entry;
for (self.completions.items) |completion| {
    try joinInto(self.mem(), &exit, completion.state);
    all_returned = try joinOpt(self.mem(), all_returned, completion.value);
}
```

After the fix, 4000 routes peaked at 1.7 GB and took 0.34 to 0.38 s. The `zttp check --json` output was byte-identical before and after on the 250-, 1000-, and 4000-route handlers and on all 33 tracked examples.

## Why This Works

The join keeps the argument order of `joinStates`: the existing entry first, then the completion's entry. It writes only maps that this fold cloned. One clone per fold replaces one clone per return, so the fold costs the size of the inputs, not returns times the accumulated state.

## Prevention

- The test "flow analysis memory grows in proportion to the number of returns" in `packages/zts/src/flow_checker_tests.zig` bounds the arena-capacity ratio between 400 and 800 returns at 300%. It read 441% before the fix and 118% after. The arena grows in chunks, so a 200-to-400 ratio still reads about 427% after the fix. Do not move the bound to smaller sizes.
- When a change touches a fold or a join over many items, look for a clone of an accumulator inside the loop.

## Second fix: branch constraints

Flow memory was still superlinear after the join fix: 221 MB at 1000 routes and 1720 MB at 4000. `FlowInterp.branchEvidence` allocated a new constraint slice at every branch and copied the earlier constraints into it. An instrumented count gave 20, 80, 320, and 1280 MB at 500, 1000, 2000, and 4000 routes, exactly 4 times per doubling.

The commit "flow: link path constraints instead of copying them" makes `PathEvidence.constraints` a parent-linked list (`flow_value.ConstraintLink`). Each branch adds one arena node. `PathEvidence.flatConstraints` builds the oldest-first slice only when a diagnostic needs a witness. `samePath` compares the head node, which keeps the identity that the slice pointer gave. Peak RSS became 145 MB at 1000 routes and 498 MB at 4000, and the `--json` output stayed byte-identical on 36 handlers. The test "flow analysis requests memory in proportion to the number of branches" read a ratio of 3.45 before and 2.19 after, against a bound of 3. The capacity-based returns test passed before this fix, so it could not catch it.

## Remaining

`flow_value.mergeSorted` still grows with the square of the branch count: 6 MB at 1000 routes and 96 MB at 4000 (17% of the arena), from an instrumented build. A projection, not a measurement, puts it above the linear rest at about 8000 branches. No fix is scheduled.
