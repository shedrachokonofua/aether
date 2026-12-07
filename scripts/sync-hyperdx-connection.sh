#!/usr/bin/env bash
# =============================================================================
# Sync HyperDX / ClickStack MongoDB `aether-clickhouse` Connection Password
# =============================================================================
# Why this script exists:
#   `tofu/home/kubernetes/hyperdx.tf` renders `clickhouse.hyperdx_password` into
#   Secret `hyperdx-config` (`connections.json`) and rolls the HyperDX pod via
#   `aether.shdr.ch/config-checksum`. However, HyperDX only imports
#   `connections.json` into MongoDB on initial empty-DB bootstrap. After a
#   `clickhouse.hyperdx_password` rotation, MongoDB retains the old password and
#   both the UI and ClickStack MCP (`/api/mcp` via Meridian) fail ClickHouse auth
#   for `hyperdx_reader` until the stored connection document is updated via
#   HyperDX's API (`PUT /api/v2/connections/<id>`) or Team Settings -> Connections.
#
# Usage (run inside `nix develop`):
#   ./scripts/sync-hyperdx-connection.sh           # dry-run (default, read-only)
#   ./scripts/sync-hyperdx-connection.sh --apply   # updates MongoDB via API
#
# Security:
#   - Never prints, logs, or passes secrets on process argv (`curl -K -` and
#     `--data-binary @-` read credentials strictly over stdin/fds).
set -euo pipefail
set +x

APPLY=false
HYPERDX_URL="${HYPERDX_URL:-https://hyperdx.home.shdr.ch}"
CONNECTION_NAME="${HYPERDX_CONNECTION_NAME:-aether-clickhouse}"
CLICKHOUSE_HOST="${HYPERDX_CLICKHOUSE_HOST:-https://clickhouse.home.shdr.ch:443}"
CLICKHOUSE_USER="${HYPERDX_CLICKHOUSE_USER:-hyperdx_reader}"

for arg in "$@"; do
  case "$arg" in
    --apply)   APPLY=true ;;
    --dry-run) APPLY=false ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg (expected --dry-run or --apply)" >&2
      exit 64
      ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS_FILE="${REPO_ROOT}/secrets/secrets.yml"

for cmd in sops yq jq curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: missing required tool '$cmd' — run inside 'nix develop --command ...'" >&2
    exit 1
  fi
done

if [[ ! -f "$SECRETS_FILE" ]]; then
  echo "ERROR: SOPS secrets file not found: $SECRETS_FILE" >&2
  exit 1
fi

# Decrypt credentials into memory without writing plaintext to disk or stdout.
DECRYPTED="$(sops -d "$SECRETS_FILE")"
HYPERDX_API_KEY="$(printf '%s' "$DECRYPTED" | yq -r '.hyperdx.api_key // ""')"
HYPERDX_CH_PASSWORD="$(printf '%s' "$DECRYPTED" | yq -r '.clickhouse.hyperdx_password // ""')"
unset DECRYPTED

if [[ -z "$HYPERDX_API_KEY" || -z "$HYPERDX_CH_PASSWORD" ]]; then
  echo "ERROR: hyperdx.api_key or clickhouse.hyperdx_password is empty in secrets/secrets.yml" >&2
  exit 1
fi

# List existing HyperDX connections via API v2 (Bearer header passed via stdin config).
# Next.js proxies /api/:path* -> Express /:path*, and Express mounts v2 at /api/v2,
# so the external URL through the UI proxy is /api/api/v2/connections.
CONNECTIONS_JSON="$(
  printf 'header = "Authorization: Bearer %s"\n' "$HYPERDX_API_KEY" \
    | curl -fsS --max-time 15 -K - "${HYPERDX_URL}/api/api/v2/connections"
)"

CONN_ID="$(
  printf '%s' "$CONNECTIONS_JSON" \
    | jq -r --arg name "$CONNECTION_NAME" --arg user "$CLICKHOUSE_USER" '
        (if type == "array" then . else (.data // .connections // []) end)
        | map(select((.name == $name) or (.username == $user)))
        | .[0] | (.id // ._id // "")
      '
)"

if [[ -z "$CONN_ID" ]]; then
  echo "ERROR: could not find HyperDX connection '${CONNECTION_NAME}' (user '${CLICKHOUSE_USER}') at ${HYPERDX_URL}" >&2
  exit 1
fi

printf 'Matched HyperDX connection: id=%s name=%s host=%s username=%s\n' \
  "$CONN_ID" "$CONNECTION_NAME" "$CLICKHOUSE_HOST" "$CLICKHOUSE_USER"

if [[ "$APPLY" != "true" ]]; then
  echo "DRY-RUN: re-run with --apply to sync clickhouse.hyperdx_password into HyperDX MongoDB."
  exit 0
fi

PAYLOAD="$(
  jq -n \
    --arg name "$CONNECTION_NAME" \
    --arg host "$CLICKHOUSE_HOST" \
    --arg username "$CLICKHOUSE_USER" \
    --arg password "$HYPERDX_CH_PASSWORD" \
    '{name: $name, host: $host, username: $username, password: $password}'
)"
unset HYPERDX_CH_PASSWORD

HTTP_CODE="$(
  printf '%s' "$PAYLOAD" | curl -sS --max-time 15 -o /dev/null -w '%{http_code}' \
    -X PUT \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$HYPERDX_API_KEY") \
    -H "Content-Type: application/json" \
    --data-binary @- \
    "${HYPERDX_URL}/api/api/v2/connections/${CONN_ID}"
)"
unset PAYLOAD HYPERDX_API_KEY

if [[ "$HTTP_CODE" =~ ^2[0-9]{2}$ ]]; then
  echo "OK (HTTP ${HTTP_CODE}): HyperDX connection '${CONNECTION_NAME}' (${CONN_ID}) password synced."
  echo "Verify ClickStack MCP (meridian) with clickstack_list_sources."
else
  echo "ERROR: HyperDX API returned HTTP ${HTTP_CODE} updating connection '${CONN_ID}'." >&2
  exit 1
fi
