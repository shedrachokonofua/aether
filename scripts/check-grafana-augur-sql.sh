#!/bin/sh
# Fast direct-ClickHouse SQL verification for static alert rules:
#   - All 19 augur-step-stall cases (extracted verbatim from augur.yml)
#   - All 3 disk-smart-unhealthy cases (extracted verbatim from infra-hosts.yml)
#   - pve-thin-pool-space-low cases (extracted verbatim from infra-hosts.yml)
# Runs in ~1-2 seconds without booting Grafana. Grafana provisioning & stateful
# hysteresis/transition tests live in scripts/check-grafana-alerts.sh.
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"

AUGUR_FILE="${AUGUR_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/augur.yml}"
HOSTS_FILE="${HOSTS_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/infra-hosts.yml}"
TABLE="otel.otel_metrics_gauge"
SERIES_START="2026-01-01 00:00:00.000000000"

# Extracts the rawSql block scalar for RULE_UID from RULE_FILE without yq.
extract_rule_sql() {
  src="$1"
  uid="$2"
  awk -v want_uid="$uid" '
    function leading_spaces(s,    n) {
      n = 0
      while (substr(s, n + 1, 1) == " ") n++
      return n
    }
    BEGIN { in_rule = 0; in_sql = 0; rule_indent = -1; sql_indent = -1; content_indent = -1; found = 0 }
    {
      sub(/\r$/, "")
      if (in_sql) {
        if ($0 ~ /^[[:space:]]*$/) {
          if (content_indent >= 0) print ""
          next
        }
        ind = leading_spaces($0)
        if (ind <= sql_indent) exit 0
        if (content_indent < 0) content_indent = ind
        print substr($0, content_indent + 1)
        found = 1
        next
      }
      if (!in_rule) {
        if ($0 ~ "^[[:space:]]*- uid: " want_uid "$") {
          in_rule = 1
          rule_indent = leading_spaces($0)
        }
        next
      }
      if ($0 !~ /^[[:space:]]*$/ && leading_spaces($0) <= rule_indent && $0 ~ /^[[:space:]]*- uid: /) exit 1
      if ($0 ~ /^[[:space:]]*rawSql:[[:space:]]*\|[[:space:]]*$/) {
        in_sql = 1
        sql_indent = leading_spaces($0)
        next
      }
    }
    END { if (!found) exit 1 }
  ' "$src"
}

init_clickhouse_schema() {
  log "Creating minimal $TABLE table..."
  ch_query "CREATE DATABASE IF NOT EXISTS otel"
  ch_query "DROP TABLE IF EXISTS ${TABLE}"
  ch_query "DROP TABLE IF EXISTS ${TABLE}_stage"
  ch_query "
    CREATE TABLE ${TABLE} (
      TimeUnix DateTime64(9),
      StartTimeUnix DateTime64(9) DEFAULT TimeUnix,
      ServiceName LowCardinality(String),
      MetricName String,
      Attributes Map(LowCardinality(String), String),
      Value Float64,
      Flags UInt32 DEFAULT 0,
      ResourceAttributes Map(LowCardinality(String), String) DEFAULT map()
    ) ENGINE = MergeTree
    ORDER BY (ServiceName, MetricName, toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix)
  "
  ch_query "CREATE TABLE ${TABLE}_stage AS ${TABLE}"
}

row() {
  printf "(now() - INTERVAL %s SECOND, '%s', '%s', map(%s), %s, %s)" "$1" "$2" "$3" "$4" "$5" "$6"
}

age_row() {
  row "$2" augur augur_last_step_age_seconds \
    "'namespace', '${4:-augur}', 'pod', '${5:-augur-0}'" "$1" "${3:-0}"
}

deployment_row() {
  row "$3" kube-state-metrics "$1" \
    "'namespace', 'augur', 'deployment', '${5:-augur}'" "$2" "${4:-0}"
}

spec_row() {
  deployment_row kube_deployment_spec_replicas "$@"
}

load_rows() {
  values=""
  for value in "$@"; do
    values="${values}${values:+, }${value}"
  done
  ch_query "TRUNCATE TABLE ${TABLE}_stage"
  if [ -n "$values" ]; then
    ch_query "INSERT INTO ${TABLE}_stage (TimeUnix, ServiceName, MetricName, Attributes, Value, Flags) VALUES ${values}"
  fi
  ch_query "EXCHANGE TABLES ${TABLE} AND ${TABLE}_stage"
}

# augur-step-stall returns exactly one row with numeric column `value` (0 or 1).
check_augur_case() {
  case_name="$1"
  expected="$2"
  shift 2
  load_rows "$@"
  got="$(ch_query "${AUGUR_SQL}
FORMAT TabSeparated" | tr -d ' \r' | awk 'NF > 0')"
  [ "$got" = "$expected" ] || fail "[augur:${case_name}] expected value='${expected}', got '${got}'"
  log "PASS [augur:${case_name}] value=${got}"
}

disk_row() {
  printf "(map('service.instance.id','%s'),'proxmox-hosts-smart','smartctl_device_smart_status',map('device','/dev/sda'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,%s)" \
    "$1" "$SERIES_START" "$2" "$3" "$4"
}

expand_time_macros() {
  sql="$1"
  window_s="$2"
  printf '%s' "$sql" | sed \
    -e "s/\\\$__fromTime/now64(9) - INTERVAL ${window_s} SECOND/g" \
    -e 's/\$__toTime/now64(9)/g'
}

check_disk_smart_cases() {
  ch_query "TRUNCATE TABLE ${TABLE}_stage"
  ch_query "
    INSERT INTO ${TABLE}_stage
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags)
    VALUES
      $(disk_row 'ci-disk-healthy-gap:9633' 60 1 0),
      $(disk_row 'ci-disk-healthy-gap:9633' 30 0 1),
      $(disk_row 'ci-disk-failed:9633' 60 0 0),
      $(disk_row 'ci-disk-failed-gap:9633' 60 0 0),
      $(disk_row 'ci-disk-failed-gap:9633' 30 0 1)
  "
  ch_query "EXCHANGE TABLES ${TABLE} AND ${TABLE}_stage"

  # disk-smart-unhealthy uses Grafana time macros ($__fromTime / $__toTime for from: 300)
  # and fires on evaluator `lt 1` (0 = unhealthy/alerting, 1 = healthy/normal).
  disk_sql_expanded="$(expand_time_macros "$DISK_SQL" 300)"
  res="$(ch_query "${disk_sql_expanded}
FORMAT TabSeparated" | awk 'NF > 0')"
  hg_val="$(printf '%s\n' "$res" | awk -F'\t' '$1 == "ci-disk-healthy-gap:9633" { print $3 }')"
  [ "$hg_val" = "1" ] || fail "[disk-smart:healthy-gap] expected 1 (healthy), got '${hg_val}' in: $res"
  for inst in ci-disk-failed:9633 ci-disk-failed-gap:9633; do
    val="$(printf '%s\n' "$res" | awk -F'\t' -v w="$inst" '$1 == w { print $3 }')"
    [ "$val" = "0" ] || fail "[disk-smart:${inst}] expected 0 (alerting, lt 1), got '${val}' in: $res"
  done
  log "PASS [disk-smart] healthy-gap=1 (quiet), failed=0 & failed-gap=0 (alerting)"
}

pve_row() {
  # args: exporter_instance metric storage_id age_seconds value [flags] [service_name]
  printf "(map('service.instance.id','%s'),'%s','%s',map('id','%s'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,%s)" \
    "$1" "${7:-proxmox-cluster}" "$2" "$3" "$SERIES_START" "$4" "$5" "${6:-0}"
}

assert_pool_value() {
  res="$1"
  node="$2"
  pool="$3"
  expected="$4"
  label="$5"
  got="$(printf '%s\n' "$res" | awk -F'\t' -v n="$node" -v p="$pool" '$1 == n && $2 == p { print $3 }')"
  count="$(printf '%s\n' "$res" | awk -F'\t' -v n="$node" -v p="$pool" '$1 == n && $2 == p { c++ } END { print c + 0 }')"
  [ "$count" -eq 1 ] || fail "[thin-pool:${label}] expected 1 row for ${node}/${pool}, got ${count} in: $res"
  awk -v g="$got" -v e="$expected" 'BEGIN { d = g - e; if (d < 0) d = -d; exit (d < 0.0001 ? 0 : 1) }' \
    || fail "[thin-pool:${label}] expected ${node}/${pool}=${expected}, got '${got}' in: $res"
}

check_thin_pool_cases() {
  ch_query "TRUNCATE TABLE ${TABLE}_stage"
  ch_query "
    INSERT INTO ${TABLE}_stage
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags)
    VALUES
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/niobe/local-lvm' 30 45),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/niobe/local-lvm' 30 100),
      $(pve_row 'ci-pve-3' pve_disk_usage_bytes 'storage/oracle/local-fast' 30 50),
      $(pve_row 'ci-pve-3' pve_disk_size_bytes 'storage/oracle/local-fast' 30 200),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/neo/local-lvm' 50 18),
      $(pve_row 'ci-pve-2' pve_disk_usage_bytes 'storage/neo/local-lvm' 40 19),
      $(pve_row 'ci-pve-3' pve_disk_usage_bytes 'storage/neo/local-lvm' 30 20),
      $(pve_row 'ci-pve-4' pve_disk_usage_bytes 'storage/neo/local-lvm' 20 20),
      $(pve_row 'ci-pve-5' pve_disk_usage_bytes 'storage/neo/local-lvm' 10 25),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/neo/local-lvm' 50 100),
      $(pve_row 'ci-pve-5' pve_disk_size_bytes 'storage/neo/local-lvm' 10 100),
      $(pve_row 'ci-pve-2' pve_disk_usage_bytes 'storage/trinity/local-lvm' 15 40),
      $(pve_row 'ci-pve-3' pve_disk_usage_bytes 'storage/trinity/local-lvm' 15 40),
      $(pve_row 'ci-pve-2' pve_disk_size_bytes 'storage/trinity/local-lvm' 15 100),
      $(pve_row 'ci-pve-3' pve_disk_size_bytes 'storage/trinity/local-lvm' 15 100),
      $(pve_row 'ci-pve-4' pve_disk_usage_bytes 'storage/smith/local-lvm' 60 92),
      $(pve_row 'ci-pve-4' pve_disk_usage_bytes 'storage/smith/local-lvm' 10 0 1),
      $(pve_row 'ci-pve-4' pve_disk_size_bytes 'storage/smith/local-lvm' 60 100),
      $(pve_row 'ci-pve-4' pve_disk_size_bytes 'storage/smith/local-lvm' 10 0 1),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/niobe/local-fast' 10 80 1),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/niobe/local-fast' 10 100 1),
      $(pve_row 'ci-pve-5' pve_disk_usage_bytes 'storage/neo/local-fast' 360 95),
      $(pve_row 'ci-pve-5' pve_disk_size_bytes 'storage/neo/local-fast' 360 100),
      $(pve_row 'ci-pve-3' pve_disk_usage_bytes 'storage/oracle/local-lvm' 30 95),
      $(pve_row 'ci-pve-3' pve_disk_size_bytes 'storage/oracle/local-lvm' 360 100),
      $(pve_row 'ci-pve-4' pve_disk_usage_bytes 'storage/smith/local-fast' 360 95),
      $(pve_row 'ci-pve-4' pve_disk_size_bytes 'storage/smith/local-fast' 30 100),
      $(pve_row 'ci-pve-2' pve_disk_usage_bytes 'storage/trinity/local-fast' 30 50),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/alpha/local-lvm' 30 50),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/alpha/local-lvm' 60 100),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/alpha/local-lvm' 10 0),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/beta/local-lvm' 30 10),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/beta/local-lvm' 30 -100),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/gamma/local-lvm' 30 "CAST('nan' AS Float64)"),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/gamma/local-lvm' 30 100),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/boundary90/local-lvm' 30 9000),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/boundary90/local-lvm' 30 10000),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/over90/local-lvm' 30 9001),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/over90/local-lvm' 30 10000),
      $(pve_row 'ci-pve-1' pve_disk_usage_bytes 'storage/wrongsvc/local-lvm' 30 95 0 other-service),
      $(pve_row 'ci-pve-1' pve_disk_size_bytes 'storage/wrongsvc/local-lvm' 30 100 0 other-service),
      $(pve_row 'ci-pve-5' pve_disk_usage_bytes 'storage/neo/ceph-vm-disks' 30 95),
      $(pve_row 'ci-pve-5' pve_disk_size_bytes 'storage/neo/ceph-vm-disks' 30 100),
      $(pve_row 'ci-pve-5' pve_disk_usage_bytes 'storage/a/b/local-lvm' 30 95),
      $(pve_row 'ci-pve-5' pve_disk_size_bytes 'storage/a/b/local-lvm' 30 100),
      $(pve_row 'ci-pve-5' pve_disk_usage_bytes 'storage//local-lvm' 30 95),
      $(pve_row 'ci-pve-5' pve_disk_size_bytes 'storage//local-lvm' 30 100)
  "
  ch_query "EXCHANGE TABLES ${TABLE} AND ${TABLE}_stage"

  pool_sql_expanded="$(expand_time_macros "$THIN_POOL_SQL" 300)"
  with_names="$(ch_query "${pool_sql_expanded}
FORMAT TabSeparatedWithNames" | awk 'NF > 0')"
  header="$(printf '%s\n' "$with_names" | sed -n '1p')"
  [ "$header" = "$(printf 'node\tpool\tvalue')" ] \
    || fail "[thin-pool:header] expected 'node<TAB>pool<TAB>value', got '${header}'"
  res="$(printf '%s\n' "$with_names" | sed '1d')"

  total_rows="$(printf '%s\n' "$res" | awk 'NF > 0 { c++ } END { print c + 0 }')"
  [ "$total_rows" -eq 7 ] || fail "[thin-pool:row-count] expected 7 valid rows, got ${total_rows} in: $res"

  assert_pool_value "$res" niobe local-lvm 45 fresh_local_lvm
  assert_pool_value "$res" oracle local-fast 25 fresh_local_fast
  assert_pool_value "$res" neo local-lvm 25 duplicate_exporters_latest_wins
  assert_pool_value "$res" trinity local-lvm 40 duplicate_exporters_same_time
  assert_pool_value "$res" smith local-lvm 92 flagged_marker_ignored
  assert_pool_value "$res" boundary90 local-lvm 90 boundary_90_not_gt
  assert_pool_value "$res" over90 local-lvm 90.01 above_90_gt

  # Total absence (all rows stale/empty) returns zero rows so noDataState: Alerting fires.
  ch_query "TRUNCATE TABLE ${TABLE}_stage"
  ch_query "EXCHANGE TABLES ${TABLE} AND ${TABLE}_stage"
  empty_rows="$(ch_query "${pool_sql_expanded}
FORMAT TabSeparated" | awk 'NF > 0 { c++ } END { print c + 0 }')"
  [ "$empty_rows" -eq 0 ] || fail "[thin-pool:empty] expected 0 rows when no valid pool exists, got ${empty_rows}"

  log "PASS [thin-pool] 7 valid rows (fresh, duplicate, flagged, 90%, 90.01%), rejected invalid/stale/missing/non-thin-pool, empty=0"
}

main() {
  [ -f "$AUGUR_FILE" ] || fail "Rule file not found: $AUGUR_FILE"
  [ -f "$HOSTS_FILE" ] || fail "Rule file not found: $HOSTS_FILE"

  AUGUR_SQL="$(extract_rule_sql "$AUGUR_FILE" "augur-step-stall")" \
    || fail "Could not extract rawSql for augur-step-stall"
  DISK_SQL="$(extract_rule_sql "$HOSTS_FILE" "disk-smart-unhealthy")" \
    || fail "Could not extract rawSql for disk-smart-unhealthy"
  THIN_POOL_SQL="$(extract_rule_sql "$HOSTS_FILE" "pve-thin-pool-space-low")" \
    || fail "Could not extract rawSql for pve-thin-pool-space-low"

  detect_http_client
  wait_for_clickhouse
  init_clickhouse_schema

  check_augur_case normal_599 0 "$(age_row 599 10)" "$(spec_row 1 10)"
  check_augur_case boundary_600 1 "$(age_row 600 10)" "$(spec_row 1 10)"
  check_augur_case recovery 0 "$(age_row 5 10)" "$(spec_row 1 10)"
  check_augur_case above_600_at_601 1 "$(age_row 601 10)" "$(spec_row 1 10)"
  check_augur_case above_600_at_745 1 "$(age_row 745 10)" "$(spec_row 1 10)"
  check_augur_case missing_no_series 1 \
    "$(spec_row 1 10)" "$(age_row 5 10 0 other)" "$(spec_row 0 5 0 other)"
  check_augur_case intentional_pause_missing 0 "$(spec_row 0 10)"
  check_augur_case stale_age_series 1 "$(age_row 20 240)" "$(spec_row 1 10)"
  check_augur_case ready_zero_does_not_suppress 1 \
    "$(spec_row 1 10)" "$(deployment_row kube_deployment_status_replicas_available 0 10)"
  check_augur_case intentional_pause_with_recent_age 0 \
    "$(age_row 50 70)" "$(age_row 700 10)" "$(spec_row 0 10)"
  check_augur_case missing_spec_healthy_age 0 "$(age_row 12 10)"
  check_augur_case missing_spec_missing_age 1
  check_augur_case stale_pause_missing_age 1 "$(spec_row 0 360)"
  check_augur_case stale_spec_ignored 0 "$(age_row 599 10)" "$(spec_row 0 360)" "$(spec_row 1 10)"
  check_augur_case flags_stale_spec_filtered 1 "$(spec_row 0 10 1)"
  check_augur_case argmax_latest_healthy 0 "$(age_row 700 70)" "$(age_row 8 10)" "$(spec_row 1 10)"
  check_augur_case argmax_latest_stalled 1 "$(age_row 8 70)" "$(age_row 700 10)" "$(spec_row 1 10)"
  check_augur_case flags_stale_bit_filtered 1 "$(age_row 800 10 1)" "$(spec_row 1 10)"
  check_augur_case duplicates_one_instance 1 \
    "$(age_row 650 10)" "$(age_row 650 10)" "$(age_row 650 10 0 augur other)" "$(spec_row 1 10)"

  check_disk_smart_cases
  check_thin_pool_cases
  log "All direct ClickHouse SQL checks passed (19 augur + disk-smart + thin-pool)."
}

main "$@"
