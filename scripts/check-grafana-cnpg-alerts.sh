#!/bin/sh
# Verifies the cnpg-checkpoint-requested-spike query read directly from
# tofu/k8s-platform/grafana_assets/alerting/rules/cnpg.yml against ClickHouse.
# Uses POSIX sh + awk (no Python, no yq; AGENTS.md rule 8) and reuses
# scripts/grafana-alert-check-lib.sh for the ClickHouse service connection.
#
# Fixture contract (three samples per counter, in time order, within 1h;
# F0 means Value 0 with Flags 1, all other samples have Flags 0):
#   - flagged_gap:                    timed [50, F0, 50], req [100, F0, 100] -> 0 rows
#                                     control without filter                 -> 1 row
#   - flagged_gap_with_real_increase: timed [50, F0, 52], req [100, F0, 106] -> 1 row (75.0)
#   - real_reset:                     timed [50, 50, 50], req [100, 100, 6]  -> 1 row (100.0)
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"

RULE_FILE="${RULE_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/cnpg.yml}"
RULE_UID="cnpg-checkpoint-requested-spike"
SERIES_START="2026-01-01 00:00:00.000000000"
TIMED_METRIC="cnpg_pg_stat_checkpointer_checkpoints_timed"
REQ_METRIC="cnpg_pg_stat_checkpointer_checkpoints_req"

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
    BEGIN {
      in_rule = 0
      in_sql = 0
      rule_indent = -1
      sql_indent = -1
      content_indent = -1
      found = 0
    }
    {
      sub(/\r$/, "")
      if (in_sql) {
        if ($0 ~ /^[[:space:]]*$/) {
          if (content_indent >= 0) print ""
          next
        }
        ind = leading_spaces($0)
        if (ind <= sql_indent) {
          exit 0
        }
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
      if ($0 !~ /^[[:space:]]*$/ && leading_spaces($0) <= rule_indent && $0 ~ /^[[:space:]]*- uid: /) {
        exit 1
      }
      if ($0 ~ /^[[:space:]]*rawSql:[[:space:]]*\|[[:space:]]*$/) {
        in_sql = 1
        sql_indent = leading_spaces($0)
        next
      }
    }
    END {
      if (!found) exit 1
    }
  ' "$src"
}

# Removes the single Flags filter from the extracted SQL for the negative control.
strip_flags_filter() {
  sql_text="$1"
  out="$(printf '%s\n' "$sql_text" | awk '
    {
      if ($0 ~ /^[[:space:]]*AND bitAnd\(Flags, 1\) = 0[[:space:]]*$/) {
        removed++
        next
      }
      n = gsub(/[[:space:]]+AND bitAnd\(Flags, 1\) = 0/, "")
      if (n > 0) removed += n
      print
    }
    END {
      if (removed != 1) exit 1
    }
  ')" || fail "Expected exactly one 'AND bitAnd(Flags, 1) = 0' filter in ${RULE_UID} SQL."
  printf '%s\n' "$out"
}

# Matches scripts/check-grafana-gpu-alerts.sh schema so both scripts can share
# the clickhouse service in grafana-alerts-test regardless of execution order.
init_clickhouse_schema() {
  log "Ensuring otel.otel_metrics_sum exists..."
  ch_query "CREATE DATABASE IF NOT EXISTS otel"
  ch_query "
    CREATE TABLE IF NOT EXISTS otel.otel_metrics_sum (
      ResourceAttributes Map(LowCardinality(String), String),
      ServiceName LowCardinality(String),
      MetricName String,
      Attributes Map(LowCardinality(String), String),
      StartTimeUnix DateTime64(9),
      TimeUnix DateTime64(9),
      Value Float64,
      Flags UInt32,
      AggregationTemporality Int32,
      IsMonotonic Boolean
    ) ENGINE = MergeTree()
    ORDER BY (ServiceName, MetricName, toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix)
  "
}

# Prints one otel_metrics_sum row tuple.
# Args: pod, metric, age_minutes, value, flags
sum_row() {
  pod="$1"
  metric="$2"
  age_min="$3"
  val="$4"
  flags="$5"
  printf "(map('service.instance.id','%s:9187'),'cnpg','%s',map('namespace','ci','cluster','ci-pg','pod','%s'),toDateTime64('%s',9),now64(9) - INTERVAL %s MINUTE,%s,%s,2,true)" \
    "$pod" "$metric" "$pod" "$SERIES_START" "$age_min" "$val" "$flags"
}

# Splits a sample token: "F0" -> value 0, flags 1; otherwise value=token, flags 0.
sample_tuple() {
  pod="$1"
  metric="$2"
  age_min="$3"
  tok="$4"
  case "$tok" in
    F*)
      val="${tok#F}"
      flags=1
      ;;
    *)
      val="$tok"
      flags=0
      ;;
  esac
  sum_row "$pod" "$metric" "$age_min" "$val" "$flags"
}

# Atomically replaces otel.otel_metrics_sum with the 6 samples for one fixture pod.
load_fixture_pod() {
  pod="$1"
  t1="$2"; t2="$3"; t3="$4"
  r1="$5"; r2="$6"; r3="$7"

  ch_query "CREATE TABLE IF NOT EXISTS otel.otel_metrics_sum_next AS otel.otel_metrics_sum"
  ch_query "TRUNCATE TABLE otel.otel_metrics_sum_next"
  ch_query "
    INSERT INTO otel.otel_metrics_sum_next
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags, AggregationTemporality, IsMonotonic)
    VALUES
      $(sample_tuple "$pod" "$TIMED_METRIC" 30 "$t1"),
      $(sample_tuple "$pod" "$TIMED_METRIC" 20 "$t2"),
      $(sample_tuple "$pod" "$TIMED_METRIC" 10 "$t3"),
      $(sample_tuple "$pod" "$REQ_METRIC" 30 "$r1"),
      $(sample_tuple "$pod" "$REQ_METRIC" 20 "$r2"),
      $(sample_tuple "$pod" "$REQ_METRIC" 10 "$r3")
  "
  ch_query "EXCHANGE TABLES otel.otel_metrics_sum AND otel.otel_metrics_sum_next"
}

run_case_query() {
  query_sql="$1"
  ch_query "${query_sql}
FORMAT TabSeparated" | awk 'NF > 0'
}

assert_empty() {
  label="$1"
  result="$2"
  if [ -z "$result" ]; then
    log "RESULT [${label}]: (0 rows)"
    log "PASS [${label}] expected=0 rows observed=0 rows"
  else
    log "RESULT [${label}]: ${result}"
    fail "[${label}] expected 0 rows, got: ${result}"
  fi
}

assert_one_row_any() {
  label="$1"
  pod="$2"
  result="$3"
  rows="$(printf '%s\n' "$result" | awk 'NF > 0 { n++ } END { print n + 0 }')"
  if [ "$rows" -ne 1 ]; then
    log "RESULT [${label}]: ${result:-'(0 rows)'}"
    fail "[${label}] expected 1 row, got ${rows}"
  fi
  got_pod="$(printf '%s\n' "$result" | awk -F'\t' '{ print $3 }')"
  got_val="$(printf '%s\n' "$result" | awk -F'\t' '{ print $4 }')"
  log "RESULT [${label}]: ${result}"
  [ "$got_pod" = "$pod" ] || fail "[${label}] expected pod '${pod}', got '${got_pod}'"
  log "PASS [${label}] expected=1 row observed=1 row pod='${got_pod}' value=${got_val}"
}

assert_one_row_value() {
  label="$1"
  pod="$2"
  want_val="$3"
  result="$4"
  rows="$(printf '%s\n' "$result" | awk 'NF > 0 { n++ } END { print n + 0 }')"
  if [ "$rows" -ne 1 ]; then
    log "RESULT [${label}]: ${result:-'(0 rows)'}"
    fail "[${label}] expected 1 row with value ${want_val}, got ${rows} rows"
  fi
  got_pod="$(printf '%s\n' "$result" | awk -F'\t' '{ print $3 }')"
  got_val="$(printf '%s\n' "$result" | awk -F'\t' '{ print $4 }')"
  log "RESULT [${label}]: ${result}"
  [ "$got_pod" = "$pod" ] || fail "[${label}] expected pod '${pod}', got '${got_pod}'"
  awk -v a="$got_val" -v b="$want_val" 'BEGIN {
    if (a !~ /^-?[0-9]+(\.[0-9]+)?$/) exit 1
    d = a - b
    if (d < 0) d = -d
    exit (d < 1e-9 ? 0 : 1)
  }' || fail "[${label}] expected value ${want_val}, got ${got_val}"
  log "PASS [${label}] expected=1 row value=${want_val} observed=1 row pod='${got_pod}' value=${got_val}"
}

main() {
  [ -f "$RULE_FILE" ] || fail "Rule file not found: $RULE_FILE"

  FILTERED_SQL="$(extract_rule_sql "$RULE_FILE" "$RULE_UID")" \
    || fail "Could not extract rawSql for ${RULE_UID} from ${RULE_FILE}"
  UNFILTERED_SQL="$(strip_flags_filter "$FILTERED_SQL")"

  log "Extracted ${RULE_UID} SQL from ${RULE_FILE}:"
  printf '%s\n' "$FILTERED_SQL"
  log "SQL sha256: $(printf '%s' "$FILTERED_SQL" | sha256sum | awk '{ print $1 }')"

  detect_http_client
  wait_for_clickhouse
  init_clickhouse_schema

  # Case 1: flagged gap with no real increase -> filtered returns 0 rows;
  # unfiltered control returns 1 row (false spike from flagged zero).
  load_fixture_pod "flagged_gap" 50 F0 50 100 F0 100
  res="$(run_case_query "$FILTERED_SQL")"
  assert_empty "flagged_gap (filtered)" "$res"

  res_ctrl="$(run_case_query "$UNFILTERED_SQL")"
  assert_one_row_any "flagged_gap (unfiltered control)" "flagged_gap" "$res_ctrl"

  # Case 2: flagged gap with a real increase -> filtered returns 1 row with 75.0.
  load_fixture_pod "flagged_gap_with_real_increase" 50 F0 52 100 F0 106
  res="$(run_case_query "$FILTERED_SQL")"
  assert_one_row_value "flagged_gap_with_real_increase (filtered)" "flagged_gap_with_real_increase" "75.0" "$res"

  # Case 3: real counter reset (Flags 0) -> filtered returns 1 row with 100.0.
  load_fixture_pod "real_reset" 50 50 50 100 100 6
  res="$(run_case_query "$FILTERED_SQL")"
  assert_one_row_value "real_reset (filtered)" "real_reset" "100.0" "$res"

  log "All CNPG checkpoint fixture checks passed."
}

main "$@"
