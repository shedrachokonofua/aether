#!/bin/sh
# End-to-end verification of the intrusion sensor silence alerts against real
# Grafana 13.4.0 and ClickHouse. Provisions infra-hosts.yml and infra-security.yml
# unchanged, plus a generated control copy of the Zeek rule without its sensor
# condition, loads controlled rows into minimal stub tables and asserts from
# Grafana's HTTP API:
#   - only the sensor host gets the page channel
#   - mirror sensor rows do not hide a silent main sensor
#   - 10 minutes without data is Normal, 20 minutes is not
# Every other rule in the two files loads too, but its tables are absent here, so
# only the rules named below are asserted.
#
# Written in POSIX sh + awk (no Python or regex-only harnesses; AGENTS.md rule 8).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"
RULES_DIR="$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules"

SENSOR_HOST="intrusion-detection-stack"
OTHER_HOST="ci-other-host"

HOST_RULE="VM Hostmetrics Missing"
ZEEK_RULE="IDS Zeek Pipeline Stalled"
SURICATA_RULE="IDS Suricata Pipeline Stalled"
CONTROL_RULE="IDS Zeek Pipeline Stalled Control"
RULES_QUERY="?rule_uid=vm-hostmetrics-missing&rule_uid=ids-zeek-pipeline-stalled&rule_uid=ids-suricata-pipeline-stalled&rule_uid=ids-zeek-pipeline-stalled-control"

# The condition is true: Pending during the rule's 5 minute wait, then Alerting.
TRUE_STATES="Pending|Alerting"

# Copies the Zeek rule into its own group and drops only the sensor condition, so
# the control keeps the 1 hour time limit.
write_control_rule_file() {
  src="$1"
  dst="$2"
  {
    printf 'apiVersion: 1\n\n'
    printf 'groups:\n'
    printf '  - orgId: 1\n'
    printf '    name: IDS Zeek Control\n'
    printf '    folder: Alerts\n'
    printf '    interval: 1m\n'
    printf '    rules:\n'
    awk -v condition="sensor = 'ids-stack-ens19' AND " '
      $0 == "      - uid: ids-zeek-pipeline-stalled" {
        in_rule = 1
        print $0 "-control"
        next
      }
      !in_rule { next }
      /^      - uid: / { exit }
      /^        title: / { print $0 " Control"; next }
      {
        at = index($0, condition)
        if (at > 0) {
          $0 = substr($0, 1, at - 1) substr($0, at + length(condition))
          removed = 1
        }
        print
      }
      END { exit(removed ? 0 : 1) }
    ' "$src"
  } > "$dst" || fail "Could not build the control rule: the Zeek rule has no sensor condition to remove."
}

init_clickhouse_schema() {
  log "Creating minimal zeek.conn, suricata.flow and aether.alert_metrics_* tables..."
  for database in zeek suricata aether; do
    ch_query "CREATE DATABASE IF NOT EXISTS ${database}"
  done
  ch_query "CREATE TABLE zeek.conn (Timestamp DateTime64(9), sensor LowCardinality(String)) ENGINE = MergeTree() ORDER BY Timestamp"
  ch_query "CREATE TABLE suricata.flow (Timestamp DateTime64(9)) ENGINE = MergeTree() ORDER BY Timestamp"
  ch_query "
    CREATE TABLE aether.alert_metrics_sum (
      ServiceName LowCardinality(String),
      MetricName LowCardinality(String),
      Attributes Map(LowCardinality(String), String),
      TimeUnix DateTime64(9),
      Value Float64
    ) ENGINE = MergeTree() ORDER BY (MetricName, TimeUnix)
  "
  ch_query "
    CREATE TABLE aether.alert_metrics_gauge (
      ServiceName LowCardinality(String),
      MetricName LowCardinality(String),
      ResourceAttributes Map(LowCardinality(String), String),
      Attributes Map(LowCardinality(String), String),
      TimeUnix DateTime64(9),
      Value Float64
    ) ENGINE = MergeTree() ORDER BY (MetricName, TimeUnix)
  "
}

host_row() {
  printf "('ci','system.filesystem.usage',map('host_name','%s','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL %s MINUTE,1)" "$1" "$2"
}

# Both hosts stopped reporting 20 minutes ago.
load_silent_host_rows() {
  ch_query "
    INSERT INTO aether.alert_metrics_sum (ServiceName, MetricName, Attributes, TimeUnix, Value)
    VALUES $(host_row "$SENSOR_HOST" 20), $(host_row "$OTHER_HOST" 20)
  "
}

# load_sensor_rows MAIN_AGE SURICATA_AGE (minutes, or "none" for no rows).
# The mirror sensor always has a fresh row. Each table is swapped in atomically,
# so that a rule evaluation never sees a half-loaded one.
load_sensor_rows() {
  main_age="$1"
  suricata_age="$2"
  for table in zeek.conn suricata.flow; do
    ch_query "CREATE TABLE IF NOT EXISTS ${table}_next AS ${table}"
    ch_query "TRUNCATE TABLE ${table}_next"
  done
  ch_query "INSERT INTO zeek.conn_next VALUES (now64(9), 'ids-stack-span')"
  if [ "$main_age" != none ]; then
    ch_query "INSERT INTO zeek.conn_next VALUES (now64(9) - INTERVAL ${main_age} MINUTE, 'ids-stack-ens19')"
  fi
  if [ "$suricata_age" != none ]; then
    ch_query "INSERT INTO suricata.flow_next VALUES (now64(9) - INTERVAL ${suricata_age} MINUTE)"
  fi
  for table in zeek.conn suricata.flow; do
    ch_query "EXCHANGE TABLES ${table} AND ${table}_next"
  done
  LAST_INSERT_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  log "Sensor rows loaded at ${LAST_INSERT_ISO}: main sensor age=${main_age}, Suricata age=${suricata_age}, mirror sensor fresh."
}

# Waits until each asserted rule has evaluated, with health ok, after the last load.
wait_for_evaluations() {
  for rule in "$HOST_RULE" "$ZEEK_RULE" "$SURICATA_RULE" "$CONTROL_RULE"; do
    wait_for_rule_tick "$rule" "" "$LAST_INSERT_ISO"
    [ "$LAST_EVAL_HEALTH" = ok ] || fail "Rule '$rule' has health '$LAST_EVAL_HEALTH', expected 'ok'."
  done
}

assert_wait_seconds() {
  observed="$(get_rule_meta "$1" | cut -f4)"
  [ "$observed" = "$2" ] || fail "Rule '$1' waits '${observed}' seconds, expected '$2'."
  log "PASS rule='$1' waits ${2}s"
}

# The sensor host pages. Another host must have no channel at all: an unexpanded
# or wrongly escaped template shows up here as a different value.
assert_host_channels() {
  assert_instance_state "host-silent" "$HOST_RULE" "$TRUE_STATES" host_name "$SENSOR_HOST"
  assert_instance_state "host-silent" "$HOST_RULE" "$TRUE_STATES" host_name "$OTHER_HOST"
  sensor_channel="$(get_instance_field "$HOST_RULE" labels.channel host_name "$SENSOR_HOST")"
  other_channel="$(get_instance_field "$HOST_RULE" labels.channel host_name "$OTHER_HOST")"
  [ "$sensor_channel" = page ] \
    || fail "Host '$SENSOR_HOST' has channel '$sensor_channel', expected 'page'."
  [ -z "$other_channel" ] \
    || fail "Host '$OTHER_HOST' has channel '$other_channel', expected none."
  log "PASS only host='$SENSOR_HOST' has channel='page'"
}

main() {
  prepare_grafana_check

  for file in infra-hosts.yml infra-security.yml; do
    cp "$RULES_DIR/$file" "$WORKDIR/provisioning/alerting/$file"
    log "Provisioning the unchanged repo rule file $file"
  done
  write_control_rule_file "$RULES_DIR/infra-security.yml" "$WORKDIR/provisioning/alerting/ids-zeek-control.yml"

  wait_for_clickhouse
  init_clickhouse_schema
  load_silent_host_rows
  # The main sensor has no rows at all while the mirror sensor still reports.
  load_sensor_rows none none
  start_grafana

  wait_for_evaluations
  assert_wait_seconds "$HOST_RULE" 300
  assert_wait_seconds "$ZEEK_RULE" 300
  assert_wait_seconds "$SURICATA_RULE" 300
  assert_host_channels
  assert_instance_state "no-main-sensor-rows" "$ZEEK_RULE" "$TRUE_STATES"
  assert_instance_state "no-main-sensor-rows" "$CONTROL_RULE" Normal

  load_sensor_rows 10 10
  wait_for_evaluations
  assert_instance_state "data-10-minutes-old" "$ZEEK_RULE" Normal
  assert_instance_state "data-10-minutes-old" "$SURICATA_RULE" Normal

  load_sensor_rows 20 20
  wait_for_evaluations
  assert_instance_state "data-20-minutes-old" "$ZEEK_RULE" "$TRUE_STATES"
  assert_instance_state "data-20-minutes-old" "$SURICATA_RULE" "$TRUE_STATES"
  assert_instance_state "data-20-minutes-old" "$CONTROL_RULE" Normal

  log "All Grafana ${EXPECTED_GRAFANA_VERSION} intrusion sensor alert checks passed."
}

main "$@"
