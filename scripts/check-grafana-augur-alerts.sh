#!/bin/sh
# End-to-end verification of the Augur stalled-step alert against real Grafana
# 13.4.0 and ClickHouse. Provisions augur.yml unchanged and checks what Grafana
# loaded. Then it provisions two generated copies that evaluate every 10s: one
# with the unchanged query and condition, and one control whose threshold can
# never be true. It loads controlled rows into a minimal gauge table and asserts
# exact states from Grafana's HTTP API, from an evaluation after each load.
#
# Written in POSIX sh + awk (no Python or regex-only harnesses; AGENTS.md rule 8).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"
RULE_FILE="$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/augur.yml"

REAL_UID="augur-step-stall"
REAL_TITLE="Augur scoring step stalled or missing"
TEST_RULE="$REAL_TITLE Test"
CONTROL_RULE="$REAL_TITLE Control"
TABLE="otel.otel_metrics_gauge"

# write_rule_copy DST NAME THRESHOLD: augur.yml with its own group, uid
# (augur-step-stall-NAME) and title, a 10s interval and the given threshold.
write_rule_copy() {
  name="$2"
  awk -v uid="$REAL_UID" -v title="$REAL_TITLE" -v name="$name" -v threshold="$3" '
    $0 == "    name: Augur" { $0 = $0 " " name; changed++ }
    $0 == "    interval: 1m" { $0 = "    interval: 10s"; changed++ }
    $0 == "      - uid: " uid { $0 = $0 "-" tolower(name); changed++ }
    $0 == "        title: " title { $0 = $0 " " name; changed++ }
    $0 == "                    params: [0]" { $0 = "                    params: [" threshold "]"; changed++ }
    { print }
    END { exit(changed == 5 ? 0 : 1) }
  ' "$RULE_FILE" > "$1" || fail "Could not build the $name copy of $RULE_FILE."
}

# The shared CI ClickHouse may hold this table from another alert check.
init_clickhouse_schema() {
  log "Creating a minimal $TABLE table..."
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

# row AGE_SECONDS SERVICE METRIC ATTRIBUTES VALUE FLAGS
# The timestamp comes from the ClickHouse clock, as the rule's now() does.
row() {
  printf "(now() - INTERVAL %s SECOND, '%s', '%s', map(%s), %s, %s)" "$1" "$2" "$3" "$4" "$5" "$6"
}

# age_row VALUE AGE_SECONDS [FLAGS] [NAMESPACE] [POD]
age_row() {
  row "$2" augur augur_last_step_age_seconds \
    "'namespace', '${4:-augur}', 'pod', '${5:-augur-0}'" "$1" "${3:-0}"
}

# deployment_row METRIC VALUE AGE_SECONDS [FLAGS] [DEPLOYMENT]
deployment_row() {
  row "$3" kube-state-metrics "$1" \
    "'namespace', 'augur', 'deployment', '${5:-augur}'" "$2" "${4:-0}"
}

# spec_row VALUE AGE_SECONDS [FLAGS] [DEPLOYMENT]
spec_row() {
  deployment_row kube_deployment_spec_replicas "$@"
}

# Replaces all rows in one atomic swap, so no evaluation reads a partial case.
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
  LAST_INSERT_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# assert_rule CASE RULE STATE: the rule evaluated with health ok after the last
# load and has exactly one instance in exactly STATE. "Alerting (NoData)" and
# "Alerting (Error)" do not match "Alerting".
assert_rule() {
  wait_for_rule_tick "$2" "" "$LAST_INSERT_ISO"
  [ "$LAST_EVAL_HEALTH" = ok ] || fail "[$1] rule '$2' has health '$LAST_EVAL_HEALTH', expected 'ok'."
  assert_instance_state "$1" "$2" "$3"
}

# check_case CASE STATE [ROW]...
check_case() {
  case_name="$1"
  expected="$2"
  shift 2
  load_rows "$@"
  assert_rule "$case_name" "$TEST_RULE" "$expected"
  assert_rule "$case_name" "$CONTROL_RULE" Normal
}

# Asserts that Grafana loaded augur.yml as written.
assert_provisioned_rule() {
  http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/${REAL_UID}" > "$WORKDIR/rule.json" \
    || fail "Grafana did not provision rule uid ${REAL_UID}."
  json_flatten < "$WORKDIR/rule.json" > "$WORKDIR/rule.tsv"
  for expected in \
    "uid=${REAL_UID}" "title=${REAL_TITLE}" ruleGroup=Augur condition=C for=0s \
    noDataState=Alerting execErrState=Error labels.severity=critical labels.domain=ai; do
    field="${expected%%=*}"
    observed="$(awk -F'\t' -v field="$field" '$1 == field { print $2 }' "$WORKDIR/rule.tsv")"
    [ "$observed" = "${expected#*=}" ] \
      || fail "Provisioned rule has ${field}='${observed}', expected '${expected#*=}'."
  done
  if grep 'logger=provisioning.alerting' "$WORKDIR/grafana.log" | grep -q 'level=error'; then
    fail "Grafana logged an alert provisioning error."
  fi
  log "PASS augur.yml provisioned as written"
}

main() {
  prepare_grafana_check

  cp "$RULE_FILE" "$WORKDIR/provisioning/alerting/augur.yml"
  write_rule_copy "$WORKDIR/provisioning/alerting/augur-test.yml" Test 0
  # The query returns only 0 or 1, so "greater than 2" must never fire.
  write_rule_copy "$WORKDIR/provisioning/alerting/augur-control.yml" Control 2

  wait_for_clickhouse
  init_clickhouse_schema
  load_rows "$(age_row 599 10)" "$(spec_row 1 10)"
  start_grafana
  assert_provisioned_rule

  # The unchanged rule runs once a minute. Its first state proves it can query.
  assert_rule unchanged-rule "$REAL_TITLE" Normal

  check_case normal_599 Normal "$(age_row 599 10)" "$(spec_row 1 10)"
  check_case boundary_600 Alerting "$(age_row 600 10)" "$(spec_row 1 10)"
  check_case recovery Normal "$(age_row 5 10)" "$(spec_row 1 10)"
  check_case above_600_at_601 Alerting "$(age_row 601 10)" "$(spec_row 1 10)"
  check_case above_600_at_745 Alerting "$(age_row 745 10)" "$(spec_row 1 10)"

  # Healthy rows of other targets must not stand in for the missing Augur rows.
  check_case missing_no_series Alerting \
    "$(spec_row 1 10)" "$(age_row 5 10 0 other)" "$(spec_row 0 5 0 other)"
  check_case intentional_pause_missing Normal "$(spec_row 0 10)"
  check_case stale_age_series Alerting "$(age_row 20 240)" "$(spec_row 1 10)"
  check_case ready_zero_does_not_suppress Alerting \
    "$(spec_row 1 10)" "$(deployment_row kube_deployment_status_replicas_available 0 10)"
  check_case intentional_pause_with_recent_age Normal \
    "$(age_row 50 70)" "$(age_row 700 10)" "$(spec_row 0 10)"

  check_case missing_spec_healthy_age Normal "$(age_row 12 10)"
  check_case missing_spec_missing_age Alerting
  check_case stale_pause_missing_age Alerting "$(spec_row 0 360)"
  check_case stale_spec_ignored Normal "$(age_row 599 10)" "$(spec_row 0 360)" "$(spec_row 1 10)"
  check_case flags_stale_spec_filtered Alerting "$(spec_row 0 10 1)"

  check_case argmax_latest_healthy Normal "$(age_row 700 70)" "$(age_row 8 10)" "$(spec_row 1 10)"
  check_case argmax_latest_stalled Alerting "$(age_row 8 70)" "$(age_row 700 10)" "$(spec_row 1 10)"
  check_case flags_stale_bit_filtered Alerting "$(age_row 800 10 1)" "$(spec_row 1 10)"
  # assert_instance_state fails with DUPLICATE(n) on more than one instance.
  check_case duplicates_one_instance Alerting \
    "$(age_row 650 10)" "$(age_row 650 10)" "$(age_row 650 10 0 augur other)" "$(spec_row 1 10)"

  log "All Grafana ${EXPECTED_GRAFANA_VERSION} Augur alert checks passed."
}

main "$@"
