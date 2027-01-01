#!/bin/sh
# Runs the capacity-amd64-large-slot rawSql unchanged in clickhouse local on
# pod request snapshot Bodies shaped like transform/pod_requests output
# (tofu/k8s-platform/otel_collector.tf). POSIX sh + yq + clickhouse.
set -eu

RULE_FILE="tofu/k8s-platform/grafana_assets/alerting/rules/capacity.yml"
RULE='.groups[].rules[] | select(.uid == "capacity-amd64-large-slot")'

SQL="$(yq -r "$RULE | .data[] | select(.refId == \"A\") | .model.rawSql" "$RULE_FILE")"
test -n "$SQL" && test "$SQL" != "null"

# Grafana file provisioning expands dollar signs and grafana.tf rewrites
# __FLEET_SQL__. Without either, the provisioned SQL is the SQL tested here.
case "$SQL" in
  *'$'* | *__FLEET_SQL__*)
    echo "FAIL: provisioning would change this SQL" >&2
    exit 1
    ;;
esac

policy="$(yq -r "$RULE | [.for, .noDataState, .execErrState, (.data[] | select(.refId == \"C\") | .model.conditions[0].evaluator | .type + \" \" + (.params[0] | tostring))] | join(\",\")" "$RULE_FILE")"
test "$policy" = "15m,OK,Error,lt 1" || {
  echo "FAIL: alert policy changed: $policy" >&2
  exit 1
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

GI=1073741824
ALLOC_MILLI=64000
ALLOC_BYTES=$((128 * GI))
# Largest observed CI job plus its helper, independent of the rule SQL.
SLOT_MILLI=4100
SLOT_BYTES=15166603264

# row <age seconds> <body> [schema]
row() {
  printf "INSERT INTO otel.otel_logs VALUES (now() - INTERVAL %s SECOND, 'k8s-pod-requests', '%s', map('log.source', 'k8s_pod_requests'), map('k8s.resource.name', 'pods', 'aether.pod_requests.schema', '%s'));\n" \
    "$1" "$2" "${3:-1}"
}

# body <uid> <node> <fields> [namespace] [name] [phase]
body() {
  printf '{"metadata.uid":"%s","metadata.namespace":"%s","metadata.name":"%s","spec.nodeName":"%s","status.phase":"%s"%s}' \
    "$1" "${4:-default}" "${5:-$1}" "$2" "${6:-Running}" "${3:+,$3}"
}

# app <index> <cpu> <memory>, init <index> <cpu> <memory> [Always]
app() {
  printf '"spec.containers.%s.name":"app%s","spec.containers.%s.resources.requests.cpu":"%s","spec.containers.%s.resources.requests.memory":"%s"' \
    "$1" "$1" "$1" "$2" "$1" "$3"
}
init() {
  printf '"spec.initContainers.%s.name":"init%s","spec.initContainers.%s.resources.requests.cpu":"%s","spec.initContainers.%s.resources.requests.memory":"%s"' \
    "$1" "$1" "$1" "$2" "$1" "$3"
  [ -z "${4:-}" ] || printf ',"spec.initContainers.%s.restartPolicy":"%s"' "$1" "$4"
}

# pod <fields>: one fresh pod on the node under test.
pod() {
  row 5 "$(body case talos-niobe "$1")"
}

# alloc <node> <resource> <value> [age minutes]
alloc() {
  printf "INSERT INTO aether.alert_metrics_gauge VALUES ('kube_node_status_allocatable', map('node', '%s', 'resource', '%s'), now() - INTERVAL %s MINUTE, %s);\n" \
    "$1" "$2" "${4:-1}" "$3"
}

# cluster: three full nodes, and an empty talos-niobe with room to balance.
cluster() {
  for node in talos-neo talos-smith talos-trinity; do
    alloc "$node" cpu 16
    alloc "$node" memory $((32 * GI))
    row 5 "$(body "full-$node" "$node" "$(app 0 16 32Gi)")"
  done
  alloc talos-niobe cpu $((ALLOC_MILLI / 1000))
  alloc talos-niobe memory "$ALLOC_BYTES"
}

# filler <cpu millicores> <bytes>: leaves exactly 4.1 CPU and 14.125 GiB free on
# talos-niobe beside pods that cost this much.
filler() {
  row 5 "$(body filler talos-niobe "$(app 0 "$((ALLOC_MILLI - SLOT_MILLI - $1))m" "$((ALLOC_BYTES - SLOT_BYTES - $2))")")"
}

# All cases run in one clickhouse local process. Each case empties the tables,
# inserts its rows and prints a "@name|expected" line before the rule result.
CASES="$WORK/cases.sql"
cat >"$CASES" <<'SQL'
CREATE DATABASE otel;
CREATE DATABASE aether;
CREATE TABLE otel.otel_logs (
  Timestamp DateTime64(9),
  ServiceName LowCardinality(String),
  Body String,
  ResourceAttributes Map(LowCardinality(String), String),
  LogAttributes Map(LowCardinality(String), String)
) ENGINE = Memory;
CREATE TABLE aether.alert_metrics_gauge (
  MetricName LowCardinality(String),
  Attributes Map(LowCardinality(String), String),
  TimeUnix DateTime64(9),
  Value Float64
) ENGINE = Memory;
SQL

# expect <name> <value or empty> <fixture file>
expect() {
  {
    echo 'TRUNCATE TABLE otel.otel_logs;'
    echo 'TRUNCATE TABLE aether.alert_metrics_gauge;'
    cat "$3"
    printf "SELECT '@%s|%s';\n" "$1" "$2"
    printf '%s;\n' "$SQL"
  } >>"$CASES"
}

# costs <name> <cpu millicores> <bytes> <rows>: the rows on talos-niobe cost
# exactly this much. The filler leaves 4.1 CPU and 14.125 GiB free at that cost, so
# the slot exists. Growing the filler by one millicore or byte removes it.
costs() {
  for edge in "0 0 1" "1 0 0" "0 1 0"; do
    read -r more_cpu more_bytes slots <<EDGE
$edge
EDGE
    {
      cluster
      printf '%s\n' "$4"
      filler $(($2 - more_cpu)) $(($3 - more_bytes))
    } >"$WORK/case.sql"
    expect "$1 (filler +${more_cpu}m +${more_bytes}B)" "$slots" "$WORK/case.sql"
  done
}

# no_row <name> <rows> [sed script applied to the cluster]
no_row() {
  {
    cluster | sed "${3:-}"
    printf '%s\n' "$2"
  } >"$WORK/case.sql"
  expect "$1" "" "$WORK/case.sql"
}

overhead='"spec.overhead.cpu":"250m","spec.overhead.memory":"1400Mi"'
pod_level='"spec.resources.requests.cpu":"1","spec.resources.requests.memory":"2048Mi"'
MI=1048576

# Neo has enough CPU but no free memory. Niobe has enough memory but lacks 1m.
{
  cluster | sed '/full-talos-neo/d'
  row 5 "$(body cpu-only talos-neo "$(app 0 1 32Gi)")"
  filler -1 0
} >"$WORK/case.sql"
expect "CPU and memory on separate nodes cannot form a slot" 0 "$WORK/case.sql"

# Accounting
costs "pod level replaces containers, overhead once" 1250 $((3448 * MI)) \
  "$(pod "$pod_level,$overhead,$(app 0 500m 1Gi)")"
costs "pod-level cpu only" 1250 $((2424 * MI)) \
  "$(pod "\"spec.resources.requests.cpu\":\"1\",$overhead,$(app 0 2 1Gi)")"
costs "pod-level memory only" 2250 $((3448 * MI)) \
  "$(pod "\"spec.resources.requests.memory\":\"2048Mi\",$overhead,$(app 0 2 1Gi)")"
costs "app containers add up" 3000 $((3 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(app 1 2 2Gi)")"
costs "ordinary init peaks do not add up" 4000 $((4 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 0 4 1Gi),$(init 1 3 4Gi)")"
costs "sidecar before init overlaps it" 5000 $((5 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 0 2 2Gi Always),$(init 1 3 3Gi)")"
costs "sidecar after init does not overlap it" 3000 $((3 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 0 3 3Gi),$(init 1 2 2Gi Always)")"
costs "init order is numeric" 5000 $((5 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 10 3 3Gi),$(init 2 2 2Gi Always)")"
costs "no requests and explicit zero" 0 0 \
  "$(pod "\"spec.containers.0.name\":\"a\",\"spec.containers.0.resources.present\":true,$(app 1 0 0)")"

# Resize status
status() { # status <kind> <name> <fields without prefix>...
  kind="$1"
  name="$2"
  shift 2
  printf '"status.%s.0.name":"%s"' "$kind" "$name"
  for field in "$@"; do
    printf ',"status.%s.0.%s":"%s"' "$kind" "${field%=*}" "${field#*=}"
  done
}
infeasible='"status.conditions.0.type":"PodResizePending","status.conditions.0.reason":"Infeasible","status.conditions.0.status":"True"'
deferred='"status.conditions.0.type":"PodResizePending","status.conditions.0.reason":"Deferred"'
resized="$(status containerStatuses app0 resources.requests.cpu=3 resources.requests.memory=1Gi allocatedResources.cpu=2 allocatedResources.memory=4Gi)"
costs "resize takes the largest value" 3000 $((4 * GI)) \
  "$(pod "$(app 0 1 2Gi),$resized")"
costs "spec above status" 8000 $((8 * GI)) \
  "$(pod "$(app 0 8 8Gi),$resized,$deferred")"
costs "infeasible resize drops the spec" 3000 $((4 * GI)) \
  "$(pod "$(app 0 8 8Gi),$resized,$infeasible")"
empty='"status.containerStatuses.0.name":"app0","status.containerStatuses.0.resources.present":true'
allocated='"status.containerStatuses.0.allocatedResources.cpu":"3"'
costs "empty status resources uses allocated" 3000 $GI \
  "$(pod "$(app 0 1 1Gi),$empty,$allocated")"
costs "missing status resources uses spec only" 1000 $GI \
  "$(pod "$(app 0 1 1Gi),\"status.containerStatuses.0.name\":\"app0\",$allocated")"
costs "infeasible with empty status resources" 0 0 \
  "$(pod "$(app 0 8 8Gi),$empty,$infeasible")"
costs "infeasible with missing status resources" 8000 $((8 * GI)) \
  "$(pod "$(app 0 8 8Gi),\"status.containerStatuses.0.name\":\"app0\",$infeasible")"
costs "sidecar resize counts" 4000 $((4 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 0 1 1Gi Always),$(status initContainerStatuses init0 resources.requests.cpu=3 resources.requests.memory=3Gi)")"
costs "ordinary init ignores status" 2000 $((2 * GI)) \
  "$(pod "$(app 0 1 1Gi),$(init 0 2 2Gi),$(status initContainerStatuses init0 resources.requests.cpu=9 resources.requests.memory=9Gi)")"
costs "gate off ignores pod-level status" 1000 $((2048 * MI)) \
  "$(pod "$pod_level,$(app 0 1 1Gi),\"status.resources.requests.cpu\":\"9\",\"status.allocatedResources.memory\":\"9Gi\"")"
costs "claim statuses are ignored with the DRA gate off" 1000 $GI \
  "$(pod "$(app 0 1 1Gi),\"status.nodeAllocatableResourceClaimStatuses.0.resources.cpu\":\"4\",\"status.nodeAllocatableResourceClaimStatuses.0.resources.memory\":\"4Gi\"")"

# Units. CPU: 500m+1500m+0.5+2+1500000u+250000000n = 6.25 cores.
# Memory: 1Gi+1.5Gi+512Ki+1k+1M+1G+1e3+2E3+1500m(2 bytes).
costs "quantity units" 6250 $((GI + GI + GI / 2 + 524288 + 1000 + 1000000 + 1000000000 + 1000 + 2000 + 2)) \
  "$(pod "$(app 0 500m 1Gi),$(app 1 1500m 1.5Gi),$(app 2 .5 512Ki),$(app 3 2 1k),$(app 4 1500000u 1M),$(app 5 250000000n 1G),$(app 6 0 1e3),$(app 7 0 2E3),$(app 8 0 1500m)")"
costs "fractional large suffixes" 2000 $((8 * GI)) \
  "$(pod "$(app 0 0.002k 0.0078125Ti)")"
costs "cpu rounds up per pod" 1 1 \
  "$(pod "$(app 0 1n 100m),$(app 1 1n 100m)")"

# Snapshots
costs "newest snapshot counts once" 2000 $((2 * GI)) \
  "$(row 65 "$(body case talos-niobe "$(app 0 7 7Gi)")")
$(row 35 "$(body case talos-niobe "$(app 0 2 2Gi)")")
$(pod "$(app 0 2 2Gi)")"
costs "snapshot 80 seconds old is charged" 2000 $((2 * GI)) \
  "$(row 80 "$(body case talos-niobe "$(app 0 2 2Gi)")")"
costs "snapshot older than 90 seconds is not charged" 0 0 \
  "$(row 100 "$(body gone talos-niobe "$(app 0 7 7Gi)")")"
costs "Pending counts" 2000 $((2 * GI)) \
  "$(row 5 "$(body case talos-niobe "$(app 0 2 2Gi)" default p Pending)")"
costs "terminal, other node, {} and other schema do not count" 0 0 \
  "$(row 5 "$(body ended talos-niobe "$(app 0 7 7Gi)" default ended Succeeded)")
$(row 5 "$(body cp talos-other "$(app 0 7 7Gi)")")
$(row 5 '{}')
$(row 5 "$(body v2 talos-niobe "$(app 0 7 7Gi)")" 2)"

# CI exclusion, for app and init requests
for kind in app init; do
  fields="$($kind 0 2 2Gi)"
  costs "$kind: CI job pod is excluded" 0 0 \
    "$(row 5 "$(body ci talos-niobe "$fields" gitlab-runner runner-dwu3pcfsk-project-435)")"
  while read -r ns name; do
    costs "$kind: $ns/$name counts" 2000 $((2 * GI)) \
      "$(row 5 "$(body ci talos-niobe "$fields" "$ns" "$name")")"
  done <<'PODS'
gitlab-runner buildkitd-1
gitlab-runner gitlab-runner-k8s-7689967b48-2hszh
default runner-not-a-ci-job
PODS
done

# No row
for value in '"abc"' '""' '"-1"' '"1x"' '"1 "' '"1GiB"' '"1e99"' '"999999999999999999E"'; do
  no_row "unparseable quantity $value" \
    "$(pod "\"spec.containers.0.name\":\"a\",\"spec.containers.0.resources.requests.cpu\":$value")"
done
costs "unparseable value in an excluded pod" 0 0 \
  "$(row 5 "$(body ci talos-niobe "$(app 0 abc abc)" gitlab-runner runner-x)")"
no_row "stale collection" "" 's/INTERVAL 5 SECOND/INTERVAL 100 SECOND/'
no_row "one node has no snapshot" "" '/full-talos-smith/d'
no_row "one node has no allocatable memory" "$(pod "$(app 0 1 1Gi)")" "/'talos-smith', 'resource', 'memory'/d"
no_row "allocatable older than 5 minutes" "$(pod "$(app 0 1 1Gi)")" "s/INTERVAL 1 MINUTE/INTERVAL 6 MINUTE/"

clickhouse local --multiquery --output-format TSVRaw <"$CASES" >"$WORK/out"

# A case passes when the lines after its "@name|expected" line equal expected.
awk -F'|' '
  function check() {
    if (name == "") return
    if (actual == want) { print "ok   " name ": " (want == "" ? "no row" : want) }
    else { print "FAIL " name ": expected " (want == "" ? "no row" : want) ", got " (actual == "" ? "no row" : actual); failed++ }
  }
  /^@/ { check(); name = substr($1, 2); want = $2; actual = ""; total++; next }
  { actual = actual $0 }
  END { check(); print total + 0 " cases, " failed + 0 " failed"; exit (failed || !total) }
' "$WORK/out"
