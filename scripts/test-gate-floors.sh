#!/usr/bin/env bash
# Rejection probes for the ripgrep floors in check-capability-helpers.sh and
# check-docs-drift.sh. Each gate must fail when rg is unusable. A gate that
# treats a broken scanner as "no match" reports a pass over a corpus it never
# read. Two stubs exercise the two floors: one fails the up-front self-test,
# the other passes the self-test and then exits 2 on every scan. The input-floor probes
# for the kernel safety gate take the built kernel-safety gate as their one argument.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
  printf 'gate floor test: %s\n' "$1" >&2
  exit 1
}

# The kernel-safety probes run the built tool in scratch repositories. A missing tool
# must fail the probe, not skip it.
if [[ $# -ne 1 ]]; then
  fail "usage: bash scripts/test-gate-floors.sh <kernel-safety-gate-executable>; run zig build test-capability-audit"
fi
[[ -x "$1" ]] || fail "kernel safety gate tool $1 is not an executable"
kernel_safety_tool="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"

work="$(mktemp -d)"
trap 'command rm -rf "$work"' EXIT

mkdir "$work/selftest" "$work/scan" "$work/empty"

# The self-test call is the only one that passes -q.
cat > "$work/selftest/rg" <<'STUB'
#!/bin/sh
exit 2
STUB
cat > "$work/scan/rg" <<'STUB'
#!/bin/sh
for arg in "$@"; do
  if [ "$arg" = "-q" ]; then
    exit 0
  fi
done
echo "stub rg: simulated scan error" >&2
exit 2
STUB
chmod +x "$work/selftest/rg" "$work/scan/rg"

# A PATH with no rg: link the tools the gates need, minus rg.
for tool in bash git xargs mktemp rm cat grep sed awk tr wc sort paste dirname env sh; do
  resolved="$(command -v "$tool" || true)"
  [[ -n "$resolved" ]] && ln -s "$resolved" "$work/empty/$tool"
done

expect_failure() {
  local label="$1"
  local path_dir="$2"
  local script="$3"
  local needle="$4"
  local output
  if output="$(PATH="$path_dir:/usr/bin:/bin" bash "$script" 2>&1)"; then
    fail "$label: $script passed with an unusable rg"
  fi
  case "$output" in
    *"$needle"*) ;;
    *) fail "$label: $script failed, but not for the expected reason: $output" ;;
  esac
}

for script in scripts/check-capability-helpers.sh scripts/check-docs-drift.sh; do
  expect_failure "rg exits 2 on the self-test" "$work/selftest" "$script" "PCRE2 self-test failed"
  expect_failure "rg exits 2 on a scan" "$work/scan" "$script" "rg errored"
done

# No rg at all. /usr/bin and /bin may hold a real rg on some hosts, so this
# probe uses only the linked tools.
for script in scripts/check-capability-helpers.sh scripts/check-docs-drift.sh; do
  if output="$(PATH="$work/empty" "$(command -v bash)" "$script" 2>&1)"; then
    fail "missing rg: $script passed with no rg on PATH"
  fi
  case "$output" in
    *"not on PATH"*) ;;
    *) fail "missing rg: $script failed for the wrong reason: $output" ;;
  esac
done

# The kernel safety gate and check-capability-helpers.sh: BSD xargs exits 0
# without running on empty input, so each gate counts its input first. Each
# probe runs the gate in a scratch repository with too few files. The
# capability control proves the same scratch layout passes at the floor.
make_scratch() {
  local dir="$1" count="$2" prefix="$3"
  mkdir -p "$dir/scripts" "$dir/$prefix"
  command cp scripts/check-capability-helpers.sh "$dir/scripts/"
  git -C "$dir" init -q
  local i=0
  while [[ "$i" -lt "$count" ]]; do
    : > "$dir/$prefix/f$i.zig"
    i=$((i + 1))
  done
  git -C "$dir" add -A
}

expect_floor_failure() {
  local label="$1" dir="$2" script="$3"
  shift 3
  local output
  if output="$(cd "$dir" && bash "scripts/$script" "$@" 2>&1)"; then
    fail "$label: $script passed with too few input files"
  fi
  case "$output" in
    *"the floor is"*) ;;
    *) fail "$label: $script failed for the wrong reason: $output" ;;
  esac
}

make_scratch "$work/k0" 0 packages/proof-checker/src
make_scratch "$work/k12" 12 packages/proof-checker/src
make_scratch "$work/c0" 0 packages/modules/src
make_scratch "$work/c29" 29 packages/modules/src
make_scratch "$work/c30" 30 packages/modules/src
expect_kernel_floor_failure() {
  local label="$1" dir="$2"
  local output
  if output="$(cd "$dir" && "$kernel_safety_tool" 2>&1)"; then
    fail "$label: the kernel safety gate passed with too few input files"
  fi
  case "$output" in
    *"expected at least 13"*) ;;
    *) fail "$label: the kernel safety gate failed for the wrong reason: $output" ;;
  esac
}

expect_kernel_floor_failure "kernel safety, empty list" "$work/k0"
expect_kernel_floor_failure "kernel safety, 12 files" "$work/k12"
expect_floor_failure "capability helpers, empty list" "$work/c0" check-capability-helpers.sh
expect_floor_failure "capability helpers, 29 files" "$work/c29" check-capability-helpers.sh
if control_output="$(cd "$work/c30" && bash scripts/check-capability-helpers.sh 2>&1)"; then
  :
else
  fail "capability control: 30 empty files were rejected: $control_output"
fi

# audit-docs.sh must reject an empty inventory and every failed scanner.
mkdir "$work/docs-empty" "$work/docs-not-git" "$work/docs-scan" "$work/fake-perl"
git -C "$work/docs-empty" init -q
git -C "$work/docs-scan" init -q
printf '[missing](missing.md)\n' > "$work/docs-scan/README.md"
git -C "$work/docs-scan" add README.md
cat > "$work/fake-perl/perl" <<'STUB'
#!/bin/sh
exit 2
STUB
chmod +x "$work/fake-perl/perl"

expect_docs_failure() {
  local label="$1" dir="$2" path="$3" needle="$4"
  local output
  if output="$(PATH="$path" bash scripts/audit-docs.sh "$dir" 2>&1)"; then
    fail "$label: audit-docs.sh reported success"
  fi
  case "$output" in
    *"$needle"*) ;;
    *) fail "$label: audit-docs.sh failed for the wrong reason: $output" ;;
  esac
}

expect_docs_failure "documentation links, empty inventory" "$work/docs-empty" "$PATH" "no tracked documentation files"
expect_docs_failure "documentation links, failed Git inventory" "$work/docs-not-git" "$PATH" "tracked documentation inventory failed"
expect_docs_failure "documentation links, failed Perl scan" "$work/docs-scan" "$work/fake-perl:$PATH" "Perl link scan failed"

# The typed renderer checks known paths, not an extra tracked spec file.
if extra_spec_output="$(bash -c '
  git() {
    command git "$@" || return "$?"
    if [[ "$*" == "ls-files -z -- packages/modules/module-specs/*.json" ]]; then
      printf "packages/modules/module-specs/orphan.json\0"
    fi
  }
  export -f git
  bash scripts/check-docs-drift.sh
' 2>&1)"; then
  fail "module spec inventory: an extra tracked spec reported success"
fi
case "$extra_spec_output" in
  *"module specs have"*) ;;
  *) fail "module spec inventory: failed for the wrong reason: $extra_spec_output" ;;
esac

# scripts/test-examples.sh: a suite that reports zero passed tests must fail
# even with zero failures. A fake zttp stands in for the real binary, so the
# probe takes no build and no example input. The control proves the fake is
# accepted when it reports a passing test. The fake refuses the one example
# whose serve row expects a refusal, and it gives a `Deploy` line and a refused
# build to the two examples that a deploy refuses. The script also fails when no
# runtime template is beside the binary. Each refusal prints more text than a
# pipe holds after the line that the gate reads, so a gate that stops at the
# match and breaks the pipe fails the control.
mkdir "$work/examples"
fake="$work/examples/zttp"
cat > "$fake" <<'STUB'
#!/bin/sh
print_context() {
  yes "  a line of context after the refusal" | head -n 10000
}
if [ "$1" = "serve" ]; then
  if [ "$2" = "examples/modules-all/modules_all.ts" ]; then
    echo "error[ZTS400]: secret data flows into response body"
    print_context
    exit 1
  fi
  echo "Results: $FAKE_PASSED passed, 0 failed, $FAKE_PASSED total"
fi
probe_cause="code that the flow analysis cannot follow"
sql_cause="data of unknown origin, such as a cache or SQL read"
refuse_build() {
  echo "Build refused: production acceptance requires no_secret_leakage, which this handler does not establish ($1); the artifact would refuse to serve."
  print_context
  exit 1
}
case "$1 $2" in
  "check examples/sql/sql-crud.ts")
    echo "  Deploy ................. REFUSED (no_secret_leakage: line 50, $sql_cause)" ;;
  "check examples/handler/feature-probes.ts")
    echo "  Deploy ................. REFUSED (no_secret_leakage: line ${FAKE_CARD_LINE:-107}, $probe_cause)" ;;
  "build -o") refuse_build "line 50: $sql_cause" ;;
  "compile "*/examples/handler/feature-probes.ts) refuse_build "line ${FAKE_BUILD_LINE:-107}: $probe_cause" ;;
esac
exit 0
STUB
chmod +x "$fake"

if no_template_output="$(FAKE_PASSED=1 bash scripts/test-examples.sh "$fake" 2>&1)"; then
  fail "examples: a run with no runtime template was accepted"
fi
case "$no_template_output" in
  *"error: no runtime template at"*) ;;
  *) fail "examples: run with no runtime template failed for the wrong reason: $no_template_output" ;;
esac
: > "$work/examples/zttp-runtime"

if control_output="$(FAKE_PASSED=1 bash scripts/test-examples.sh "$fake" 2>&1)"; then
  :
else
  fail "examples control: a suite with one passing test was rejected: $control_output"
fi
if zero_output="$(FAKE_PASSED=0 bash scripts/test-examples.sh "$fake" 2>&1)"; then
  fail "examples: a suite with zero passed tests and zero failures was accepted"
fi
case "$zero_output" in
  *"FAIL  handler/handler.ts (0 passed, 0 failed)"*) ;;
  *) fail "examples: zero-test run failed for the wrong reason: $zero_output" ;;
esac
# A card or a build that names another line must fail.
for wrong_line in FAKE_CARD_LINE FAKE_BUILD_LINE; do
  if line_output="$(env "$wrong_line=999" FAKE_PASSED=1 bash scripts/test-examples.sh "$fake" 2>&1)"; then
    fail "examples: a refusal at the wrong line was accepted ($wrong_line)"
  fi
  case "$line_output" in
    *"FAIL  handler/feature-probes.ts (card verdict"*) ;;
    *) fail "examples: a wrong line failed for the wrong reason: $line_output" ;;
  esac
done

echo "gate floor test: ok (scanner and input floors, module-spec inventory, examples zero-test probe)"
