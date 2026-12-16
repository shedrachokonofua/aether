#!/usr/bin/env bash
# Turmeric project Admin with projects:read and projects:write. The Pop token
# belongs to another organization and cannot configure this project.
set -euo pipefail
: "${TURMERIC_API_TOKEN:?Set a Turmeric Orion admin API token}"
url=https://turmeric.home.shdr.ch/api/v1/projects/93683bdb-d3bf-4115-b2c8-e186b3f2ed27/otel-export
desired=$(jq -ce . config/turmeric-orion-otel.json)
request() {
  printf 'Authorization: Bearer %s\n' "$TURMERIC_API_TOKEN" |
    curl --fail-with-body --silent --show-error --max-time 20 --header @- "$@" "$url"
}
before=$(request)
if jq -e --argjson desired "$desired" '. == $desired' <<<"$before" >/dev/null; then
  echo "Orion UX export already matches"
  exit 0
fi
jq -e '.enabled == false' <<<"$before" >/dev/null || {
  echo "Orion export has different active settings. Review before replacing them." >&2
  exit 1
}
request --request PUT --json "$desired" >/dev/null
request | jq -e --argjson desired "$desired" 'select(. == $desired)'
