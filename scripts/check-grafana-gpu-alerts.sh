#!/bin/sh
# End-to-end verification of GPU alert rules against real Grafana 13.4.0 and ClickHouse.
# Provisions tofu/k8s-platform/grafana_assets/alerting/rules/infra-services.yml unchanged
# alongside a generated control copy of gpu-high-temp without unloadEvaluator, inserts
# controlled timestamps into minimal otel.otel_metrics_gauge and otel.otel_metrics_sum
# tables, and asserts rule states from Grafana's HTTP API across evaluation ticks.
#
# Written in POSIX sh + awk (no Python or regex-only harnesses; AGENTS.md rule 8).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"
RULE_FILE="${RULE_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/infra-services.yml}"
SERIES_START="2026-01-01 00:00:00.000000000"

# Extracts the gpu-high-temp rule block from infra-services.yml, removes unloadEvaluator,
# and writes a standalone control rule file in its own group.
write_control_rule_file() {
  src="$1"
  dst="$2"
  {
    printf 'apiVersion: 1\n\n'
    printf 'groups:\n'
    printf '  - orgId: 1\n'
    printf '    name: GPU High Temp Control\n'
    printf '    folder: Alerts\n'
    printf '    interval: 1m\n'
    printf '    rules:\n'
    awk '
      BEGIN { in_rule = 0; skip_indent = -1 }
      {
        match($0, /^[[:space:]]*/)
        indent = RLENGTH
        if (!in_rule) {
          if ($0 ~ /^      - uid: gpu-high-temp$/) {
            in_rule = 1
            print "      - uid: gpu-high-temp-control"
          }
          next
        }
        if ($0 ~ /^      - uid: /) {
          exit
        }
        if (skip_indent >= 0) {
          if ($0 ~ /^[[:space:]]*$/ || indent > skip_indent) {
            next
          }
          skip_indent = -1
        }
        if ($0 ~ /^[[:space:]]*unloadEvaluator:[[:space:]]*$/) {
          skip_indent = indent
          next
        }
        if ($0 ~ /^        title: GPU High Temperature$/) {
          print "        title: GPU High Temperature Control"
          next
        }
        print $0
      }
    ' "$src"
  } > "$dst"
  grep -q 'uid: gpu-high-temp-control' "$dst" || fail "Failed to build control rule file."
  if grep -q 'unloadEvaluator' "$dst"; then
    fail "Control rule file unexpectedly retained unloadEvaluator."
  fi
}

init_clickhouse_schema() {
  log "Creating minimal otel.otel_metrics_gauge and otel.otel_metrics_sum tables..."
  ch_query "CREATE DATABASE IF NOT EXISTS otel"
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

gauge_row() {
  host="$1"
  metric="$2"
  offset_sec="$3"
  val="$4"
  printf "(map('service.instance.id','%s:9400'),'dcgm-exporter','%s',map('Hostname','%s','gpu','0'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,0)" \
    "$host" "$metric" "$host" "$SERIES_START" "$offset_sec" "$val"
}

sum_row() {
  host="$1"
  metric="$2"
  offset_sec="$3"
  val="$4"
  printf "(map('service.instance.id','%s:9400'),'dcgm-exporter','%s',map('Hostname','%s','gpu','0'),toDateTime64('%s',9),now64(9) - INTERVAL %s SECOND,%s,0,2,true)" \
    "$host" "$metric" "$host" "$SERIES_START" "$offset_sec" "$val"
}

steady_temp_rows() {
  host="$1"
  val="$2"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 10 "$val")"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 75 "$val")"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 145 "$val")"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 210 "$val")"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 270 "$val")"
  printf '%s,\n' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 330 "$val")"
  printf '%s' "$(gauge_row "$host" DCGM_FI_DEV_GPU_TEMP 390 "$val")"
}

# Each phase fills staging tables and swaps them in atomically, so that a rule
# evaluation never sees an empty table. Rule groups evaluate at different seconds,
# and an empty read would clear a firing alert through noDataState.
load_phase_rows() {
  phase="$1"
  for table in otel_metrics_gauge otel_metrics_sum; do
    ch_query "CREATE TABLE IF NOT EXISTS otel.${table}_next AS otel.${table}"
    ch_query "TRUNCATE TABLE otel.${table}_next"
  done

  case "$phase" in
    1)
      # Phase 1: fire=86 (all 3 windows), steady 80, steady 85, cur-only 86,
      # spike w0=86 w1=80 w2=80 ((98+80+80)/3=86, (80+80)/2=80, 80=80),
      # plus all 12 isolated gpu-heat-slowdown cases.
      fire_val=86
      spike_sql="$(printf '%s,\n%s,\n%s' \
        "$(gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 10 98)" \
        "$(gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 75 80)" \
        "$(gauge_row ci-spike-then-80 DCGM_FI_DEV_GPU_TEMP 145 80)")"
      ;;
    2)
      fire_val=80
      spike_sql="$(steady_temp_rows ci-spike-then-80 80)"
      ;;
    3)
      fire_val=75.5
      spike_sql="$(steady_temp_rows ci-spike-then-80 80)"
      ;;
    4)
      fire_val=75
      spike_sql="$(steady_temp_rows ci-spike-then-80 80)"
      ;;
    *)
      fail "Unknown phase: $phase"
      ;;
  esac

  ch_query "
    INSERT INTO otel.otel_metrics_gauge_next
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags)
    VALUES
      $(steady_temp_rows ci-steady-80 80),
      $(steady_temp_rows ci-steady-85 85),
      $(gauge_row ci-cur-only-86 DCGM_FI_DEV_GPU_TEMP 10 86),
      ${spike_sql},
      $(steady_temp_rows ci-fire-hold-clear "$fire_val"),
      $(gauge_row hs-reason-32 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 32),
      $(gauge_row hs-reason-64 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 64),
      $(gauge_row hs-reason-36 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 36),
      $(gauge_row hs-reason-68 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 68),
      $(gauge_row hs-reason-32-then-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 180 32),
      $(gauge_row hs-reason-32-then-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 0),
      $(gauge_row hs-reason-32-then-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 180 32),
      $(gauge_row hs-reason-32-then-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 4),
      $(gauge_row hs-reason-0 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 0),
      $(gauge_row hs-reason-4 DCGM_FI_DEV_CLOCKS_EVENT_REASONS 30 4)
  "

  ch_query "
    INSERT INTO otel.otel_metrics_sum_next
      (ResourceAttributes, ServiceName, MetricName, Attributes, StartTimeUnix, TimeUnix, Value, Flags, AggregationTemporality, IsMonotonic)
    VALUES
      $(sum_row hs-counter-growth DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(sum_row hs-counter-growth DCGM_FI_DEV_THERMAL_VIOLATION 30 250),
      $(sum_row hs-counter-flat DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(sum_row hs-counter-flat DCGM_FI_DEV_THERMAL_VIOLATION 30 100),
      $(sum_row hs-counter-reset DCGM_FI_DEV_THERMAL_VIOLATION 180 100),
      $(sum_row hs-counter-reset DCGM_FI_DEV_THERMAL_VIOLATION 30 0),
      $(sum_row hs-counter-new DCGM_FI_DEV_THERMAL_VIOLATION 30 100)
  "

  ch_query "EXCHANGE TABLES otel.otel_metrics_gauge AND otel.otel_metrics_gauge_next"
  ch_query "EXCHANGE TABLES otel.otel_metrics_sum AND otel.otel_metrics_sum_next"

  log "Phase $phase ClickHouse window preview (gpu-high-temp):"
  ch_query "
    SELECT
      Attributes['Hostname'] AS Hostname,
      countIf(TimeUnix > now64(9) - INTERVAL 5 MINUTE AND TimeUnix <= now64(9)) AS n0,
      countIf(TimeUnix > now64(9) - INTERVAL 6 MINUTE AND TimeUnix <= now64(9) - INTERVAL 1 MINUTE) AS n1,
      countIf(TimeUnix > now64(9) - INTERVAL 7 MINUTE AND TimeUnix <= now64(9) - INTERVAL 2 MINUTE) AS n2,
      round(avgIf(Value, TimeUnix > now64(9) - INTERVAL 5 MINUTE AND TimeUnix <= now64(9)), 2) AS w0,
      if(n1 > 0, round(avgIf(Value, TimeUnix > now64(9) - INTERVAL 6 MINUTE AND TimeUnix <= now64(9) - INTERVAL 1 MINUTE), 2), 85.0) AS w1_cap,
      if(n2 > 0, round(avgIf(Value, TimeUnix > now64(9) - INTERVAL 7 MINUTE AND TimeUnix <= now64(9) - INTERVAL 2 MINUTE), 2), 85.0) AS w2_cap,
      round(least(w0, w1_cap, w2_cap), 2) AS value
    FROM otel.otel_metrics_gauge
    WHERE ServiceName = 'dcgm-exporter'
      AND MetricName = 'DCGM_FI_DEV_GPU_TEMP'
      AND TimeUnix > now64(9) - INTERVAL 7 MINUTE
      AND TimeUnix <= now64(9)
      AND bitAnd(Flags, 1) = 0
    GROUP BY Hostname
    ORDER BY Hostname
    FORMAT PrettyCompact
  "
  LAST_INSERT_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  log "Phase $phase rows loaded at ${LAST_INSERT_ISO}."
}

assert_state() {
  assert_instance_state "$1" "$2" "$4" Hostname "$3" gpu 0
}

# Aligns inserts to ~35s after the scheduled main eval timestamp (~25s before next 1m tick)
# so that sample ages stay inside their intended windows at that tick.
wait_for_safe_insert_window() {
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  eval_epoch="$(ch_query "SELECT toUnixTimestamp(parseDateTime64BestEffort('${main_eval}'))" | tr -d ' \t\r\n')"
  now_epoch="$(date +%s)"
  elapsed=$(( now_epoch - eval_epoch ))
  if [ "$elapsed" -gt 45 ]; then
    now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    log "Already ${elapsed}s past scheduled main eval (${main_eval}); waiting for next tick before refreshing fixtures..."
    wait_for_rule_tick "GPU High Temperature" "$main_eval" "$now_iso"
    main_eval="$LAST_EVAL_TS"
    eval_epoch="$(ch_query "SELECT toUnixTimestamp(parseDateTime64BestEffort('${main_eval}'))" | tr -d ' \t\r\n')"
    now_epoch="$(date +%s)"
    elapsed=$(( now_epoch - eval_epoch ))
  fi
  if [ "$elapsed" -lt 35 ]; then
    wait_s=$(( 35 - elapsed ))
    log "Waiting ${wait_s}s to refresh fixtures ~25s before the next 1m evaluation tick (last=${main_eval})..."
    sleep "$wait_s"
  fi
}

verify_provisioned_rules() {
  http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules" > "$WORKDIR/provisioned.json"
  json_flatten < "$WORKDIR/provisioned.json" > "$WORKDIR/provisioned.tsv"

  for uid in gpu-high-temp gpu-high-temp-control gpu-heat-slowdown; do
    awk -F'\t' -v want="$uid" '$1 ~ /\.uid$/ && $2 == want { found=1 } END { exit(found ? 0 : 1) }' "$WORKDIR/provisioned.tsv" \
      || fail "Provisioned alert rule uid '$uid' missing from /api/v1/provisioning/alert-rules."
  done

  awk -F'\t' '
    $1 ~ /^\[[0-9]+\]\.uid$/ && $2 == "gpu-high-temp" {
      p = $1; sub(/\.uid$/, "", p); target = p
    }
    $1 ~ /unloadEvaluator\.type$/ { utype[$1] = $2 }
    $1 ~ /unloadEvaluator\.params\[0\]$/ { uparam[$1] = $2 }
    END {
      if (target == "") exit 1
      ok = 0
      for (k in utype) {
        if (index(k, target ".data[") == 1 && utype[k] == "lte") {
          pk = k; sub(/\.type$/, ".params[0]", pk)
          if (uparam[pk] == "75") ok = 1
        }
      }
      exit(ok ? 0 : 1)
    }
  ' "$WORKDIR/provisioned.tsv" || fail "gpu-high-temp did not retain unloadEvaluator {type: lte, params: [75]} after provisioning."

  awk -F'\t' '
    $1 ~ /^\[[0-9]+\]\.uid$/ && $2 == "gpu-high-temp-control" {
      p = $1; sub(/\.uid$/, "", p); target = p
    }
    $1 ~ /unloadEvaluator/ { found_keys[n++] = $1 }
    END {
      if (target == "") exit 1
      for (i = 0; i < n; i++) {
        if (index(found_keys[i], target ".data[") == 1) exit 1
      }
      exit 0
    }
  ' "$WORKDIR/provisioned.tsv" || fail "gpu-high-temp-control unexpectedly contains unloadEvaluator."

  log "Confirmed provisioned rules loaded: gpu-high-temp (with unloadEvaluator lte 75), gpu-high-temp-control (without), gpu-heat-slowdown."
}

assert_all_heat_cases() {
  step="$1"
  assert_state "$step" "GPU Heat Slowdown" hs-reason-32 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-64 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-36 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-68 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-32-then-0 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-32-then-4 Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-counter-growth Alerting
  assert_state "$step" "GPU Heat Slowdown" hs-reason-0 Normal
  assert_state "$step" "GPU Heat Slowdown" hs-reason-4 Normal
  assert_state "$step" "GPU Heat Slowdown" hs-counter-flat Normal
  assert_state "$step" "GPU Heat Slowdown" hs-counter-reset Normal
  assert_state "$step" "GPU Heat Slowdown" hs-counter-new Normal
}

main() {
  [ -f "$RULE_FILE" ] || fail "Rule file not found: $RULE_FILE"

  prepare_grafana_check

  # Provision repo infra-services.yml literally unchanged.
  cp "$RULE_FILE" "$WORKDIR/provisioning/alerting/infra-services.yml"
  cmp "$RULE_FILE" "$WORKDIR/provisioning/alerting/infra-services.yml" \
    || fail "Provisioned rule file differs from the repo rule file."
  log "Provisioning the unchanged repo rule file (sha256 of repo file, then provisioned copy):"
  sha256sum "$RULE_FILE" "$WORKDIR/provisioning/alerting/infra-services.yml"
  write_control_rule_file "$RULE_FILE" "$WORKDIR/provisioning/alerting/gpu-high-temp-control.yml"

  wait_for_clickhouse
  init_clickhouse_schema
  start_grafana
  verify_provisioned_rules

  # Wait for initial baseline evaluation on all three rules.
  wait_for_rule_tick "GPU High Temperature" ""
  main_eval="$LAST_EVAL_TS"
  wait_for_rule_tick "GPU Heat Slowdown" ""
  heat_eval="$LAST_EVAL_TS"
  wait_for_rule_tick "GPU High Temperature Control" ""
  ctrl_eval="$LAST_EVAL_TS"
  log "Baseline evaluations complete (main=$main_eval, heat=$heat_eval, ctrl=$ctrl_eval)."

  # Phase 1: fire=86, steady 80/85, cur-only 86, spike (86,80,80), and all 12 heat cases.
  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  ctrl_eval="$(get_rule_meta "GPU High Temperature Control" | cut -f2)"
  heat_eval="$(get_rule_meta "GPU Heat Slowdown" | cut -f2)"
  load_phase_rows 1
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase1-fire-and-guards" "GPU High Temperature" ci-steady-80 Normal
  assert_state "phase1-fire-and-guards" "GPU High Temperature" ci-steady-85 Normal
  assert_state "phase1-fire-and-guards" "GPU High Temperature" ci-cur-only-86 Normal
  assert_state "phase1-fire-and-guards" "GPU High Temperature" ci-spike-then-80 Normal
  assert_state "phase1-fire-and-guards" "GPU High Temperature" ci-fire-hold-clear Alerting

  wait_for_rule_tick "GPU Heat Slowdown" "$heat_eval" "$LAST_INSERT_ISO"
  heat_eval="$LAST_EVAL_TS"
  assert_all_heat_cases "phase1-heat-slowdown"

  wait_for_rule_tick "GPU High Temperature Control" "$ctrl_eval" "$LAST_INSERT_ISO"
  ctrl_eval="$LAST_EVAL_TS"
  assert_state "phase1-control-fire" "GPU High Temperature Control" ci-fire-hold-clear Alerting

  # Phase 2: hold at 80 for >=2 evals; control must clear to Normal at 80; spike stays Normal.
  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  ctrl_eval="$(get_rule_meta "GPU High Temperature Control" | cut -f2)"
  load_phase_rows 2
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase2-eval1-hold-80" "GPU High Temperature" ci-fire-hold-clear Alerting
  assert_state "phase2-eval1-hold-80" "GPU High Temperature" ci-spike-then-80 Normal
  assert_state "phase2-eval1-hold-80" "GPU High Temperature" ci-steady-80 Normal
  assert_state "phase2-eval1-hold-80" "GPU High Temperature" ci-steady-85 Normal

  wait_for_rule_tick "GPU High Temperature Control" "$ctrl_eval" "$LAST_INSERT_ISO"
  ctrl_eval="$LAST_EVAL_TS"
  assert_state "phase2-control-clear-80" "GPU High Temperature Control" ci-fire-hold-clear Normal

  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  load_phase_rows 2
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase2-eval2-hold-80" "GPU High Temperature" ci-fire-hold-clear Alerting
  assert_state "phase2-eval2-hold-80" "GPU High Temperature" ci-spike-then-80 Normal

  # Phase 3: hold at 75.5 for >=2 evals; spike stays Normal (>2m at 80 complete).
  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  load_phase_rows 3
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase3-eval1-hold-75.5" "GPU High Temperature" ci-fire-hold-clear Alerting
  assert_state "phase3-eval1-hold-75.5" "GPU High Temperature" ci-spike-then-80 Normal

  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  load_phase_rows 3
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase3-eval2-hold-75.5" "GPU High Temperature" ci-fire-hold-clear Alerting
  assert_state "phase3-eval2-hold-75.5" "GPU High Temperature" ci-spike-then-80 Normal

  # Phase 4: clear at 75.
  wait_for_safe_insert_window
  fetch_rules_flat
  main_eval="$(get_rule_meta "GPU High Temperature" | cut -f2)"
  load_phase_rows 4
  wait_for_rule_tick "GPU High Temperature" "$main_eval" "$LAST_INSERT_ISO"
  main_eval="$LAST_EVAL_TS"
  assert_state "phase4-clear-75" "GPU High Temperature" ci-fire-hold-clear Normal
  assert_state "phase4-clear-75" "GPU High Temperature" ci-spike-then-80 Normal

  # Confirm GPU Heat Slowdown evaluated Phase 4 cleanly without error.
  wait_for_rule_tick "GPU Heat Slowdown" "" "$LAST_INSERT_ISO"
  log "Final health check GPU Heat Slowdown: $LAST_EVAL_HEALTH"

  log "All Grafana ${EXPECTED_GRAFANA_VERSION} GPU alert checks passed."
}

main "$@"
