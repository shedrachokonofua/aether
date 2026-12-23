#!/usr/bin/env bash
# Prepare one Talos node for a planned host reboot: check, cordon, move the
# cnpg-system pods, drain, then prove the workloads run elsewhere.
# This script never shuts down or reboots anything and never uncordons.
# Runbook: docs/operations.md, "Planned niobe reboot".
#
# Usage: task talos:drain-for-reboot -- <node>
# Exit: 0 all gates passed, 1 a gate or command failed, 2 usage error,
#       unknown node or wrong kubectl context (nothing was changed).
#
# AETHER_DRAIN_WAIT_SECONDS and AETHER_DRAIN_POLL_SECONDS shorten the waits
# (the offline test uses them). The wait cannot exceed 600 seconds.
#
# Pod JSON holds vcluster service account tokens in annotations. It goes only
# through a pipe into SNAPSHOT_JQ, which keeps identity and status fields.
# Never write it to a variable or file, and never show jq error text for it.
set -euo pipefail

readonly CONTEXT="admin@aether-k8s"

# Turns pods and their owner objects into {pods: [...], cnpg: [workloads]}.
# A workload is {key, label, desired, allow_missing}.
# shellcheck disable=SC2016
readonly SNAPSHOT_JQ='
def controller: [.metadata.ownerReferences[]? | select(.controller == true)] | first;
def nsname: .metadata.namespace + "/" + .metadata.name;
def number: if type == "number" then . else error("count") end;
def has_condition($type; $status):
  any(.status.conditions[]?; .type == $type and .status == $status);
def workload($kind; $allow_missing; $desired):
  {key: "\($kind)|\(.)", label: "\($kind) \(.)", desired: $desired, allow_missing: $allow_missing};

# The virtual controller of a vcluster host pod, or null if it cannot be proven.
def virtual_workload($host):
  . as $pod
  | ($pod.metadata.annotations["vcluster.loft.sh/namespace"] // "") as $vns
  | (try ($pod.metadata.annotations["vcluster.loft.sh/owner-references"] | fromjson
          | [.[] | select(.controller == true)] | first) catch null) as $v
  | if $vns == "" or ($v | type) != "object" or ($v.name | type) != "string" then null
    else
      (if $v.apiVersion == "apps/v1" and $v.kind == "StatefulSet" then {name: $v.name, allow: true}
       elif $v.apiVersion == "apps/v1" and $v.kind == "ReplicaSet" then
         ($pod.metadata.labels["pod-template-hash"] // "") as $hash
         | if $hash != "" and ($v.name | endswith("-" + $hash))
           then {name: ($v.name | rtrimstr("-" + $hash)), allow: true} else null end
       elif (($v.apiVersion // "") | startswith("postgresql.cnpg.io/")) and $v.kind == "Cluster"
         then {name: $v.name, allow: false}
       else null end) as $w
      | if $w == null then null
        else {key: "virtual|\($host.namespace)|\($host.name)|\($vns)|\($v.kind)|\($w.name)",
              label: "virtual \($v.kind) \($vns)/\($w.name) (Service \($host.namespace)/\($host.name))",
              desired: null, allow_missing: $w.allow}
        end
    end;

def classify($rs; $deployments; $statefulsets; $clusters):
  controller as $c
  | .metadata.namespace as $ns
  | ($c.apiVersion // "") as $api
  | ($c.kind // "") as $kind
  | ($ns + "/" + ($c.name // "")) as $owner
  | if .status.phase == "Succeeded" or .status.phase == "Failed" then {class: "finished"}
    elif ($api == "apps/v1" and $kind == "DaemonSet")
         or (.metadata.annotations["kubernetes.io/config.mirror"] != null) then {class: "stays"}
    else
      (if $api == "apps/v1" and $kind == "ReplicaSet" then
         $rs[$owner] as $d
         | if $d.apiVersion == "apps/v1" and $d.kind == "Deployment" and $deployments[$ns + "/" + $d.name] != null
           then ($ns + "/" + $d.name) as $id | $id | workload("Deployment"; true; $deployments[$id] | number)
           else null end
       elif $api == "apps/v1" and $kind == "StatefulSet" and $statefulsets[$owner] != null then
         $owner | workload("StatefulSet"; true; $statefulsets[$owner] | number)
       elif ($api | startswith("postgresql.cnpg.io/")) and $kind == "Cluster" and $clusters[$owner] != null then
         $owner | workload("Cluster"; false; $clusters[$owner] | number)
       elif $api == "v1" and $kind == "Service" and .metadata.labels["vcluster.loft.sh/managed-by"] != null then
         virtual_workload({namespace: $ns, name: $c.name})
       else null end) as $w
      | if $w != null then {class: "workload", wl: $w}
        else {class: "blocking", kind: (if $c == null then "no controller" else "controller " + $kind end)}
        end
    end;

if .kind != "List" or (.items | type) != "array" or (.items | length) == 0 then error("list") else . end
| .items
| if all(.[]; (.kind | type) == "string" and (.metadata.name | type) == "string") then . else error("item") end
| . as $items
| (reduce ($items[] | select(.kind == "ReplicaSet" and .apiVersion == "apps/v1")) as $o
     ({}; .[$o | nsname] = ($o | controller))) as $rs
| (reduce ($items[] | select(.kind == "Deployment" and .apiVersion == "apps/v1")) as $o
     ({}; .[$o | nsname] = $o.spec.replicas)) as $deployments
| (reduce ($items[] | select(.kind == "StatefulSet" and .apiVersion == "apps/v1")) as $o
     ({}; .[$o | nsname] = $o.spec.replicas)) as $statefulsets
| (reduce ($items[] | select(.kind == "Cluster" and (.apiVersion | startswith("postgresql.cnpg.io/")))) as $o
     ({}; .[$o | nsname] = $o.spec.instances)) as $clusters
| [$items[] | select(.kind == "Pod")
   | if (.status.phase | IN("Pending", "Running", "Succeeded", "Failed")) then . else error("phase") end
   | {ns: .metadata.namespace, name: .metadata.name, node: .spec.nodeName,
      finished: (.status.phase | IN("Succeeded", "Failed")),
      terminating: (.metadata.deletionTimestamp != null),
      ready: has_condition("Ready"; "True"),
      unschedulable: (.status.phase == "Pending"
        and any(.status.conditions[]?; .type == "PodScheduled" and .status == "False" and .reason == "Unschedulable"))}
     + classify($rs; $deployments; $statefulsets; $clusters)] as $pods
| if ($pods | length) == 0 then error("pods") else . end
# A virtual controller has no host object, so its desired count is the live pods.
| (reduce ($pods[] | select(.class == "workload" and (.finished or .terminating | not))) as $p
     ({}; .[$p.wl.key] += 1)) as $live
| {pods: [$pods[] | if .class == "workload" and .wl.desired == null
                    then .wl.desired = ([$live[.wl.key] // 0, 1] | max) else . end],
   cnpg: [$deployments | to_entries[] | select(.key | startswith("cnpg-system/"))
          | .value as $n | .key | workload("Deployment"; true; $n | number)]}
'

# Workloads in $want that do not have enough Ready pods. $avoid is a node whose
# pods do not count ("" counts every node). $strict disables the allowance for
# an unschedulable replica.
# shellcheck disable=SC2016
readonly UNREADY_JQ='
.pods as $pods
| $want[] as $w
| [$pods[] | select(.wl.key == $w.key)] as $mine
| ([$mine[] | select(.ready and (.terminating | not) and .node != $avoid)] | length) as $ready
| ([$mine[] | select(.unschedulable and (.terminating | not))] | length) as $unschedulable
| select($ready < $w.desired
         and (($strict | not) and $w.allow_missing and $ready >= 1
              and $ready + $unschedulable >= $w.desired | not))
| "\($w.label): \($ready) of \($w.desired) Ready pods"
  + (if $avoid == "" then "" else " on other nodes" end)
'

# shellcheck disable=SC2016
readonly NODE_WORKLOADS_JQ='[.pods[] | select(.node == $node and .class == "workload") | .wl] | unique_by(.key)'
# Union by key that keeps the larger desired count.
# shellcheck disable=SC2016
readonly UNION_JQ='$a + $b | group_by(.key) | map(max_by(.desired))'

NODE=""
STEP="usage"
CORDONED=0

usage_error() {
  echo "talos-drain-for-reboot: $*" >&2
  echo "Usage: task talos:drain-for-reboot -- <node>. Nothing was changed." >&2
  exit 2
}

# fail <message> [offending objects, one per line]
fail() {
  echo >&2
  echo "FAILED at step ${STEP}: $1" >&2
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2" | sed 's/^/  - /' >&2
  fi
  exit 1
}

on_exit() {
  local status=$?
  if [ "$status" -eq 0 ] || { [ "$status" -eq 2 ] && [ "$STEP" = "usage" ]; }; then
    return
  fi
  echo "DO NOT REBOOT the host of ${NODE}." >&2
  if [ "$CORDONED" -eq 1 ]; then
    echo "${NODE} is cordoned. To abandon: kubectl --context ${CONTEXT} uncordon ${NODE}" >&2
  fi
  exit 1
}

kube() {
  kubectl --context "$CONTEXT" --request-timeout=30s "$@"
}

talos() {
  timeout 60 talosctl "$@"
}

snapshot() {
  local model
  model="$(kube get pods,replicasets.apps,deployments.apps,statefulsets.apps,clusters.postgresql.cnpg.io \
    --all-namespaces -o json | jq -ce "$SNAPSHOT_JQ" 2>/dev/null)" && [ -n "$model" ] || return 1
  printf '%s' "$model"
}

# unready <model> <workloads> <avoid node> <strict>
unready() {
  printf '%s' "$1" | jq -r --argjson want "$2" --arg avoid "$3" --argjson strict "$4" "$UNREADY_JQ"
}

node_workloads() {
  printf '%s' "$1" | jq -c --arg node "$NODE" "$NODE_WORKLOADS_JQ"
}

union() {
  jq -cn --argjson a "$1" --argjson b "$2" "$UNION_JQ"
}

# Splits talosctl table output into rows of columns. Columns are padded with
# spaces, and only single spaces occur inside a value.
table() {
  jq -Rnc '[inputs | select(length > 0) | sub(" +$"; "") | [splits("  +")]]'
}

# Prints what is wrong with etcd, or nothing. Uses $CP_IPS.
etcd_problems() {
  local first members status alarms
  first="${CP_IPS%%,*}"
  members="$(talos -n "$first" etcd members | table)" || { echo "talosctl etcd members failed"; return 1; }
  status="$(talos -n "$CP_IPS" etcd status | table)" || { echo "talosctl etcd status failed"; return 1; }
  alarms="$(talos -n "$CP_IPS" etcd alarm list)" || { echo "talosctl etcd alarm list failed"; return 1; }
  # talosctl prints nothing at all when there is no alarm.
  if [ -n "$alarms" ]; then
    printf 'etcd alarm list is not empty:\n%s\n' "$alarms"
    return 1
  fi
  jq -ne --argjson m "$members" --argjson s "$status" --arg ips "$CP_IPS" '
    def hex: test("^[0-9a-f]{16}$");
    ($m[0] == ["NODE","ID","HOSTNAME","PEER URLS","CLIENT URLS","LEARNER"])
    and ($s[0] == ["NODE","MEMBER","DB SIZE","IN USE","LEADER","RAFT INDEX","RAFT TERM",
                   "RAFT APPLIED INDEX","LEARNER","PROTOCOL","STORAGE","ERRORS"])
    and ($m[1:] | length == 3 and all(.[]; length == 6 and (.[1] | hex) and .[5] == "false")
         and (map(.[1]) | unique | length == 3))
    # An eleventh column is the last one; a twelfth means ERRORS is not empty.
    and ($s[1:] | length == 3 and all(.[]; length == 11 and .[8] == "false")
         and (map(.[0]) | sort) == ($ips | split(",") | sort)
         and (map(.[1]) | sort) == ($m[1:] | map(.[1]) | sort)
         and (map(.[4]) | unique | length == 1)
         and (.[0][4] as $leader | $m[1:] | any(.[]; .[1] == $leader)))
  ' >/dev/null 2>&1 || {
    echo "etcd does not show 3 healthy voting members with one leader (see: talosctl -n $CP_IPS etcd status)"
    return 1
  }
}

# Re-reads until the check prints nothing and succeeds, for at most $WAIT seconds.
wait_for() {
  local problems deadline=$((SECONDS + WAIT))
  until problems="$("$1")"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "not done after ${WAIT}s" "$problems"
    sleep "$POLL"
  done
}

cnpg_moved() {
  local model want problems
  model="$(snapshot)" || { echo "cannot read pods and workloads"; return 1; }
  want="$(printf '%s' "$model" | jq -c '.cnpg')"
  [ "$want" != "[]" ] || { echo "no Deployment found in cnpg-system"; return 1; }
  problems="$(unready "$model" "$want" "$NODE" false)" || { echo "cannot evaluate readiness"; return 1; }
  [ -z "$problems" ] || { echo "$problems"; return 1; }
}

drain_verified() {
  local model left volumes workloads etcd problems=""
  if model="$(snapshot)"; then
    left="$(printf '%s' "$model" | jq -r --arg node "$NODE" '.pods[]
      | select(.node == $node and .class != "stays" and .class != "finished")
      | "Pod \(.ns)/\(.name) is still on the node"')" || left="cannot list the pods on the node"
    workloads="$(unready "$model" "$RECORD" "$NODE" false)" || workloads="cannot evaluate readiness"
  else
    left="cannot read pods and workloads"
    workloads=""
  fi
  volumes="$(kube get volumeattachments.storage.k8s.io -o json | jq -r --arg node "$NODE" '
    if .kind == "List" and (.items | type) == "array" and all(.items[]; .spec.nodeName | type == "string")
    then .items[] | select(.spec.nodeName == $node) | "VolumeAttachment \(.metadata.name) still names the node"
    else error("list") end, "ok"' 2>/dev/null)" || volumes=""
  case "$volumes" in
    ok) volumes="" ;;
    *$'\nok') volumes="${volumes%$'\nok'}" ;;
    *) volumes="cannot read VolumeAttachments" ;;
  esac
  etcd="$(etcd_problems)" || etcd="${etcd:-cannot check etcd}"
  local problem
  for problem in "$left" "$volumes" "$workloads" "$etcd"; do
    [ -z "$problem" ] || problems+="${problems:+$'\n'}$problem"
  done
  [ -z "$problems" ] || { echo "$problems"; return 1; }
}

# --- arguments and target ---------------------------------------------------

[ "$#" -eq 1 ] || usage_error "give exactly one node name"
[[ "$1" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || usage_error "not a node name: $1"
NODE="$1"
WAIT="${AETHER_DRAIN_WAIT_SECONDS:-600}"
POLL="${AETHER_DRAIN_POLL_SECONDS:-5}"
[[ "$WAIT" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$WAIT))" -le 600 ] || usage_error "AETHER_DRAIN_WAIT_SECONDS must be 0 to 600"
[[ "$POLL" =~ ^[1-9][0-9]?$ ]] || usage_error "AETHER_DRAIN_POLL_SECONDS must be 1 to 99"
WAIT=$((10#$WAIT))

trap on_exit EXIT
trap 'exit 1' INT TERM HUP

for tool in kubectl talosctl jq timeout; do
  command -v "$tool" >/dev/null || { STEP="tools"; fail "$tool is not on PATH (use nix develop)"; }
done

context="$(kubectl config current-context)" || context=""
[ "$context" = "$CONTEXT" ] || usage_error "kubectl context is '${context}', not ${CONTEXT}"

# --- 1 preflight (read-only) ------------------------------------------------

STEP="1 preflight"
NODES="$(kube get nodes -o json | jq -ce '
  if .kind != "List" or (.items | length) == 0 then error("list") else . end
  | [.items[] | {name: .metadata.name,
      control_plane: (.metadata.labels | has("node-role.kubernetes.io/control-plane")),
      ready: any(.status.conditions[]?; .type == "Ready" and .status == "True"),
      cordoned: (.spec.unschedulable == true),
      ip: ([.status.addresses[]? | select(.type == "InternalIP") | .address] | first)}]
')" || fail "cannot read the nodes"
printf '%s' "$NODES" | jq -e --arg node "$NODE" 'any(.[]; .name == $node)' >/dev/null || {
  STEP="usage"
  usage_error "unknown node: $NODE"
}
if printf '%s' "$NODES" | jq -e --arg node "$NODE" 'any(.[]; .name == $node and .cordoned)' >/dev/null; then
  CORDONED=1
fi

problems="$(printf '%s' "$NODES" | jq -r '[.[] | select(.control_plane)]
  | (if length != 3 then "expected 3 control-plane nodes, found \(length)" else empty end),
    (.[] | select(.ready | not) | "Node \(.name) is not Ready"),
    (.[] | select((.ip // "" | test("^[0-9a-fA-F.:]+$")) | not) | "Node \(.name) has no InternalIP")')"
[ -z "$problems" ] || fail "control plane is not healthy" "$problems"
CP_IPS="$(printf '%s' "$NODES" | jq -r '[.[] | select(.control_plane) | .ip] | join(",")')"

problems="$(etcd_problems)" || fail "etcd is not healthy" "$problems"

STATE_DIR="${AETHER_CACHE_DIR:-$HOME/.aether-toolbox}/drain"
STATE_FILE="${STATE_DIR}/${NODE}.json"
EARLIER="[]"
if [ -e "$STATE_FILE" ]; then
  EARLIER="$(jq -ce --arg node "$NODE" 'select(.node == $node) | .workloads
    | select(type == "array" and all(.[]; (.key | type) == "string" and (.label | type) == "string"
        and (.desired | type) == "number" and (.allow_missing | type) == "boolean"))' "$STATE_FILE")" &&
    [ -n "$EARLIER" ] || fail "cannot read the state file of an earlier run: $STATE_FILE"
fi

model="$(snapshot)" || fail "cannot read pods and workloads"
cnpg="$(printf '%s' "$model" | jq -c '.cnpg')"
[ "$cnpg" != "[]" ] || fail "no Deployment found in cnpg-system"
on_node="$(node_workloads "$model")"
# Workloads on the node, with the larger count from an earlier run.
wanted="$(jq -cn --argjson now "$on_node" --argjson earlier "$EARLIER" \
  '[$now[] | .key as $k | .desired = ([.desired, ($earlier[] | select(.key == $k) | .desired)] | max)]')"
problems="$(unready "$model" "$(union "$cnpg" "$wanted")" "" true)"
[ -z "$problems" ] || fail "workloads are not fully Ready" "$problems"
CHECKED="$on_node"

# --- 2 cordon ----------------------------------------------------------------

STEP="2 cordon"
started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
started=$SECONDS
CORDONED=1
kube cordon "$NODE" || fail "kubectl cordon failed"

# --- 3 record ----------------------------------------------------------------

STEP="3 record"
model="$(snapshot)" || fail "cannot read pods and workloads"
on_node="$(node_workloads "$model")"
new="$(jq -cn --argjson now "$on_node" --argjson seen "$(union "$CHECKED" "$EARLIER")" \
  '[$now[] | select(.key as $k | $seen | all(.[]; .key != $k))]')"
problems="$(unready "$model" "$new" "" true)"
[ -z "$problems" ] || fail "newly seen workloads are not fully Ready" "$problems"
RECORD="$(union "$EARLIER" "$(union "$CHECKED" "$on_node")")"
mkdir -p "$STATE_DIR"
jq -n --arg node "$NODE" --argjson workloads "$RECORD" '{node: $node, workloads: $workloads}' >"${STATE_FILE}.tmp"
mv "${STATE_FILE}.tmp" "$STATE_FILE"

# --- 4 blocking pods ---------------------------------------------------------

STEP="4 blocking pods"
problems="$(printf '%s' "$model" | jq -r --arg node "$NODE" '.pods[]
  | select(.node == $node and .class == "blocking") | "Pod \(.ns)/\(.name): \(.kind)"')"
[ -z "$problems" ] || fail "pods on the node cannot be drained safely" "$problems"

# --- 5 move cnpg-system ------------------------------------------------------

STEP="5 move cnpg-system"
cnpg_pods="$(printf '%s' "$model" | jq -r --arg node "$NODE" '.pods[]
  | select(.node == $node and .ns == "cnpg-system" and .class == "workload") | .name')"
if [ -n "$cnpg_pods" ]; then
  mapfile -t names <<<"$cnpg_pods"
  kube delete pod --namespace cnpg-system --wait=false "${names[@]}" || fail "kubectl delete failed" "$cnpg_pods"
  wait_for cnpg_moved
fi

# --- 6 drain -----------------------------------------------------------------

STEP="6 drain"
kubectl --context "$CONTEXT" drain "$NODE" --ignore-daemonsets --delete-emptydir-data \
  --disable-eviction --timeout=10m || fail "kubectl drain failed"

# --- 7 verify ----------------------------------------------------------------

STEP="7 verify"
wait_for drain_verified

# --- 8 done ------------------------------------------------------------------

STEP="8 cleanup"
rm -f "$STATE_FILE"
duration=$((SECONDS - started))
echo
echo "${NODE} is ready for the owner to shut down. This script did not shut it down."
echo "Drain started ${started_at}, ended $(date -u +%Y-%m-%dT%H:%M:%SZ), duration ${duration}s."
