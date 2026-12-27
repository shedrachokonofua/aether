#!/usr/bin/env bash
# Called at apply time, before the watched ConfigMap or Recreate Deployment.
# A loaded model is not a request. Observe an empty snapshot and no subsequent
# in-flight events for the whole window. Never log events or request data.
set -euo pipefail
idle() {
  jq -Rse '
    [split("\n")[] | select(startswith("data:")) | .[5:] | fromjson
      | select(.type == "inflight") | .data | fromjson] == [{"operation":"snapshot"}]'
}
if [[ ${1:-} == --check-stream ]]; then idle; exit; fi
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf %s "$CLIENT_CERT" >"$tmp/cert"
printf %s "$CLIENT_KEY" >"$tmp/key"
printf %s "$CLUSTER_CA" >"$tmp/ca"
unset CLIENT_CERT CLIENT_KEY CLUSTER_CA
get() {
  curl --silent --no-buffer --connect-timeout 3 --max-time 10 \
    --cert "$tmp/cert" --key "$tmp/key" --cacert "$tmp/ca" \
    --output "$tmp/body" --write-out '%{http_code}' "$API/$1"
}
# A new cluster has no serving workload to interrupt.
status=$(get "apis/apps/v1/namespaces/$NAMESPACE/deployments/llama-swap")
if [[ $status == 404 ]] && jq -e '.reason=="NotFound" and .details.name=="llama-swap"' "$tmp/body" >/dev/null; then exit 0; fi
[[ $status == 200 ]] || { echo "Cannot verify llama-swap deployment" >&2; exit 1; }
for ((attempt=1;attempt<=6;attempt++)); do
  rc=0
  status=$(get "api/v1/namespaces/$NAMESPACE/services/http:llama-swap:8080/proxy/api/events") || rc=$?
  # The SSE connection must stay open until curl's deadline.
  if [[ $rc == 28 && $status == 200 ]] && idle <"$tmp/body" >/dev/null 2>&1; then
    echo "llama-swap had no in-flight requests during preflight"
    exit 0
  fi
  echo "Deferring llama-swap restart (busy or observation unavailable, attempt $attempt/6)" >&2
done
echo "No idle window. Leave the running configuration intact for the next apply." >&2
exit 1
