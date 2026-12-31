#!/bin/sh
# End-to-end verification of the intrusion sensor silence alerts against real
# Grafana 13.4.0 and ClickHouse. Provisions infra-hosts.yml and infra-security.yml
# unchanged, plus generated control copies of the Zeek rule (without its sensor
# condition) and the Disk SMART rule (without its missing-value marker filter).
# It loads controlled rows into minimal stub tables and asserts from Grafana's
# HTTP API:
#   - only the sensor host gets the page channel
#   - expected hosts silent for 81 minutes or with no samples still alert, and
#     clear once fresh samples arrive
#   - nix-builder with no samples stays quiet only with confirmed stopped evidence
#   - mirror sensor rows do not hide a silent main sensor
#   - 10 minutes without data is Normal, 20 minutes is not
#   - disk-smart-unhealthy ignores Flags bit 0 markers and still alerts on real failures
#   - trivy-critical-vulns-exposed reports missingSeriesEvalsToResolve=90 from
#     the provisioning API (confirms Grafana accepts missing_series_evals_to_resolve)
# The disk SMART cases use otel.otel_metrics_gauge as their stub table; update
# that stub if disk-smart-unhealthy moves to a filtered view.
# Every other rule in the two files loads too, but its tables are absent here, so
# only the rules named below are asserted.
#
# Written in POSIX sh + awk (no Python or regex-only harnesses; AGENTS.md rule 8).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"
RULES_DIR="$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules"

SENSOR_HOST="intrusion-detection-stack"
OTHER_HOST="adguard"
NO_SAMPLE_HOST="adguard-secondary"
BUILDER_HOST="nix-builder"

DISK_HEALTHY_GAP_INSTANCE="ci-disk-healthy-gap:9633"
DISK_FAILED_INSTANCE="ci-disk-failed:9633"
DISK_FAILED_GAP_INSTANCE="ci-disk-failed-gap:9633"
DISK_DEVICE="/dev/sda"

HOST_RULE="VM Hostmetrics Missing"
ZEEK_RULE="IDS Zeek Pipeline Stalled"
SURICATA_RULE="IDS Suricata Pipeline Stalled"
CONTROL_RULE="IDS Zeek Pipeline Stalled Control"
DISK_RULE_UID="disk-smart-unhealthy"
DISK_RULE="Disk SMART Unhealthy"
DISK_CONTROL_RULE="Disk SMART Unhealthy Control"
RULES_QUERY="?rule_uid=vm-hostmetrics-missing&rule_uid=ids-zeek-pipeline-stalled&rule_uid=ids-suricata-pipeline-stalled&rule_uid=ids-zeek-pipeline-stalled-control&rule_uid=disk-smart-unhealthy&rule_uid=disk-smart-unhealthy-control"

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

# Copies the Disk SMART rule into its own group and removes only the missing-value
# marker filter, proving case 1 alerts with the old query in the same run.
write_disk_control_rule_file() {
  src="$1"
  dst="$2"
  {
    printf 'apiVersion: 1\n\n'
    printf 'groups:\n'
    printf '  - orgId: 1\n'
    printf '    name: Disk SMART Control\n'
    printf '    folder: Alerts\n'
    printf '    interval: 1m\n'
    printf '    rules:\n'
    awk -v filter="AND bitAnd(Flags, 1) = 0 " '
      $0 == "      - uid: disk-smart-unhealthy" {
        in_rule = 1
        print $0 "-control"
        next
      }
      !in_rule { next }
      /^      - uid: / { exit }
      /^        title: / { print $0 " Control"; next }
      {
        at = index($0, filter)
        if (at > 0) {
          $0 = substr($0, 1, at - 1) substr($0, at + length(filter))
          removed++
        }
        print
      }
      END { exit(removed == 1 ? 0 : 1) }
    ' "$src"
  } > "$dst" || fail "Could not build the disk control rule: expected exactly one 'AND bitAnd(Flags, 1) = 0 ' filter in ${DISK_RULE_UID}."
}

init_clickhouse_schema() {
  log "Creating minimal zeek.conn, suricata.flow, aether.alert_metrics_* and otel.otel_metrics_gauge tables..."
  for database in zeek suricata aether otel; do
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
  # Stub table for the disk-smart-unhealthy cases; matches
  # scripts/check-grafana-gpu-alerts.sh so both checks share ClickHouse.
  # Update this stub if disk-smart-unhealthy moves to a filtered view.
  ch_query "
    CREATE TABLE IF NOT EXISTS otel.otel_metrics_gauge (
      ResourceAttributes Map(LowCardinality(String), String),
      ServiceName LowCardinality(String),
      MetricName String,
      Attributes Map(LowCardinality(String), String),
      StartTimeUnix DateTime64(9),
      TimeUnix DateTime64(9),
      Value Float64,
      Flags UInt32
    ) ENGINE = MergeTree()
    ORDER BY (ServiceName, MetricName, toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix)
  "
}

disk_row() {
  printf "(map('service.instance.id','%s'),'proxmox-hosts-smart','smartctl_device_smart_status',map('device','%s'),now64(9) - INTERVAL %s SECOND,now64(9) - INTERVAL %s SECOND,%s,%s)" \
    "$1" "$DISK_DEVICE" "$2" "$2" "$3" "$4"
}

# Loads three SMART cases inside the 5-minute query window:
#   1. Value 1 (Flags 0), then newer marker (Value 0, Flags 1) -> Normal
#   2. Value 0 (Flags 0) -> Alerting
#   3. Value 0 (Flags 0), then newer marker (Value 0, Flags 1) -> Alerting
# Appends unique instance IDs without replacing rows from the GPU check.
load_disk_rows() {
  ch_query "
    INSERT INTO otel.otel_metrics_gauge
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags)
    VALUES
      $(disk_row "$DISK_HEALTHY_GAP_INSTANCE" 60 1 0),
      $(disk_row "$DISK_HEALTHY_GAP_INSTANCE" 30 0 1),
      $(disk_row "$DISK_FAILED_INSTANCE" 60 0 0),
      $(disk_row "$DISK_FAILED_GAP_INSTANCE" 60 0 0),
      $(disk_row "$DISK_FAILED_GAP_INSTANCE" 30 0 1)
  "
  LAST_INSERT_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  log "Disk SMART rows loaded at ${LAST_INSERT_ISO} into otel.otel_metrics_gauge."
}

host_row() {
  printf "('ci','system.filesystem.usage',map('host_name','%s','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL %s MINUTE,1)" "$1" "$2"
}

# Hosts with samples 81 minutes old stay Pending/Alerting under the explicit
# roster (the old 1-hour query dropped them). NO_SAMPLE_HOST and BUILDER_HOST
# have no samples at all.
load_silent_host_rows() {
  ch_query "
    INSERT INTO aether.alert_metrics_sum (ServiceName, MetricName, Attributes, TimeUnix, Value)
    VALUES $(host_row "$SENSOR_HOST" 81), $(host_row "$OTHER_HOST" 81)
  "
}

# Fresh samples clear previously silent hosts on the next evaluation tick.
load_fresh_host_rows() {
  ch_query "
    INSERT INTO aether.alert_metrics_sum (ServiceName, MetricName, Attributes, TimeUnix, Value)
    VALUES
      ('ci','system.filesystem.usage',map('host_name','${SENSOR_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1),
      ('ci','system.filesystem.usage',map('host_name','${OTHER_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1),
      ('ci','system.filesystem.usage',map('host_name','${NO_SAMPLE_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1)
  "
  log "Fresh root filesystem rows loaded for ${SENSOR_HOST}, ${OTHER_HOST}, and ${NO_SAMPLE_HOST}."
}

# Load 3 distinct pve_up=0 collectors for qemu/1033 after Grafana starts so the
# 2-minute window cannot expire during SQLite startup.
load_builder_stopped_rows() {
  ch_query "
    INSERT INTO aether.alert_metrics_gauge
      (ServiceName, MetricName, ResourceAttributes, Attributes, TimeUnix, Value)
    VALUES
      ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-1'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0),
      ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-2'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0),
      ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-3'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0)
  "
  LAST_INSERT_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  log "Confirmed-stopped pve_up rows loaded at ${LAST_INSERT_ISO} for qemu/1033."
}

# Remove only our proxmox-cluster pve_up rows so shared aether.alert_metrics_gauge
# stays safe for later checks regardless of script order.
clear_builder_stopped_rows() {
  ch_query "
    ALTER TABLE aether.alert_metrics_gauge
    DELETE WHERE ServiceName = 'proxmox-cluster' AND MetricName = 'pve_up'
    SETTINGS mutations_sync = 2
  "
  log "Cleared confirmed-stopped pve_up rows for qemu/1033."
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

wait_for_disk_evaluations() {
  for rule in "$DISK_RULE" "$DISK_CONTROL_RULE"; do
    wait_for_rule_tick "$rule" "" "$LAST_INSERT_ISO"
    [ "$LAST_EVAL_HEALTH" = ok ] || fail "Rule '$rule' has health '$LAST_EVAL_HEALTH', expected 'ok'."
  done
}

assert_disk_rule_settings() {
  http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/${DISK_RULE_UID}" > "$WORKDIR/disk_rule.json" \
    || fail "Grafana did not provision rule uid ${DISK_RULE_UID}."
  json_flatten < "$WORKDIR/disk_rule.json" > "$WORKDIR/disk_rule.tsv"
  # /api/prometheus/grafana/api/v1/rules omits duration when for=0s, so check both
  # fields against the provisioning API like scripts/check-grafana-augur-alerts.sh.
  for expected in for=0s noDataState=OK; do
    field="${expected%%=*}"
    observed="$(awk -F'\t' -v field="$field" '$1 == field { print $2; exit }' "$WORKDIR/disk_rule.tsv")"
    [ "$observed" = "${expected#*=}" ] \
      || fail "Rule '${DISK_RULE}' has ${field}='${observed}', expected '${expected#*=}'."
  done
  log "PASS rule='${DISK_RULE}' for='0s' noDataState='OK'"
}

assert_disk_smart_cases() {
  # Case 1: Value 1 (Flags 0), then newer marker (Value 0, Flags 1).
  # The control rule omits the filter and must alert, proving case 1 fails with the old query.
  assert_instance_state "disk-healthy-then-marker" "$DISK_RULE" Normal instance "$DISK_HEALTHY_GAP_INSTANCE" device "$DISK_DEVICE"
  assert_instance_state "disk-healthy-then-marker" "$DISK_CONTROL_RULE" Alerting instance "$DISK_HEALTHY_GAP_INSTANCE" device "$DISK_DEVICE"
  # Case 2: Value 0 (Flags 0).
  assert_instance_state "disk-failed" "$DISK_RULE" Alerting instance "$DISK_FAILED_INSTANCE" device "$DISK_DEVICE"
  # Case 3: Value 0 (Flags 0), then newer marker (Value 0, Flags 1).
  assert_instance_state "disk-failed-then-marker" "$DISK_RULE" Alerting instance "$DISK_FAILED_GAP_INSTANCE" device "$DISK_DEVICE"
}

assert_wait_seconds() {
  observed="$(get_rule_meta "$1" | cut -f4)"
  [ "$observed" = "$2" ] || fail "Rule '$1' waits '${observed}' seconds, expected '$2'."
  log "PASS rule='$1' waits ${2}s"
}

# The sensor host pages. Every other listed host must have no channel at all:
# an unexpanded or wrongly escaped template shows up here as a different value.
assert_host_channels() {
  assert_instance_state "host-81m-old" "$HOST_RULE" "$TRUE_STATES" host_name "$SENSOR_HOST"
  assert_instance_state "host-81m-old" "$HOST_RULE" "$TRUE_STATES" host_name "$OTHER_HOST"
  assert_instance_state "host-no-samples" "$HOST_RULE" "$TRUE_STATES" host_name "$NO_SAMPLE_HOST"
  bad_channels="$(awk -F'\t' -v want_rule="$HOST_RULE" -v sensor="$SENSOR_HOST" '
    { kv[$1] = $2 }
    $1 ~ /\.rules\[[0-9]+\]\.name$/ && $2 == want_rule {
      rprefix = $1
      sub(/\.name$/, "", rprefix)
    }
    END {
      if (rprefix == "") {
        print "MISSING_RULE"
        exit 0
      }
      sensor_seen = 0
      other_seen = 0
      for (k in kv) {
        if (index(k, rprefix ".alerts[") != 1) continue
        if (substr(k, length(rprefix) + 1) !~ /^\.alerts\[[0-9]+\]\.state$/) continue
        ap = k
        sub(/\.state$/, "", ap)
        host = kv[ap ".labels.host_name"]
        ch = kv[ap ".labels.channel"]
        if (host == sensor) {
          sensor_seen++
          if (ch != "page") printf "SENSOR:%s=%s ", host, ch
        } else {
          other_seen++
          if (ch != "") printf "OTHER:%s=%s ", host, ch
        }
      }
      if (sensor_seen != 1) printf "SENSOR_COUNT=%d ", sensor_seen
      if (other_seen < 1) printf "OTHER_COUNT=%d ", other_seen
    }
  ' "$WORKDIR/last_rules.tsv")"
  [ -z "$bad_channels" ] \
    || fail "Unexpected channel labels on '${HOST_RULE}': ${bad_channels}"
  log "PASS only host='$SENSOR_HOST' has channel='page'"
}

# Checks that Grafana accepted missing_series_evals_to_resolve from infra-security.yml.
# The provisioning API returns the field as missingSeriesEvalsToResolve and omits it
# when no hold is set, so an absent or non-90 value must fail.
assert_trivy_missing_series_hold() {
  rule_json="$(http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/trivy-critical-vulns-exposed")" \
    || fail "Could not read trivy-critical-vulns-exposed from the Grafana provisioning API."
  rule_flat="$(printf '%s' "$rule_json" | json_flatten)" \
    || fail "Could not flatten provisioning API response for trivy-critical-vulns-exposed."
  result="$(printf '%s\n' "$rule_flat" | awk -F'\t' '
    BEGIN { count = 0 }
    $1 == "missingSeriesEvalsToResolve" {
      count++
      val = $2
    }
    END {
      if (count == 0) {
        print "ABSENT"
      } else if (count > 1) {
        print "DUPLICATE:" count
      } else {
        print "VALUE:" val
      }
    }
  ')"
  case "$result" in
    ABSENT)
      fail "Rule 'trivy-critical-vulns-exposed' has no top-level missingSeriesEvalsToResolve field in the provisioning API response."
      ;;
    DUPLICATE:*)
      fail "Rule 'trivy-critical-vulns-exposed' returned ${result#DUPLICATE:} top-level missingSeriesEvalsToResolve fields, expected 1."
      ;;
    VALUE:*)
      observed="${result#VALUE:}"
      ;;
    *)
      fail "Unexpected parse result for missingSeriesEvalsToResolve: ${result}"
      ;;
  esac
  [ "$observed" = "90" ] \
    || fail "Rule 'trivy-critical-vulns-exposed' has missingSeriesEvalsToResolve='${observed}', expected '90'."
  log "PASS rule='trivy-critical-vulns-exposed' missingSeriesEvalsToResolve=${observed}"
}

main() {
  prepare_grafana_check

  for file in infra-hosts.yml infra-security.yml; do
    cp "$RULES_DIR/$file" "$WORKDIR/provisioning/alerting/$file"
    log "Provisioning the unchanged repo rule file $file"
  done
  write_control_rule_file "$RULES_DIR/infra-security.yml" "$WORKDIR/provisioning/alerting/ids-zeek-control.yml"
  write_disk_control_rule_file "$RULES_DIR/infra-hosts.yml" "$WORKDIR/provisioning/alerting/disk-smart-control.yml"

  wait_for_clickhouse
  init_clickhouse_schema
  load_silent_host_rows
  # The main sensor has no rows at all while the mirror sensor still reports.
  load_sensor_rows none none
  start_grafana
  load_disk_rows
  load_builder_stopped_rows

  wait_for_evaluations
  wait_for_disk_evaluations
  assert_trivy_missing_series_hold
  assert_wait_seconds "$HOST_RULE" 300
  assert_wait_seconds "$ZEEK_RULE" 300
  assert_wait_seconds "$SURICATA_RULE" 300
  assert_disk_rule_settings
  assert_host_channels
  assert_instance_state "nix-builder-confirmed-stopped" "$HOST_RULE" "NoInstance" host_name "$BUILDER_HOST"
  assert_instance_state "no-main-sensor-rows" "$ZEEK_RULE" "$TRUE_STATES"
  assert_instance_state "no-main-sensor-rows" "$CONTROL_RULE" Normal
  assert_disk_smart_cases

  load_fresh_host_rows
  clear_builder_stopped_rows
  load_sensor_rows 10 10
  wait_for_evaluations
  assert_instance_state "host-81m-recovered" "$HOST_RULE" "Normal|NoInstance" host_name "$SENSOR_HOST"
  assert_instance_state "host-81m-recovered" "$HOST_RULE" "Normal|NoInstance" host_name "$OTHER_HOST"
  assert_instance_state "host-no-samples-recovered" "$HOST_RULE" "Normal|NoInstance" host_name "$NO_SAMPLE_HOST"
  assert_instance_state "nix-builder-no-stopped-evidence" "$HOST_RULE" "$TRUE_STATES" host_name "$BUILDER_HOST"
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
