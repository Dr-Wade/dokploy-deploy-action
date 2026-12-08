#!/usr/bin/env bash
# shellcheck disable=SC2016 # the ${{vault…}} strings are literal: what Dokploy reads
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
# Record the call (its last argument is the URL) and any body sent on stdin.
url="${*: -1}"
echo "$url" >> "$CURL_CALLS"
for a in "$@"; do [ "$a" = "@-" ] && { cat > "$CURL_BODY.$(wc -l < "$CURL_CALLS")"; }; done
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
  export CURL_PLAN="$WORK/plan" CURL_CALLS="$WORK/calls" CURL_BODY="$WORK/body"
  cat > "$CURL_PLAN"
  : > "$GITHUB_OUTPUT"
  : > "$CURL_CALLS"
  rm -f "$WORK"/body.*
}

wrote () { grep -q 'saveEnvironment$' "$CURL_CALLS"; }
saved () { jq -r "$1" "$WORK/body.4"; } # login, list, one, save: the save is call 4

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

# ── vault-env.sh ──────────────────────────────────────────────────────────────

vault () { # extra env as arguments
  env INFISICAL_URL=https://infisical.test INFISICAL_CLIENT_ID=id INFISICAL_CLIENT_SECRET=secret \
    INFISICAL_PROJECT_ID=p1 INFISICAL_ENVIRONMENT=production INFISICAL_PATH=/app/api/ \
    VAULT_PROVIDER=infisical-prod "$@" "$ROOT/scripts/vault-env.sh" >/dev/null 2>&1
}
LOGIN='json:{"accessToken":"t0k"}'
LIST='json:{"secrets":[{"secretKey":"B_KEY"},{"secretKey":"A_KEY"}],"imports":[{"secretPath":"/app/_shared","secrets":[{"secretKey":"SHARED"},{"secretKey":"A_KEY"}]}]}'
REFS='A_KEY=`${{vault.infisical-prod./app/api:A_KEY}}`
B_KEY=`${{vault.infisical-prod./app/api:B_KEY}}`
SHARED=`${{vault.infisical-prod./app/api:SHARED}}`'

scenario <<P
$LOGIN
$LIST
json:{"env":"OLD=\${{vault.infisical-prod./app/api:OLD}}","buildArgs":"V=1","buildSecrets":null,"createEnvFile":false}
json:{}
P
vault
check "vault: writes one reference per name, imports included, build settings kept" 0 $? "env_removed=OLD"
if wrote && [ "$(saved .env)" = "$REFS" ] && [ "$(saved .buildArgs)" = "V=1" ] && [ "$(saved .createEnvFile)" = "false" ] \
  && [ "$(saved .applicationId)" = "app-1" ]; then echo "PASS  vault: body"; pass=$((pass+1)); else echo "FAIL  vault: body"; fail=$((fail+1)); fi
if grep -q 'viewSecretValue=false' "$CURL_CALLS" && grep -q 'secretPath=%2Fapp%2Fapi&' "$CURL_CALLS"; then
  echo "PASS  vault: asks Infisical for names only, normalised path"; pass=$((pass+1)); else echo "FAIL  vault: list query"; fail=$((fail+1)); fi

scenario <<P
$LOGIN
$LIST
json:{"env":"A_KEY=typed-in-value\nB_KEY=\${{vault.infisical-prod./app/api:B_KEY}}\nC=\${{project.C}}"}
P
vault
check "vault: refuses an env holding values or other references" 1 $?
if ! wrote; then echo "PASS  vault: refused env left alone"; pass=$((pass+1)); else echo "FAIL  vault: refused env was written"; fail=$((fail+1)); fi

scenario <<P
$LOGIN
$LIST
json:{"env":"A_KEY=typed-in-value","buildArgs":null,"buildSecrets":null}
json:{}
P
vault REPLACE_LITERALS=true
check "vault: replace_literals overwrites once the values are in Infisical" 0 $? "env_keys=3"

scenario <<P
$LOGIN
$LIST
json:{"env":$(jq -Rs . <<<"$REFS")}
P
vault
check "vault: an env already equal is not rewritten" 0 $?
if ! wrote; then echo "PASS  vault: no write when unchanged"; pass=$((pass+1)); else echo "FAIL  vault: rewrote an equal env"; fail=$((fail+1)); fi

scenario <<P
$LOGIN
$LIST
json:{"env":""}
P
vault DRY_RUN=true
check "vault: dry run writes nothing" 0 $? "env_added=A_KEY,B_KEY,SHARED"
if ! wrote; then echo "PASS  vault: dry run left env alone"; pass=$((pass+1)); else echo "FAIL  vault: dry run wrote"; fail=$((fail+1)); fi

scenario <<P
$LOGIN
json:{"secrets":[],"imports":[]}
P
vault
check "vault: an empty folder (a wrong path?) fails instead of emptying the env" 1 $?

scenario <<'P'
exit:22
P
vault
check "vault: a refused login fails" 1 $?

scenario <<P
$LOGIN
json:{"secrets":[{"secretKey":"bad-name"}]}
P
vault
check "vault: a name no shell could export fails" 1 $?

scenario <<P
$LOGIN
$LIST
json:{"env":"","createEnvFile":true}
json:{}
P
vault RESOURCE_TYPE=compose RESOURCE_ID=cmp-1 INFISICAL_PATH=/
check "vault: compose, root folder" 0 $?
if [ "$(saved .composeId)" = "cmp-1" ] && [ "$(saved .env | head -1)" = 'A_KEY=`${{vault.infisical-prod.A_KEY}}`' ] \
  && [ "$(saved 'has("buildArgs")')" = "false" ]; then echo "PASS  vault: compose body"; pass=$((pass+1)); else echo "FAIL  vault: compose body"; fail=$((fail+1)); fi

scenario <<P
json:{"value":"gh-jwt"}
$LOGIN
$LIST
json:{"env":""}
json:{}
P
vault INFISICAL_IDENTITY_ID=ident-1 INFISICAL_CLIENT_ID= INFISICAL_CLIENT_SECRET= \
  ACTIONS_ID_TOKEN_REQUEST_URL='https://gh.test/token?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=rt \
  INFISICAL_OIDC_AUDIENCE=https://github.com/acme
check "vault: OIDC login with the job's GitHub token" 0 $? "env_keys=3"
if [ "$(sed -n 1p "$CURL_CALLS")" = 'https://gh.test/token?api-version=2.0&audience=https%3A%2F%2Fgithub.com%2Facme' ] \
  && [ "$(sed -n 2p "$CURL_CALLS")" = 'https://infisical.test/api/v1/auth/oidc-auth/login' ] \
  && [ "$(jq -c . "$WORK/body.2")" = '{"identityId":"ident-1","jwt":"gh-jwt"}' ] && [ "$(jq -r .applicationId "$WORK/body.5")" = "app-1" ]; then
  echo "PASS  vault: OIDC token asked with the audience, then sent to Infisical"; pass=$((pass+1)); else echo "FAIL  vault: OIDC calls"; fail=$((fail+1)); fi

scenario <<P
json:{"value":"gh-jwt"}
$LOGIN
$LIST
json:{"env":""}
json:{}
P
vault INFISICAL_IDENTITY_ID=ident-1 ACTIONS_ID_TOKEN_REQUEST_URL='https://gh.test/token?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=rt
check "vault: the identity id wins over a client id/secret" 0 $?
if [ "$(sed -n 1p "$CURL_CALLS")" = 'https://gh.test/token?api-version=2.0' ] && ! grep -q universal-auth "$CURL_CALLS"; then
  echo "PASS  vault: GitHub's default audience, no universal-auth login"; pass=$((pass+1)); else echo "FAIL  vault: OIDC precedence"; fail=$((fail+1)); fi

scenario <<'P'
P
vault INFISICAL_IDENTITY_ID=ident-1 ACTIONS_ID_TOKEN_REQUEST_URL= ACTIONS_ID_TOKEN_REQUEST_TOKEN=
check "vault: OIDC without id-token: write fails before any call" 1 $?
if [ ! -s "$CURL_CALLS" ]; then echo "PASS  vault: no call without a GitHub token"; pass=$((pass+1)); else echo "FAIL  vault: called without a token"; fail=$((fail+1)); fi

scenario <<P
json:{"value":"gh-jwt"}
exit:22
P
vault INFISICAL_IDENTITY_ID=ident-1 ACTIONS_ID_TOKEN_REQUEST_URL='https://gh.test/token?x=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=rt
check "vault: Infisical refusing the OIDC token fails" 1 $?

scenario <<'P'
P
vault INFISICAL_CLIENT_ID= INFISICAL_CLIENT_SECRET=
check "vault: neither an identity id nor a client id/secret fails" 1 $?

scenario <<P
$LOGIN
$LIST
json:{"env":"A_KEY=\${{vault.infisical-prod./app/api:A_KEY}}","buildArgs":null,"buildSecrets":null}
json:{}
P
vault
check "vault: unquoted references from before are references, rewritten in backticks" 0 $? "env_keys=3"
if wrote && [ "$(saved .env)" = "$REFS" ]; then echo "PASS  vault: quoted rewrite"; pass=$((pass+1)); else echo "FAIL  vault: quoted rewrite"; fail=$((fail+1)); fi

# required_env: names the app cannot start without.
scenario <<P
$LOGIN
$LIST
json:{"env":""}
json:{}
P
vault REQUIRED_ENV="A_KEY, SHARED"
check "vault: required names all present (one in an import), the env is written" 0 $? "env_missing="
if wrote; then echo "PASS  vault: wrote with every required name present"; pass=$((pass+1)); else echo "FAIL  vault: did not write"; fail=$((fail+1)); fi

scenario <<P
$LOGIN
$LIST
P
vault REQUIRED_ENV=$'A_KEY\nD_KEY C_KEY # the boot check'"'"'s'
check "vault: a required name the folder lacks fails before Dokploy is touched" 1 $? "env_missing=C_KEY,D_KEY"
if [ "$(wc -l < "$CURL_CALLS")" -eq 2 ]; then echo "PASS  vault: only Infisical was called"; pass=$((pass+1)); else echo "FAIL  vault: called Dokploy with names missing"; fail=$((fail+1)); fi

printf '# what the API refuses to boot without\nA_KEY\n\nB_KEY  # its own\nSHARED\n' > "$WORK/required.txt"
scenario <<P
$LOGIN
$LIST
json:{"env":""}
json:{}
P
vault REQUIRED_ENV_FILE="$WORK/required.txt"
check "vault: a required file, one name per line, with comments and blanks" 0 $?

printf '["A_KEY","CORS_ORIGINS"]' > "$WORK/required.json"
scenario <<P
$LOGIN
$LIST
P
vault REQUIRED_ENV_FILE="$WORK/required.json"
check "vault: a required file as a JSON array" 1 $? "env_missing=CORS_ORIGINS"

printf '{"A_KEY":true}' > "$WORK/required-object.json"
scenario <<P
P
vault REQUIRED_ENV_FILE="$WORK/required-object.json"
check "vault: a required file that is JSON but not an array of names fails" 1 $?

scenario <<P
P
vault REQUIRED_ENV_FILE="$WORK/no-such-file"
check "vault: a required file that does not exist fails before any call" 1 $?
if [ ! -s "$CURL_CALLS" ]; then echo "PASS  vault: no call for a missing required file"; pass=$((pass+1)); else echo "FAIL  vault: called with no required file"; fail=$((fail+1)); fi

scenario <<P
P
vault REQUIRED_ENV="A_KEY not-a-name"
check "vault: a required entry that is not a name fails before any call" 1 $?

# ── health.sh ─────────────────────────────────────────────────────────────────

scenario <<'P'
fail
json:{"status":"ok","commit":"0000000aaaa"}
json:{"status":"ok","commit":"abc1234def5678"}
P
HEALTH_URL=https://app.test/health EXPECTED_COMMIT=abc1234def567890aaaaaaaaaaaaaaaaaaaaaaaa CHECK_INTERVAL=0 HEALTH_TIMEOUT=30 \
  "$ROOT/scripts/health.sh" >/dev/null 2>&1
check "health: waits past a down app and an old commit" 0 $? "health=ok"

scenario <<'P'
json:{"commit":"0000000aaaa"}
json:{"commit":"0000000aaaa"}
json:{"commit":"0000000aaaa"}
json:{"commit":"0000000aaaa"}
P
HEALTH_URL=https://app.test/health EXPECTED_COMMIT=abc1234 CHECK_INTERVAL=1 HEALTH_TIMEOUT=2 \
  "$ROOT/scripts/health.sh" >/dev/null 2>&1
check "health: the old commit never leaving times out" 1 $? "health=timeout"

scenario <<'P'
json:ok
P
HEALTH_URL=https://app.test/health CHECK_INTERVAL=0 HEALTH_TIMEOUT=5 "$ROOT/scripts/health.sh" >/dev/null 2>&1
check "health: without a commit, 2xx is enough" 0 $? "health=ok"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
