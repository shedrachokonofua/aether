#!/bin/sh
# Verifies k8s-replicaset-not-ready on real Grafana 13.4.0 with ClickHouse
# tables built from clickhouse/36-alert-metric-slices.sql and
# clickhouse/38-namespace-contract-view.sql.
#
# Checks:
#   - Loads the real rule from infra-k8s.yml. The temporary copy changes only
#     group interval (10s) and for (0s).
#   - Deployment and standalone ReplicaSet (owner_kind != 'Deployment'):
#       desired=1, ready=0 -> Alerting, value 1
#       desired=0, ready=0 -> same label set stays present as exactly Normal
#         (not NoInstance, Normal (MissingSeries), or Normal (NoData)),
#         value -2, summary "Scaled to 0, not recovered: <ns>/<workload>",
#         still present after more evaluations than the missing-series count.
#   - Equal and surplus ready counts -> Normal, value 0,
#     summary "Workload <ns>/<workload> is not ready".
#   - Verbatim summary renders without template error or raw "{{" when value B
#     is absent (tested via an auxiliary rule whose reduce node is refId R).
#
# Written in POSIX sh + awk (no Python; AGENTS.md rule 8).
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/grafana-alert-check-lib.sh"

RULE_FILE="${RULE_FILE:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/infra-k8s.yml}"
SLICE_SQL_FILE="${SLICE_SQL_FILE:-$REPO_ROOT/clickhouse/36-alert-metric-slices.sql}"
CONTRACT_SQL_FILE="${CONTRACT_SQL_FILE:-$REPO_ROOT/clickhouse/38-namespace-contract-view.sql}"

RULE_UID="k8s-replicaset-not-ready"
RULE_NAME="Kubernetes Workload Not Ready"
NO_B_UID="k8s-replicaset-not-ready-no-b"
NO_B_NAME="Kubernetes Workload Not Ready NoB"
RULES_QUERY="?rule_uid=${RULE_UID}&rule_uid=${NO_B_UID}"

NS="ns-ci-zero"
DEP_ZERO="web-zero"
RS_ZERO="standalone-rs-abc"
DEP_EQUAL="web-equal"
DEP_SURPLUS="web-surplus"
RS_EQUAL="rs-equal"
RS_SURPLUS="rs-surplus"
DEP_NO_B="no-b"

# Extracts the full YAML block of RULE_UID from RULE_FILE.
extract_rule_yaml() {
  src="$1"
  uid="$2"
  awk -v want_uid="$uid" '
    BEGIN { in_rule = 0; found = 0 }
    { sub(/\r$/, "") }
    /^      - uid: / {
      if (in_rule) exit 0
      if ($0 == "      - uid: " want_uid) {
        in_rule = 1
        found = 1
        print
      }
      next
    }
    in_rule && /^  - / { exit 0 }
    in_rule { print }
    END { exit(found ? 0 : 1) }
  ' "$src"
}

# Extracts the rawSql block scalar for RULE_UID from RULE_FILE unchanged.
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
      in_rule = 0; in_sql = 0; rule_indent = -1; sql_indent = -1; content_indent = -1; found = 0
    }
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
      if ($0 !~ /^[[:space:]]*$/ && leading_spaces($0) <= rule_indent && $0 ~ /^[[:space:]]*- uid: /) {
        exit 1
      }
      if ($0 ~ /^[[:space:]]*rawSql:[[:space:]]*\|[[:space:]]*$/) {
        in_sql = 1
        sql_indent = leading_spaces($0)
        next
      }
    }
    END { if (!found) exit 1 }
  ' "$src"
}

# Extracts the single-line annotations.summary line from the extracted rule YAML.
extract_summary_line() {
  awk '
    /^          summary: / { print; found = 1; exit 0 }
    END { exit(found ? 0 : 1) }
  '
}

write_rule_files() {
  raw_rule="$WORKDIR/rule-raw.yml"
  extract_rule_yaml "$RULE_FILE" "$RULE_UID" > "$raw_rule" \
    || fail "Could not extract rule uid '${RULE_UID}' from ${RULE_FILE}"

  # Change only group interval (10s) and rule for (0s). Keep query, labels,
  # annotations, threshold, noDataState, execErrState, and missing-series key.
  {
    printf 'apiVersion: 1\n\ngroups:\n'
    printf '  - orgId: 1\n    name: Workload Ready CI\n    folder: Alerts\n    interval: 10s\n    rules:\n'
    awk '
      /^        for: / { print "        for: 0s"; changed = 1; next }
      { print }
      END { exit(changed ? 0 : 1) }
    ' "$raw_rule" || fail "Rule '${RULE_UID}' did not contain a top-level 'for:' field."
  } > "$WORKDIR/provisioning/alerting/workload-ready.yml"

  summary_line="$(extract_summary_line < "$raw_rule")" \
    || fail "Rule '${RULE_UID}' did not contain a single-line 'summary:' field."

  # Auxiliary rule copies summary verbatim and uses refId R instead of B so
  # $values.B is absent when Grafana 13.4.0 renders the annotation template.
  cat > "$WORKDIR/provisioning/alerting/workload-ready-no-b.yml" <<EOF
apiVersion: 1

groups:
  - orgId: 1
    name: Workload Ready NoB CI
    folder: Alerts
    interval: 10s
    rules:
      - uid: ${NO_B_UID}
        title: ${NO_B_NAME}
        condition: C
        data:
          - refId: A
            relativeTimeRange:
              from: 300
              to: 0
            datasourceUid: clickhouse
            model:
              datasource:
                type: grafana-clickhouse-datasource
                uid: clickhouse
              format: 1
              intervalMs: 1000
              maxDataPoints: 43200
              queryType: sql
              editorType: sql
              rawSql: |
                SELECT '${NS}' AS namespace, '${DEP_NO_B}' AS deployment, '' AS replicaset, toFloat64(1) AS value
              refId: A
          - refId: R
            datasourceUid: __expr__
            model:
              type: reduce
              expression: A
              reducer: last
              refId: R
          - refId: C
            datasourceUid: __expr__
            model:
              type: threshold
              expression: R
              conditions:
                - evaluator:
                    type: gt
                    params: [0]
              refId: C
        noDataState: OK
        execErrState: Error
        for: 0s
        labels:
          severity: critical
        annotations:
${summary_line}
EOF
}

# Executes each semicolon-terminated statement from a ClickHouse SQL file,
# stripping full-line "--" comments.
run_sql_file() {
  sql_file="$1"
  [ -f "$sql_file" ] || fail "SQL file not found: $sql_file"
  stmt_dir="$WORKDIR/sql_stmts"
  rm -rf "$stmt_dir"
  mkdir -p "$stmt_dir"

  awk -v dir="$stmt_dir" '
    /^[[:space:]]*--/ { next }
    {
      sub(/\r$/, "")
      buf = (buf == "" ? $0 : buf "\n" $0)
      if ($0 ~ /;[[:space:]]*$/) {
        sub(/;[[:space:]]*$/, "", buf)
        if (buf ~ /[^[:space:]]/) {
          n++
          path = sprintf("%s/%03d.sql", dir, n)
          print buf > path
          close(path)
        }
        buf = ""
      }
    }
    END {
      if (buf ~ /[^[:space:]]/) {
        n++
        path = sprintf("%s/%03d.sql", dir, n)
        print buf > path
        close(path)
      }
    }
  ' "$sql_file"

  ran=0
  for f in "$stmt_dir"/*.sql; do
    [ -f "$f" ] || continue
    ch_query "$(cat "$f")"
    ran=$(( ran + 1 ))
  done
  [ "$ran" -gt 0 ] || fail "Executed 0 statements from $sql_file"
  log "Executed ${ran} statement(s) from ${sql_file}"
}

init_clickhouse_schema() {
  log "Creating otel source tables and loading repo SQL files..."
  ch_query "CREATE DATABASE IF NOT EXISTS otel"
  ch_query "CREATE DATABASE IF NOT EXISTS aether"
  # Minimal raw tables so the materialized views in 36-alert-metric-slices.sql load verbatim.
  ch_query "
    CREATE TABLE IF NOT EXISTS otel.otel_metrics_gauge (
      ServiceName LowCardinality(String),
      MetricName String,
      ResourceAttributes Map(LowCardinality(String), String),
      Attributes Map(LowCardinality(String), String),
      TimeUnix DateTime64(9),
      Value Float64
    ) ENGINE = MergeTree()
    ORDER BY (ServiceName, MetricName, TimeUnix)
  "
  ch_query "
    CREATE TABLE IF NOT EXISTS otel.otel_metrics_sum (
      ServiceName LowCardinality(String),
      MetricName String,
      Attributes Map(LowCardinality(String), String),
      TimeUnix DateTime64(9),
      Value Float64
    ) ENGINE = MergeTree()
    ORDER BY (ServiceName, MetricName, TimeUnix)
  "
  run_sql_file "$SLICE_SQL_FILE"
  run_sql_file "$CONTRACT_SQL_FILE"
  ch_query "DROP TABLE IF EXISTS aether.alert_metrics_gauge_next"
  ch_query "CREATE TABLE aether.alert_metrics_gauge_next AS aether.alert_metrics_gauge"
}

seed_phase() {
  phase="$1"
  case "$phase" in
    alert) zero_spec=1 ;;
    zero)  zero_spec=0 ;;
    *)     fail "Unknown fixture phase: $phase" ;;
  esac

  ch_query "TRUNCATE TABLE aether.alert_metrics_gauge_next"
  ch_query "
    INSERT INTO aether.alert_metrics_gauge_next
      (ServiceName, MetricName, ResourceAttributes, Attributes, TimeUnix, Value)
    VALUES
      ('kube-state-metrics','kube_namespace_labels',map(),map('namespace','${NS}','label_aether_shdr_ch_tier','platform','label_aether_shdr_ch_owner','aether','label_aether_shdr_ch_backup','none','label_aether_shdr_ch_criticality','high','label_aether_shdr_ch_exposure','internal'),now64(9) - INTERVAL 10 SECOND,1),
      ('kube-state-metrics','kube_deployment_spec_replicas',map(),map('namespace','${NS}','deployment','${DEP_ZERO}'),now64(9) - INTERVAL 10 SECOND,${zero_spec}),
      ('kube-state-metrics','kube_deployment_status_replicas_ready',map(),map('namespace','${NS}','deployment','${DEP_ZERO}'),now64(9) - INTERVAL 10 SECOND,0),
      ('kube-state-metrics','kube_replicaset_spec_replicas',map(),map('namespace','${NS}','replicaset','${RS_ZERO}'),now64(9) - INTERVAL 10 SECOND,${zero_spec}),
      ('kube-state-metrics','kube_replicaset_status_ready_replicas',map(),map('namespace','${NS}','replicaset','${RS_ZERO}'),now64(9) - INTERVAL 10 SECOND,0),
      ('kube-state-metrics','kube_replicaset_owner',map(),map('namespace','${NS}','replicaset','${RS_ZERO}','owner_kind','none'),now64(9) - INTERVAL 10 SECOND,1),
      ('kube-state-metrics','kube_deployment_spec_replicas',map(),map('namespace','${NS}','deployment','${DEP_EQUAL}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_deployment_status_replicas_ready',map(),map('namespace','${NS}','deployment','${DEP_EQUAL}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_deployment_spec_replicas',map(),map('namespace','${NS}','deployment','${DEP_SURPLUS}'),now64(9) - INTERVAL 10 SECOND,1),
      ('kube-state-metrics','kube_deployment_status_replicas_ready',map(),map('namespace','${NS}','deployment','${DEP_SURPLUS}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_replicaset_spec_replicas',map(),map('namespace','${NS}','replicaset','${RS_EQUAL}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_replicaset_status_ready_replicas',map(),map('namespace','${NS}','replicaset','${RS_EQUAL}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_replicaset_owner',map(),map('namespace','${NS}','replicaset','${RS_EQUAL}','owner_kind','none'),now64(9) - INTERVAL 10 SECOND,1),
      ('kube-state-metrics','kube_replicaset_spec_replicas',map(),map('namespace','${NS}','replicaset','${RS_SURPLUS}'),now64(9) - INTERVAL 10 SECOND,1),
      ('kube-state-metrics','kube_replicaset_status_ready_replicas',map(),map('namespace','${NS}','replicaset','${RS_SURPLUS}'),now64(9) - INTERVAL 10 SECOND,2),
      ('kube-state-metrics','kube_replicaset_owner',map(),map('namespace','${NS}','replicaset','${RS_SURPLUS}','owner_kind','none'),now64(9) - INTERVAL 10 SECOND,1)
  "
  ch_query "EXCHANGE TABLES aether.alert_metrics_gauge AND aether.alert_metrics_gauge_next"
  log "Seeded phase '${phase}' (zero_spec=${zero_spec})"
}

# Prints "<state>\t<value>\t<summary>\t<sorted_labels>" for the single matching
# workload alert instance, or "NoInstance" / "DUPLICATE(n)" / "MISSING_RULE".
get_workload_instance() {
  rule_name="$1"
  ns="$2"
  dep="$3"
  rs="$4"
  awk -F'\t' -v want_rule="$rule_name" -v want_ns="$ns" -v want_dep="$dep" -v want_rs="$rs" '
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
      count = 0
      for (k in kv) {
        if (index(k, rprefix ".alerts[") != 1) continue
        if (substr(k, length(rprefix) + 1) !~ /^\.alerts\[[0-9]+\]\.state$/) continue
        ap = k
        sub(/\.state$/, "", ap)
        got_ns = ((ap ".labels.namespace") in kv) ? kv[ap ".labels.namespace"] : ""
        got_dep = ((ap ".labels.deployment") in kv) ? kv[ap ".labels.deployment"] : ""
        got_rs = ((ap ".labels.replicaset") in kv) ? kv[ap ".labels.replicaset"] : ""
        if (got_ns == want_ns && got_dep == want_dep && got_rs == want_rs) {
          count++
          hit = ap
        }
      }
      if (count == 0) {
        print "NoInstance"
        exit 0
      }
      if (count > 1) {
        print "DUPLICATE(" count ")"
        exit 0
      }
      # Build sorted label string without relying on gawk asort().
      lprefix = hit ".labels."
      n = 0
      for (k in kv) {
        if (index(k, lprefix) == 1) {
          lk = substr(k, length(lprefix) + 1)
          n++
          items[n] = lk "=" kv[k]
        }
      }
      for (i = 1; i <= n; i++) {
        for (j = i + 1; j <= n; j++) {
          if (items[j] < items[i]) {
            tmp = items[i]; items[i] = items[j]; items[j] = tmp
          }
        }
      }
      labels_str = ""
      for (i = 1; i <= n; i++) {
        labels_str = (labels_str == "" ? items[i] : labels_str "," items[i])
      }
      obs_state = ((hit ".state") in kv) ? kv[hit ".state"] : ""
      obs_val = ((hit ".value") in kv) ? kv[hit ".value"] : ""
      obs_summary = ((hit ".annotations.summary") in kv) ? kv[hit ".annotations.summary"] : ""
      printf "%s\t%s\t%s\t%s\n", obs_state, obs_val, obs_summary, labels_str
    }
  ' "$WORKDIR/last_rules.tsv"
}

# Evaluates the unchanged rule SQL directly against ClickHouse and prints the
# observed value for (ns, dep, rs), or "NO_ROW".
ch_eval_value() {
  ns="$1"
  dep="$2"
  rs="$3"
  ch_query "${RULE_SQL}
FORMAT TabSeparated" | awk -F'\t' -v want_ns="$ns" -v want_dep="$dep" -v want_rs="$rs" '
    $1 == want_ns && $2 == want_dep && $3 == want_rs {
      count++
      val = $7
    }
    END {
      if (count == 1) print val
      else if (count > 1) print "DUPLICATE(" count ")"
      else print "NO_ROW"
    }
  '
}

num_eq() {
  awk -v got="$1" -v want="$2" '
    BEGIN {
      if (got !~ /^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$/) exit 1
      d = (got + 0) - (want + 0)
      if (d < 0) d = -d
      exit (d < 1e-9 ? 0 : 1)
    }
  '
}

assert_no_template_garbage() {
  label="$1"
  summary="$2"
  case "$summary" in
    *"{{"*|*"}}"*|*"<no value>"*|*"error executing template"*|*"template:"*)
      fail "[${label}] invalid rendered summary: ${summary}"
      ;;
  esac
}

# assert_workload STEP RULE NS DEP RS WANT_STATE WANT_VALUE WANT_SUMMARY [EXPECTED_LABELS]
assert_workload() {
  step="$1"
  rule_name="$2"
  ns="$3"
  dep="$4"
  rs="$5"
  want_state="$6"
  want_value="$7"
  want_summary="$8"
  want_labels="${9:-}"

  wl="${dep}${rs}"
  rec="$(get_workload_instance "$rule_name" "$ns" "$dep" "$rs")"
  case "$rec" in
    MISSING_RULE|NoInstance|DUPLICATE*)
      fail "[${step}] ${ns}/${wl}: expected state='${want_state}' value='${want_value}' summary='${want_summary}', observed='${rec}'"
      ;;
  esac

  obs_state="$(printf '%s' "$rec" | cut -f1)"
  obs_val="$(printf '%s' "$rec" | cut -f2)"
  obs_summary="$(printf '%s' "$rec" | cut -f3)"
  obs_labels="$(printf '%s' "$rec" | cut -f4)"

  if [ "$obs_state" != "$want_state" ]; then
    fail "[${step}] ${ns}/${wl}: expected state='${want_state}', observed state='${obs_state}' value='${obs_val}' summary='${obs_summary}' labels='${obs_labels}'"
  fi

  if [ -n "$want_labels" ] && [ "$obs_labels" != "$want_labels" ]; then
    fail "[${step}] ${ns}/${wl}: labels changed from '${want_labels}' to '${obs_labels}'"
  fi

  val_source="rules_api"
  if [ -z "$obs_val" ]; then
    obs_val="$(ch_eval_value "$ns" "$dep" "$rs")"
    val_source="clickhouse_sql"
  fi
  if ! num_eq "$obs_val" "$want_value"; then
    fail "[${step}] ${ns}/${wl}: expected value='${want_value}', observed value='${obs_val}' (source=${val_source})"
  fi

  assert_no_template_garbage "${step} ${ns}/${wl}" "$obs_summary"
  if [ "$obs_summary" != "$want_summary" ]; then
    fail "[${step}] ${ns}/${wl}: expected summary='${want_summary}', observed summary='${obs_summary}'"
  fi

  log "PASS [${step}] ${ns}/${wl} state='${obs_state}' value='${obs_val}' (source=${val_source}) summary='${obs_summary}'"
  LAST_LABELS="$obs_labels"
}

check_logs_clean() {
  if grep 'logger=provisioning.alerting' "$WORKDIR/grafana.log" | grep -q 'level=error'; then
    fail "Grafana logged an alert provisioning error."
  fi
  if grep -E 'error executing template|failed to expand template' "$WORKDIR/grafana.log" >/dev/null 2>&1; then
    fail "Grafana logged an alert template error."
  fi
}

main() {
  [ -f "$RULE_FILE" ] || fail "Rule file not found: $RULE_FILE"
  RULE_SQL="$(extract_rule_sql "$RULE_FILE" "$RULE_UID")" \
    || fail "Could not extract rawSql for '${RULE_UID}' from ${RULE_FILE}"

  prepare_grafana_check
  write_rule_files
  wait_for_clickhouse
  init_clickhouse_schema
  seed_phase alert
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  start_grafana

  # Poll until the real rule is visible in the provisioning API.
  prov_deadline=$(( $(date +%s) + 60 ))
  until http_get "${GRAFANA_URL}/api/v1/provisioning/alert-rules/${RULE_UID}" > "$WORKDIR/prov_rule.json" 2>/dev/null; do
    [ "$(date +%s)" -lt "$prov_deadline" ] || fail "Grafana did not provision rule uid '${RULE_UID}' within 60s."
    sleep 2
  done
  prov_missing="$(json_flatten < "$WORKDIR/prov_rule.json" \
    | awk -F'\t' '$1 == "missingSeriesEvalsToResolve" { v = $2 } END { print (v == "" ? "absent" : v) }')"
  log "Provisioned rule uid='${RULE_UID}' missingSeriesEvalsToResolve=${prov_missing}"

  # Wait past missing-series count: max(configured, 5) + 2 distinct evaluations.
  min_evals=7
  case "$prov_missing" in
    [0-9]*)
      if [ "$prov_missing" -gt 5 ]; then
        min_evals=$(( prov_missing + 2 ))
      fi
      ;;
  esac

  # Phase 1: desired=1/ready=0 reaches Alerting with value 1.
  wait_for_rule_tick "$RULE_NAME" "" "$PHASE_ISO"
  assert_workload "p1-dep-alert" "$RULE_NAME" "$NS" "$DEP_ZERO" "" "Alerting" "1" "Workload ${NS}/${DEP_ZERO} is not ready"
  dep_zero_labels="$LAST_LABELS"
  assert_workload "p1-rs-alert" "$RULE_NAME" "$NS" "" "$RS_ZERO" "Alerting" "1" "Workload ${NS}/${RS_ZERO} is not ready"
  rs_zero_labels="$LAST_LABELS"

  # Phase 2: scale desired to 0 and hold past min_evals evaluations.
  # Check desired-0 before equal/surplus so a run against the old WHERE value > 0
  # rule fails directly on the desired-0 assertion.
  seed_phase zero
  PHASE_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  prev_eval=""
  eval_count=0
  while [ "$eval_count" -lt "$min_evals" ]; do
    if [ "$eval_count" -eq 4 ]; then
      # Refresh timestamps midway so samples remain strictly inside 5 minutes.
      seed_phase zero
    fi
    wait_for_rule_tick "$RULE_NAME" "$prev_eval" "$PHASE_ISO"
    prev_eval="$LAST_EVAL_TS"
    eval_count=$(( eval_count + 1 ))
    log "Phase 2 evaluation ${eval_count}/${min_evals} completed (lastEvaluation=${prev_eval})"
  done

  assert_workload "p2-dep-zero" "$RULE_NAME" "$NS" "$DEP_ZERO" "" "Normal" "-2" "Scaled to 0, not recovered: ${NS}/${DEP_ZERO}" "$dep_zero_labels"
  assert_workload "p2-rs-zero" "$RULE_NAME" "$NS" "" "$RS_ZERO" "Normal" "-2" "Scaled to 0, not recovered: ${NS}/${RS_ZERO}" "$rs_zero_labels"
  assert_workload "p2-dep-equal" "$RULE_NAME" "$NS" "$DEP_EQUAL" "" "Normal" "0" "Workload ${NS}/${DEP_EQUAL} is not ready"
  assert_workload "p2-dep-surplus" "$RULE_NAME" "$NS" "$DEP_SURPLUS" "" "Normal" "0" "Workload ${NS}/${DEP_SURPLUS} is not ready"
  assert_workload "p2-rs-equal" "$RULE_NAME" "$NS" "" "$RS_EQUAL" "Normal" "0" "Workload ${NS}/${RS_EQUAL} is not ready"
  assert_workload "p2-rs-surplus" "$RULE_NAME" "$NS" "" "$RS_SURPLUS" "Normal" "0" "Workload ${NS}/${RS_SURPLUS} is not ready"

  # Check summary template with value B absent via the auxiliary refId-R rule.
  wait_for_rule_tick "$NO_B_NAME" "" "$PHASE_ISO"
  assert_workload "value-b-absent" "$NO_B_NAME" "$NS" "$DEP_NO_B" "" "Alerting" "1" "Workload ${NS}/${DEP_NO_B} is not ready"

  check_logs_clean
  log "All Grafana ${EXPECTED_GRAFANA_VERSION} workload-ready checks passed."
}

main "$@"
