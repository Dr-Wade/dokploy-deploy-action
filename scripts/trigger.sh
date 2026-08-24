#!/usr/bin/env bash
# Trigger a Dokploy deployment with real-world network semantics.
#
# The naive approach — one bare curl — fails in practice: a Dokploy host that
# is busy deploying (exactly what happens when CI publishes several services
# at once) can drop the TCP connect, and curl without --connect-timeout hangs
# until the kernel gives up (~130s) before dying with exit 28. Each attempt
# here fails fast instead, and transient HTTP errors (a 502 from the reverse
# proxy reloading mid-deploy) are retried too. Re-triggering is safe: Dokploy
# queues deployments per resource, and re-pulling a current image is a no-op.
#
# Env:
#   DOKPLOY_URL       base URL, e.g. https://dokploy.example.com
#   DOKPLOY_API_KEY   API key (Settings → Profile → API/CLI)
#   RESOURCE_TYPE     "application" | "compose"
#   RESOURCE_ID       the application/compose id
#   MAX_ATTEMPTS      trigger attempts before giving up   (default 5)
#   CONNECT_TIMEOUT   seconds to establish the connection (default 15)
#   MAX_TIME          seconds per attempt overall         (default 120)
#
# Writes `attempts=<n>` to $GITHUB_OUTPUT when set.
set -euo pipefail

: "${DOKPLOY_URL:?DOKPLOY_URL is required}"
: "${DOKPLOY_API_KEY:?DOKPLOY_API_KEY is required}"
: "${RESOURCE_TYPE:?RESOURCE_TYPE is required}"
: "${RESOURCE_ID:?RESOURCE_ID is required}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-5}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"
MAX_TIME="${MAX_TIME:-120}"
# Linear backoff step in seconds (attempt N sleeps N×BACKOFF_BASE); the test
# harness sets it to 0.
BACKOFF_BASE="${BACKOFF_BASE:-15}"

case "$RESOURCE_TYPE" in
  application|compose) ;;
  *) echo "::error::Invalid type '$RESOURCE_TYPE' (must be 'application' or 'compose')"; exit 1 ;;
esac

endpoint="${DOKPLOY_URL%/}/api/${RESOURCE_TYPE}.deploy"
body="{\"${RESOURCE_TYPE}Id\": \"${RESOURCE_ID}\"}"

for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
  status=$(curl -X POST "$endpoint" \
    -H 'accept: application/json' \
    -H "x-api-key: $DOKPLOY_API_KEY" \
    -H 'Content-Type: application/json' \
    -d "$body" \
    --connect-timeout "$CONNECT_TIMEOUT" \
    --max-time "$MAX_TIME" \
    -w "%{http_code}" -o /dev/null -s) || status="curl:$?"

  if [ "$status" = "200" ]; then
    echo "Deployment triggered for $RESOURCE_TYPE $RESOURCE_ID (attempt $attempt)"
    [ -n "${GITHUB_OUTPUT:-}" ] && echo "attempts=$attempt" >> "$GITHUB_OUTPUT"
    exit 0
  fi

  # 4xx (other than 429) won't improve with retries — bad id or key.
  case "$status" in
    4[0-9][0-9])
      if [ "$status" != "429" ]; then
        echo "::error::Dokploy rejected the deploy trigger with HTTP $status — check the ${RESOURCE_TYPE}_id and api_key"
        exit 1
      fi
      ;;
  esac

  echo "Attempt $attempt/$MAX_ATTEMPTS failed ($status)"
  if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
    sleep $((attempt * BACKOFF_BASE))
  fi
done

echo "::error::Deploy trigger failed after $MAX_ATTEMPTS attempts"
[ -n "${GITHUB_OUTPUT:-}" ] && echo "attempts=$MAX_ATTEMPTS" >> "$GITHUB_OUTPUT"
exit 1
