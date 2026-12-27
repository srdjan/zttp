#!/bin/bash
# End-to-end smoke test for the v1 user flow:
#   init -> doctor -> check -> build -> run -> deploy -> run.
# Exits non-zero on first failure, with a one-line diagnostic.
#
# Usage: bash scripts/smoke-v1.sh

set -euo pipefail

ZIG="${ZIG:-zig}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZTTP="${ZTTP:-$REPO_ROOT/zig-out/bin/zttp}"
ZTS="${ZTS:-$REPO_ROOT/zig-out/bin/zts}"
MISSING_CERTIFICATE_FIXTURE="${1:-}"

# The build step passes its fixture writer as the first argument. A direct
# Bash run asks the same build step to run only that writer.
if [ "${2:-}" = "--fixture-only" ]; then
    [ "$#" -eq 4 ] || { printf 'usage: smoke-v1.sh WRITER --fixture-only SOURCE OUTPUT\n' >&2; exit 1; }
    exec "$MISSING_CERTIFICATE_FIXTURE" "$3" "$4"
fi
[ "$#" -le 1 ] || { printf 'usage: bash scripts/smoke-v1.sh\n' >&2; exit 1; }

# Random ports in the ephemeral range; reduces flake when smoke runs concurrently.
BASE_PORT=$((RANDOM % 1000 + 5000))
BUILD_PORT=$((BASE_PORT + 1))
DEPLOY_PORT=$((BASE_PORT + 2))
IMPORTS_PORT=$((BASE_PORT + 3))
GUARD_PORT=$((BASE_PORT + 4))
WATCH_PORT=$((BASE_PORT + 5))
HEADERS_PORT=$((BASE_PORT + 6))
HIDDEN_PORT=$((BASE_PORT + 7))
POLICY_PORT=$((BASE_PORT + 8))
TRACE_PORT=$((BASE_PORT + 9))

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zttp-smoke.XXXXXX")
APP_NAME="smoke-app"
APP_DIR="$TMP_DIR/$APP_NAME"
BROKEN_APP_DIR="$TMP_DIR/broken-app"

cleanup() {
    pkill -f "$APP_DIR/.zttp/build/$APP_NAME" 2>/dev/null || true
    pkill -f "$APP_DIR/.zttp/deploy/$APP_NAME" 2>/dev/null || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

step() { printf '\n[smoke-v1] %s\n' "$*"; }
fail() { printf '\n[smoke-v1] FAIL: %s\n' "$*" >&2; exit 1; }

# Keep successful smoke steps quiet, but preserve the command's diagnostic when
# a normal user-flow build or deploy fails.
run_captured() {
    local failure_message="$1"
    shift
    local output_path="$TMP_DIR/captured-command-output.log"
    local status=0
    "$@" >"$output_path" 2>&1 || status=$?
    if [ "$status" -ne 0 ]; then
        [ ! -s "$output_path" ] || /bin/cat "$output_path" >&2
        fail "$failure_message"
    fi
}

write_missing_certificate_fixture() {
    local source_artifact="$1" output_artifact="$2"
    if [ -n "$MISSING_CERTIFICATE_FIXTURE" ]; then
        "$MISSING_CERTIFICATE_FIXTURE" "$source_artifact" "$output_artifact"
        return
    fi
    (cd "$REPO_ROOT" && "$ZIG" build smoke-v1 -- --fixture-only "$source_artifact" "$output_artifact")
}

# Poll URL until reachable (HTTP 2xx) or attempts exhausted, printing the
# response body to stdout. Returns non-zero on exhaustion so callers can
# chain `|| fail "..."` - bash command substitution does not propagate
# `set -e`, so we cannot rely on an inner `fail` to abort the parent.
# Pass an expected body when waiting for a reload to replace the old response.
# Usage: body=$(wait_for_http URL ATTEMPTS [EXPECTED_BODY]) || fail "..."
wait_for_http() {
    local url="$1" attempts="$2" body
    for _ in $(seq 1 "$attempts"); do
        if body=$(/usr/bin/curl -sf --max-time 2 "$url" 2>/dev/null) && { [ "$#" -eq 2 ] || [ "$body" = "$3" ]; }; then
            printf '%s' "$body"
            return 0
        fi
        sleep 0.2
    done
    return 1
}

# Stop a backgrounded zttp process: kill by PID, sweep stragglers by pattern, wait.
# Usage: stop_bg PID PATTERN
stop_bg() {
    local pid="$1" pattern="$2"
    kill "$pid" 2>/dev/null || true
    pkill -f "$pattern" 2>/dev/null || true
    wait 2>/dev/null || true
}

step "build $ZTTP and zttp-runtime"
(cd "$REPO_ROOT" && $ZIG build) || fail "zig build"
[ -x "$ZTTP" ] || fail "missing $ZTTP after build"

step "diagnostics: successful captures stay quiet and failures explain"
quiet_out=$(run_captured "quiet probe failed" /bin/sh -c 'printf noisy-success-output' 2>&1)
[ -z "$quiet_out" ] || fail "successful captured command leaked output: $quiet_out"
if captured_failure=$(run_captured "diagnostic probe failed" /bin/sh -c 'printf inner-command-diagnostic >&2; exit 23' 2>&1); then
    fail "diagnostic capture probe unexpectedly succeeded"
fi
printf '%s' "$captured_failure" | grep -q "inner-command-diagnostic" || fail "captured failure lost command diagnostic: $captured_failure"
printf '%s' "$captured_failure" | grep -q "diagnostic probe failed" || fail "captured failure lost smoke context: $captured_failure"

step "negative: init rejects path-like project names"
if invalid_out=$(cd "$TMP_DIR" && "$ZTTP" init "../bad-app" 2>&1); then
    fail "init accepted path-like project name"
fi
printf '%s' "$invalid_out" | grep -q "Invalid project name" || fail "init rejection did not explain invalid project name: $invalid_out"

step "negative: build outside a project prints a project diagnostic"
mkdir -p "$TMP_DIR/no-project"
if missing_out=$(cd "$TMP_DIR/no-project" && "$ZTTP" build 2>&1); then
    fail "build succeeded without zttp.json"
fi
printf '%s' "$missing_out" | grep -q "No zttp.json found" || fail "missing-project diagnostic did not mention zttp.json: $missing_out"

step "negative: dev outside a project prints a project diagnostic"
dev_missing_status=0
dev_missing_out=$(cd "$TMP_DIR/no-project" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" dev -p 0 2>&1 </dev/null) || dev_missing_status=$?
[ "$dev_missing_status" -eq 1 ] || fail "dev outside a project exited $dev_missing_status, expected 1: $dev_missing_out"
printf '%s' "$dev_missing_out" | grep -q "No zttp.json found" || fail "dev outside a project did not mention zttp.json: $dev_missing_out"

step "negative: dev rejects a bad serve flag by its own name before it starts serve"
# The handler path does not exist: if the serve child started first, the output
# would be its file error instead of the flag message.
dev_flag_status=0
dev_flag_out=$(cd "$TMP_DIR/no-project" && "$ZTTP" dev -p abc missing-handler.ts 2>&1 </dev/null) || dev_flag_status=$?
[ "$dev_flag_status" -eq 1 ] || fail "dev -p abc exited $dev_flag_status, expected 1: $dev_flag_out"
dev_flag_want='zttp dev: the port must be a whole number from 0 to 65535 (-p, --port). Run `zttp dev --help` for usage.'
[ "$dev_flag_out" = "$dev_flag_want" ] || fail "dev -p abc printed unexpected text: $dev_flag_out"

step "negative: zts and zttp print the same analyzer usage errors, apart from the binary name"
# Arguments: label, binary path, expected exit status, expected output, then the command arguments.
analyzer_error_case() {
    local label="$1" bin="$2" want_status="$3" want_out="$4"
    shift 4
    local got_status=0 got_out
    got_out=$(cd "$TMP_DIR/no-project" && "$bin" "$@" 2>&1 </dev/null) || got_status=$?
    [ "$got_status" -eq "$want_status" ] || fail "$label $* exited $got_status, expected $want_status: $got_out"
    [ "$got_out" = "$want_out" ] || fail "$label $* printed unexpected text: $got_out"
}
analyzer_error_case zts "$ZTS" 1 "No zttp.json found in the current directory or any parent.
Pass a handler path, for example \`zts check src/handler.ts\`." check
analyzer_error_case zttp "$ZTTP" 1 "No zttp.json found in the current directory or any parent.
Pass a handler path, for example \`zttp check src/handler.ts\`." check
analyzer_error_case zts "$ZTS" 1 "zts check: invalid arguments (InvalidArgument). Run \`zts check --help\` for usage." check --no-such-flag
analyzer_error_case zttp "$ZTTP" 1 "zttp check: invalid arguments (InvalidArgument). Run \`zttp check --help\` for usage." check --no-such-flag

step "negative: help for an unknown command is an error"
help_status=0
help_out=$("$ZTTP" help bogus 2>&1 </dev/null) || help_status=$?
[ "$help_status" -eq 1 ] || fail "help bogus exited $help_status, expected 1: $help_out"
help_want="zttp help: unknown command 'bogus'. Run \`zttp help --all\` to list every command."
[ "$help_out" = "$help_want" ] || fail "help bogus printed unexpected text: $help_out"
"$ZTTP" help dev >/dev/null 2>&1 </dev/null || fail "help dev should still succeed"

step "negative: broken handler build fails without emitting an artifact"
(cd "$TMP_DIR" && "$ZTTP" init "broken-app" >/dev/null 2>&1) || fail "init broken-app"
printf 'function handler(req) {\n' > "$BROKEN_APP_DIR/src/handler.ts"
if broken_out=$(cd "$BROKEN_APP_DIR" && "$ZTTP" build 2>&1); then
    fail "build succeeded for syntactically broken handler"
fi
[ ! -e "$BROKEN_APP_DIR/.zttp/build/broken-app" ] || fail "broken handler emitted a build artifact"
printf '%s' "$broken_out" | grep -Eq "Compilation failed|Parse|error" || fail "broken-handler diagnostic was not actionable: $broken_out"

step "init writes agent instructions and a hook that reports a check error to the agent"
(cd "$TMP_DIR" && "$ZTTP" init "agent-app" >/dev/null 2>&1) || fail "init agent-app"
AGENT_APP_DIR="$TMP_DIR/agent-app"
[ "$(cat "$AGENT_APP_DIR/CLAUDE.md")" = "@AGENTS.md" ] || fail "CLAUDE.md does not read AGENTS.md"
grep -qF 'zttp check' "$AGENT_APP_DIR/AGENTS.md" || fail "AGENTS.md does not name zttp check"
hook_command=$(sed -n 's/^ *"command": "\(.*\)"$/\1/p' "$AGENT_APP_DIR/.claude/settings.json" | sed 's/\\"/"/g')
[ -n "$hook_command" ] || fail ".claude/settings.json holds no hook command"
# Runs the hook as Claude Code does, with PATH in $1. Claude Code shows standard error to the agent on exit 2 only.
run_agent_hook() {
    hook_status=0
    hook_err=$(cd "$TMP_DIR" && CLAUDE_PROJECT_DIR="$AGENT_APP_DIR" PATH="$1" /bin/sh -c "$hook_command" 2>&1 >/dev/null </dev/null) || hook_status=$?
}
hook_path="$(dirname "$ZTTP"):$PATH"
run_agent_hook "$hook_path"
[ "$hook_status" -eq 0 ] || fail "the hook exited $hook_status for the starter project, expected 0: $hook_err"
run_agent_hook "/usr/bin:/bin"
[ "$hook_status" -eq 2 ] || fail "the hook exited $hook_status with no zttp on PATH, expected 2: $hook_err"
sed 's/status: 404/statuss: 404/' "$AGENT_APP_DIR/src/handler.ts" > "$TMP_DIR/agent-handler.ts"
cp "$TMP_DIR/agent-handler.ts" "$AGENT_APP_DIR/src/handler.ts"
run_agent_hook "$hook_path"
[ "$hook_status" -eq 2 ] || fail "the hook exited $hook_status for a wrong handler, expected 2: $hook_err"
grep -qF "error[ZTS203]: Response.json does not support the init member 'statuss'" <<<"$hook_err" || fail "the hook did not report the check error: $hook_err"

step "a handler with file imports compiles and serves its response"
mkdir -p "$TMP_DIR/imports-app"
cp "$REPO_ROOT/examples/handler/handler-with-imports.ts" "$REPO_ROOT/examples/handler/utils.ts" "$TMP_DIR/imports-app/"
imports_status=0
imports_out=$(cd "$TMP_DIR/imports-app" && "$ZTTP" compile handler-with-imports.ts -o imports-bin --no-attest 2>&1 </dev/null) || imports_status=$?
[ "$imports_status" -eq 0 ] || fail "compile with file imports exited $imports_status, expected 0: $imports_out"
[ -x "$TMP_DIR/imports-app/imports-bin" ] || fail "compile with file imports wrote no binary: $imports_out"
"$TMP_DIR/imports-app/imports-bin" -p "$IMPORTS_PORT" >/dev/null 2>&1 </dev/null &
imports_pid=$!
imports_body=$(wait_for_http "http://127.0.0.1:$IMPORTS_PORT/" 25) || { stop_bg "$imports_pid" "$TMP_DIR/imports-app/imports-bin"; fail "binary with file imports did not respond on /"; }
stop_bg "$imports_pid" "$TMP_DIR/imports-app/imports-bin"
[ "$imports_body" = '{"message":"Hello, world!"}' ] || fail "binary with file imports served unexpected body: $imports_body"

step "a Response init header is served, asserted by a fixture, and a hidden reserved header answers 500"
mkdir -p "$TMP_DIR/headers-app"
cat > "$TMP_DIR/headers-app/handler.ts" <<'TS'
function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, { headers: { "access-control-allow-origin": "https://app.example.com" } });
}
TS
cat > "$TMP_DIR/headers-app/fixture.jsonl" <<'JSONL'
{"type":"test","name":"sets the header"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"expect","status":200,"headers":{"access-control-allow-origin":"https://app.example.com"}}
JSONL
cat > "$TMP_DIR/headers-app/hidden.ts" <<'TS'
const init = { headers: { a: String(1), "transfer-encoding": "chunked" } };

function send(h: { a: string }): Response {
    return Response.json({ ok: true }, { headers: h });
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return send(init.headers);
}
TS
headers_check_status=0
headers_check_out=$(cd "$TMP_DIR/headers-app" && "$ZTTP" check hidden.ts 2>&1 </dev/null) || headers_check_status=$?
[ "$headers_check_status" -eq 0 ] || fail "check refused the width-subtyped header handler, exit $headers_check_status: $headers_check_out"
printf '{"entry":"handler.ts"}\n' > "$TMP_DIR/headers-app/zttp.json"
test_out=$(cd "$TMP_DIR/headers-app" && "$ZTTP" test fixture.jsonl 2>&1 </dev/null) || fail "test did not pass a fixture that asserts the response header: $test_out"
grep -qF -- "Results: 1 passed, 0 failed" <<<"$test_out" || fail "test did not report the header fixture as passed: $test_out"
: > "$TMP_DIR/headers-app/empty.jsonl"
empty_suite_status=0
empty_suite_out=$(cd "$TMP_DIR/headers-app" && "$ZTTP" test empty.jsonl 2>&1 </dev/null) || empty_suite_status=$?
[ "$empty_suite_status" -eq 2 ] || fail "test of a suite with no test exited $empty_suite_status, expected 2: $empty_suite_out"
grep -qF -- "No tests found in 'empty.jsonl'" <<<"$empty_suite_out" || fail "test did not say that the suite holds no test: $empty_suite_out"
(cd "$TMP_DIR/headers-app" && "$ZTTP" serve handler.ts -p "$HEADERS_PORT" >/dev/null 2>&1 </dev/null) &
headers_pid=$!
wait_for_http "http://127.0.0.1:$HEADERS_PORT/" 25 >/dev/null || { stop_bg "$headers_pid" "serve handler.ts -p $HEADERS_PORT"; fail "serve did not answer for the header handler"; }
headers_response=$(/usr/bin/curl -si --max-time 2 "http://127.0.0.1:$HEADERS_PORT/" </dev/null) || { stop_bg "$headers_pid" "serve handler.ts -p $HEADERS_PORT"; fail "curl failed on the header handler"; }
stop_bg "$headers_pid" "serve handler.ts -p $HEADERS_PORT"
grep -qi '^HTTP/1.1 200' <<<"$headers_response" || fail "the header handler did not answer 200: $headers_response"
grep -qi '^access-control-allow-origin: https://app.example.com' <<<"$headers_response" || fail "the response lacks the init header: $headers_response"
(cd "$TMP_DIR/headers-app" && "$ZTTP" serve hidden.ts -p "$HIDDEN_PORT" >/dev/null 2>&1 </dev/null) &
hidden_pid=$!
hidden_status=""
for _ in $(seq 1 25); do
    hidden_status=$(/usr/bin/curl -s -o /dev/null --max-time 2 -w '%{http_code}' "http://127.0.0.1:$HIDDEN_PORT/" </dev/null 2>/dev/null) || hidden_status=""
    [ -z "$hidden_status" ] || [ "$hidden_status" = 000 ] || break
    sleep 0.2
done
stop_bg "$hidden_pid" "serve hidden.ts -p $HIDDEN_PORT"
[ "$hidden_status" = 500 ] || fail "a reserved header hidden by width subtyping answered ${hidden_status:-nothing}, expected 500"

step "negative: a handler with no capsule answers for its dependency under the default profile"
mkdir -p "$TMP_DIR/default-profile-app"
cat > "$TMP_DIR/default-profile-app/dep.ts" <<'EOF'
let count: number = 0;
export function bump(): number {
  count = count + 1;
  return count;
}
EOF
cat > "$TMP_DIR/default-profile-app/h.ts" <<'EOF'
import { bump } from "./dep.ts";
export function handler(req: Request): Response {
  return Response.text("ok");
}
EOF
default_status=0
default_out=$(cd "$TMP_DIR/default-profile-app" && "$ZTTP" compile h.ts -o default-bin --no-attest 2>&1 </dev/null) || default_status=$?
[ "$default_status" -eq 1 ] || fail "compile of a dependency that breaks the default profile exited $default_status, expected 1: $default_out"
[ ! -e "$TMP_DIR/default-profile-app/default-bin" ] || fail "refused compile of a dependency that breaks the default profile wrote a binary"
grep -qF -- "ZTS500" <<<"$default_out" || fail "compile of a dependency that breaks the default profile named no ZTS500: $default_out"
grep -qF -- "No binary was written." <<<"$default_out" || fail "compile of a dependency that breaks the default profile did not say that no binary exists: $default_out"

step "negative: build refuses a dependency helper whose declared Proof capsule does not hold"
mkdir -p "$TMP_DIR/dep-capsule-app"
cat > "$TMP_DIR/dep-capsule-app/dep.ts" <<'EOF'
export function stamp(): Proof<number, "pure"> {
  return Date.now();
}
EOF
cat > "$TMP_DIR/dep-capsule-app/handler.ts" <<'EOF'
import { stamp } from "./dep.ts";

export function handler(req: Request): Proof<Response, "read_only"> {
  const t = stamp();
  return Response.text(String(t));
}
EOF
cat > "$TMP_DIR/dep-capsule-app/zttp.json" <<'EOF'
{ "entry": "handler.ts", "port": 3000 }
EOF
dep_capsule_status=0
dep_capsule_out=$(cd "$TMP_DIR/dep-capsule-app" && "$ZTTP" build -o "$TMP_DIR/dep-capsule-app/capsule-bin" --no-attest 2>&1 </dev/null) || dep_capsule_status=$?
[ "$dep_capsule_status" -eq 1 ] || fail "build of a dependency helper with a false capsule exited $dep_capsule_status, expected 1: $dep_capsule_out"
grep -qF -- "dep.ts" <<<"$dep_capsule_out" || fail "build of a dependency helper with a false capsule did not name dep.ts: $dep_capsule_out"
[ ! -e "$TMP_DIR/dep-capsule-app/capsule-bin" ] || fail "refused build of a dependency helper with a false capsule wrote a binary"

step "negative: build refuses a read_only helper that calls a module-state writer of another file"
mkdir -p "$TMP_DIR/writer-capsule-app"
cat > "$TMP_DIR/writer-capsule-app/b.ts" <<'EOF'
let count = 0;

export function bump(): number {
  count = count + 1;
  return count;
}
EOF
cat > "$TMP_DIR/writer-capsule-app/handler.ts" <<'EOF'
import { bump } from "./b.ts";

function tally(): Proof<number, "read_only"> {
  return bump();
}

export function handler(req: Request): Proof<Response, "injection_safe"> {
  return Response.text("ok");
}
EOF
cat > "$TMP_DIR/writer-capsule-app/zttp.json" <<'EOF'
{ "entry": "handler.ts", "port": 3000 }
EOF
writer_capsule_status=0
writer_capsule_out=$(cd "$TMP_DIR/writer-capsule-app" && "$ZTTP" build -o "$TMP_DIR/writer-capsule-app/writer-bin" --no-attest 2>&1 </dev/null) || writer_capsule_status=$?
[ "$writer_capsule_status" -eq 1 ] || fail "build of a read_only helper over an imported writer exited $writer_capsule_status, expected 1: $writer_capsule_out"
grep -qF -- "handler.ts" <<<"$writer_capsule_out" || fail "build of a read_only helper over an imported writer did not name handler.ts: $writer_capsule_out"
[ ! -e "$TMP_DIR/writer-capsule-app/writer-bin" ] || fail "refused build of a read_only helper over an imported writer wrote a binary"

step "negative: build and compile refuse a hole in the handler, and check still accepts it"
mkdir -p "$TMP_DIR/hole-app"
cat > "$TMP_DIR/hole-app/handler.ts" <<'EOT'
export function handler(req: Request): Response {
  return hole();
}
EOT
cat > "$TMP_DIR/hole-app/zttp.json" <<'EOT'
{ "entry": "handler.ts", "port": 3000 }
EOT
hole_check_status=0
hole_check_out=$(cd "$TMP_DIR/hole-app" && "$ZTTP" check 2>&1 </dev/null) || hole_check_status=$?
[ "$hole_check_status" -eq 0 ] || fail "check of a handler with a hole exited $hole_check_status, expected 0: $hole_check_out"
hole_status=0
hole_out=$(cd "$TMP_DIR/hole-app" && "$ZTTP" build -o "$TMP_DIR/hole-app/hole-bin" --no-attest 2>&1 </dev/null) || hole_status=$?
[ "$hole_status" -eq 1 ] || fail "build of a handler with a hole exited $hole_status, expected 1: $hole_out"
grep -qF -- "Aborted: the handler holds 1 hole() call. No binary was written." <<<"$hole_out" || fail "build of a handler with a hole did not refuse by name: $hole_out"
grep -qF -- "handler.ts:2:10" <<<"$hole_out" || fail "build of a handler with a hole did not name the site handler.ts:2:10: $hole_out"
[ ! -e "$TMP_DIR/hole-app/hole-bin" ] || fail "refused build of a handler with a hole wrote a binary"
hole_compile_status=0
hole_compile_out=$(cd "$TMP_DIR/hole-app" && "$ZTTP" compile handler.ts -o "$TMP_DIR/hole-app/hole-compile-bin" --no-attest 2>&1 </dev/null) || hole_compile_status=$?
[ "$hole_compile_status" -eq 1 ] || fail "compile of a handler with a hole exited $hole_compile_status, expected 1: $hole_compile_out"
grep -qF -- "handler.ts:2:10" <<<"$hole_compile_out" || fail "compile of a handler with a hole did not name the site: $hole_compile_out"
[ ! -e "$TMP_DIR/hole-app/hole-compile-bin" ] || fail "refused compile of a handler with a hole wrote a binary"

step "negative: build refuses a hole in an imported module, under a narrow capsule, and names its file"
mkdir -p "$TMP_DIR/dep-hole-app"
cat > "$TMP_DIR/dep-hole-app/dep.ts" <<'EOT'
export function greet(name: string): string {
  return hole();
}
EOT
cat > "$TMP_DIR/dep-hole-app/handler.ts" <<'EOT'
import { greet } from "./dep.ts";
export function handler(req: Request): Proof<Response, "injection_safe"> {
  return Response.text(greet("x"));
}
EOT
cat > "$TMP_DIR/dep-hole-app/zttp.json" <<'EOT'
{ "entry": "handler.ts", "port": 3000 }
EOT
dep_hole_check_status=0
dep_hole_check_out=$(cd "$TMP_DIR/dep-hole-app" && "$ZTTP" check 2>&1 </dev/null) || dep_hole_check_status=$?
[ "$dep_hole_check_status" -eq 0 ] || fail "check of a handler that imports a hole exited $dep_hole_check_status, expected 0: $dep_hole_check_out"
dep_hole_status=0
dep_hole_out=$(cd "$TMP_DIR/dep-hole-app" && "$ZTTP" build -o "$TMP_DIR/dep-hole-app/dep-hole-bin" --no-attest 2>&1 </dev/null) || dep_hole_status=$?
[ "$dep_hole_status" -eq 1 ] || fail "build of a handler that imports a hole exited $dep_hole_status, expected 1: $dep_hole_out"
grep -qF -- "Aborted: the handler holds 1 hole() call. No binary was written." <<<"$dep_hole_out" || fail "build of a handler that imports a hole did not refuse by name: $dep_hole_out"
grep -qF -- "dep.ts:2:10" <<<"$dep_hole_out" || fail "build of a handler that imports a hole did not name dep.ts:2:10: $dep_hole_out"
[ ! -e "$TMP_DIR/dep-hole-app/dep-hole-bin" ] || fail "refused build of a handler that imports a hole wrote a binary"

step "a capability read with a computed name in a dependency obeys the project policy"
mkdir -p "$TMP_DIR/guard-app/src"
cat > "$TMP_DIR/guard-app/src/dep.ts" <<'EOF'
import { env } from "zttp:env";
export function read(name: string): string {
  return env(name) ?? "unset";
}
EOF
cat > "$TMP_DIR/guard-app/src/h.ts" <<'EOF'
import { read } from "./dep.ts";
export function handler(req: Request): Proof<Response, "state_isolated"> {
  const name = req.url === "/other" ? "OTHER_KEY" : "ALLOWED_KEY";
  if (read(name) === "unset") {
    return Response.text("missing");
  }
  return Response.text("present");
}
EOF
cat > "$TMP_DIR/guard-app/zttp.json" <<'EOF'
{ "entry": "src/h.ts", "port": 3000, "policy": "policy.json" }
EOF
cat > "$TMP_DIR/guard-app/policy.json" <<'EOF'
{ "env": { "allow": ["ALLOWED_KEY"], "public": ["ALLOWED_KEY"] } }
EOF
guard_status=0
guard_out=$(cd "$TMP_DIR/guard-app" && "$ZTTP" build --no-attest 2>&1 </dev/null) || guard_status=$?
[ "$guard_status" -eq 0 ] || fail "build with a computed capability read in a dependency exited $guard_status, expected 0: $guard_out"
guard_artifact="$TMP_DIR/guard-app/.zttp/build/guard-app"
guard_log="$TMP_DIR/guard-startup.log"
missing_certificate_artifact="$TMP_DIR/guard-app/.zttp/build/guard-app-missing-certificate"
write_missing_certificate_fixture "$guard_artifact" "$missing_certificate_artifact" || fail "could not write the missing-certificate fixture"
ALLOWED_KEY=one OTHER_KEY=two "$guard_artifact" -p "$GUARD_PORT" >"$guard_log" 2>&1 </dev/null &
guard_pid=$!
guard_body=$(wait_for_http "http://127.0.0.1:$GUARD_PORT/" 25) || { stop_bg "$guard_pid" "$guard_artifact"; fail "binary with a dependency guard did not serve"; }
guard_allowed_status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$GUARD_PORT/" </dev/null) ||
    { stop_bg "$guard_pid" "$guard_artifact"; fail "could not read status for an allowed key"; }
guard_denied=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$GUARD_PORT/other" </dev/null) ||
    { stop_bg "$guard_pid" "$guard_artifact"; fail "could not read status for a disallowed key"; }

step "negative: the guarded artifact without its certificate refuses before pool creation"
# The accepted binary holds the port. Check that refusal occurs before the
# second process attempts to bind.
missing_certificate_status=0
missing_certificate_out=$(ALLOWED_KEY=one OTHER_KEY=two perl -e 'alarm 60; exec @ARGV' "$missing_certificate_artifact" -p "$GUARD_PORT" 2>&1 </dev/null) ||
    missing_certificate_status=$?
kill -0 "$guard_pid" 2>/dev/null || fail "the accepted artifact stopped before the refusal check finished"
stop_bg "$guard_pid" "$guard_artifact"

[ "$guard_allowed_status" = '200' ] || fail "a key inside the policy gave status $guard_allowed_status, expected 200"
[ "$guard_body" = 'present' ] || fail "a key inside the policy read as: $guard_body"
[ "$guard_denied" = '500' ] || fail "a key outside the policy gave status $guard_denied, expected 500"
grep -qF -- 'Proof accepted:' "$guard_log" || fail "the guarded artifact did not report proof acceptance: $(/bin/cat "$guard_log")"

[ "$missing_certificate_status" -eq 1 ] || fail "the missing-certificate artifact exited $missing_certificate_status, expected 1: $missing_certificate_out"
grep -qF -- 'activation: proof acceptance failed at decode (missing_required_section); refusing to serve.' <<<"$missing_certificate_out" || fail "the missing-certificate artifact did not report decode/missing_required_section: $missing_certificate_out"
! grep -qF -- 'Pool ready' <<<"$missing_certificate_out" || fail "the missing-certificate artifact created a handler pool: $missing_certificate_out"
! grep -qF -- 'Server listening' <<<"$missing_certificate_out" || fail "the missing-certificate artifact started listening: $missing_certificate_out"

step "serve, reload, and test run a computed capability that the project policy covers"
mkdir -p "$TMP_DIR/guard-app/tests"
cat > "$TMP_DIR/guard-app/tests/handler.test.jsonl" <<'EOF'
{"type":"test","name":"a policy covers the computed name"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"io","seq":0,"module":"env","fn":"env","args":["ALLOWED_KEY"],"result":"one"}
{"type":"expect","status":200,"body":"present"}
EOF
(cd "$TMP_DIR/guard-app" && run_captured "zttp test ignored the project policy in a dependency" "$ZTTP" test)
(
    cd "$TMP_DIR/guard-app"
    ALLOWED_KEY=one OTHER_KEY=two "$ZTTP" serve --watch --port "$POLICY_PORT" >serve.log 2>&1 </dev/null &
    policy_pid=$!
    trap 'kill "$policy_pid" 2>/dev/null || true; wait "$policy_pid" 2>/dev/null || true' EXIT
    policy_url="http://127.0.0.1:$POLICY_PORT"
    wait_for_http "$policy_url/" 50 present >/dev/null || { cat serve.log >&2; fail "serve ignored the project policy in a dependency"; }
    denied=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "$policy_url/other" </dev/null) || fail "could not read the status of a name outside the policy"
    [ "$denied" = 500 ] || fail "serve answered $denied for a name outside the policy, expected 500"
    sed 's/"present"/"reloaded"/' src/h.ts > h.new && mv h.new src/h.ts
    wait_for_http "$policy_url/" 50 reloaded >/dev/null || { cat serve.log >&2; fail "a reload ignored the project policy"; }
)
mkdir -p "$TMP_DIR/policy-app/tests"
cat > "$TMP_DIR/policy-app/handler.ts" <<'EOF'
import { fetch } from "zttp:fetch";
function handler(req: Request): Proof<Response, "state_isolated"> {
  const url = req.method === "POST" ? "https://a.example.com/x" : "https://b.example.com/x";
  const reply = fetch(url);
  return Response.json({ status: reply.status });
}
EOF
cat > "$TMP_DIR/policy-app/tests/handler.test.jsonl" <<'EOF'
{"type":"test","name":"a policy covers the computed URL"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"io","seq":0,"module":"fetch","fn":"fetch","args":["https://b.example.com/x"],"result":{"status":204,"ok":true,"headers":{},"body":""}}
{"type":"expect","status":200,"body":"{\"status\":204}"}
EOF
cat > "$TMP_DIR/policy-app/policy.json" <<'EOF'
{ "egress": { "allow_endpoints": ["https://a.example.com:443", "https://b.example.com:443"], "allow_address_scopes": ["public"] } }
EOF
printf '{ "entry": "handler.ts" }\n' > "$TMP_DIR/policy-app/zttp.json"
policy_status=0
policy_out=$(cd "$TMP_DIR/policy-app" && "$ZTTP" test 2>&1 </dev/null) || policy_status=$?
[ "$policy_status" -eq 1 ] || fail "test of a computed URL with no policy exited $policy_status, expected 1: $policy_out"
grep -qF -- 'ZTS602' <<<"$policy_out" || fail "test of a computed URL with no policy did not print ZTS602: $policy_out"
printf '{ "entry": "handler.ts", "policy": "policy.json" }\n' > "$TMP_DIR/policy-app/zttp.json"
(cd "$TMP_DIR/policy-app" && run_captured "zttp test ignored the project policy in the entry file" "$ZTTP" test)

step "negative: a refused artifact names the property and the line that clears it"
mkdir -p "$TMP_DIR/unknown-origin-app"
cat > "$TMP_DIR/unknown-origin-app/h.ts" <<'TS'
import { cacheGet } from "zttp:cache";

function handler(req: Request): Proof<Response, "state_isolated"> {
  const hit = cacheGet("ns", "k");
  return Response.text(hit ?? "none");
}
TS
cat > "$TMP_DIR/unknown-origin-app/dep.ts" <<'TS'
import { cacheGet } from "zttp:cache";
import { logInfo } from "zttp:log";

export function warm(key: string): Effects<string, "clock" | "stderr" | "policy_check"> {
  logInfo(cacheGet("ns", key) ?? "miss", {});
  return key;
}
TS
cat > "$TMP_DIR/unknown-origin-app/imports.ts" <<'TS'
import { warm } from "./dep.ts";

function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.text(warm("k"));
}
TS
origin_case() {
  origin_entry="$1"
  origin_place="$2"
  origin_status=0
  origin_out=$(cd "$TMP_DIR/unknown-origin-app" && "$ZTTP" compile "$origin_entry" -o origin-bin --no-attest 2>&1 </dev/null) || origin_status=$?
  [ "$origin_status" -eq 1 ] || fail "compile of $origin_entry exited $origin_status, expected 1: $origin_out"
  [ ! -e "$TMP_DIR/unknown-origin-app/origin-bin" ] || fail "refused compile of $origin_entry wrote a binary"
  origin_want="Build refused: production acceptance requires no_secret_leakage, which this handler does not establish ($origin_place: data of unknown origin, such as a cache or SQL read); the artifact would refuse to serve."
  grep -qxF -- "$origin_want" <<<"$origin_out" || fail "compile of $origin_entry did not print '$origin_want': $origin_out"
}
origin_case h.ts "line 5"
origin_case imports.ts "dep.ts:5"

step "negative: two modules that bind one top-level name are refused by compile and serve"
mkdir -p "$TMP_DIR/shared-name-app"
cat > "$TMP_DIR/shared-name-app/a.ts" <<'TS'
function label(): string { return "a"; }
export function fromA(): string { return label(); }
TS
cat > "$TMP_DIR/shared-name-app/b.ts" <<'TS'
function label(): string { return "b"; }
export function fromB(): string { return label(); }
TS
cat > "$TMP_DIR/shared-name-app/h.ts" <<'TS'
import { fromA } from "./a.ts";
import { fromB } from "./b.ts";
export function handler(req: Request): Response {
  return Response.text([fromA(), fromB()].join(""));
}
TS
shared_want="Top-level name 'label' is bound in both 'a.ts' and 'b.ts'. Modules share one namespace, so rename one binding."
shared_compile_status=0
shared_compile_out=$(cd "$TMP_DIR/shared-name-app" && "$ZTTP" compile h.ts -o shared-bin --no-attest 2>&1 </dev/null) || shared_compile_status=$?
[ "$shared_compile_status" -eq 1 ] || fail "compile with a shared top-level name exited $shared_compile_status, expected 1: $shared_compile_out"
[ ! -e "$TMP_DIR/shared-name-app/shared-bin" ] || fail "refused compile with a shared top-level name wrote a binary"
grep -qxF -- "$shared_want" <<<"$shared_compile_out" || fail "compile did not name the shared top-level name: $shared_compile_out"
shared_serve_status=0
shared_serve_out=$(cd "$TMP_DIR/shared-name-app" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve h.ts -p 0 2>&1 </dev/null) || shared_serve_status=$?
[ "$shared_serve_status" -eq 1 ] || fail "serve with a shared top-level name exited $shared_serve_status, expected 1: $shared_serve_out"
shared_serve_want="a.ts: ZTS063 $shared_want"
grep -qxF -- "$shared_serve_want" <<<"$shared_serve_out" || fail "serve did not print the line that check prints for the shared top-level name: $shared_serve_out"

step "negative: a defect in a dependency is refused by compile for each check"
mkdir -p "$TMP_DIR/dep-check-app"
cat > "$TMP_DIR/dep-check-app/h.ts" <<'TS'
import { value } from "./dep.ts";
export function handler(req: Request): Response {
  return Response.text(String(value()));
}
TS
dep_check_case() {
  dep_name="$1"
  dep_want="$2"
  dep_status=0
  dep_out=$(cd "$TMP_DIR/dep-check-app" && "$ZTTP" compile h.ts -o "dep-bin-$dep_name" --no-attest 2>&1 </dev/null) || dep_status=$?
  [ "$dep_status" -eq 1 ] || fail "compile with a $dep_name defect in a dependency exited $dep_status, expected 1: $dep_out"
  [ ! -e "$TMP_DIR/dep-check-app/dep-bin-$dep_name" ] || fail "refused compile with a $dep_name defect in a dependency wrote a binary"
  grep -qF -- "$dep_want" <<<"$dep_out" || fail "compile with a $dep_name defect in a dependency did not print '$dep_want': $dep_out"
}
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
export function value(): number {
  if (5) { return 1; }
  return 2;
}
TS
dep_check_case boolean "error[ZTS100]: boolean context requires a value of type boolean"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
export function value(): number {
  const wrong: number = "wrong";
  return wrong;
}
TS
dep_check_case type "type error[ZTS200]: type '\"wrong\"' is not assignable to type 'number'"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
export function value() {
  return 1;
}
TS
dep_check_case strict "strict error[ZTS601]: strict ZigTS requires explicit function parameter and return types"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
export function value(): number {
  let n = 1;
  return n;
}
TS
dep_check_case canonical "strict error[ZTS604]: let binding is never reassigned"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
import { jwtVerify } from "zttp:auth";
export function value(): string {
  const result = jwtVerify("token", "secret");
  return String(result.value);
}
TS
dep_check_case verifier "verify error[ZTS303]: result.value accessed without checking result.ok first"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
import { definitelyMissing } from "zttp:sql";
export function value(): number {
  return 1;
}
TS
dep_check_case virtual-import "import error: module 'zttp:sql' does not export 'definitelyMissing'"
cat > "$TMP_DIR/dep-check-app/dep.ts" <<'TS'
assert 1 === 1;
export function value(): number {
  return 1;
}
TS
dep_check_case top-level-assert "error at 1:1: a top-level statement must be a declaration, or a registration call with literal arguments; move the statement into a function"

step "negative: a string imported from a file is refused where a Response is declared"
mkdir -p "$TMP_DIR/import-type-app"
cat > "$TMP_DIR/import-type-app/h.ts" <<'TS'
import { greet } from "./dep.ts";
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return greet();
}
TS
cat > "$TMP_DIR/import-type-app/dep.ts" <<'TS'
export function greet(): string {
  return "x";
}
TS
import_type_status=0
import_type_out=$(cd "$TMP_DIR/import-type-app" && "$ZTTP" compile h.ts -o import-type-bin --no-attest 2>&1 </dev/null) || import_type_status=$?
[ "$import_type_status" -eq 1 ] || fail "compile of a string imported from a file exited $import_type_status, expected 1: $import_type_out"
[ ! -e "$TMP_DIR/import-type-app/import-type-bin" ] || fail "refused compile of a string imported from a file wrote a binary"
grep -qF -- "type error[ZTS204]: return type does not match declared return type" <<<"$import_type_out" || fail "compile of a string imported from a file did not print the ZTS204 diagnostic: $import_type_out"
cat > "$TMP_DIR/import-type-app/dep.ts" <<'TS'
export function greet(): Response {
  return Response.text("x");
}
TS
import_type_ok_status=0
import_type_ok_out=$(cd "$TMP_DIR/import-type-app" && "$ZTTP" compile h.ts -o import-type-bin --no-attest 2>&1 </dev/null) || import_type_ok_status=$?
[ "$import_type_ok_status" -eq 0 ] || fail "compile of a Response imported from a file exited $import_type_ok_status, expected 0: $import_type_ok_out"
[ -x "$TMP_DIR/import-type-app/import-type-bin" ] || fail "compile of a Response imported from a file wrote no binary: $import_type_ok_out"
if grep -qF -- "ZTS204" <<<"$import_type_ok_out"; then fail "compile of a Response imported from a file printed a type error: $import_type_ok_out"; fi
cat > "$TMP_DIR/import-type-app/dep.ts" <<'TS'
export function pick<T>(value: T): T {
  return value;
}
TS
cat > "$TMP_DIR/import-type-app/h.ts" <<'TS'
import { pick } from "./dep.ts";
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.text(String(pick(1)));
}
TS
import_untyped_want="h.ts: import 'pick' has no type that can cross modules. Export a non-generic function or a value with a declared type."
import_untyped_status=0
import_untyped_out=$(cd "$TMP_DIR/import-type-app" && "$ZTTP" compile h.ts -o import-untyped-bin --no-attest 2>&1 </dev/null) || import_untyped_status=$?
[ "$import_untyped_status" -eq 1 ] || fail "compile of a generic function imported from a file exited $import_untyped_status, expected 1: $import_untyped_out"
[ ! -e "$TMP_DIR/import-type-app/import-untyped-bin" ] || fail "refused compile of a generic function imported from a file wrote a binary"
grep -qF -- "$import_untyped_want" <<<"$import_untyped_out" || fail "compile of a generic function imported from a file did not print '$import_untyped_want': $import_untyped_out"

step "negative: a helper mutation stops a capsule that demands state_isolated or deterministic, and not one that demands neither"
mkdir -p "$TMP_DIR/helper-state-app"
cat > "$TMP_DIR/helper-state-app/demanded.ts" <<'TS'
let count = 0;
function bump(): number {
  count = count + 1;
  return count;
}
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.text(String(bump()));
}
TS
cat > "$TMP_DIR/helper-state-app/counted.ts" <<'TS'
let count = 0;
function bump(): number {
  count = count + 1;
  return count;
}
export function handler(req: Request): Proof<Response, "deterministic"> {
  return Response.text(String(bump()));
}
TS
cat > "$TMP_DIR/helper-state-app/narrow.ts" <<'TS'
let count = 0;
function bump(): number {
  count = count + 1;
  return count;
}
export function handler(req: Request): Proof<Response, "injection_safe"> {
  return Response.text(String(bump()));
}
TS
helper_status=0
helper_out=$(cd "$TMP_DIR/helper-state-app" && "$ZTTP" compile demanded.ts -o demanded-bin --no-attest 2>&1 </dev/null) || helper_status=$?
[ "$helper_status" -eq 1 ] || fail "compile of a demanded state_isolated with a mutating helper exited $helper_status, expected 1: $helper_out"
[ ! -e "$TMP_DIR/helper-state-app/demanded-bin" ] || fail "refused compile of a demanded state_isolated wrote a binary"
helper_status=0
helper_out=$(cd "$TMP_DIR/helper-state-app" && "$ZTTP" compile counted.ts -o counted-bin --no-attest 2>&1 </dev/null) || helper_status=$?
[ "$helper_status" -eq 1 ] || fail "compile of a deterministic capsule over a mutating helper exited $helper_status, expected 1: $helper_out"
grep -qF -- "ZTS500" <<<"$helper_out" || fail "refused compile of a deterministic capsule over a mutating helper did not name ZTS500: $helper_out"
[ ! -e "$TMP_DIR/helper-state-app/counted-bin" ] || fail "refused compile of a deterministic capsule wrote a binary"
helper_status=0
helper_out=$(cd "$TMP_DIR/helper-state-app" && "$ZTTP" compile narrow.ts -o narrow-bin --no-attest 2>&1 </dev/null) || helper_status=$?
[ "$helper_status" -eq 0 ] || fail "compile of a capsule without state_isolated exited $helper_status, expected 0: $helper_out"
[ -x "$TMP_DIR/helper-state-app/narrow-bin" ] || fail "compile of a capsule without state_isolated wrote no binary"

step "a write that only the flow evaluator finds prints a ZTS310 warning at its line in the file that holds it"
mkdir -p "$TMP_DIR/flow-write-app"
cat > "$TMP_DIR/flow-write-app/value.ts" <<'TS'
export function value(): number {
  return 1;
}
TS
cat > "$TMP_DIR/flow-write-app/entry.ts" <<'TS'
import { value } from "./value.ts";
const seen: number[] = [];
function pick(): number[] {
  return seen;
}
export function handler(req: Request): Proof<Response, "result_safe"> {
  const alias = pick();
  alias.push(1);
  return Response.text(String(value()));
}
TS
cat > "$TMP_DIR/flow-write-app/writer.ts" <<'TS'
const seen: number[] = [];
function addTo(xs: number[]): undefined {
  xs.push(1);
  return undefined;
}
export function record(): undefined {
  addTo(seen);
  return undefined;
}
TS
cat > "$TMP_DIR/flow-write-app/dependency-entry.ts" <<'TS'
import { record } from "./writer.ts";
export function handler(req: Request): Proof<Response, "result_safe"> {
  record();
  return Response.text("ok");
}
TS
flow_status=0
flow_out=$(cd "$TMP_DIR/flow-write-app" && "$ZTTP" compile entry.ts -o entry-bin --no-attest 2>&1 </dev/null) || flow_status=$?
[ "$flow_status" -eq 0 ] || fail "compile with a flow-only write in the entry exited $flow_status, expected 0: $flow_out"
grep -qF -- "ZTS310" <<<"$flow_out" || fail "compile with a flow-only write in the entry named no ZTS310: $flow_out"
grep -qF -- "--> entry.ts:8:13" <<<"$flow_out" || fail "compile with a flow-only write in the entry did not point at entry.ts:8:13: $flow_out"
flow_status=0
flow_out=$(cd "$TMP_DIR/flow-write-app" && "$ZTTP" compile dependency-entry.ts -o dependency-bin --no-attest 2>&1 </dev/null) || flow_status=$?
[ "$flow_status" -eq 0 ] || fail "compile with a flow-only write in a dependency exited $flow_status, expected 0: $flow_out"
grep -qF -- "ZTS310" <<<"$flow_out" || fail "compile with a flow-only write in a dependency named no ZTS310: $flow_out"
grep -qF -- "--> writer.ts:3:10" <<<"$flow_out" || fail "compile with a flow-only write in a dependency did not point at writer.ts:3:10: $flow_out"

step "negative: test prints each error that its summary counts"
cat > "$BROKEN_APP_DIR/src/handler.ts" <<'TS'
import { env } from "zttp:env";
type RO<T> = Proof<T, "read_only">;
function handler(req: Request): RO<Response> {
  return Response.json({ v: env("API_TOKEN") ?? "" });
}
TS
leak_status=0
leak_out=$(cd "$BROKEN_APP_DIR" && "$ZTTP" test 2>&1 </dev/null) || leak_status=$?
[ "$leak_status" -ne 0 ] || fail "test succeeded for a handler that leaks a secret"
printf '%s' "$leak_out" | grep -q "ZTS400" || fail "test counted a flow error and did not print it: $leak_out"

step "negative: serve refuses each source that check refuses, and serves the source without the fault"
SERVE_RULE_DIR="$TMP_DIR/serve-rule-app"
mkdir -p "$SERVE_RULE_DIR"
# serve_rule_case ROW CODE FAULT CONTROL BODY: FAULT and CONTROL are versions of
# `pick` that differ by one edit. The fault exits 1 with CODE before pool creation.
# The control returns BODY with HTTP 200.
serve_rule_case() {
  local row="$1" code="$2" fault="$3" control="$4" body="$5" variant helper out rc args
  local imported_entry='import { pick } from "./dep.ts";
export function handler(req: Request): Proof<Response, "state_isolated"> { return Response.text(String(pick(1))); }'
  cat > "$SERVE_RULE_DIR/fixture.jsonl" <<'JSONL'
{"type":"test","name":"serves"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
JSONL
  printf '{"type":"expect","status":200,"body":"%s"}\n' "$body" >> "$SERVE_RULE_DIR/fixture.jsonl"
  for variant in fault control; do
    if [ "$variant" = fault ]; then helper="$fault"; else helper="$control"; fi
    rm -f "$SERVE_RULE_DIR/h.ts" "$SERVE_RULE_DIR/dep.ts"
    case "$row" in
      file)
        printf '%s\nexport function handler(req: Request): Proof<Response, "state_isolated"> { return Response.text(String(pick(1))); }\n' "$helper" > "$SERVE_RULE_DIR/h.ts"
        args=(h.ts) ;;
      import|eval-import)
        printf 'export %s\n' "$helper" > "$SERVE_RULE_DIR/dep.ts"
        if [ "$row" = import ]; then
          printf '%s\n' "$imported_entry" > "$SERVE_RULE_DIR/h.ts"
          args=(h.ts)
        else
          args=(-e "$imported_entry")
        fi ;;
      eval)
        args=(-e "$helper function handler(req: Request): Proof<Response, \"state_isolated\"> { return Response.text(String(pick(1))); }") ;;
    esac
    rc=0
    out=$(cd "$SERVE_RULE_DIR" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve "${args[@]}" --test fixture.jsonl 2>&1 </dev/null) || rc=$?
    if [ "$variant" = fault ]; then
      [ "$rc" -eq 1 ] || fail "serve $row $code exited $rc, expected 1: $out"
      grep -qF -- "$code" <<<"$out" || fail "serve $row did not print $code: $out"
      if [ "$row" = eval-import ]; then
        grep -qF -- 'dep.ts' <<<"$out" || fail "inline import refusal did not name its dependency: $out"
      fi
      ! grep -qF -- "Pool ready" <<<"$out" || fail "serve $row $code built a pool: $out"
    else
      [ "$rc" -eq 0 ] || fail "serve $row control for $code exited $rc, expected 0: $out"
      grep -qF -- "Results: 1 passed, 0 failed" <<<"$out" || fail "serve $row control for $code did not pass its fixture: $out"
    fi
  done
}
for serve_rule_row in file import eval eval-import; do
  serve_rule_case "$serve_rule_row" ZTS601 \
    'function pick(n) { return n; }' \
    'function pick(n: number): number { return n; }' 1
  serve_rule_case "$serve_rule_row" ZTS613 \
    'function pick(n: number): number { let x: number = n; x += 1; return x; }' \
    'function pick(n: number): number { let x: number = n; x = x + 1; return x; }' 2
  serve_rule_case "$serve_rule_row" ZTS629 \
    'function pick(n: number): number { console.log("a"); return n; }' \
    'function pick(n: number): number { String("a"); return n; }' 1
done

step "zttp test warns about a stub that has other arguments, and the test still passes"
mkdir -p "$TMP_DIR/stub-args-app/src"
cat > "$TMP_DIR/stub-args-app/src/handler.ts" <<'TS'
import { env } from "zttp:env";
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.text("ok", { status: env("REGION") === "eu" ? 200 : 500 });
}
TS
cat > "$TMP_DIR/stub-args-app/fixture.jsonl" <<'JSONL'
{"type":"test","name":"region"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"io","seq":0,"module":"env","fn":"env","args":["ZONE"],"result":"eu"}
{"type":"expect","status":200}
JSONL
printf '{"entry":"src/handler.ts"}\n' > "$TMP_DIR/stub-args-app/zttp.json"
rc=0
out=$(cd "$TMP_DIR/stub-args-app" && "$ZTTP" test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 0 ] || fail "zttp test with a stub for other arguments exited $rc, expected 0: $out"
grep -qF -- '        warning: the handler called env.env with ["REGION"], but the stub has ["ZONE"]' <<<"$out" || fail "zttp test did not warn about the stub: $out"
grep -qF -- "Results: 1 passed, 0 failed, 0 unchecked, 1 total" <<<"$out" || fail "the stub warning changed the test result: $out"

step "a trace of Dict and Result values replays as identical"
mkdir -p "$TMP_DIR/trace-app"
cat > "$TMP_DIR/trace-app/handler.ts" <<'TS'
import { jwtVerify } from "zttp:auth";
import { dictGet } from "zttp:collections";
import { parseJson } from "zttp:json";
import { rateCheck } from "zttp:ratelimit";
import { mapResult } from "zttp:result";

export function handler(req: Request): Proof<Response, "state_isolated"> {
  const body = parseJson("{\"name\":\"ann\"}");
  if (!body.ok) { return Response.text("bad body", { status: 400 }); }
  const record = body.value;
  if (!isDict(record)) { return Response.text("not a record", { status: 400 }); }
  const name = dictGet(record, "name");
  if (typeof name !== "string") { return Response.text("no name", { status: 400 }); }
  const claims = jwtVerify("not-a-token", "secret", "HS256");
  if (claims.ok) { return Response.text("accepted", { status: 500 }); }
  const limit = mapResult(rateCheck("k", 5, 60), (n) => n);
  if (!limit.ok) { return Response.text("limited", { status: 429 }); }
  return Response.json({ name: name, limit: limit.value });
}
TS
(cd "$TMP_DIR/trace-app" && "$ZTTP" serve handler.ts -p "$TRACE_PORT" --trace trace.jsonl >/dev/null 2>&1 </dev/null) &
trace_pid=$!
wait_for_http "http://127.0.0.1:$TRACE_PORT/" 25 >/dev/null || { stop_bg "$trace_pid" "serve handler.ts -p $TRACE_PORT"; fail "serve --trace did not answer 200"; }
stop_bg "$trace_pid" "serve handler.ts -p $TRACE_PORT"
rc=0
out=$(cd "$TMP_DIR/trace-app" && "$ZTTP" serve handler.ts --replay trace.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 0 ] || fail "the replay of a trace with Dict and Result values exited $rc, expected 0: $out"
grep -qF -- "1/1 identical" <<<"$out" || fail "the replay was not identical: $out"

step "negative: requiredProperties that the handler does not prove refuse check and serve"
mkdir -p "$TMP_DIR/required-props-app/src"
cat > "$TMP_DIR/required-props-app/src/handler.ts" <<'TS'
import { uuid } from "zttp:id";
export function handler(req: Request): Proof<Response, "state_isolated"> { return Response.text(uuid()); }
TS
cat > "$TMP_DIR/required-props-app/fixture.jsonl" <<'JSONL'
{"type":"test","name":"serves"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"expect","status":200}
JSONL
printf '{"entry":"src/handler.ts"}\n' > "$TMP_DIR/required-props-app/zttp.json"
rc=0
out=$(cd "$TMP_DIR/required-props-app" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve --test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 0 ] || fail "serve without requiredProperties exited $rc, expected 0: $out"
printf '{"entry":"src/handler.ts","requiredProperties":["deterministic"]}\n' > "$TMP_DIR/required-props-app/zttp.json"
rc=0
out=$(cd "$TMP_DIR/required-props-app" && "$ZTTP" check 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "check with an unproven required property exited $rc, expected 1: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "check did not name the unproven property: $out"
rc=0
out=$(cd "$TMP_DIR/required-props-app" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve --test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "serve with an unproven required property exited $rc, expected 1: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "serve did not name the unproven property: $out"
! grep -qF -- "Pool ready" <<<"$out" || fail "serve with an unproven required property built a pool: $out"
rc=0
out=$(cd "$TMP_DIR/required-props-app" && "$ZTTP" doctor 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "doctor with an unproven required property exited $rc, expected 1: $out"
grep -qF -- "ZTS000 (error)" <<<"$out" || fail "doctor did not print the ZTS000 line: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "doctor did not name the unproven property: $out"
grep -qF -- "help: satisfy each property listed in zttp.json requiredProperties, or update requiredProperties" <<<"$out" || fail "doctor did not print the requiredProperties help: $out"
! grep -qF -- "Doctor: OK" <<<"$out" || fail "doctor with an unproven required property reported OK: $out"
rc=0
out=$(cd "$TMP_DIR/required-props-app" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "test with an unproven required property exited $rc, expected 1: $out"
grep -qF -- "ZTS000 (error)" <<<"$out" || fail "test did not print the ZTS000 line: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "test did not name the unproven property: $out"
grep -qF -- "help: satisfy each property listed in zttp.json requiredProperties, or update requiredProperties" <<<"$out" || fail "test did not print the requiredProperties help: $out"
! grep -qF -- "Results:" <<<"$out" || fail "test with an unproven required property ran its fixtures: $out"

cat > "$TMP_DIR/required-props-app/src/id.ts" <<'TS'
import { uuid } from "zttp:id";
export function makeId(): string { return uuid(); }
TS
inline_required='import { makeId } from "./src/id.ts";
function handler(req: Request): Proof<Response, "state_isolated"> { return Response.text(makeId()); }'
rc=0
out=$(cd "$TMP_DIR/required-props-app" && perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve -e "$inline_required" --test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "inline import with an unproven required property exited $rc, expected 1: $out"
grep -qF -- '<eval>:2:' <<<"$out" || fail "inline property refusal did not name the entry: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "inline import did not name the unproven property: $out"
! grep -qF -- "Pool ready" <<<"$out" || fail "inline import with an unproven required property built a pool: $out"

step "implicit serve, dev, and reload use the project that selected the entry"
CONTEXT_DIR="$TMP_DIR/required-props-app"
mkdir -p "$CONTEXT_DIR/work"
printf '{"entry":"handler.ts","requiredProperties":["deterministic"]}\n' > "$CONTEXT_DIR/src/zttp.json"
printf '{"entry":"src/handler.ts"}\n' > "$CONTEXT_DIR/zttp.json"
cat > "$CONTEXT_DIR/src/handler.ts" <<'TS'
import { uuid } from "zttp:id";
export function handler(req: Request): Proof<Response, "state_isolated"> {
  if (uuid() === "") { return Response.text("empty"); }
  return Response.text("before");
}
TS
cat > "$CONTEXT_DIR/fixture.jsonl" <<'JSONL'
{"type":"test","name":"serves project entry"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
{"type":"expect","status":200,"body":"before"}
JSONL
(cd "$CONTEXT_DIR" && run_captured "implicit check refused the root entry" "$ZTTP" check)
(cd "$CONTEXT_DIR" && run_captured "implicit serve did not serve the root entry" "$ZTTP" serve --test fixture.jsonl)
(cd "$CONTEXT_DIR/work" && run_captured "implicit dev did not serve the root entry from a subdirectory" "$ZTTP" dev --test ../fixture.jsonl)
rc=0
out=$(cd "$CONTEXT_DIR" && "$ZTTP" serve src/handler.ts --test fixture.jsonl 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "explicit serve ignored the nested manifest: $out"
grep -qF -- "requires properties that the handler does not prove: deterministic" <<<"$out" || fail "explicit serve did not name the nested required property: $out"
cp "$CONTEXT_DIR/src/handler.ts" "$CONTEXT_DIR/work/handler.ts"
(cd "$CONTEXT_DIR" && run_captured "serve did not use the project of its last handler path" "$ZTTP" serve src/handler.ts work/handler.ts --test fixture.jsonl)
(
    cd "$CONTEXT_DIR"
    "$ZTTP" serve --watch --port "$WATCH_PORT" >reload.log 2>&1 </dev/null &
    watch_pid=$!
    trap 'kill "$watch_pid" 2>/dev/null || true; wait "$watch_pid" 2>/dev/null || true' EXIT
    watch_url="http://127.0.0.1:$WATCH_PORT/"
    wait_for_http "$watch_url" 50 before >/dev/null || { cat reload.log >&2; fail "watch did not serve the root entry"; }
    sed 's/"before"/"after" ?? "unused"/' src/handler.ts > replacement.ts
    mv replacement.ts src/handler.ts
    wait_for_http "$watch_url" 50 after >/dev/null || { cat reload.log >&2; fail "watch did not reload the root entry"; }
    watch_status=$(/usr/bin/curl -s --max-time 2 -o /dev/null -w '%{http_code}' "$watch_url")
    [ "$watch_status" = 200 ] || fail "watch returned HTTP $watch_status after reload, expected 200"
    [ "$(grep -cF 'ZTS103' reload.log)" -eq 1 ] || { cat reload.log >&2; fail "watch did not report the new warning once"; }
    grep -qF 'warning[ZTS103]' reload.log || { cat reload.log >&2; fail "watch did not label the new warning"; }
    ! grep -qF 'error: warning[ZTS103]' reload.log || { cat reload.log >&2; fail "watch logged its warning as an error"; }
)

step "serve uses manifest-relative SQLite and lets the command line override it"
SQL_DIR="$TMP_DIR/sql-context"
mkdir -p "$SQL_DIR/app"
printf '{"entry":"handler.ts","sqlite":"schema.sql"}\n' > "$SQL_DIR/app/zttp.json"
printf 'CREATE TABLE sample (name TEXT NOT NULL);\n' > "$SQL_DIR/app/schema.sql"
cp "$SQL_DIR/app/schema.sql" "$SQL_DIR/override.sql"
cat > "$SQL_DIR/app/handler.ts" <<'TS'
import { sql } from "zttp:sql";
sql("list", "SELECT name FROM sample");
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.text("before");
}
TS
(cd "$SQL_DIR" && run_captured "serve did not resolve SQLite relative to the manifest" "$ZTTP" serve app/handler.ts --test "$CONTEXT_DIR/fixture.jsonl")
printf 'CREATE TABLE alternate (value INTEGER NOT NULL);\n' > "$SQL_DIR/app/schema.sql"
(cd "$SQL_DIR" && run_captured "serve did not use the explicit SQLite path" "$ZTTP" serve app/handler.ts --sqlite override.sql --test "$CONTEXT_DIR/fixture.jsonl")

step "serve prints each nonblocking source diagnostic once"
DIAGNOSTIC_DIR="$TMP_DIR/serve-diags"
mkdir -p "$DIAGNOSTIC_DIR"
serve_diagnostic_case() {
    local fixture="$1" kind="$2" code="$3" body="$4" rc=0 out
    cp "$REPO_ROOT/tests/corpus/check/bad/$fixture.ts" "$DIAGNOSTIC_DIR/handler.ts"
    cat > "$DIAGNOSTIC_DIR/fixture.jsonl" <<'JSONL'
{"type":"test","name":"accepts a handler with a nonblocking diagnostic"}
{"type":"request","method":"GET","url":"/","headers":{},"body":null}
JSONL
    printf '{"type":"expect","status":200,"body":"%s"}\n' "$body" >> "$DIAGNOSTIC_DIR/fixture.jsonl"
    out=$(cd "$DIAGNOSTIC_DIR" && "$ZTTP" serve handler.ts --test fixture.jsonl 2>&1 </dev/null) || rc=$?
    [ "$rc" -eq 0 ] || fail "serve $code exited $rc, expected 0: $out"
    grep -qF -- 'Results: 1 passed, 0 failed, 0 unchecked, 1 total' <<<"$out" || fail "serve $code did not pass the fixture: $out"
    [ "$(grep -cF -- "$code" <<<"$out")" -eq 1 ] || fail "serve did not print $code once: $out"
    grep -qF -- "$kind[$code]" <<<"$out" || fail "serve did not label $code: $out"
    ! grep -qF -- "error: $kind[$code]" <<<"$out" || fail "serve logged $code as an error: $out"
}
serve_diagnostic_case bool_nullish_on_non_nullable warning ZTS103 1
serve_diagnostic_case dict_entries_reduce 'strict advisory' ZTS628 '{\"total\":3}'

step "serve names a missing file and gives the recovery command"
rc=0
out=$(cd "$DIAGNOSTIC_DIR" && "$ZTTP" serve missing.ts 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "serve of a missing file exited $rc, expected 1: $out"
missing_serve_want=$'Error reading handler file \'missing.ts\': no such file\nNext: check the handler path, or run `serve` with no argument inside a project.'
[ "$out" = "$missing_serve_want" ] || fail "serve of a missing file printed unexpected text: $out"

step "runtime help describes serving the embedded handler"
ZTTP_RUNTIME="${ZTTP_RUNTIME:-$REPO_ROOT/zig-out/bin/zttp-runtime}"
out=$("$ZTTP_RUNTIME" --help)
grep -qF -- 'zttp-runtime serve [options]' <<<"$out" || fail "runtime help did not name serve: $out"
grep -qE -- '^  zttp-runtime attest +Requires a self-contained binary$' <<<"$out" || fail "runtime help did not name the attest requirement: $out"
! grep -qF -- 'handler.ts' <<<"$out" || fail "runtime help advertises a source file: $out"
out=$("$ZTTP_RUNTIME" serve --help)
grep -qFx -- 'zttp-runtime serve [options]' <<<"$out" || fail "runtime serve help has the wrong command: $out"
grep -qF -- '--port <PORT>' <<<"$out" || fail "runtime serve help did not list --port: $out"
grep -qF -- '--sqlite <FILE>' <<<"$out" || fail "runtime serve help did not list --sqlite: $out"
! grep -Eq -- 'handler[.]ts|--eval|--watch|--prove|--force-swap|--test|--replay' <<<"$out" || fail "runtime serve help lists source-only options: $out"

step "negative: zttp-runtime refuses a source handler"
printf 'export function handler(req: Request): Response { return Response.text("ok"); }\n' > "$SERVE_RULE_DIR/runtime.ts"
rc=0
out=$(cd "$SERVE_RULE_DIR" && perl -e 'alarm 60; exec @ARGV' "$ZTTP_RUNTIME" serve runtime.ts 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "zttp-runtime serve of a source file exited $rc, expected 1: $out"
grep -qF -- "zttp-runtime serves a self-contained build only" <<<"$out" || fail "zttp-runtime did not name its refusal: $out"
! grep -qF -- "Pool ready" <<<"$out" || fail "zttp-runtime built a pool for a source file: $out"

step "negative: serve -e refuses a parse error and prints its code and location"
rc=0
out=$(perl -e 'alarm 60; exec @ARGV' "$ZTTP" serve -e 'function handler(req: Request): Response { return Response.json({ ok: true }) }' -p 0 2>&1 </dev/null) || rc=$?
[ "$rc" -eq 1 ] || fail "serve -e with a parse error exited $rc, expected 1: $out"
grep -qF -- "ZTS047" <<<"$out" || fail "serve -e did not print ZTS047: $out"
grep -qF -- "<eval>:1:77" <<<"$out" || fail "serve -e did not print the location <eval>:1:77: $out"
! grep -qF -- "Pool ready" <<<"$out" || fail "serve -e built a pool for a parse error: $out"

step "init --extension scaffolds a handler that compiles as its README says"
(cd "$TMP_DIR" && "$ZTTP" init --extension demo-ext >/dev/null) || fail "init --extension"
(cd "$TMP_DIR/demo-ext" && "$ZTS" compile --module-manifest zttp-module.json handler.ts handler.zig >/dev/null 2>&1) ||
    fail "the extension scaffold handler did not compile"

step "init $APP_NAME under $TMP_DIR"
(cd "$TMP_DIR" && "$ZTTP" init "$APP_NAME" >/dev/null) || fail "init"
[ -f "$APP_DIR/zttp.json" ] || fail "no zttp.json after init"
[ -f "$APP_DIR/src/handler.ts" ] || fail "no src/handler.ts after init"
[ -f "$APP_DIR/tests/handler.test.jsonl" ] || fail "no tests/handler.test.jsonl after init"
[ -f "$APP_DIR/README.md" ] || fail "no README.md after init"

cd "$APP_DIR"

step "doctor"
"$ZTTP" doctor >/dev/null || fail "doctor exited non-zero"

step "check"
"$ZTTP" check >/dev/null || fail "check exited non-zero"

step "build emits .zttp/build/$APP_NAME"
run_captured "build exited non-zero" "$ZTTP" build
[ -x "$APP_DIR/.zttp/build/$APP_NAME" ] || fail "build artifact missing or not executable"

step "run build artifact on :$BUILD_PORT and curl /"
"$APP_DIR/.zttp/build/$APP_NAME" -p "$BUILD_PORT" >/dev/null 2>&1 &
BUILD_PID=$!
build_body=$(wait_for_http "http://127.0.0.1:$BUILD_PORT/" 25) || fail "build artifact did not respond on /"
[ -n "$build_body" ] || fail "build artifact returned empty body on /"
stop_bg "$BUILD_PID" "$APP_DIR/.zttp/build/$APP_NAME"

step "negative: deploy without zttp-runtime emits an install hint"
NO_RUNTIME_DIR="$TMP_DIR/no-runtime"
mkdir -p "$NO_RUNTIME_DIR"
cp "$ZTTP" "$NO_RUNTIME_DIR/zttp"
chmod +x "$NO_RUNTIME_DIR/zttp"
missing_runtime_status=0
missing_runtime_out=$("$NO_RUNTIME_DIR/zttp" deploy 2>&1) || missing_runtime_status=$?
[ "$missing_runtime_status" -ne 0 ] || fail "deploy succeeded with zttp-runtime missing"
printf '%s' "$missing_runtime_out" | grep -q "zttp-runtime template not found" || fail "missing-runtime diagnostic was not actionable: $missing_runtime_out"
[ ! -e "$APP_DIR/.zttp/deploy/$APP_NAME" ] || fail "deploy artifact was created despite missing runtime"

step "deploy emits .zttp/deploy/$APP_NAME and appends ledger row"
run_captured "deploy exited non-zero" "$ZTTP" deploy
[ -x "$APP_DIR/.zttp/deploy/$APP_NAME" ] || fail "deploy artifact missing or not executable"
[ -s "$APP_DIR/.zttp/proofs.jsonl" ] || fail "proofs.jsonl missing or empty after deploy"
grep -q '"kind":"deploy"' "$APP_DIR/.zttp/proofs.jsonl" || fail "no kind=deploy row in proofs.jsonl"

step "proofs bundle takes the deploy output and verifies with --require-proof"
run_captured "proofs bundle exited non-zero" "$ZTTP" proofs bundle --binary ".zttp/deploy/$APP_NAME" --out bundle
[ -s bundle/handler.contract.json ] || fail "bundle holds no contract"
run_captured "proofs verify --require-proof exited non-zero" "$ZTTP" proofs verify bundle --require-proof

step "negative: proofs bundle names a missing contract path"
missing_contract_status=0
missing_contract_out=$("$ZTTP" proofs bundle --contract nope.json --binary ".zttp/deploy/$APP_NAME" --out bundle2 2>&1) || missing_contract_status=$?
[ "$missing_contract_status" -eq 1 ] || fail "missing --contract exited $missing_contract_status, want 1"
printf '%s' "$missing_contract_out" | grep -q "cannot read contract 'nope.json'" || fail "missing --contract did not name the path: $missing_contract_out"
printf '%s' "$missing_contract_out" | grep -q "stack\|\.zig:" && fail "missing --contract printed a stack trace: $missing_contract_out"

step "run deploy artifact on :$DEPLOY_PORT and curl /"
"$APP_DIR/.zttp/deploy/$APP_NAME" -p "$DEPLOY_PORT" >/dev/null 2>&1 &
DEPLOY_PID=$!
deploy_body=$(wait_for_http "http://127.0.0.1:$DEPLOY_PORT/" 25) || fail "deploy artifact did not respond on /"
[ -n "$deploy_body" ] || fail "deploy artifact returned empty body on /"
stop_bg "$DEPLOY_PID" "$APP_DIR/.zttp/deploy/$APP_NAME"

step "PASS: init -> doctor -> check -> build -> deploy"
exit 0
