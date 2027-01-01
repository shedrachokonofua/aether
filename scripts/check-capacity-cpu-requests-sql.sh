#!/bin/sh
# Runs the capacity-amd64-cpu-requests rawSql unchanged in clickhouse local on
# a 6-column aether.alert_metrics_gauge fixture matching
# clickhouse/36-alert-metric-slices.sql. Proves CI job pod exclusion for app
# and dominant init requests, retention of runner managers, buildkitd, and
# runner-prefixed pods outside gitlab-runner, non-CI >85% behavior, phase and
# window gating, per-container argMax, and an unfiltered control derived from
# the same query without a second maintained SQL copy. POSIX sh + yq + clickhouse.
set -eu

RULE_FILE="${RULE_FILE:-tofu/k8s-platform/grafana_assets/alerting/rules/capacity.yml}"
RULE='.groups[].rules[] | select(.uid == "capacity-amd64-cpu-requests")'
PREDICATE="AND NOT (Attributes['namespace'] = 'gitlab-runner' AND startsWith(Attributes['pod'], 'runner-'))"

SQL="$(yq -r "$RULE | .data[] | select(.refId == \"A\") | .model.rawSql" "$RULE_FILE")"
test -n "$SQL" && test "$SQL" != "null" || {
  echo "FAIL: capacity-amd64-cpu-requests refId A rawSql missing" >&2
  exit 1
}

# Grafana file provisioning expands dollar signs and grafana.tf rewrites
# __FLEET_SQL__. Without either, the provisioned SQL is the SQL tested here.
case "$SQL" in
  *'$'* | *__FLEET_SQL__*)
    echo "FAIL: provisioning would change capacity-amd64-cpu-requests SQL" >&2
    exit 1
    ;;
esac

policy="$(yq -r "$RULE | [.for, .noDataState, .execErrState, (.missingSeriesEvalsToResolve | tostring), .condition, .labels.severity, (.data[] | select(.refId == \"C\") | .model.conditions[0].evaluator | .type + \" \" + (.params[0] | tostring))] | join(\",\")" "$RULE_FILE")"
test "$policy" = "30m,OK,Error,5,C,warning,gt 85" || {
  echo "FAIL: alert policy changed: $policy" >&2
  exit 1
}

summary="$(yq -r "$RULE | .annotations.summary" "$RULE_FILE")"
case "$summary" in
  *'{{ $labels.node }}'*) ;;
  *)
    echo "FAIL: summary missing node label: $summary" >&2
    exit 1
    ;;
esac

# Derive the unfiltered control mechanically from the checked-in SQL so there
# is no second maintained copy of the query. Require exactly one standalone
# predicate line so accidental duplicates or compound lines fail loudly.
pred_count="$(printf '%s\n' "$SQL" | awk -v pred="$PREDICATE" '
  {
    line = $0
    gsub(/^[ \t]+|[ \t]+$/, "", line)
    if (line == pred) count++
  }
  END { print count + 0 }
')"
if [ "$pred_count" -ne 1 ]; then
  echo "FAIL: expected exactly 1 standalone exclusion predicate line in rawSql, found $pred_count" >&2
  exit 1
fi

CONTROL_SQL="$(printf '%s\n' "$SQL" | awk -v pred="$PREDICATE" '
  {
    line = $0
    gsub(/^[ \t]+|[ \t]+$/, "", line)
    if (line == pred) next
    print
  }
')"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# alloc <node> <resource> <value> [age minutes]
alloc() {
  printf "INSERT INTO aether.alert_metrics_gauge VALUES ('kube-state-metrics', 'kube_node_status_allocatable', map(), map('node', '%s', 'resource', '%s'), now() - INTERVAL %s MINUTE, %s);\n" \
    "$1" "$2" "${4:-1}" "$3"
}

# cluster: all four eligible amd64 nodes with 10 allocatable CPU cores each
# (1 core = 10%) and 32 GiB memory.
cluster() {
  for node in talos-neo talos-smith talos-trinity talos-niobe; do
    alloc "$node" cpu 10
    alloc "$node" memory 34359738368
  done
}

# phase <uid> <namespace> <pod> <phase> <value> [age seconds]
phase() {
  printf "INSERT INTO aether.alert_metrics_gauge VALUES ('kube-state-metrics', 'kube_pod_status_phase', map(), map('uid', '%s', 'namespace', '%s', 'pod', '%s', 'phase', '%s'), now() - INTERVAL %s SECOND, %s);\n" \
    "$1" "$2" "$3" "$4" "${6:-30}" "$5"
}

# req <kind:app|init> <node> <uid> <namespace> <pod> <container> <value> <resource> [age seconds]
req() {
  if [ "$1" = "app" ]; then
    metric="kube_pod_container_resource_requests"
  else
    metric="kube_pod_init_container_resource_requests"
  fi
  printf "INSERT INTO aether.alert_metrics_gauge VALUES ('kube-state-metrics', '%s', map(), map('node', '%s', 'uid', '%s', 'namespace', '%s', 'pod', '%s', 'container', '%s', 'resource', '%s'), now() - INTERVAL %s SECOND, %s);\n" \
    "$metric" "$2" "$3" "$4" "$5" "$6" "$8" "${9:-30}" "$7"
}

# req_no_pod_attrs <node> <uid> <container> <resource> <value> [age seconds]
req_no_pod_attrs() {
  printf "INSERT INTO aether.alert_metrics_gauge VALUES ('kube-state-metrics', 'kube_pod_container_resource_requests', map(), map('node', '%s', 'uid', '%s', 'container', '%s', 'resource', '%s'), now() - INTERVAL %s SECOND, %s);\n" \
    "$1" "$2" "$3" "$4" "${6:-30}" "$5"
}

CASES="$WORK/cases.sql"
cat >"$CASES" <<'SQL'
CREATE DATABASE aether;
CREATE TABLE aether.alert_metrics_gauge (
  ServiceName LowCardinality(String),
  MetricName LowCardinality(String),
  ResourceAttributes Map(LowCardinality(String), String),
  Attributes Map(LowCardinality(String), String),
  TimeUnix DateTime64(9),
  Value Float64
) ENGINE = Memory;
SQL

# run_query <label> <expected node=val,...> <fixture file> <query>
run_query() {
  {
    echo 'TRUNCATE TABLE aether.alert_metrics_gauge;'
    cat "$3"
    printf "SELECT '@%s|%s';\n" "$1" "$2"
    printf '%s;\n' "$4"
  } >>"$CASES"
}

# expect_both <name> <filtered expected> <control expected> <fixture file>
expect_both() {
  run_query "$1 [filtered]" "$2" "$4" "$SQL"
  run_query "$1 [control]" "$3" "$4" "$CONTROL_SQL"
}

# 1. CI app request in gitlab-runner/runner-* crosses 85% unfiltered, drops below 85% filtered.
{
  cluster
  phase u-app apps web-1 Running 1
  req app talos-neo u-app apps web-1 app 7 cpu
  phase u-ci-app gitlab-runner runner-job-1 Running 1
  req app talos-neo u-ci-app gitlab-runner runner-job-1 build 2 cpu
} >"$WORK/ci-app.sql"
expect_both "CI app request excluded" \
  "talos-neo=70,talos-niobe=0,talos-smith=0,talos-trinity=0" \
  "talos-neo=90,talos-niobe=0,talos-smith=0,talos-trinity=0" \
  "$WORK/ci-app.sql"

# 2. Dominant CI init request in gitlab-runner/runner-* crosses 85% unfiltered, drops below 85% filtered.
{
  cluster
  phase u-base apps web-1 Running 1
  req app talos-neo u-base apps web-1 app 1 cpu
  phase u-ci-init1 gitlab-runner runner-init-1 Pending 1
  req app talos-neo u-ci-init1 gitlab-runner runner-init-1 build 1 cpu
  req init talos-neo u-ci-init1 gitlab-runner runner-init-1 setup 9 cpu
  phase u-ci-init2 gitlab-runner runner-init-2 Running 1
  req app talos-smith u-ci-init2 gitlab-runner runner-init-2 build 2 cpu
  req init talos-smith u-ci-init2 gitlab-runner runner-init-2 setup 8.6 cpu
} >"$WORK/ci-init.sql"
expect_both "dominant CI init request excluded" \
  "talos-neo=10,talos-niobe=0,talos-smith=0,talos-trinity=0" \
  "talos-neo=100,talos-niobe=0,talos-smith=86,talos-trinity=0" \
  "$WORK/ci-init.sql"

# 3. Runner managers, buildkitd, and runner-* outside gitlab-runner retain their requests.
{
  cluster
  phase u-mgr-k8s gitlab-runner gitlab-runner-k8s-7689967b48-2hszh Running 1
  req app talos-neo u-mgr-k8s gitlab-runner gitlab-runner-k8s-7689967b48-2hszh manager 2 cpu
  phase u-ci-skip gitlab-runner runner-ignored Running 1
  req app talos-neo u-ci-skip gitlab-runner runner-ignored build 3 cpu
  phase u-bk gitlab-runner buildkitd-0 Running 1
  req app talos-smith u-bk gitlab-runner buildkitd-0 buildkitd 3 cpu
  req init talos-smith u-bk gitlab-runner buildkitd-0 init-perms 4 cpu
  phase u-other-ns apps runner-job-1 Running 1
  req app talos-trinity u-other-ns apps runner-job-1 worker 2.5 cpu
  phase u-mgr gitlab-runner gitlab-runner-manager Running 1
  req app talos-niobe u-mgr gitlab-runner gitlab-runner-manager manager 1 cpu
  req init talos-niobe u-mgr gitlab-runner gitlab-runner-manager init-cfg 2 cpu
  phase u-other-init apps runner-init-job Running 1
  req app talos-niobe u-other-init apps runner-init-job worker 0.5 cpu
  req init talos-niobe u-other-init apps runner-init-job init-setup 1.5 cpu
} >"$WORK/retained.sql"
expect_both "runner managers, buildkitd, and non-gitlab-runner runner-* retained" \
  "talos-neo=20,talos-niobe=35,talos-smith=40,talos-trinity=25" \
  "talos-neo=50,talos-niobe=35,talos-smith=40,talos-trinity=25" \
  "$WORK/retained.sql"

# 4. Non-CI load above 85% stays above 85% (and exact 85 stays at 85).
{
  cluster
  phase u-neo apps api-0 Running 1
  req app talos-neo u-neo apps api-0 c1 4 cpu
  req app talos-neo u-neo apps api-0 c2 5 cpu
  phase u-sm1 apps worker-1 Running 1
  req app talos-smith u-sm1 apps worker-1 c1 5 cpu
  phase u-sm2 apps worker-2 Pending 1
  req app talos-smith u-sm2 apps worker-2 c1 3.6 cpu
  phase u-tr apps migrate-0 Running 1
  req app talos-trinity u-tr apps migrate-0 app 2 cpu
  req init talos-trinity u-tr apps migrate-0 init 9 cpu
  phase u-ni apps exact-85 Running 1
  req app talos-niobe u-ni apps exact-85 app 8.5 cpu
} >"$WORK/non-ci-high.sql"
expect_both "non-CI load above 85% remains above 85%" \
  "talos-neo=90,talos-niobe=85,talos-smith=86,talos-trinity=90" \
  "talos-neo=90,talos-niobe=85,talos-smith=86,talos-trinity=90" \
  "$WORK/non-ci-high.sql"

# 5. Accounting semantics: active Running/Pending gating, 5m window, per-container argMax,
#    per-pod greatest(app, init), resource=cpu, node filter, and missing namespace/pod keys.
{
  cluster
  # talos-neo: latest c1=1 (not stale 8), c2=2 -> sum(app)=3 >= init=2 -> 3.
  phase u-neo-ok apps multi-0 Running 1 30
  req app talos-neo u-neo-ok apps multi-0 c1 8 cpu 240
  req app talos-neo u-neo-ok apps multi-0 c1 1 cpu 30
  req app talos-neo u-neo-ok apps multi-0 c2 2 cpu 30
  req init talos-neo u-neo-ok apps multi-0 init0 2 cpu 30
  # Pending pod with fresh request counts (+1 -> 4).
  phase u-neo-pend apps pend-0 Pending 1 30
  req app talos-neo u-neo-pend apps pend-0 app 1 cpu 30
  # Succeeded pod does not count.
  phase u-neo-done apps done-0 Succeeded 1 30
  req app talos-neo u-neo-done apps done-0 app 5 cpu 30
  # Pod that transitioned Running=1 -> Running=0 does not count.
  phase u-neo-stopped apps stopped-0 Running 1 240
  phase u-neo-stopped apps stopped-0 Running 0 30
  req app talos-neo u-neo-stopped apps stopped-0 app 5 cpu 30
  # Stale request (>5m) for active pod does not count.
  phase u-neo-stale apps stale-0 Running 1 30
  req app talos-neo u-neo-stale apps stale-0 app 5 cpu 360

  # talos-smith: memory and other node ignored; greatest(sum(app)=3, max(init)=4) = 4.
  phase u-sm-mem apps mem-0 Running 1 30
  req app talos-smith u-sm-mem apps mem-0 app 9 memory 30
  phase u-other apps cp-0 Running 1 30
  req app talos-other u-other apps cp-0 app 9 cpu 30
  phase u-sm-init apps initdom-0 Running 1 30
  req app talos-smith u-sm-init apps initdom-0 c1 1.5 cpu 30
  req app talos-smith u-sm-init apps initdom-0 c2 1.5 cpu 30
  req init talos-smith u-sm-init apps initdom-0 i1 2 cpu 30
  req init talos-smith u-sm-init apps initdom-0 i2 4 cpu 30

  # talos-trinity: missing namespace/pod attributes evaluate to empty string and are kept (+2).
  phase u-tr-bare "" "" Running 1 30
  req_no_pod_attrs talos-trinity u-tr-bare app cpu 2 30
  # Excluded CI pod with stale+fresh rows contributes 0.
  phase u-tr-ci gitlab-runner runner-x Running 1 30
  req app talos-trinity u-tr-ci gitlab-runner runner-x build 7 cpu 30

  # talos-niobe: fresh allocatable=10 supersedes stale allocatable=2 (6m old).
  alloc talos-niobe cpu 2 6
  phase u-ni-ok apps small-0 Running 1 30
  req app talos-niobe u-ni-ok apps small-0 app 1 cpu 30
} >"$WORK/semantics.sql"
run_query "active phase, 5m window, argMax, greatest(app, init), and missing labels" \
  "talos-neo=40,talos-niobe=10,talos-smith=40,talos-trinity=20" \
  "$WORK/semantics.sql" \
  "$SQL"

# 6. Stale allocatable omits that node while idle fresh nodes still return 0.
{
  for node in talos-neo talos-smith talos-trinity; do
    alloc "$node" cpu 10
    alloc "$node" memory 34359738368
  done
  alloc talos-niobe cpu 10 6
  alloc talos-niobe memory 34359738368 6
  phase u-neo-only apps api-0 Running 1
  req app talos-neo u-neo-only apps api-0 app 5 cpu
} >"$WORK/stale-alloc.sql"
run_query "stale allocatable omitted and idle nodes report 0" \
  "talos-neo=50,talos-smith=0,talos-trinity=0" \
  "$WORK/stale-alloc.sql" \
  "$SQL"

clickhouse local --multiquery --output-format TSVRaw <"$CASES" >"$WORK/out"

# Verify exact node set and numeric Float64 percentages (within 1e-9) for every case.
awk -F'\t' '
  function sort_and_join(arr, n,    i, j, tmp, out) {
    for (i = 1; i <= n; i++) {
      for (j = i + 1; j <= n; j++) {
        if (arr[i] > arr[j]) { tmp = arr[i]; arr[i] = arr[j]; arr[j] = tmp }
      }
    }
    out = ""
    for (i = 1; i <= n; i++) {
      out = (out == "" ? arr[i] : out "," arr[i])
    }
    return out
  }
  function check(    n_want, want_parts, i, eq_pos, k, v, want_map, n_keys, keys, seen, ok, got_fmt, want_fmt) {
    if (name == "") return
    delete want_map
    delete seen
    n_want = split(want, want_parts, ",")
    if (want == "") n_want = 0
    for (i = 1; i <= n_want; i++) {
      eq_pos = index(want_parts[i], "=")
      k = substr(want_parts[i], 1, eq_pos - 1)
      v = substr(want_parts[i], eq_pos + 1)
      want_map[k] = v + 0
    }
    ok = (bad == 0 && n_rows == n_want)
    for (i = 1; i <= n_rows; i++) {
      k = row_k[i]
      v = row_v[i]
      if (!(k in want_map)) { ok = 0; continue }
      if (k in seen) { ok = 0; continue }
      seen[k] = 1
      if (v !~ /^-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/) { ok = 0; continue }
      diff = (v + 0) - want_map[k]
      if (diff < 0) diff = -diff
      if (diff > 1e-9) ok = 0
    }
    n_keys = 0
    for (i = 1; i <= n_rows; i++) {
      keys[++n_keys] = row_k[i] "=" row_v[i]
    }
    got_fmt = sort_and_join(keys, n_keys)
    want_fmt = want
    if (ok) {
      print "ok   " name ": " got_fmt
    } else {
      print "FAIL " name ": expected " want_fmt ", got " (got_fmt == "" ? "no row" : got_fmt)
      failed++
    }
  }
  /^@/ {
    check()
    sep = index($0, "|")
    name = substr($0, 2, sep - 2)
    want = substr($0, sep + 1)
    delete row_k
    delete row_v
    n_rows = 0
    bad = 0
    total++
    next
  }
  {
    if (NF != 2) { bad = 1; n_rows++; row_k[n_rows] = $0; row_v[n_rows] = ""; next }
    n_rows++
    row_k[n_rows] = $1
    row_v[n_rows] = $2
  }
  END {
    check()
    print total + 0 " cases, " failed + 0 " failed"
    exit (failed || !total)
  }
' "$WORK/out"
