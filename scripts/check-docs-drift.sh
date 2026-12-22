#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'docs drift: %s\n' "$1" >&2
  exit 1
}

# Floor on the ripgrep scanner. A missing rg, or one without PCRE2, would leave
# every census below empty and report a pass. rg exit status 1 means no match
# and is tolerated; any other status is recorded and fails the gate. The
# marker file carries that status out of the xargs pipelines below.
command -v rg >/dev/null 2>&1 || fail "rg (ripgrep) is not on PATH; the source censuses cannot scan"
rg --pcre2 -q a <<<a || fail "rg PCRE2 self-test failed; the source censuses cannot scan"
rg_error_marker="$(mktemp)"
trap 'command rm -f "$rg_error_marker"' EXIT
export rg_error_marker
rg_scan_body='rg "$@"; status=$?; if [ "$status" -gt 1 ]; then echo "rg exited with status $status" >> "$rg_error_marker"; fi; exit 0'
rg_scan_ok() {
  if [[ -s "$rg_error_marker" ]]; then
    cat "$rg_error_marker" >&2
    fail "rg errored during a source census; a failed scan is not a clean result"
  fi
}

# Typed module specs and the catalog are checked by the renderer dependency
# of test-docs-drift. This script owns the remaining source and CLI censuses.
registry_file="packages/zts/src/builtin_modules.zig"
[[ -f "$registry_file" ]] || fail "missing $registry_file"

module_count=$(
  awk '
    /pub const builtin_governance_entries/ { in_entries = 1 }
    in_entries && /\.specifier = "zttp:/ { count += 1 }
    in_entries && /^};/ { print count; exit }
  ' "$registry_file"
)

[[ -n "$module_count" && "$module_count" -gt 0 ]] || fail "could not count builtin governance entries"

# The renderer compares known spec paths; retain the orphan-file census here.
if ! spec_count="$(git ls-files -z -- 'packages/modules/module-specs/*.json' |
  tr -cd '\0' | wc -c | tr -d '[:space:]')"; then
  fail "module spec inventory failed"
fi
[[ "$spec_count" == "$module_count" ]] ||
  fail "module specs have $spec_count modules, registry has $module_count"

# ---------------------------------------------------------------------------
# CLI reference coverage.
#
# Every command the two dispatch registries advertise must appear in
# docs/cli.md as `zttp <name>`. Without this, a command can ship, be listed by
# `zttp help --all`, and never reach the reference. Entries with `.listed = false` (`help`) are
# exempt, because `help --all` does not advertise them either.
# ---------------------------------------------------------------------------

cli_doc="docs/cli.md"
dev_cli="packages/runtime/src/dev_cli.zig"
zts_cli="packages/tools/src/zts_cli.zig"

[[ -f "$cli_doc" ]] || fail "missing $cli_doc"
[[ -f "$dev_cli" ]] || fail "missing $dev_cli"
[[ -f "$zts_cli" ]] || fail "missing $zts_cli"

listed_commands() {
  awk '
    /^const commands = \[_\]cli_help\.Command\{/ { in_table = 1; next }
    in_table && /^};/ { exit }
    in_table && /\.listed = false/ { next }
    in_table && match($0, /\.name = "[^"]+"/) {
      field = substr($0, RSTART + 9, RLENGTH - 10)
      print field
    }
  ' "$dev_cli"
  awk '
    /^pub const commands = \[_\]Command\{/ { in_table = 1; next }
    in_table && /^};/ { exit }
    in_table && match($0, /\.name = "[^"]+"/) {
      field = substr($0, RSTART + 9, RLENGTH - 10)
      print field
    }
  ' "$zts_cli"
}

command_count=0
while IFS= read -r command_name; do
  [[ -n "$command_name" ]] || continue
  command_count=$((command_count + 1))
  grep -q -F -- "zttp $command_name" "$cli_doc" ||
    fail "$cli_doc does not document \`zttp $command_name\`"
done < <(listed_commands)

# A registry that stops parsing (renamed table, changed literal) would silently
# pass the loop above with zero iterations.
[[ "$command_count" -ge 31 ]] ||
  fail "only $command_count commands parsed from the dispatch registries; the table format changed"

# ---------------------------------------------------------------------------
# Capability inventory coverage.
#
# docs/internals/capabilities.md splits every built-in into "declares
# capabilities" and "declares none". It is hand-maintained, and zttp:queue and
# zttp:workflow were absent from both halves. Every registry specifier has to
# appear somewhere in the file.
# ---------------------------------------------------------------------------

capabilities_doc="docs/internals/capabilities.md"
[[ -f "$capabilities_doc" ]] || fail "missing $capabilities_doc"

while IFS= read -r specifier; do
  grep -qF -- "\`$specifier\`" "$capabilities_doc" ||
    fail "$capabilities_doc does not list $specifier in either capability inventory"
done < <(
  awk '
    /pub const builtin_governance_entries/ { in_entries = 1 }
    in_entries && /\.specifier = "zttp:/ {
      line = $0
      sub(/^.*\.specifier = "/, "", line)
      sub(/".*$/, "", line)
      print line
    }
    in_entries && /^};/ { exit }
  ' "$registry_file"
)

# ---------------------------------------------------------------------------
# Restriction matrix coverage.
#
# docs/restrictions-to-proofs.md renders packages/zts/src/restriction_registry.zig.
# Nothing regenerated it, so it drifted by 14 rows in both directions: it listed
# canonical-profile rules that were never restrictions, and missed every row
# added after the version-1 freeze. Two counts and a per-row lookup catch that.
# ---------------------------------------------------------------------------

restrictions_doc="docs/restrictions-to-proofs.md"
restrictions_registry="packages/zts/src/restriction_registry.zig"

[[ -f "$restrictions_doc" ]] || fail "missing $restrictions_doc"
[[ -f "$restrictions_registry" ]] || fail "missing $restrictions_registry"

doc_table_rows() {
  awk -v heading="$1" '
    $0 == heading { in_section = 1; next }
    /^## / && in_section { exit }
    in_section && /^\| / && $0 !~ /^\| *Restriction *\|/ && $0 !~ /^\|---/ { count += 1 }
    END { print count + 0 }
  ' "$restrictions_doc"
}

registry_total=$(grep -c '\.id = "restriction\.' "$restrictions_registry")
registry_v1=$(grep -c '\.v1_feature_name = ' "$restrictions_registry")

[[ "$registry_total" -ge 20 ]] ||
  fail "only $registry_total rows parsed from $restrictions_registry; the table format changed"

doc_v1_rows=$(doc_table_rows '## Restrictions With A Named Proof')
doc_rest_rows=$(doc_table_rows '## Further Refused Forms')

[[ "$doc_v1_rows" == "$registry_v1" ]] ||
  fail "$restrictions_doc lists $doc_v1_rows version-1 restrictions, registry has $registry_v1"

[[ $((doc_v1_rows + doc_rest_rows)) == "$registry_total" ]] ||
  fail "$restrictions_doc lists $((doc_v1_rows + doc_rest_rows)) restrictions, registry has $registry_total"

while IFS= read -r feature; do
  grep -qF -- "$feature" "$restrictions_doc" ||
    fail "$restrictions_doc is missing the restriction '$feature'"
done < <(sed -n 's/^ *\.v1_feature_name = "\(.*\)",$/\1/p' "$restrictions_registry")

# ---------------------------------------------------------------------------
# Prose bans.
#
# Each row is one accumulated one-off, as data rather than as another hand-
# written if/grep block. Fields are tab-separated:
#
#   kind     fixed = literal substring (grep -F), regex = extended (grep -E)
#   pattern  what must not appear
#   paths    space-separated files/directories to search
#   exclude  grep -E pattern for hits to ignore, or "-" for none
#   message  what the author should do instead
# ---------------------------------------------------------------------------

prose_docs="docs README.md CHANGELOG.md SECURITY.md RELEASE_CHECKLIST.md"

prose_bans=(
  "fixed	src/generated/embedded_handler.zig	$prose_docs	-	docs reference obsolete src/generated/embedded_handler.zig"
  "fixed	docs/capabilities.md	$prose_docs	-	docs reference obsolete docs/capabilities.md"
  "fixed	std.net	docs/internals/architecture.md	-	architecture docs still describe the HTTP server as std.net"
  "fixed	zero external dependencies	docs/internals/architecture.md	-	architecture docs still claim zero external dependencies"
  "fixed	threaded and evented I/O paths	docs/performance.md	-	performance docs still claim evented request path support"
  # Front-door docs must link to the module catalog rather than restate its size,
  # which is how the count drifted before the catalog became generated.
  "regex	[0-9]+[^[:cntrl:]]*\`zttp:\\*\`[^[:cntrl:]]*modules|[0-9]+[^[:cntrl:]]*(native|built-in)[^[:cntrl:]]*modules[^[:cntrl:]]*\`zttp:\\*\`	README.md docs/README.md docs/user-guide.md docs/roadmap.md	-	front-door docs hardcode zttp:* module counts; link to docs/virtual-modules/README.md instead"
)

# Dated plan and decision records under docs/plans/ are excluded from every
# row. These bans exist to keep the docs a reader is pointed at accurate; a
# plan that records retiring a path has to be able to name the path it
# retired.
plans_exclude='^docs/plans/'

for row in "${prose_bans[@]}"; do
  IFS=$'\t' read -r kind pattern paths exclude message <<<"$(printf '%b' "$row")"
  case "$kind" in
    fixed) hits="$(grep -R -n -F -- "$pattern" $paths 2>/dev/null || true)" ;;
    regex) hits="$(grep -R -n -E -- "$pattern" $paths 2>/dev/null || true)" ;;
    *) fail "unknown prose ban kind '$kind'" ;;
  esac
  hits="$(printf '%s\n' "$hits" | grep -v -E "$plans_exclude" || true)"
  if [[ "$exclude" != "-" ]]; then
    hits="$(printf '%s\n' "$hits" | grep -v -E "$exclude" || true)"
  fi
  # An all-whitespace result means no hits survived the exclusion.
  if [[ -n "${hits//[[:space:]]/}" ]]; then
    fail "$message"
  fi
done

# ---------------------------------------------------------------------------
# Artifact version claims.
#
# Docs state the current self-extract payload format and certificate schema.
# Unit S1 moved the payload format from 7 to 8, and six docs kept 7. Each claim
# must name the value of the owning constant. A claim about a refused version
# names no number, so it cannot drift. The roadmap and dated records keep the
# version that was current when they were written. Fields are tab-separated:
# owner file, constant, claim pattern (grep -E, case-insensitive), floor.
# ---------------------------------------------------------------------------

version_docs="$(git ls-files -- 'docs/*.md' README.md SECURITY.md |
  grep -v -E '^docs/(plans|archive|solutions)/|^docs/roadmap\.md$')"
version_claims=(
  "packages/runtime/src/self_extract.zig	FORMAT_VERSION	(self-extract|payload)[a-z ]{0,12}format \`?[0-9]+	6"
  "packages/proof-checker/src/proof_system.zig	schema_version	certificate (is )?schema \`?[0-9]+|schema-[0-9]+ certificate|schema \`?[0-9]+\`? (and|under) \`zttp_pcc	9"
)

for row in "${version_claims[@]}"; do
  IFS=$'\t' read -r owner constant claim floor <<<"$row"
  current="$(sed -n -E "s/^pub const ${constant}: u16 = ([0-9]+);\$/\\1/p" "$owner")"
  [[ -n "$current" ]] || fail "could not read $constant from $owner"
  claims="$(printf '%s\n' "$version_docs" | tr '\n' '\0' |
    xargs -0 grep -n -o -i -E -- "$claim" || true)"
  claim_count="$(printf '%s\n' "$claims" | grep -c . || true)"
  (( claim_count >= floor )) ||
    fail "found $claim_count docs claims of $constant, floor is $floor; the claim pattern no longer matches"
  # A claim may end in a word, as in "schema-5 certificate", so test the whole
  # matched text for the current number, not only its last characters.
  stale="$(printf '%s\n' "$claims" | grep -v -E "^[^:]+:[0-9]+:.*[^0-9]${current}([^0-9]|\$)" || true)"
  if [[ -n "${stale//[[:space:]]/}" ]]; then
    printf '%s\n' "$stale" >&2
    fail "docs name a $constant other than $current, the value in $owner"
  fi
done

# The model-1 proof capsules are ambient. A stale `zttp:types` import is
# refused as ZTS053, so no live source, scaffold, skill, or current document
# may teach it. Historical records, the refusal probes, and the CLI parity
# golden retain the spelling. The source diagnostic also quotes it to tell users why
# the removed import was refused. Count the tracked input first: a successful
# empty scan over an accidentally empty corpus is not evidence.
live_surface_count="$(git ls-files -z | tr -cd '\0' | wc -c | tr -d '[:space:]')"
if (( live_surface_count < 100 )); then
  fail "legacy types-import gate scanned only $live_surface_count tracked files"
fi

retired_types_hits="$({
  git ls-files -z |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -F -- 'zttp:types'
} | grep -v -E '^(CHANGELOG\.md:|docs/(archive|plans|solutions)/|docs/(restrictions-to-proofs|ts-restrictions)\.md:|packages/pi/src/eval/simulator/testdata/empirical/|packages/zts/src/(source_diagnostics|restriction_registry)\.zig:|packages/tools/src/precompile(_check_tests)?\.zig:|packages/tools/src/(ts_restrictions_probes\.zig|check_compile_parity_golden\.jsonl):|packages/pi/src/expert_persona\.zig:|scripts/check-docs-drift\.sh:|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${retired_types_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$retired_types_hits" >&2
  fail "live source still references removed zttp:types; use ambient Proof<T, P> and Effects<T, R>"
fi

# Model-1 function parameters have one fixed-arity spelling. Check authored
# TypeScript rather than every `:` and `=` in Zig, where configuration defaults
# are ordinary host-language code. `-U` is load-bearing: multiline signatures
# are the common place a line-only expression would miss the removed form.
# The diagnostic corpus `bad` cases use removed forms on purpose: they pin
# their refusal. Every census below excludes tests/corpus/*/bad/.
parameter_surface_count="$(git ls-files -z -- '*.ts' '*.tsx' | tr -cd '\0' | wc -c | tr -d '[:space:]')"
if (( parameter_surface_count < 50 )); then
  fail "parameter-form gate scanned only $parameter_surface_count TypeScript files"
fi

removed_parameter_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -U --pcre2 -- '(?s)(?:function\s+[A-Za-z_$][A-Za-z0-9_$]*(?:\s*<[^>{}]*>)?\s*\([^)]*\b[A-Za-z_$][A-Za-z0-9_$]*\s*(?:\?\s*:|:\s*[^,)=]+?\s*=)|\([^)]*\b[A-Za-z_$][A-Za-z0-9_$]*\s*(?:\?\s*:|:\s*[^,)=]+?\s*=)[^)]*\)\s*=>)'
} | grep -v -E '^(docs/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_parameter_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_parameter_hits" >&2
  fail "tracked TypeScript still uses a default or optional parameter; use T | undefined and resolve absence in the body"
fi

# Public declarations have one spelling and module state is constant. Keep the
# refusal probes in Zig, but no tracked handler may retain either form.
removed_module_export_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n --pcre2 -- '^\s*export\s+(?:default|let)\b'
} | grep -v -E '^(docs/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_module_export_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_module_export_hits" >&2
  fail "tracked TypeScript still uses a default or mutable export; use a statically named export function or export const"
fi

# Array and absence types have one spelling. This scans authored TypeScript,
# where every hit is source syntax rather than a Zig host-language return type.
removed_type_spelling_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n --pcre2 -- '(?:\b(?:Array|ReadonlyArray)\s*<|\bvoid\b)'
} | grep -v -E '^(docs/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_type_spelling_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_type_spelling_hits" >&2
  fail "tracked TypeScript still uses Array<T>, ReadonlyArray<T>, or void; use postfix arrays and undefined"
fi

# Statements must name an operation, and match has one catch-all spelling.
# The parser is authoritative; this tracked-source census prevents live examples
# and fixtures from continuing to teach the forms its ZTS001 diagnostics remove.
removed_statement_form_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -U --pcre2 -- '(?m)(?:\bdebugger\s*;|\bwhen\s+_\s*:|^\s*;\s*(?://[^\n]*)?$|;;)'
} | grep -v -E '^(docs/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_statement_form_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_statement_form_hits" >&2
  fail "tracked TypeScript still uses debugger, an empty statement, or when _; remove inert statements and use default:"
fi

# Bindings have one named form. Historical provider recordings remain evidence
# of what models emitted and are deliberately excluded from this live-source
# census rather than rewritten.
removed_declaration_destructuring_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -U --pcre2 -- '(?s)\b(?:const|let|var)\s+(?:\{|\[)'
} | grep -v -E '^(docs/|packages/pi/src/eval/simulator/testdata/empirical/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_declaration_destructuring_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_declaration_destructuring_hits" >&2
  fail "tracked TypeScript still uses declaration destructuring; bind one name and read members or indexed elements explicitly"
fi

# Record construction names every field and keeps fixed record shapes visible.
# Match binding shorthand remains intentional and is not selected by this
# object-expression census. Historical recordings remain immutable evidence.
removed_record_field_hits="$({
  git ls-files -z -- '*.ts' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -U --pcre2 -- '(?s)(?:(?:=|return|\(|,)\s*\{\s*(?:\.\.\.[^,}]+,\s*)?(?:[A-Za-z_$][A-Za-z0-9_$]*\s*,\s*)*[A-Za-z_$][A-Za-z0-9_$]*\s*(?:,|\})|(?:return|Response\.json\(|=>|=)\s*\{(?:(?![{}()]).)*,\s*[A-Za-z_$][A-Za-z0-9_$]*\s*(?:,|\})|\{\s*\[[^]]+\]\s*:)'
} | grep -v -E '^(docs/|packages/pi/src/eval/simulator/testdata/empirical/|tests/corpus/[a-z]+/bad/)' || true)"
rg_scan_ok
if [[ -n "${removed_record_field_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_record_field_hits" >&2
  fail "tracked TypeScript still uses object shorthand or a computed record key; spell fields explicitly or use Dict"
fi

# Expression forms keep absence and conversion branches explicit. This scans
# authored TypeScript only; the parser E2E probes live in Zig and remain the
# authoritative diagnostic check. Historical recordings remain evidence.
removed_expression_form_hits="$({
  git ls-files -z -- '*.ts' '*.tsx' |
    xargs -0 bash -c "$rg_scan_body" rg_scan -n -U --pcre2 -- '(?m)(?:\?\.\s*[\[(]|(?:^|[=(:,;!?{}\[])\s*\+\s*(?:[A-Za-z_$]|\()|(?:\b[A-Za-z_$][A-Za-z0-9_$]*|\)|\])\s+in\s+(?:[A-Za-z_$]|\(|\{|\[))'
} | grep -v -E '^(docs/|packages/pi/src/eval/simulator/testdata/empirical/|tests/corpus/[a-z]+/bad/)' | grep -v -E ':[[:space:]]*(//|\*)' || true)"
rg_scan_ok
if [[ -n "${removed_expression_form_hits//[[:space:]]/}" ]]; then
  printf '%s\n' "$removed_expression_form_hits" >&2
  fail "tracked TypeScript still uses in, unary plus, optional call, or optional computed access; use explicit predicates, conversions, and absence branches"
fi

# ---------------------------------------------------------------------------
# Allowlist row-count claims in the binding instruction files.
#
# AGENTS.md said scripts/unseeded-rules.allow carried "19 rows" with "17 of its
# 19" naming unconstructed codes. The file had one row, and its own header
# recorded that seventeen were removed. Nothing read the prose: this script has
# real floors and never looked at AGENTS.md, so a count in the file that also
# binds other agents could go stale and stay stale.
#
# The rule is narrow on purpose. It does not try to check prose; it checks that
# a sentence naming an allowlist and a row count agrees with that file. Writing
# the count is optional - referring to the file and getting the number wrong is
# not.
# ---------------------------------------------------------------------------
declare -a allowlists=(
  scripts/unseeded-rules.allow
  scripts/proof-swallow.allow
  scripts/module-boundary.allow
)
claim_files=(AGENTS.md CLAUDE.md)
claims_checked=0
for allowlist in "${allowlists[@]}"; do
  [[ -f "$allowlist" ]] || fail "listed allowlist $allowlist does not exist; update this gate"
  rows="$(grep -cvE '^#|^[[:space:]]*$' "$allowlist" || true)"
  base="$(basename "$allowlist")"
  for claim_file in "${claim_files[@]}"; do
    [[ -f "$claim_file" ]] || fail "listed claim file $claim_file does not exist; update this gate"
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      claims_checked=$((claims_checked + 1))
      # Every "<n> rows" / "<n> row" count in a sentence naming this allowlist
      # must equal the real row count.
      while read -r claimed; do
        [[ -n "$claimed" ]] || continue
        if [[ "$claimed" != "$rows" ]]; then
          printf '%s claims %s row(s) for %s, which has %s\n' "$claim_file" "$claimed" "$base" "$rows" >&2
          fail "a row-count claim in $claim_file disagrees with $allowlist"
        fi
      done < <(printf '%s\n' "$line" | grep -oE '[0-9]+ rows?' | grep -oE '^[0-9]+' || true)
    done < <(grep -n "$base" "$claim_file" | grep -E '[0-9]+ rows?' || true)
  done
done
# Floor: the loop above must have looked at something. With no claim sentence
# anywhere it iterates zero times and reports a pass, which is the shape this
# gate exists to refuse.
[[ "$claims_checked" -ge 1 ]] || fail "no allowlist row-count claim found in ${claim_files[*]}; this check ran over nothing - point it at the file that carries the claim"

printf 'docs drift: OK (%s builtin virtual modules, %s allowlist row-count claim(s))\n' "$module_count" "$claims_checked"
