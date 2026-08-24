#!/usr/bin/env bash
# Wait for the deployment triggered by trigger.sh to finish.
#
# "Trigger returned 200" only means Dokploy queued the deployment — the pull
# can still fail (bad registry auth, missing tag, crash on start of the pull
# job). Polls deployment.allByType until a deployment NEWER than the
# pre-trigger snapshot reaches a terminal state, so a still-running previous
# deployment is never mistaken for this one.
#
# Env:
#   DOKPLOY_URL, DOKPLOY_API_KEY, RESOURCE_TYPE, RESOURCE_ID   as trigger.sh
#   BASELINE_DEPLOYMENT_ID   newest deployment id BEFORE the trigger ("" if none)
#   CHECK_INTERVAL           seconds between polls              (default 5)
#   DEPLOYMENT_TIMEOUT       max seconds to wait                (default 600)
#   CONNECT_TIMEOUT          per-poll connect timeout           (default 15)
#
# Writes `status=done|error|timeout` to $GITHUB_OUTPUT when set.
# Exit 0 only on `done`.
set -euo pipefail

: "${DOKPLOY_URL:?DOKPLOY_URL is required}"
: "${DOKPLOY_API_KEY:?DOKPLOY_API_KEY is required}"
: "${RESOURCE_TYPE:?RESOURCE_TYPE is required}"
: "${RESOURCE_ID:?RESOURCE_ID is required}"
BASELINE_DEPLOYMENT_ID="${BASELINE_DEPLOYMENT_ID:-}"
CHECK_INTERVAL="${CHECK_INTERVAL:-5}"
DEPLOYMENT_TIMEOUT="${DEPLOYMENT_TIMEOUT:-600}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"

list_url="${DOKPLOY_URL%/}/api/deployment.allByType?id=${RESOURCE_ID}&type=${RESOURCE_TYPE}"

emit () {
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "status=$1" >> "$GITHUB_OUTPUT"
  return 0
}

deadline=$(( $(date +%s) + DEPLOYMENT_TIMEOUT ))
echo "Waiting up to ${DEPLOYMENT_TIMEOUT}s for the new deployment to complete..."

while [ "$(date +%s)" -lt "$deadline" ]; do
  response=$(curl -s --connect-timeout "$CONNECT_TIMEOUT" --max-time 30 \
    -H 'accept: application/json' \
    -H "x-api-key: $DOKPLOY_API_KEY" \
    "$list_url") || response=""

  if [ -n "$response" ]; then
    # Newest first. Ignore everything up to and including the baseline —
    # only a deployment created after our trigger counts.
    latest_id=$(echo "$response" | jq -r 'if type == "array" and length > 0 then .[0].deploymentId else "" end' 2>/dev/null || echo "")
    latest_status=$(echo "$response" | jq -r 'if type == "array" and length > 0 then .[0].status else "" end' 2>/dev/null || echo "")

    if [ -n "$latest_id" ] && [ "$latest_id" != "$BASELINE_DEPLOYMENT_ID" ]; then
      case "$latest_status" in
        done)
          echo "Deployment $latest_id completed successfully"
          emit "done"
          exit 0
          ;;
        error)
          echo "::error::Deployment $latest_id failed — check the deployment log in Dokploy"
          emit error
          exit 1
          ;;
        *)
          echo "Deployment $latest_id status: ${latest_status:-unknown}"
          ;;
      esac
    else
      echo "New deployment not visible yet (still queued)..."
    fi
  else
    echo "Status poll failed; retrying..."
  fi

  sleep "$CHECK_INTERVAL"
done

echo "::error::Deployment did not complete within ${DEPLOYMENT_TIMEOUT}s"
emit timeout
exit 1
