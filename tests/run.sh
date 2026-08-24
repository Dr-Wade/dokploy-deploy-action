#!/usr/bin/env bash
# Test harness for trigger.sh / wait.sh using a scripted curl stub.
#
# Each scenario writes a plan file: one line per curl invocation.
#   trigger plan lines:  exit:<code>  |  http:<status>
#   wait plan lines:     fail         |  json:<body>
# The stub consumes one line per call, so retry/polling sequences are exact.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
cat > "$WORK/bin/curl" <<'STUB'
#!/usr/bin/env bash
plan="$CURL_PLAN"
line=$(head -1 "$plan")
sed -i '1d' "$plan"
case "$line" in
  exit:*) exit "${line#exit:}" ;;
  http:*) printf '%s' "${line#http:}"; exit 0 ;;
  fail)   exit 28 ;;
  json:*) printf '%s' "${line#json:}"; exit 0 ;;
  *)      echo "stub: plan exhausted or bad line: '$line'" >&2; exit 99 ;;
esac
STUB
chmod +x "$WORK/bin/curl"

export PATH="$WORK/bin:$PATH"
export DOKPLOY_URL="https://dokploy.test"
export DOKPLOY_API_KEY="test-key"
export RESOURCE_TYPE="application"
export RESOURCE_ID="app-1"
export GITHUB_OUTPUT="$WORK/gh-output"

pass=0
fail=0

check () { # <name> <expected_exit> <actual_exit> [expected_output_line]
  local name="$1" expected="$2" actual="$3" wants="${4:-}"
  local ok=1
  [ "$actual" -eq "$expected" ] || { echo "  exit: wanted $expected, got $actual"; ok=0; }
  if [ -n "$wants" ] && ! grep -q "^$wants$" "$GITHUB_OUTPUT" 2>/dev/null; then
    echo "  output: wanted '$wants' in GITHUB_OUTPUT, got: $(cat "$GITHUB_OUTPUT" 2>/dev/null)"; ok=0
  fi
  if [ "$ok" -eq 1 ]; then echo "PASS  $name"; pass=$((pass+1)); else echo "FAIL  $name"; fail=$((fail+1)); fi
}

scenario () { # <plan lines via stdin>
  export CURL_PLAN="$WORK/plan"
  cat > "$CURL_PLAN"
  : > "$GITHUB_OUTPUT"
}

# ── trigger.sh ────────────────────────────────────────────────────────────────

scenario <<'P'
http:200
P
MAX_ATTEMPTS=5 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: succeeds first try" 0 $? "attempts=1"

scenario <<'P'
exit:28
exit:7
http:200
P
MAX_ATTEMPTS=5 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: recovers from connect timeouts" 0 $? "attempts=3"

scenario <<'P'
http:502
http:200
P
MAX_ATTEMPTS=5 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: retries transient 502" 0 $? "attempts=2"

scenario <<'P'
exit:28
exit:28
exit:28
P
MAX_ATTEMPTS=3 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: exhausts attempts and fails" 1 $?

scenario <<'P'
http:401
P
MAX_ATTEMPTS=5 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: 401 fails immediately (no pointless retries)" 1 $?

scenario <<'P'
http:429
http:200
P
MAX_ATTEMPTS=5 BACKOFF_BASE=0 "$ROOT/scripts/trigger.sh" >/dev/null 2>&1
check "trigger: 429 is retried" 0 $? "attempts=2"

# ── wait.sh ───────────────────────────────────────────────────────────────────

scenario <<'P'
json:[{"deploymentId":"new-1","status":"running"}]
json:[{"deploymentId":"new-1","status":"done"}]
P
BASELINE_DEPLOYMENT_ID="old-1" CHECK_INTERVAL=0 DEPLOYMENT_TIMEOUT=30 \
  "$ROOT/scripts/wait.sh" >/dev/null 2>&1
check "wait: running → done succeeds" 0 $? "status=done"

scenario <<'P'
json:[{"deploymentId":"old-1","status":"done"}]
json:[{"deploymentId":"new-1","status":"error"}]
P
BASELINE_DEPLOYMENT_ID="old-1" CHECK_INTERVAL=0 DEPLOYMENT_TIMEOUT=30 \
  "$ROOT/scripts/wait.sh" >/dev/null 2>&1
check "wait: baseline ignored, new error fails" 1 $? "status=error"

scenario <<'P'
fail
json:[{"deploymentId":"new-1","status":"done"}]
P
BASELINE_DEPLOYMENT_ID="" CHECK_INTERVAL=0 DEPLOYMENT_TIMEOUT=30 \
  "$ROOT/scripts/wait.sh" >/dev/null 2>&1
check "wait: poll failure is retried, then done" 0 $? "status=done"

scenario <<'P'
json:[{"deploymentId":"old-1","status":"done"}]
json:[{"deploymentId":"old-1","status":"done"}]
json:[{"deploymentId":"old-1","status":"done"}]
json:[{"deploymentId":"old-1","status":"done"}]
P
BASELINE_DEPLOYMENT_ID="old-1" CHECK_INTERVAL=1 DEPLOYMENT_TIMEOUT=2 \
  "$ROOT/scripts/wait.sh" >/dev/null 2>&1
check "wait: no new deployment → timeout" 1 $? "status=timeout"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
