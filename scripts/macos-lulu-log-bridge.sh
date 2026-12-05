#!/usr/bin/env bash
# Bridge Objective-See LuLu v4.6 macOS Unified Log events into rotating NDJSON
# (/var/log/metatron/lulu.ndjson) for OTel Collector -> ClickHouse ingestion.
#
# Run as a LaunchDaemon via config/fleet/com.aether.metatron.lulu-log-bridge.plist.
set -euo pipefail

LOG_DIR="${METATRON_LOG_DIR:-/var/log/metatron}"
LOG_FILE="${LOG_DIR}/lulu.ndjson"
MAX_BYTES="${METATRON_LULU_MAX_BYTES:-26214400}" # 25 MiB rotation threshold

mkdir -p "${LOG_DIR}"
touch "${LOG_FILE}"
chmod 0640 "${LOG_FILE}"

PREDICATE='subsystem == "com.objective-see.lulu" OR process == "LuLu" OR process == "com.objective-see.lulu.extension"'

rotate_if_needed() {
  local size=0
  if [ -f "${LOG_FILE}" ]; then
    size=$(stat -f%z "${LOG_FILE}" 2>/dev/null || stat -c%s "${LOG_FILE}" 2>/dev/null || echo 0)
  fi
  if [ "${size}" -ge "${MAX_BYTES}" ]; then
    mv -f "${LOG_FILE}" "${LOG_FILE}.1"
    : > "${LOG_FILE}"
    chmod 0640 "${LOG_FILE}"
  fi
}

line_count=0
/usr/bin/log stream --style ndjson --level info --predicate "${PREDICATE}" | while IFS= read -r line; do
  # Skip non-JSON banner lines emitted by `log stream` on startup
  case "${line}" in
    \{*)
      printf '%s\n' "${line}" >> "${LOG_FILE}"
      line_count=$((line_count + 1))
      if [ $((line_count % 500)) -eq 0 ]; then
        rotate_if_needed
      fi
      ;;
  esac
done
