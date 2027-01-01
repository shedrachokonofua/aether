#!/bin/sh
# Single-boot end-to-end verification of Grafana 13.4.0 alert provisioning and
# stateful evaluation behavior (GPU hysteresis + IDS/host silence transitions).
#
# Why this is ~12x faster than the old 3-script sequential suite:
#   - Downloads grafana-clickhouse-datasource once and boots Grafana once.
#   - Provisions augur.yml, infra-services.yml, infra-hosts.yml, and
#     infra-security.yml verbatim to validate schemas, unloadEvaluator,
#     missingSeriesEvalsToResolve, for, noDataState, and label templates.
#   - Runs stateful multi-phase checks on 10s-interval generated copies in
#     parallel over disjoint ClickHouse tables (otel.* vs zeek/suricata/aether.*).
#   - Drops permanent *-control.yml mutation copies; static SQL edge cases
#     (augur 19 cases, cnpg, tls-renewal, disk-smart) run directly in ClickHouse
#     via the grafana-sql-checks job (~3s).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"

RULES_DIR="$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules"
SERIES_START="2026-01-01 00:00:00.000000000"

SENSOR_HOST="intrusion-detection-stack"
OTHER_HOST="adguard"
NO_SAMPLE_HOST="adguard-secondary"
BUILDER_HOST="nix-builder"
TRUE_STATES="Pending|Alerting"

GPU_FAST_RULE="GPU High Temperature Fast"
HEAT_FAST_RULE="GPU Heat Slowdown Fast"
HOST_FAST_RULE="VM Hostmetrics Missing Fast"
ZEEK_FAST_RULE="IDS Zeek Pipeline Stalled Fast"
SURICATA_FAST_RULE="IDS Suricata Pipeline Stalled Fast"

RULES_QUERY="?rule_uid=augur-step-stall&rule_uid=gpu-high-temp-fast&rule_uid=gpu-heat-slowdown-fast&rule_uid=vm-hostmetrics-missing-fast&rule_uid=ids-zeek-pipeline-stalled-fast&rule_uid=ids-suricata-pipeline-stalled-fast"

# write_fast_rule_file SRC DST GROUP_NAME UID1 [UID2 ...]
# Extracts the named rules from SRC into a 10s-interval group with "-fast" UIDs
# and " Fast" titles so stateful transitions run without waiting on 1m ticks.
write_fast_rule_file() {
  src="$1"
  dst="$2"
  group_name="$3"
  shift 3
  want_list="$*"
  {
    printf 'apiVersion: 1\n\ngroups:\n'
    printf '  - orgId: 1\n    name: %s\n    folder: Alerts\n    interval: 10s\n    rules:\n' "$group_name"
    awk -v wants="$want_list" '
      BEGIN {
        n = split(wants, arr, " ")
        for (i = 1; i <= n; i++) want[arr[i]] = 1
        in_rule = 0
        found = 0
      }
      /^      - uid: / {
        uid = substr($0, 14)
        if (uid in want) {
          in_rule = 1
          found++
          print "      - uid: " uid "-fast"
          next
        }
        in_rule = 0
        next
      }
      /^  - / && in_rule { in_rule = 0; next }
      in_rule && /^        title: / {
        print $0 " Fast"
        next
      }
      in_rule { print }
      END { exit(found == n ? 0 : 1) }
    ' "$src"
  } > "$dst" || fail "Failed to build fast rule file $dst from $src (wanted: $want_list)"
}

init_clickhouse_schema() {
  log "Creating minimal disjoint ClickHouse tables..."
  for database in otel zeek suricata aether; do
    ch_query "CREATE DATABASE IF NOT EXISTS ${database}"
  done
  # GPU tables (otel.*)
  ch_query "DROP TABLE IF EXISTS otel.otel_metrics_gauge"
  ch_query "DROP TABLE IF EXISTS otel.otel_metrics_gauge_next"
  ch_query "DROP TABLE IF EXISTS otel.otel_metrics_sum"
  ch_query "DROP TABLE IF EXISTS otel.otel_metrics_sum_next"
  ch_query "
    CREATE TABLE otel.otel_metrics_gauge (
      ResourceAttributes Map(LowCardinality(String), String),
      ServiceName LowCardinality(String),
      MetricName String,
      Attributes Map(LowCardinality(String), String),
      StartTimeUnix DateTime64(9) DEFAULT TimeUnix,
      TimeUnix DateTime64(9),
      Value Float64,
      Flags UInt32 DEFAULT 0
    ) ENGINE = MergeTree()
    ORDER BY (ServiceName, MetricName, toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix)
  "
  ch_query "
    CREATE TABLE otel.otel_metrics_sum (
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
  ch_query "CREATE TABLE otel.otel_metrics_gauge_next AS otel.otel_metrics_gauge"
  ch_query "CREATE TABLE otel.otel_metrics_sum_next AS otel.otel_metrics_sum"

  # IDS & host tables (zeek.*, suricata.*, aether.*)
  for t in zeek.conn suricata.flow aether.alert_metrics_sum aether.alert_metrics_gauge; do
    ch_query "DROP TABLE IF EXISTS ${t}"
    ch_query "DROP TABLE IF EXISTS ${t}_next"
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
  for t in zeek.conn suricata.flow aether.alert_metrics_sum aether.alert_metrics_gauge; do
    ch_query "CREATE TABLE ${t}_next AS ${t}"
  done
}

# --- GPU fixtures (otel.*) ---------------------------------------------------
gpu_gauge_row() {
  printf "(map('service.instance.id','%s:9400'),'dcgm-exporter','%s',map('Hostname','%s','gpu','0'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,0)" \
    "$1" "$2" "$1" "$SERIES_START" "$3" "$4"
}

gpu_sum_row() {
  printf "(map('service.instance.id','%s:9400'),'dcgm-exporter','%s',map('Hostname','%s','gpu','0'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,0,2,true)" \
    "$1" "$2" "$1" "$SERIES_START" "$3" "$4"
}

steady_temp_rows() {
  for off in 10 75 145 210 270 330; do
    printf '%s,\n' "$(gpu_gauge_row "$1" DCGM_FI_DEV_GPU_TEMP "$off" "$2")"
  done
  printf '%s' "$(gpu_gauge_row "$1" DCGM_FI_DEV_GPU_TEMP 390 "$2")"
}

load_gpu_phase() {
  phase="$1"
  ch_query "TRUNCATE TABLE otel.otel_metrics_gauge_next"
  ch_query "TRUNCATE TABLE otel.otel_metrics_sum_next"
  case "$phase" in
    1)
      fire_val=86
      spike_sql="$(printf '%s,\n%s,\n%s' \
        "$(gpu_gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 10 98)" \
        "$(gpu_gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 75 80)" \
        "$(gpu_gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 145 80)")"
      ;;
    2) fire_val=80;   spike_sql="$(steady_temp_rows ci-spike-then-80 80)" ;;
    3) fire_val=75.5; spike_sql="$(steady_temp_rows ci-spike-then-80 80)" ;;
    4) fire_val=75;   spike_sql="$(steady_temp_rows ci-spike-then-80 80)" ;;
    *) fail "Unknown GPU phase: $phase" ;;
  esac
  ch_query "
    INSERT INTO otel.otel_metrics_gauge_next
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags)
    VALUES
      $(steady_temp_rows ci-steady-80 80),
      $(steady_temp_rows ci-steady-85 85),
      $(gpu_gauge_row ci-cur-only-86 DCGM_FI_DEV_GPU_TEMP 10 86),
      ${spike_sql},
      $(steady_temp_rows ci-fire-hold-clear "$fire_val"),
      $(gpu_gauge_row hs-reason-32 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 32),
      $(gpu_gauge_row hs-reason-64 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 64),
      $(gpu_gauge_row hs-reason-36 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 36),
      $(gpu_gauge_row hs-reason-68 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 68),
      $(gpu_gauge_row hs-reason-32-then-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 180 32),
      $(gpu_gauge_row hs-reason-32-then-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 0),
      $(gpu_gauge_row hs-reason-32-then-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 180 32),
      $(gpu_gauge_row hs-reason-32-then-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 4),
      $(gpu_gauge_row hs-reason-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 0),
      $(gpu_gauge_row hs-reason-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 4),
      (map('service.instance.id','ci-augur'),'augur','augur_last_step_age_seconds',map('namespace','augur','pod','augur-0'),now64(9),now64(9) - INTERVAL 10 SECOND,10,0)
  "
  ch_query "
    INSERT INTO otel.otel_metrics_sum_next
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags, AggregationTemporality, IsMonotonic)
    VALUES
      $(gpu_sum_row hs-counter-growth DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(gpu_sum_row hs-counter-growth DCGM_FI_DEV_THERMAL_VIOLATION 30 250),
      $(gpu_sum_row hs-counter-flat DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(gpu_sum_row hs-counter-flat DCGM_FI_DEV_THERMAL_VIOLATION 30 100),
      $(gpu_sum_row hs-counter-reset DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(gpu_sum_row hs-counter-reset DCGM_FI_DEV_THERMAL_VIOLATION 30 0),
      $(gpu_sum_row hs-counter-new DCGM_FI_DEV_THERMAL_VIOLATION 30 100)
  "
  ch_query "EXCHANGE TABLES otel.otel_metrics_gauge AND otel.otel_metrics_gauge_next"
  ch_query "EXCHANGE TABLES otel.otel_metrics_sum AND otel.otel_metrics_sum_next"
}

# --- IDS & host fixtures (zeek.*, suricata.*, aether.*) ----------------------
load_sensor_rows() {
  main_age="$1"; suricata_age="$2"
  ch_query "TRUNCATE TABLE zeek.conn_next"
  ch_query "TRUNCATE TABLE suricata.flow_next"
  ch_query "INSERT INTO zeek.conn_next VALUES (now64(9), 'ids-stack-span')"
  [ "$main_age" != none ] && ch_query "INSERT INTO zeek.conn_next VALUES (now64(9) - INTERVAL ${main_age} MINUTE, 'ids-stack-ens19')"
  [ "$suricata_age" != none ] && ch_query "INSERT INTO suricata.flow_next VALUES (now64(9) - INTERVAL ${suricata_age} MINUTE)"
  ch_query "EXCHANGE TABLES zeek.conn AND zeek.conn_next"
  ch_query "EXCHANGE TABLES suricata.flow AND suricata.flow_next"
}

load_ids_phase() {
  phase="$1"
  ch_query "TRUNCATE TABLE aether.alert_metrics_sum_next"
  ch_query "TRUNCATE TABLE aether.alert_metrics_gauge_next"
  case "$phase" in
    1)
      ch_query "
        INSERT INTO aether.alert_metrics_sum_next (ServiceName, MetricName, Attributes, TimeUnix, Value) VALUES
          ('ci','system.filesystem.usage',map('host_name','${SENSOR_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 81 MINUTE,1),
          ('ci','system.filesystem.usage',map('host_name','${OTHER_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 81 MINUTE,1)
      "
      ch_query "
        INSERT INTO aether.alert_metrics_gauge_next (ServiceName, MetricName, ResourceAttributes, Attributes, TimeUnix, Value) VALUES
          ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-1'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0),
          ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-2'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0),
          ('proxmox-cluster','pve_up',map('service.instance.id','ci-pve-3'),map('id','qemu/1033'),now64(9) - INTERVAL 5 SECOND,0)
      "
      ch_query "EXCHANGE TABLES aether.alert_metrics_sum AND aether.alert_metrics_sum_next"
      ch_query "EXCHANGE TABLES aether.alert_metrics_gauge AND aether.alert_metrics_gauge_next"
      load_sensor_rows none none
      ;;
    2)
      ch_query "
        INSERT INTO aether.alert_metrics_sum_next (ServiceName, MetricName, Attributes, TimeUnix, Value) VALUES
          ('ci','system.filesystem.usage',map('host_name','${SENSOR_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1),
          ('ci','system.filesystem.usage',map('host_name','${OTHER_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1),
          ('ci','system.filesystem.usage',map('host_name','${NO_SAMPLE_HOST}','mountpoint','/','state','free','type','ext4'),now64(9) - INTERVAL 5 SECOND,1)
      "
      ch_query "EXCHANGE TABLES aether.alert_metrics_sum AND aether.alert_metrics_sum_next"
      ch_query "EXCHANGE TABLES aether.alert_metrics_gauge AND aether.alert_metrics_gauge_next"
      load_sensor_rows 10 10
      ;;
    3)
      load_sensor_rows 20 20
      ;;
    *) fail "Unknown IDS phase: $phase" ;;
  esac
}

# --- Provisioning assertions against unmodified repo rule files --------------
assert_prov_field() {
  uid="$1"; field="$2"; want="$3"
  http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/${uid}" > "$WORKDIR/p_${uid}.json" \
    || fail "Grafana did not provision rule uid '${uid}'."
  got="$(json_flatten < "$WORKDIR/p_${uid}.json" | awk -F'\t' -v f="$field" '$1 == f { print $2; exit }')"
  [ "$got" = "$want" ] || fail "Rule '${uid}' field ${field}='${got}', expected '${want}'."
}

verify_verbatim_provisioning() {
  if grep 'logger=provisioning.alerting' "$WORKDIR/grafana.log" | grep -q 'level=error'; then
    fail "Grafana logged an alert provisioning error."
  fi
  # augur.yml
  assert_prov_field augur-step-stall ruleGroup Augur
  assert_prov_field augur-step-stall condition C
  assert_prov_field augur-step-stall for 0s
  assert_prov_field augur-step-stall noDataState Alerting
  assert_prov_field augur-step-stall execErrState Error
  assert_prov_field augur-step-stall labels.severity critical
  assert_prov_field augur-step-stall labels.domain ai
  # infra-security.yml & infra-hosts.yml
  assert_prov_field trivy-critical-vulns-exposed missingSeriesEvalsToResolve 90
  assert_prov_field vm-hostmetrics-missing for 5m
  assert_prov_field ids-zeek-pipeline-stalled for 5m
  assert_prov_field ids-suricata-pipeline-stalled for 5m
  assert_prov_field disk-smart-unhealthy for 0s
  assert_prov_field disk-smart-unhealthy noDataState OK
  assert_prov_field host-high-cpu for 10m
  assert_prov_field host-high-cpu keep_firing_for 10m
  log "Provisioned host-high-cpu $(json_flatten < "$WORKDIR/p_host-high-cpu.json" |
    awk -F'\t' '$1 == "for" || $1 == "keep_firing_for" { printf "%s=%s ", $1, $2 }')"
  # infra-services.yml gpu-high-temp unloadEvaluator {type: lte, params: [75]}
  http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/gpu-high-temp" > "$WORKDIR/p_gpu.json" \
    || fail "Grafana did not provision gpu-high-temp."
  json_flatten < "$WORKDIR/p_gpu.json" | awk -F'\t' '
    $1 ~ /unloadEvaluator\.type$/ { ut[$1] = $2 }
    $1 ~ /unloadEvaluator\.params\[0\]$/ { up[$1] = $2 }
    END {
      ok = 0
      for (k in ut) {
        if (ut[k] == "lte") {
          pk = k; sub(/\.type$/, ".params[0]", pk)
          if (up[pk] == "75") ok = 1
        }
      }
      exit(ok ? 0 : 1)
    }
  ' || fail "gpu-high-temp did not retain unloadEvaluator {type: lte, params: [75]}."
  log "PASS all verbatim provisioning assertions (augur, gpu, ids, trivy, disk-smart)"
}

assert_gpu() {
  assert_instance_state "$1" "$2" "$4" Hostname "$3" gpu 0
}

assert_host_channels() {
  assert_instance_state "host-81m-old" "$HOST_FAST_RULE" "$TRUE_STATES" host_name "$SENSOR_HOST"
  assert_instance_state "host-81m-old" "$HOST_FAST_RULE" "$TRUE_STATES" host_name "$OTHER_HOST"
  assert_instance_state "host-no-samples" "$HOST_FAST_RULE" "$TRUE_STATES" host_name "$NO_SAMPLE_HOST"
  bad="$(awk -F'\t' -v want_rule="$HOST_FAST_RULE" -v sensor="$SENSOR_HOST" '
    { kv[$1] = $2 }
    $1 ~ /\.rules\[[0-9]+\]\.name$/ && $2 == want_rule { rprefix = $1; sub(/\.name$/, "", rprefix) }
    END {
      if (rprefix == "") { print "MISSING_RULE"; exit 0 }
      s = 0; o = 0
      for (k in kv) {
        if (index(k, rprefix ".alerts[") != 1) continue
        if (substr(k, length(rprefix) + 1) !~ /^\.alerts\[[0-9]+\]\.state$/) continue
        ap = k; sub(/\.state$/, "", ap)
        host = kv[ap ".labels.host_name"]; ch = kv[ap ".labels.channel"]
        if (host == sensor) { s++; if (ch != "page") printf "SENSOR:%s=%s ", host, ch }
        else { o++; if (ch != "") printf "OTHER:%s=%s ", host, ch }
      }
      if (s != 1) printf "SENSOR_COUNT=%d ", s
      if (o < 1) printf "OTHER_COUNT=%d ", o
    }
  ' "$WORKDIR/last_rules.tsv")"
  [ -z "$bad" ] || fail "Unexpected channel labels on '${HOST_FAST_RULE}': ${bad}"
  log "PASS only host='${SENSOR_HOST}' has channel='page'"
}

wait_phase_ticks() {
  after_iso="$1"
  shift
  for r in "$@"; do
    wait_for_rule_tick "$r" "" "$after_iso"
  done
}

main() {
  prepare_grafana_check

  for f in augur.yml infra-services.yml infra-hosts.yml infra-security.yml; do
    cp "$RULES_DIR/$f" "$WORKDIR/provisioning/alerting/$f"
  done
  write_fast_rule_file "$RULES_DIR/infra-services.yml" "$WORKDIR/provisioning/alerting/gpu-fast.yml" \
    "GPU Fast CI" gpu-high-temp gpu-heat-slowdown
  write_fast_rule_file "$RULES_DIR/infra-hosts.yml" "$WORKDIR/provisioning/alerting/ids-host-fast.yml" \
    "Host Fast CI" vm-hostmetrics-missing
  write_fast_rule_file "$RULES_DIR/infra-security.yml" "$WORKDIR/provisioning/alerting/ids-sec-fast.yml" \
    "IDS Fast CI" ids-zeek-pipeline-stalled ids-suricata-pipeline-stalled

  wait_for_clickhouse
  init_clickhouse_schema
  load_gpu_phase 1
  load_ids_phase 1
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  start_grafana
  verify_verbatim_provisioning

  # Phase 1 (both GPU and IDS on the same initial 10s tick).
  wait_phase_ticks "$PHASE_ISO" "$GPU_FAST_RULE" "$HEAT_FAST_RULE" "$HOST_FAST_RULE" "$ZEEK_FAST_RULE" "$SURICATA_FAST_RULE"
  assert_gpu p1 "$GPU_FAST_RULE" ci-steady-80 Normal
  assert_gpu p1 "$GPU_FAST_RULE" ci-steady-85 Normal
  assert_gpu p1 "$GPU_FAST_RULE" ci-cur-only-86 Normal
  assert_gpu p1 "$GPU_FAST_RULE" ci-spike-then-80 Normal
  assert_gpu p1 "$GPU_FAST_RULE" ci-fire-hold-clear Alerting
  for h in hs-reason-32 hs-reason-64 hs-reason-36 hs-reason-68 hs-reason-32-then-0 hs-reason-32-then-4 hs-counter-growth; do
    assert_gpu p1 "$HEAT_FAST_RULE" "$h" Alerting
  done
  for h in hs-reason-0 hs-reason-4 hs-counter-flat hs-counter-reset hs-counter-new; do
    assert_gpu p1 "$HEAT_FAST_RULE" "$h" Normal
  done
  assert_host_channels
  assert_instance_state p1 "$HOST_FAST_RULE" NoInstance host_name "$BUILDER_HOST"
  assert_instance_state p1 "$ZEEK_FAST_RULE" "$TRUE_STATES"
  assert_instance_state p1 "$SURICATA_FAST_RULE" "$TRUE_STATES"

  # Phase 2: GPU holds 80°C Alerting; hosts recover, nix-builder alerts, sensors 10m Normal.
  load_gpu_phase 2
  load_ids_phase 2
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  wait_phase_ticks "$PHASE_ISO" "$GPU_FAST_RULE" "$HOST_FAST_RULE" "$ZEEK_FAST_RULE" "$SURICATA_FAST_RULE"
  assert_gpu p2 "$GPU_FAST_RULE" ci-fire-hold-clear Alerting
  assert_gpu p2 "$GPU_FAST_RULE" ci-spike-then-80 Normal
  assert_instance_state p2 "$HOST_FAST_RULE" "Normal|NoInstance" host_name "$SENSOR_HOST"
  assert_instance_state p2 "$HOST_FAST_RULE" "Normal|NoInstance" host_name "$OTHER_HOST"
  assert_instance_state p2 "$HOST_FAST_RULE" "Normal|NoInstance" host_name "$NO_SAMPLE_HOST"
  assert_instance_state p2 "$HOST_FAST_RULE" "$TRUE_STATES" host_name "$BUILDER_HOST"
  assert_instance_state p2 "$ZEEK_FAST_RULE" Normal
  assert_instance_state p2 "$SURICATA_FAST_RULE" Normal

  # Phase 3: GPU holds 75.5°C Alerting; sensors 20m Alerting.
  load_gpu_phase 3
  load_ids_phase 3
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  wait_phase_ticks "$PHASE_ISO" "$GPU_FAST_RULE" "$ZEEK_FAST_RULE" "$SURICATA_FAST_RULE"
  assert_gpu p3 "$GPU_FAST_RULE" ci-fire-hold-clear Alerting
  assert_gpu p3 "$GPU_FAST_RULE" ci-spike-then-80 Normal
  assert_instance_state p3 "$ZEEK_FAST_RULE" "$TRUE_STATES"
  assert_instance_state p3 "$SURICATA_FAST_RULE" "$TRUE_STATES"

  # Phase 4: GPU clears at 75°C; confirm unchanged augur rule evaluates health ok.
  load_gpu_phase 4
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  wait_phase_ticks "$PHASE_ISO" "$GPU_FAST_RULE"
  assert_gpu p4 "$GPU_FAST_RULE" ci-fire-hold-clear Normal
  assert_gpu p4 "$GPU_FAST_RULE" ci-spike-then-80 Normal
  wait_for_rule_tick "Augur scoring step stalled or missing" ""
  [ "$LAST_EVAL_HEALTH" = ok ] || fail "augur-step-stall health='$LAST_EVAL_HEALTH', expected 'ok'."

  log "All single-boot Grafana ${EXPECTED_GRAFANA_VERSION} alert checks passed."
}

main "$@"
