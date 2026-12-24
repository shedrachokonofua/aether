#!/bin/sh
# Verifies delphi-http-5xx-rate and delphi-sql-errors rawSql unchanged from
# tofu/k8s-platform/grafana_assets/alerting/rules/delphi.yml in clickhouse local.
# Uses POSIX sh + yq + clickhouse + git (no Python; AGENTS.md rule 8).
set -eu

RULE_FILE="${RULE_FILE:-tofu/k8s-platform/grafana_assets/alerting/rules/delphi.yml}"
HTTP_UID="delphi-http-5xx-rate"
SQL_UID="delphi-sql-errors"

for tool in clickhouse yq git sha256sum awk; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL: missing required tool: $tool" >&2
    exit 1
  fi
done

if [ ! -f "$RULE_FILE" ]; then
  echo "FAIL: rule file not found: $RULE_FILE" >&2
  exit 1
fi

TESTED_SHA="$(git rev-parse HEAD)"
BASE_SHA="${CI_MERGE_REQUEST_DIFF_BASE_SHA:?CI_MERGE_REQUEST_DIFF_BASE_SHA is required}"
echo "tested_sha=${TESTED_SHA}"
echo "base_sha=${BASE_SHA}"

if ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
  git fetch --no-tags --depth=1 origin "$BASE_SHA"
fi

extract_sql() {
  _src="$1"
  _uid="$2"
  _yq=".groups[].rules[] | select(.uid == \"${_uid}\") | .data[] | select(.refId == \"A\") | .model.rawSql"
  if [ "$_src" = "HEAD" ]; then
    _out="$(yq -r "$_yq" "$RULE_FILE")"
  else
    _out="$(git show "${_src}:${RULE_FILE}" | yq -r "$_yq")"
  fi
  if [ -z "$_out" ] || [ "$_out" = "null" ]; then
    echo "FAIL: empty rawSql for ${_uid} at ${_src}" >&2
    exit 1
  fi
  printf '%s' "$_out"
}

HTTP_SQL="$(extract_sql HEAD "$HTTP_UID")"
SQL_SQL="$(extract_sql HEAD "$SQL_UID")"
BASE_HTTP_SQL="$(extract_sql "$BASE_SHA" "$HTTP_UID")"
BASE_SQL_SQL="$(extract_sql "$BASE_SHA" "$SQL_UID")"

print_sha256() {
  _label="$1"
  _text="$2"
  _hash="$(printf '%s' "$_text" | sha256sum | awk '{print $1}')"
  echo "${_label}=${_hash}"
}

print_sha256 "sha256[${HTTP_UID}]" "$HTTP_SQL"
print_sha256 "sha256[${SQL_UID}]" "$SQL_SQL"
print_sha256 "base_sha256[${HTTP_UID}]" "$BASE_HTTP_SQL"
print_sha256 "base_sha256[${SQL_UID}]" "$BASE_SQL_SQL"

# Minimal otel schema matching ansible/playbooks/monitoring_stack/clickhouse/20-otel-schema.sql.
SCHEMA_SQL="
CREATE DATABASE IF NOT EXISTS otel;
CREATE TABLE otel.otel_metrics_sum (
  ResourceAttributes Map(LowCardinality(String), String),
  ServiceName LowCardinality(String),
  MetricName String,
  Attributes Map(LowCardinality(String), String),
  StartTimeUnix DateTime64(9),
  TimeUnix DateTime64(9),
  Value Float64,
  Flags UInt32
) ENGINE = Memory;
CREATE TABLE otel.otel_metrics_gauge (
  ResourceAttributes Map(LowCardinality(String), String),
  ServiceName LowCardinality(String),
  MetricName String,
  Attributes Map(LowCardinality(String), String),
  StartTimeUnix DateTime64(9),
  TimeUnix DateTime64(9),
  Value Float64,
  Flags UInt32
) ENGINE = Memory;
"

# Helper to emit a single otel_metrics_sum row with live pod keys and 1970 StartTimeUnix.
# Args: metric, pod, extra_attr_kv (e.g. "'method', 'POST', 'route', '/x', 'status_class', '5xx'"), time_expr, value, [flags=0]
sum_row() {
  _metric="$1"
  _pod="$2"
  _attrs="$3"
  _ts="$4"
  _val="$5"
  _flags="${6:-0}"
  if [ -n "$_pod" ]; then
    _res="map('k8s.pod.name', '${_pod}')"
    _attr_map="map('pod', '${_pod}', ${_attrs})"
  else
    _res="map()"
    _attr_map="map(${_attrs})"
  fi
  printf "INSERT INTO otel.otel_metrics_sum VALUES (%s, 'delphi', '%s', %s, toDateTime64('1970-01-01 00:00:00', 9), %s, %s, %s);\n" \
    "$_res" "$_metric" "$_attr_map" "$_ts" "$_val" "$_flags"
}

# Helper to emit a delphi `up` gauge row with pod in ResourceAttributes['k8s.pod.name'].
up_row() {
  _pod="$1"
  _ts="$2"
  _val="$3"
  _flags="${4:-0}"
  printf "INSERT INTO otel.otel_metrics_gauge VALUES (map('k8s.pod.name', '%s'), 'delphi', 'up', map('pod', '%s'), toDateTime64('1970-01-01 00:00:00', 9), %s, %s, %s);\n" \
    "$_pod" "$_pod" "$_ts" "$_val" "$_flags"
}

# Helper to emit a kube_pod_container_state_started row with NO ResourceAttributes['k8s.pod.name'].
ksm_start_row() {
  _pod="$1"
  _ts="$2"
  _start_unix_expr="$3"
  _flags="${4:-0}"
  printf "INSERT INTO otel.otel_metrics_gauge VALUES (map(), 'kube-state-metrics', 'kube_pod_container_state_started', map('namespace', 'delphi', 'container', 'delphi', 'pod', '%s'), toDateTime64('1970-01-01 00:00:00', 9), %s, %s, %s);\n" \
    "$_pod" "$_ts" "$_start_unix_expr" "$_flags"
}

run_sql() {
  _query="$1"
  _inserts="$2"
  {
    printf '%s\n' "$SCHEMA_SQL"
    printf '%s\n' "$_inserts"
    printf '%s;\n' "$_query"
  } | clickhouse local --multiquery --output-format TabSeparated
}

failures=0
passed=0

check_case() {
  _name="$1"
  _kind="$2"
  _expected="$3"
  _inserts="$4"

  if [ "$_kind" = "http" ]; then
    _head_sql="$HTTP_SQL"
    _base_sql="$BASE_HTTP_SQL"
  else
    _head_sql="$SQL_SQL"
    _base_sql="$BASE_SQL_SQL"
  fi

  _actual="$(run_sql "$_head_sql" "$_inserts")"
  _base="$(run_sql "$_base_sql" "$_inserts")"

  _disp_actual="$_actual"
  [ -n "$_disp_actual" ] || _disp_actual="<empty>"
  _disp_base="$_base"
  [ -n "$_disp_base" ] || _disp_base="<empty>"

  echo "case=${_name} query=${_kind} expected=${_expected} actual=${_disp_actual} base=${_disp_base}"

  case "$_disp_actual" in
    *"
"*)
      echo "FAIL: case=${_name} returned multiple lines" >&2
      failures=$((failures + 1))
      return 0
      ;;
  esac

  if [ "$_disp_actual" != "$_expected" ]; then
    echo "FAIL: case=${_name} expected=${_expected} got=${_disp_actual}" >&2
    failures=$((failures + 1))
    return 0
  fi
  passed=$((passed + 1))
}

POD_A="delphi-69f857996d-dw2s7"
POD_B="delphi-69f857996d-x7r69"
H2XX="'method', 'GET', 'route', '/ok', 'status_class', '2xx'"
H5XX="'method', 'POST', 'route', '/v1/batch', 'status_class', '5xx'"
SQL_ERR="'mode', 'single', 'status', 'error'"

# 1. New 5xx series on a pod with an earlier successful scrape, container started before read range.
#    Existing 2xx rises by 19 inside the window (10 -> 29), new 5xx starts at 1 => 1 / 20 = 0.05 (base: 0 / 19 = 0).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_A" "now() - INTERVAL 8 MINUTE" "1"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 4 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "29"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "1"
)"
check_case "http-new-series-scrape-proof" "http" "0.05" "$FIXTURE"

# 2. The 22 December shape: existing 5xx rises by 1, new 5xx on another pod starts at 1, total = 10 => 0.2.
#    Base misses the new series (sees 8 + 1 = 9 < 10 => <empty>).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_A" "now() - INTERVAL 8 MINUTE" "1"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 4 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "18"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 6 MINUTE" "3"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 4 MINUTE" "3"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "4"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "1"
)"
check_case "http-22-dec-shape" "http" "0.2" "$FIXTURE"

# 3. New series, container started inside the window, no earlier scrape: first value counts (1 / 20 = 0.05).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 3 MINUTE)"
  up_row "$POD_A" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 4 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "29"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "1"
)"
check_case "http-new-series-container-start-in-window" "http" "0.05" "$FIXTURE"

# 4. New series, container started just before the window, no earlier successful scrape,
#    first sample inside the window: first value counts (1 / 20 = 0.05).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 6 MINUTE)"
  up_row "$POD_A" "now() - INTERVAL 8 MINUTE" "1"
  up_row "$POD_B" "now() - INTERVAL 4 MINUTE" "0"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 4 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "29"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "1"
)"
check_case "http-new-series-container-start-before-window" "http" "0.05" "$FIXTURE"

# 5. Existing series with a baseline: only the increase inside the window counts (2 / 10 = 0.2).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 10 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "108"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 10 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "102"
)"
check_case "http-existing-series-baseline" "http" "0.2" "$FIXTURE"

# 6. Old series that grew only before the window: it adds 0 (0 / 10 = 0).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_A" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 4 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "20"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 12 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 8 MINUTE" "5"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "5"
)"
check_case "http-old-series-grew-before-window" "http" "0" "$FIXTURE"

# 7. Counter reset inside the window: value after the reset counts (2 + 1 = 3 out of 10 => 0.3).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "17"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 3 MINUTE" "2"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 1 MINUTE" "3"
)"
check_case "http-counter-reset-in-window" "http" "0.3" "$FIXTURE"

# 8. Gap shorter than the read range: only the step from the baseline counts (2 / 10 = 0.2).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "108"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 12 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "52"
)"
check_case "http-gap-shorter-than-read-range" "http" "0.2" "$FIXTURE"

# 9. Gap longer than the read range, container started before read range, no earlier sample or scrape:
#    the old total (50) adds 0; the subsequent step (50 -> 51) adds 1 => 1 / 10 = 0.1.
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "109"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 20 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 1 MINUTE" "51"
)"
check_case "http-gap-longer-than-read-range" "http" "0.1" "$FIXTURE"

# 10. Gap with stale marker rows (Flags bit 1), container started before read range: old total adds 0.
#     Also includes a stale up=1 row (Flags=1) to confirm stale up markers are ignored.
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "1" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "110"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 10 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 7 MINUTE" "0" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 3 MINUTE" "0" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "50"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "40"
)"
check_case "http-gap-with-stale-markers" "http" "0" "$FIXTURE"

# 11. Only a failed scrape (up = 0) before an old series returns, container started before read range:
#     old total adds 0 (0 / 10 = 0).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "0"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "110"
  sum_row delphi_http_requests_total "$POD_B" "$H5XX" "now() - INTERVAL 2 MINUTE" "50"
)"
check_case "http-failed-scrape-only" "http" "0" "$FIXTURE"

# 12. First SQL error on a pod with no earlier SQL series: it counts (1; base: 0).
FIXTURE="$(
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_sql_queries_total "$POD_B" "$SQL_ERR" "now() - INTERVAL 2 MINUTE" "1"
)"
check_case "sql-first-error-no-prior-series" "sql" "1" "$FIXTURE"

# 13. Fewer than 10 HTTP requests: no row. Paired with a 10-request control that returns a row.
FIXTURE_CTRL="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "19"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 6 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "2"
)"
check_case "http-10-requests-control" "http" "0.1" "$FIXTURE_CTRL"

FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "10"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "18"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 6 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H5XX" "now() - INTERVAL 2 MINUTE" "2"
)"
check_case "http-below-10-requests" "http" "<empty>" "$FIXTURE"

# Additional SQL boundary checks: Proof B before window, unproved gap + stale markers, no window row (HAVING count() > 0).
FIXTURE="$(
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 6 MINUTE)"
  up_row "$POD_B" "now() - INTERVAL 4 MINUTE" "0"
  sum_row delphi_sql_queries_total "$POD_B" "$SQL_ERR" "now() - INTERVAL 2 MINUTE" "2"
)"
check_case "sql-container-start-before-window" "sql" "2" "$FIXTURE"

FIXTURE="$(
  ksm_start_row "$POD_B" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  up_row "$POD_B" "now() - INTERVAL 8 MINUTE" "0"
  up_row "$POD_B" "now() - INTERVAL 7 MINUTE" "1" "1"
  sum_row delphi_sql_queries_total "$POD_B" "$SQL_ERR" "now() - INTERVAL 20 MINUTE" "10"
  sum_row delphi_sql_queries_total "$POD_B" "$SQL_ERR" "now() - INTERVAL 3 MINUTE" "0" "1"
  sum_row delphi_sql_queries_total "$POD_B" "$SQL_ERR" "now() - INTERVAL 2 MINUTE" "10"
)"
check_case "sql-gap-and-stale-markers" "sql" "0" "$FIXTURE"

FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_sql_queries_total "$POD_A" "$SQL_ERR" "now() - INTERVAL 8 MINUTE" "5"
)"
check_case "sql-no-window-sample" "sql" "<empty>" "$FIXTURE"

# Empty pod key must never join to a proof row (even if a proof row has an empty pod key).
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  ksm_start_row "" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 2 MINUTE)"
  up_row "" "now() - INTERVAL 8 MINUTE" "1"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 6 MINUTE" "100"
  sum_row delphi_http_requests_total "$POD_A" "$H2XX" "now() - INTERVAL 2 MINUTE" "110"
  sum_row delphi_http_requests_total "" "$H5XX" "now() - INTERVAL 2 MINUTE" "50"
)"
check_case "http-empty-pod-key-no-proof" "http" "0" "$FIXTURE"

# Future rows beyond now() must be excluded by TimeUnix <= now().
FIXTURE="$(
  ksm_start_row "$POD_A" "now() - INTERVAL 1 MINUTE" "toUnixTimestamp(now() - INTERVAL 30 MINUTE)"
  sum_row delphi_sql_queries_total "$POD_A" "$SQL_ERR" "now() - INTERVAL 6 MINUTE" "5"
  sum_row delphi_sql_queries_total "$POD_A" "$SQL_ERR" "now() - INTERVAL 2 MINUTE" "6"
  sum_row delphi_sql_queries_total "$POD_A" "$SQL_ERR" "now() + INTERVAL 2 MINUTE" "100"
)"
check_case "sql-upper-bound-excludes-future" "sql" "1" "$FIXTURE"

echo "summary: passed=${passed} failed=${failures}"
test "$failures" -eq 0
