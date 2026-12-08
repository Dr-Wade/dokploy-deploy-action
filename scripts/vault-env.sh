#!/usr/bin/env bash
# Write a Dokploy application's (or compose's) environment as Infisical vault
# references: one KEY=`${{vault.<provider>.<path>:KEY}}` line per secret in an
# Infisical folder, its imports included.
#
# The backticks matter. Dokploy pastes each resolved value into the env text and
# only then parses it with dotenv, so an unquoted reference to a multi-line value
# (a PEM key) keeps its first line, and one holding `#` loses the rest. Inside
# backticks dotenv takes the value verbatim: newlines, `#`, quotes, spaces. Only a
# value that itself holds a backtick can't pass; the migration tool refuses those.
#
# Dokploy resolves `${{vault.…}}` references itself at deploy time and fails
# the deploy when one is missing, but it takes them one key at a time, and
# Infisical has no Dokploy sync. Run before every deploy, this keeps the env
# equal to the folder: a secret added in Infisical reaches the app on its next
# deploy, and nobody types env into Dokploy's UI.
#
# It never handles a secret value: Infisical is asked for names only
# (viewSecretValue=false), and Dokploy's current env is read only to compare
# names. Nothing it prints contains a value.
#
# It refuses, rather than overwrite, an env holding anything that isn't a vault
# reference (a value typed into Dokploy, a `${{project.X}}` reference): that is
# data the folder may not hold yet. Move it into Infisical first, or pass
# REPLACE_LITERALS=true once you have.
#
# Env:
#   DOKPLOY_URL, DOKPLOY_API_KEY, RESOURCE_TYPE, RESOURCE_ID   as trigger.sh
#   INFISICAL_URL            e.g. https://infisical.example.com
#   INFISICAL_IDENTITY_ID    machine identity to log in as with the job's GitHub OIDC token
#                            (needs `permissions: id-token: write`); or, instead:
#   INFISICAL_CLIENT_ID      universal-auth machine identity (read access to the folder)
#   INFISICAL_CLIENT_SECRET
#   INFISICAL_OIDC_AUDIENCE  audience of the OIDC token     (default: GitHub's, the owner's URL)
#   INFISICAL_PROJECT_ID
#   INFISICAL_ENVIRONMENT    environment slug, e.g. production
#   INFISICAL_PATH           folder, e.g. /my-app or /my-app/api      (default /)
#   VAULT_PROVIDER           the Dokploy secrets provider's name
#   REQUIRED_ENV             names the app cannot start without, separated by commas,
#                            spaces or newlines; a `#` starts a comment   (default none)
#   REQUIRED_ENV_FILE        a file of such names, one per line or as a JSON array
#                            of strings, relative to the working directory
#   REPLACE_LITERALS         "true" to overwrite non-reference lines  (default false)
#   DRY_RUN                  "true" to report without writing         (default false)
#
# The required names are checked against the folder (imports included) before
# anything is written: a name the app needs but Infisical lacks fails the step,
# so the deploy never starts an app that would refuse to boot and leave the old
# one serving behind a health timeout. Only names are compared: a required
# secret that exists but is blank or invalid still gets through, and shows as
# the app's own boot error.
#
# Writes `env_added`, `env_removed` (comma-separated names), `env_keys`
# (count) and `env_missing` (required names the folder lacks) to $GITHUB_OUTPUT
# when set.
set -euo pipefail

: "${DOKPLOY_URL:?DOKPLOY_URL is required}"
: "${DOKPLOY_API_KEY:?DOKPLOY_API_KEY is required}"
: "${RESOURCE_TYPE:?RESOURCE_TYPE is required}"
: "${RESOURCE_ID:?RESOURCE_ID is required}"
: "${INFISICAL_URL:?INFISICAL_URL is required}"
if [ -z "${INFISICAL_IDENTITY_ID:-}" ]; then
  : "${INFISICAL_CLIENT_ID:?INFISICAL_IDENTITY_ID (OIDC) or INFISICAL_CLIENT_ID/SECRET is required}"
  : "${INFISICAL_CLIENT_SECRET:?INFISICAL_CLIENT_SECRET is required with INFISICAL_CLIENT_ID}"
fi
: "${INFISICAL_PROJECT_ID:?INFISICAL_PROJECT_ID is required}"
: "${INFISICAL_ENVIRONMENT:?INFISICAL_ENVIRONMENT is required}"
: "${VAULT_PROVIDER:?VAULT_PROVIDER is required}"
INFISICAL_PATH="${INFISICAL_PATH:-/}"
REPLACE_LITERALS="${REPLACE_LITERALS:-false}"
REQUIRED_ENV="${REQUIRED_ENV:-}"
REQUIRED_ENV_FILE="${REQUIRED_ENV_FILE:-}"
DRY_RUN="${DRY_RUN:-false}"

case "$RESOURCE_TYPE" in
  application) id_field=applicationId ;;
  compose)     id_field=composeId ;;
  *) echo "::error::Invalid type '$RESOURCE_TYPE' (must be 'application' or 'compose')"; exit 1 ;;
esac

# The folder as Dokploy's reference wants it: absolute, no trailing slash.
folder="/${INFISICAL_PATH#/}"
folder="${folder%/}"
[ -n "$folder" ] || folder="/"

emit () { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1=$2" >> "$GITHUB_OUTPUT"; return 0; }

# ── The names the app requires, before any call ──────────────────────────────
# From the input and the file together. A list that cannot be read is an error,
# never "nothing required": the check must not pass by not running.
required_raw="$REQUIRED_ENV"
if [ -n "$REQUIRED_ENV_FILE" ]; then
  [ -f "$REQUIRED_ENV_FILE" ] || { echo "::error::required_env_file $REQUIRED_ENV_FILE does not exist"; exit 1; }
  if [ "$(tr -d '[:space:]' < "$REQUIRED_ENV_FILE" | head -c 1)" = "[" ]; then
    from_file=$(jq -r 'if type == "array" and all(type == "string") then .[] else error("not an array of strings") end' \
      "$REQUIRED_ENV_FILE" 2>/dev/null) || { echo "::error::required_env_file $REQUIRED_ENV_FILE is not a JSON array of names"; exit 1; }
  else
    from_file=$(cat "$REQUIRED_ENV_FILE")
  fi
  required_raw="$required_raw"$'\n'"$from_file"
fi
# Comments go first (per line), then every comma, space or tab becomes a line break.
# shellcheck disable=SC2001 # a per-line edit of a multi-line list, not one string
required=$(sed 's/#.*//' <<<"$required_raw" | tr ',[:blank:]' '\n' | sed '/^$/d' | LC_ALL=C sort -u)
bad_required=$(grep -Ev '^[A-Za-z_][A-Za-z0-9_]*$' <<<"$required" || true)
if [ -n "$bad_required" ]; then
  echo "::error::Not environment variable names in required_env: $(paste -sd, <<<"$bad_required")"
  exit 1
fi

# curl that fails on HTTP errors without printing the body (it may hold values).
fetch () { curl -sf --connect-timeout 15 --max-time 60 "$@"; }

# ── Infisical: the folder's names ────────────────────────────────────────────
if [ -n "${INFISICAL_IDENTITY_ID:-}" ]; then
  # OIDC: GitHub signs a token naming the repo, branch and workflow, and Infisical
  # checks it against the identity's subject, audience and claims. No stored secret.
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    echo "::error::No GitHub OIDC token available: give the job \`permissions: id-token: write\`"
    exit 1
  fi
  id_url="$ACTIONS_ID_TOKEN_REQUEST_URL"
  [ -n "${INFISICAL_OIDC_AUDIENCE:-}" ] && id_url="$id_url&audience=$(jq -rn --arg a "$INFISICAL_OIDC_AUDIENCE" '$a | @uri')"
  jwt=$(fetch -H "authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$id_url" | jq -r '.value // empty') || jwt=""
  [ -n "$jwt" ] || { echo "::error::GitHub would not issue an OIDC token for this job"; exit 1; }
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$jwt"
  login_body=$(jq -n --arg id "$INFISICAL_IDENTITY_ID" --arg jwt "$jwt" '{identityId: $id, jwt: $jwt}')
  login_url="${INFISICAL_URL%/}/api/v1/auth/oidc-auth/login"
  login_hint="check the identity's OIDC subject, audience and claims against this repo and branch"
  unset jwt
else
  login_body=$(jq -n --arg id "$INFISICAL_CLIENT_ID" --arg secret "$INFISICAL_CLIENT_SECRET" \
    '{clientId: $id, clientSecret: $secret}')
  login_url="${INFISICAL_URL%/}/api/v1/auth/universal-auth/login"
  login_hint="check INFISICAL_CLIENT_ID/SECRET and the URL"
fi
# Bodies go through stdin, never the command line, where a process list would show them.
login=$(fetch -X POST -H 'content-type: application/json' --data-binary @- "$login_url" <<<"$login_body") || {
  echo "::error::Infisical refused the machine identity's login ($login_hint)"
  exit 1
}
unset login_body
token=$(jq -r '.accessToken // empty' <<<"$login")
[ -n "$token" ] || { echo "::error::Infisical's login answer has no access token"; exit 1; }
[ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$token"

query=$(jq -rn --arg p "$INFISICAL_PROJECT_ID" --arg e "$INFISICAL_ENVIRONMENT" --arg s "$folder" \
  '{projectId: $p, environment: $e, secretPath: $s, viewSecretValue: "false",
    expandSecretReferences: "false", includeImports: "true"} | to_entries
   | map("\(.key)=\(.value | @uri)") | join("&")')
listing=$(fetch -H "authorization: Bearer $token" "${INFISICAL_URL%/}/api/v4/secrets?$query") || {
  echo "::error::Infisical would not list $INFISICAL_ENVIRONMENT:$folder (does the folder exist, and can the identity read it?)"
  exit 1
}
# A folder's own secrets override its imports'; names are what we keep.
names=$(jq -r '[.secrets[].secretKey, (.imports // [] | .[].secrets[].secretKey)] | unique | .[]' <<<"$listing")
unset listing login token

bad=$(grep -Ev '^[A-Za-z_][A-Za-z0-9_]*$' <<<"$names" || true)
if [ -n "$bad" ]; then
  echo "::error::Not usable as environment variable names: $(paste -sd, <<<"$bad")"
  exit 1
fi
if [ -z "$names" ]; then
  # An empty env would be written for a mistyped path; never do that silently.
  echo "::error::$INFISICAL_ENVIRONMENT:$folder holds no secrets. A wrong path or environment? Nothing was written."
  exit 1
fi

if [ -n "$required" ]; then
  missing=$(LC_ALL=C comm -23 <(echo "$required") <(LC_ALL=C sort -u <<<"$names") | paste -sd, -)
  emit env_missing "$missing"
  if [ -n "$missing" ]; then
    echo "::error::The app requires $missing, which $INFISICAL_ENVIRONMENT:$folder does not hold (imports included). Add them in Infisical, or take them off the required list. Nothing was written or deployed."
    exit 1
  fi
  echo "All $(grep -c . <<<"$required") required names are in $INFISICAL_ENVIRONMENT:$folder."
fi

if [ "$folder" = "/" ]; then ref_of () { printf '%s' "$1"; }; else ref_of () { printf '%s:%s' "$folder" "$1"; }; fi
# shellcheck disable=SC2016 # the ${{…}} is literal: it is what Dokploy reads
next=$(while IFS= read -r k; do printf '%s=`${{vault.%s.%s}}`\n' "$k" "$VAULT_PROVIDER" "$(ref_of "$k")"; done <<<"$names")

# ── Dokploy: compare, then write ─────────────────────────────────────────────
current_json=$(fetch -H 'accept: application/json' -H "x-api-key: $DOKPLOY_API_KEY" \
  "${DOKPLOY_URL%/}/api/${RESOURCE_TYPE}.one?${id_field}=${RESOURCE_ID}") || {
  echo "::error::Dokploy would not return $RESOURCE_TYPE $RESOURCE_ID"
  exit 1
}
current=$(jq -r '.env // ""' <<<"$current_json")

# Lines that aren't a vault reference: values typed into Dokploy (a multi-line
# one shows up as several such lines) or other kinds of reference.
literal=$(grep -Ev '^[[:space:]]*(#|$)' <<<"$current" | grep -Ev '^[A-Za-z_][A-Za-z0-9_]*=`?\$\{\{vault\.' \
  | sed -E 's/^([A-Za-z_][A-Za-z0-9_]*)=.*/\1/; t; s/.*/(a line without a name)/' | sort -u || true)

names_of () { grep -Eo '^[A-Za-z_][A-Za-z0-9_]*=' <<<"$1" | tr -d '=' | sort -u || true; }
before=$(names_of "$current")
after=$(names_of "$next")
added=$(comm -13 <(echo "$before") <(echo "$after") | paste -sd, -)
removed=$(comm -23 <(echo "$before") <(echo "$after") | paste -sd, -)
count=$(grep -c . <<<"$names")
emit env_added "$added"
emit env_removed "$removed"
emit env_keys "$count"

[ -n "$added" ] && echo "Added: $added"
[ -n "$removed" ] && echo "Removed: $removed"

if [ -n "$literal" ] && [ "$REPLACE_LITERALS" != "true" ]; then
  echo "::error::The $RESOURCE_TYPE's env holds values that are not vault references: $(paste -sd, <<<"$literal"). Move them into Infisical $INFISICAL_ENVIRONMENT:$folder, then rerun with replace_literals: true. Nothing was written."
  exit 1
fi

if [ "$(printf '%s\n' "$current" | sed '/^[[:space:]]*$/d')" = "$next" ]; then
  echo "The env already holds the $count references of $INFISICAL_ENVIRONMENT:$folder."
  exit 0
fi

if [ "$DRY_RUN" = "true" ]; then
  echo "Dry run: would write $count references from $INFISICAL_ENVIRONMENT:$folder."
  exit 0
fi

# saveEnvironment replaces every field it takes, so the build settings go back as they were.
if [ "$RESOURCE_TYPE" = application ]; then
  body=$(jq -n --arg id "$RESOURCE_ID" --arg env "$next" --argjson cur "$current_json" \
    '{applicationId: $id, env: $env, buildArgs: $cur.buildArgs, buildSecrets: $cur.buildSecrets,
      createEnvFile: (if $cur.createEnvFile == null then true else $cur.createEnvFile end)}')
  # (not `// true`: jq's `//` takes false for missing and would turn the setting on)
else
  body=$(jq -n --arg id "$RESOURCE_ID" --arg env "$next" --argjson cur "$current_json" \
    '{composeId: $id, env: $env} + (if $cur | has("createEnvFile") then {createEnvFile: $cur.createEnvFile} else {} end)')
fi
unset current_json current
fetch -X POST -H 'content-type: application/json' -H "x-api-key: $DOKPLOY_API_KEY" \
  --data-binary @- "${DOKPLOY_URL%/}/api/${RESOURCE_TYPE}.saveEnvironment" <<<"$body" >/dev/null || {
  echo "::error::Dokploy refused the new env ($RESOURCE_TYPE.saveEnvironment)"
  exit 1
}
echo "Wrote $count references from $INFISICAL_ENVIRONMENT:$folder."
