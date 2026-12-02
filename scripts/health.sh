#!/usr/bin/env bash
# Wait until the app answers on its health URL, and, given a commit, until it
# says it runs that commit.
#
# Dokploy marks a deployment `done` once Docker has the new service spec, even
# when the new container then exits at start-up and Swarm keeps the old one
# serving: an app can run a weeks-old version while every deploy is green.
# Asking the app which commit it runs is the only proof the new one took over.
#
# Env:
#   HEALTH_URL        e.g. https://app.example.com/api/health
#   EXPECTED_COMMIT   sha the app must report (full or short); empty = 2xx is enough
#   HEALTH_TIMEOUT    max seconds to wait                (default 300)
#   CHECK_INTERVAL    seconds between polls              (default 5)
#   CONNECT_TIMEOUT   per-poll connect timeout           (default 15)
#
# The body is searched for a hex string of 7–40 characters that is a prefix of
# EXPECTED_COMMIT or has it as a prefix, so `{"commit":"abc1234"}`, a full sha
# or a plain-text version line all work.
#
# Writes `health=ok|timeout` to $GITHUB_OUTPUT when set. Exit 0 only on ok.
set -euo pipefail

: "${HEALTH_URL:?HEALTH_URL is required}"
EXPECTED_COMMIT="${EXPECTED_COMMIT:-}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-300}"
CHECK_INTERVAL="${CHECK_INTERVAL:-5}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"

emit () { [ -n "${GITHUB_OUTPUT:-}" ] && echo "health=$1" >> "$GITHUB_OUTPUT"; return 0; }

runs_expected () { # <body>
  local c
  while IFS= read -r c; do
    case "$EXPECTED_COMMIT" in "$c"*) return 0 ;; esac
    case "$c" in "$EXPECTED_COMMIT"*) return 0 ;; esac
  done < <(grep -Eio '[0-9a-f]{7,40}' <<<"$1" || true)
  return 1
}

deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
echo "Waiting up to ${HEALTH_TIMEOUT}s for $HEALTH_URL${EXPECTED_COMMIT:+ to report $EXPECTED_COMMIT}..."
while [ "$(date +%s)" -lt "$deadline" ]; do
  if body=$(curl -sf --connect-timeout "$CONNECT_TIMEOUT" --max-time 30 "$HEALTH_URL"); then
    if [ -z "$EXPECTED_COMMIT" ] || runs_expected "$body"; then
      echo "Healthy${EXPECTED_COMMIT:+, running $EXPECTED_COMMIT}."
      emit ok
      exit 0
    fi
    echo "Healthy, but not on $EXPECTED_COMMIT yet (the previous container is still serving)..."
  else
    echo "Not healthy yet..."
  fi
  sleep "$CHECK_INTERVAL"
done

echo "::error::$HEALTH_URL did not ${EXPECTED_COMMIT:+report $EXPECTED_COMMIT and }answer healthy within ${HEALTH_TIMEOUT}s. Dokploy may have kept the previous container: check the new one's logs."
emit timeout
exit 1
