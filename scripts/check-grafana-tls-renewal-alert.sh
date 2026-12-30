#!/bin/sh
# Verifies the tls-short-lived-cert-renewal-stalled query read directly from
# tofu/k8s-platform/grafana_assets/alerting/rules/infra-services.yml against
# ClickHouse. Uses POSIX sh + awk (no Python, no yq; AGENTS.md rule 8) and
# reuses scripts/grafana-alert-check-lib.sh for the ClickHouse connection.
#
# Creates only aether.alert_metrics_gauge (never drops or exchanges otel
# tables) and inserts timestamps inside the last five minutes.
#
# Fixtures (all with non-empty service.instance.id values):
#   - two-failed: two probe_success=0 rows, no expiry rows -> 2 rows,
#                 distinct non-empty instances, both value -1.
#   - two-failed old-query-control: embedded production FULL OUTER JOIN on
#                 the same two-failed rows -> 2 rows, both instance ''.
#   - healthy:    ~20h left, probe_success=1 -> 1 row, value within 0.2h of 20, >= 4.
#   - stalled:    ~3h left, probe_success=1  -> 1 row, value within 0.2h of 3, < 4.
#   - one-failed: one healthy endpoint + one probe_success=0 with no expiry row
#                 -> 2 rows, distinct instances, failed value -1, healthy ~20h.
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"

RULE_FILE="${RULE_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/infra-services.yml}"
RULE_UID="tls-short-lived-cert-renewal-stalled"
TABLE="aether.alert_metrics_gauge"

# Today's production FULL OUTER JOIN from so/aether@09c5e576c344, embedded as
# the false-success control on the two-failed fixture.
OLD_SQL="SELECT instance, probe_hostname, probe_namespace, probe_exposure, if(e.instance != '', (e.expiry - toUnixTimestamp(now())) / 3600, s.value - 1) AS value
FROM (
  SELECT ResourceAttributes['service.instance.id'] AS instance, Attributes['probe_hostname'] AS probe_hostname, Attributes['probe_namespace'] AS probe_namespace, Attributes['probe_exposure'] AS probe_exposure, argMax(Value, TimeUnix) AS expiry FROM aether.alert_metrics_gauge WHERE MetricName = 'probe_ssl_earliest_cert_expiry' AND TimeUnix > now() - INTERVAL 5 MINUTE AND ServiceName = 'blackbox-tls' GROUP BY instance, probe_hostname, probe_namespace, probe_exposure
) AS e
FULL OUTER JOIN (
  SELECT ResourceAttributes['service.instance.id'] AS instance, Attributes['probe_hostname'] AS probe_hostname, Attributes['probe_namespace'] AS probe_namespace, Attributes['probe_exposure'] AS probe_exposure, argMax(Value, TimeUnix) AS value FROM aether.alert_metrics_gauge WHERE MetricName = 'probe_success' AND TimeUnix > now() - INTERVAL 5 MINUTE AND ServiceName = 'blackbox-tls' GROUP BY instance, probe_hostname, probe_namespace, probe_exposure
) AS s ON e.instance = s.instance"

# Extracts the rawSql block scalar for RULE_UID from RULE_FILE without yq,
# matching scripts/check-grafana-cnpg-alerts.sh.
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

# Matches clickhouse/36-alert-metric-slices.sql and check-grafana-ids-alerts.sh.
# Uses IF NOT EXISTS because check-grafana-ids-alerts.sh runs earlier in
# grafana-alerts-test and creates the same table.
init_clickhouse_schema() {
  log "Ensuring ${TABLE} exists..."
  ch_query "CREATE DATABASE IF NOT EXISTS aether"
  ch_query "
    CREATE TABLE IF NOT EXISTS ${TABLE} (
      ServiceName LowCardinality(String),
      MetricName LowCardinality(String),
      ResourceAttributes Map(LowCardinality(String), String),
      Attributes Map(LowCardinality(String), String),
      TimeUnix DateTime64(9),
      Value Float64
    ) ENGINE = MergeTree()
    ORDER BY (MetricName, TimeUnix)
  "
}

reset_table() {
  ch_query "TRUNCATE TABLE ${TABLE}"
}

# Prints one aether.alert_metrics_gauge row tuple inside the last 5 minutes.
# Args: instance, metric, age_sec, value_expr, [probe_hostname, probe_namespace, probe_exposure]
gauge_row() {
  inst="$1"
  metric="$2"
  age_sec="$3"
  val_expr="$4"
  host="${5:-}"
  ns="${6:-}"
  exp="${7:-}"
  if [ -z "$host" ] && [ -z "$ns" ] && [ -z "$exp" ]; then
    attrs="map()"
  else
    attrs="map('probe_hostname','${host}','probe_namespace','${ns}','probe_exposure','${exp}')"
  fi
  printf "('blackbox-tls','%s',map('service.instance.id','%s'),%s,now64(9) - INTERVAL %s SECOND,%s)" \
    "$metric" "$inst" "$attrs" "$age_sec" "$val_expr"
}

insert_rows() {
  values="$1"
  reset_table
  ch_query "
    INSERT INTO ${TABLE}
      (ServiceName, MetricName, ResourceAttributes, Attributes, TimeUnix, Value)
    VALUES
      ${values}
  "
}

run_case_query() {
  query_sql="$1"
  ch_query "${query_sql}
FORMAT TabSeparated" | awk -F'\t' 'NF > 0'
}

print_rows() {
  label="$1"
  result="$2"
  if [ -z "$result" ]; then
    log "RESULT [${label}]: (0 rows)"
    return 0
  fi
  log "RESULT [${label}]:"
  printf '%s\n' "$result" | awk -F'\t' '{
    printf "  row %d: instance=\"%s\" probe_hostname=\"%s\" probe_namespace=\"%s\" probe_exposure=\"%s\" value=%s\n", NR, $1, $2, $3, $4, $5
  }'
}

assert_single_hours() {
  label="$1"
  want_inst="$2"
  want_hours="$3"
  cmp_mode="$4"
  result="$5"
  print_rows "$label" "$result"
  printf '%s\n' "$result" | awk -F'\t' \
    -v want_inst="$want_inst" \
    -v want_hours="$want_hours" \
    -v cmp_mode="$cmp_mode" '
    function abs(x) { return x < 0 ? -x : x }
    NF > 0 {
      n++
      cols = NF
      inst = $1
      val = $5
    }
    END {
      if (n != 1) {
        printf "expected 1 row, got %d\n", n + 0 > "/dev/stderr"
        exit 1
      }
      if (cols != 5) {
        printf "expected 5 columns, got %d\n", cols > "/dev/stderr"
        exit 1
      }
      if (inst != want_inst || inst == "") {
        printf "expected instance \"%s\", got \"%s\"\n", want_inst, inst > "/dev/stderr"
        exit 1
      }
      if (val !~ /^-?[0-9]+(\.[0-9]+)?$/) {
        printf "expected numeric value, got \"%s\"\n", val > "/dev/stderr"
        exit 1
      }
      num = val + 0
      if (abs(num - want_hours) > 0.2) {
        printf "expected value within 0.2 of %s, got %s\n", want_hours, val > "/dev/stderr"
        exit 1
      }
      if (cmp_mode == "ge4" && num < 4) {
        printf "expected value >= 4, got %s\n", val > "/dev/stderr"
        exit 1
      }
      if (cmp_mode == "lt4" && num >= 4) {
        printf "expected value < 4, got %s\n", val > "/dev/stderr"
        exit 1
      }
    }
  ' || fail "[${label}] assertion failed"
  log "PASS [${label}] instance=${want_inst} target=${want_hours}h"
}

assert_two_failed() {
  label="$1"
  inst_a="$2"
  inst_b="$3"
  result="$4"
  print_rows "$label" "$result"
  printf '%s\n' "$result" | awk -F'\t' -v inst_a="$inst_a" -v inst_b="$inst_b" '
    function abs(x) { return x < 0 ? -x : x }
    NF > 0 {
      n++
      if (NF != 5) {
        printf "row %d: expected 5 columns, got %d\n", n, NF > "/dev/stderr"
        failed = 1
        exit 1
      }
      if ($1 == "") {
        printf "row %d: instance is empty\n", n > "/dev/stderr"
        failed = 1
        exit 1
      }
      if ($5 !~ /^-?[0-9]+(\.[0-9]+)?$/ || abs(($5 + 0) - (-1)) > 1e-9) {
        printf "row %d: expected value -1, got \"%s\"\n", n, $5 > "/dev/stderr"
        failed = 1
        exit 1
      }
      seen[$1]++
    }
    END {
      if (failed) exit 1
      if (n != 2) {
        printf "expected 2 rows, got %d\n", n + 0 > "/dev/stderr"
        exit 1
      }
      if (seen[inst_a] != 1 || seen[inst_b] != 1) {
        printf "expected distinct instances \"%s\" and \"%s\"\n", inst_a, inst_b > "/dev/stderr"
        exit 1
      }
    }
  ' || fail "[${label}] assertion failed"
  log "PASS [${label}] rows=2 distinct_instances=${inst_a},${inst_b} values=-1"
}

assert_two_failed_old_control() {
  label="$1"
  result="$2"
  print_rows "$label" "$result"
  printf '%s\n' "$result" | awk -F'\t' '
    NF > 0 {
      n++
      if (NF != 5) {
        printf "row %d: expected 5 columns, got %d\n", n, NF > "/dev/stderr"
        failed = 1
        exit 1
      }
      inst[n] = $1
    }
    END {
      if (failed) exit 1
      if (n != 2) {
        printf "old query control expected 2 rows, got %d\n", n + 0 > "/dev/stderr"
        exit 1
      }
      if (inst[1] != "" || inst[2] != "") {
        printf "old query control expected both rows to have empty instance labels, got \"%s\" and \"%s\"\n", inst[1], inst[2] > "/dev/stderr"
        exit 1
      }
    }
  ' || fail "[${label}] old query did not reproduce identical empty instance labels"
  log "PASS [${label}] rows=2 instances=\"\",\"\""
}

assert_one_failed() {
  label="$1"
  healthy_inst="$2"
  failed_inst="$3"
  result="$4"
  print_rows "$label" "$result"
  printf '%s\n' "$result" | awk -F'\t' -v healthy_inst="$healthy_inst" -v failed_inst="$failed_inst" '
    function abs(x) { return x < 0 ? -x : x }
    NF > 0 {
      n++
      if (NF != 5) {
        printf "row %d: expected 5 columns, got %d\n", n, NF > "/dev/stderr"
        failed = 1
        exit 1
      }
      if ($1 == "") {
        printf "row %d: instance is empty\n", n > "/dev/stderr"
        failed = 1
        exit 1
      }
      if ($5 !~ /^-?[0-9]+(\.[0-9]+)?$/) {
        printf "row %d: expected numeric value, got \"%s\"\n", n, $5 > "/dev/stderr"
        failed = 1
        exit 1
      }
      seen[$1]++
      vals[$1] = $5 + 0
    }
    END {
      if (failed) exit 1
      if (n != 2) {
        printf "expected 2 rows, got %d\n", n + 0 > "/dev/stderr"
        exit 1
      }
      if (seen[healthy_inst] != 1 || seen[failed_inst] != 1) {
        printf "expected distinct instances \"%s\" and \"%s\"\n", healthy_inst, failed_inst > "/dev/stderr"
        exit 1
      }
      if (abs(vals[failed_inst] - (-1)) > 1e-9) {
        printf "expected failed instance value -1, got %s\n", vals[failed_inst] > "/dev/stderr"
        exit 1
      }
      if (abs(vals[healthy_inst] - 20) > 0.2 || vals[healthy_inst] < 4) {
        printf "expected healthy instance value near 20 and >= 4, got %s\n", vals[healthy_inst] > "/dev/stderr"
        exit 1
      }
    }
  ' || fail "[${label}] assertion failed"
  log "PASS [${label}] rows=2 distinct_instances=${healthy_inst},${failed_inst} failed_value=-1"
}

main() {
  [ -f "$RULE_FILE" ] || fail "Rule file not found: $RULE_FILE"

  RULE_SQL="$(extract_rule_sql "$RULE_FILE" "$RULE_UID")" \
    || fail "Could not extract rawSql for ${RULE_UID} from ${RULE_FILE}"

  log "Extracted ${RULE_UID} SQL from ${RULE_FILE}:"
  printf '%s\n' "$RULE_SQL"
  log "SQL sha256: $(printf '%s' "$RULE_SQL" | sha256sum | awk '{ print $1 }')"

  detect_http_client
  wait_for_clickhouse
  init_clickhouse_schema

  # Fixture: two-failed (two probe_success=0 endpoints, no expiry rows).
  # Run first so executing this script against OLD_SQL fails directly here.
  insert_rows "$(gauge_row "openbao-ci:8200" "probe_success" 30 "0"),
      $(gauge_row "step-ca-ci:8443" "probe_success" 30 "0")"
  res="$(run_case_query "$RULE_SQL")"
  assert_two_failed "two-failed" "openbao-ci:8200" "step-ca-ci:8443" "$res"

  # False-success control on the exact same two-failed rows.
  res_old="$(run_case_query "$OLD_SQL")"
  assert_two_failed_old_control "two-failed old-query-control" "$res_old"

  # Fixture: healthy (~20h left, probe_success=1).
  insert_rows "$(gauge_row "healthy-ci:8443" "probe_ssl_earliest_cert_expiry" 60 "toUnixTimestamp(now()) + 20 * 3600" "healthy-ci" "infra" "internal"),
      $(gauge_row "healthy-ci:8443" "probe_success" 30 "1" "healthy-ci" "infra" "internal")"
  res="$(run_case_query "$RULE_SQL")"
  assert_single_hours "healthy" "healthy-ci:8443" 20 "ge4" "$res"

  # Fixture: stalled (~3h left, probe_success=1).
  insert_rows "$(gauge_row "stalled-ci:8443" "probe_ssl_earliest_cert_expiry" 60 "toUnixTimestamp(now()) + 3 * 3600" "stalled-ci" "infra" "internal"),
      $(gauge_row "stalled-ci:8443" "probe_success" 30 "1" "stalled-ci" "infra" "internal")"
  res="$(run_case_query "$RULE_SQL")"
  assert_single_hours "stalled" "stalled-ci:8443" 3 "lt4" "$res"

  # Fixture: one-failed (one healthy endpoint + one probe_success=0 with no expiry row).
  insert_rows "$(gauge_row "healthy-ci:8443" "probe_ssl_earliest_cert_expiry" 60 "toUnixTimestamp(now()) + 20 * 3600" "healthy-ci" "infra" "internal"),
      $(gauge_row "healthy-ci:8443" "probe_success" 30 "1" "healthy-ci" "infra" "internal"),
      $(gauge_row "failed-ci:8200" "probe_success" 30 "0")"
  res="$(run_case_query "$RULE_SQL")"
  assert_one_failed "one-failed" "healthy-ci:8443" "failed-ci:8200" "$res"

  log "All TLS renewal alert fixture checks passed."
}

main "$@"
