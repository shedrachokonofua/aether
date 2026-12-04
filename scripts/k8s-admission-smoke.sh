#!/usr/bin/env bash
# Read-only smoke test for the Kubernetes admission changes (Jellyfin Pod
# Security level, Kyverno enforcement, image registry audit policy).
#
#   scripts/k8s-admission-smoke.sh snapshot <file>   record the current state
#   scripts/k8s-admission-smoke.sh check    <file>   compare now against <file>
#
# Run `snapshot` before an apply and `check` after it (and again at each
# stop-condition). Exit status is non-zero on any regression, and every
# regression is printed. Only kubectl get/exec-of-a-read-only-command and curl
# GET are used; nothing is changed.
#
# Checked, for the namespaces in $NAMESPACES (default: jellyfin plus every
# namespace labelled aether.shdr.ch/backup=critical):
#   1. every Deployment/StatefulSet/DaemonSet has its desired replicas ready
#   2. no pod group (namespace + controller) is newly not Running/Succeeded/Ready
#   3. every hostname of the namespace (HTTPRoutes and the namespace hostnames
#      annotation) answers with the same HTTP status class as in the snapshot,
#      and never with 5xx or no answer
#   4. Jellyfin: GPU device nodes in the container, nvidia-smi sees the GPU, and
#      an NVENC encode with ffmpeg succeeds (hardware transcoding works)
#   5. Kyverno: admission controller Ready, no policy NotReady
set -uo pipefail

mode=${1:-}
file=${2:-}
[[ $mode == snapshot || $mode == check ]] && [[ -n $file ]] || {
  sed -n '2,22p' "$0"
  exit 2
}

ctx=$(kubectl config current-context)
[[ $ctx == admin@aether-k8s ]] || { echo "wrong kubectl context: $ctx" >&2; exit 2; }

if [[ -n ${NAMESPACES:-} ]]; then
  # shellcheck disable=SC2206
  namespaces=($NAMESPACES)
else
  mapfile -t namespaces < <({ echo jellyfin; kubectl get ns -l aether.shdr.ch/backup=critical -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; } | sort -u)
fi

# Collect the current state as one JSON document on stdout.
collect() {
  local ns
  local nsjson
  nsjson=$(printf '%s\n' "${namespaces[@]}" | jq -R . | jq -s .)

  local t
  t=$(mktemp -d)
  kubectl get deploy,sts,ds -A -o json >"$t/w.json"
  kubectl get pods -A -o json >"$t/p.json"
  kubectl get httproute -A -o json >"$t/r.json"
  kubectl get ns -o json >"$t/n.json"
  printf '%s' "$nsjson" >"$t/ns.json"

  # hostnames per namespace
  jq -n --slurpfile ns "$t/ns.json" --slurpfile r "$t/r.json" --slurpfile n "$t/n.json" '
    [ $ns[0][] as $x
      | ( [ $r[0].items[] | select(.metadata.namespace==$x) | .spec.hostnames[]? ]
        + ( ( $n[0].items[] | select(.metadata.name==$x) | .metadata.annotations["aether.shdr.ch/hostnames"] // "" ) | split(",") | map(select(length>0)) ) )
      | unique | map({ns:$x, host:.}) ] | add // []' >"$t/hosts.json"

  local codes="[]" row h code
  while IFS=$'\t' read -r ns h; do
    [[ -n $h && $h != \** ]] || continue
    code=$(curl -ksS -o /dev/null -m 10 -w '%{http_code}' "https://$h/" 2>/dev/null || true)
    [[ -n $code ]] || code=000
    row=$(jq -n --arg ns "$ns" --arg h "$h" --arg c "$code" '{ns:$ns,host:$h,code:$c}')
    codes=$(jq -n --argjson a "$codes" --argjson b "$row" '$a+[$b]')
  done < <(jq -r '.[]|[.ns,.host]|@tsv' "$t/hosts.json")
  printf '%s' "$codes" >"$t/codes.json"

  # jellyfin hardware transcoding
  echo null >"$t/gpu.json"
  if printf '%s\n' "${namespaces[@]}" | grep -qx jellyfin; then
    local out
    out=$(kubectl -n jellyfin exec deploy/jellyfin -c jellyfin -- sh -c '
      ls /dev/nvidia0 /dev/nvidiactl >/dev/null 2>&1 && echo DEV_OK
      nvidia-smi -L 2>/dev/null | grep -q "^GPU 0" && echo SMI_OK
      /usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -loglevel error -init_hw_device cuda=cu -f lavfi -i testsrc2=size=1280x720:rate=30 -t 2 -c:v h264_nvenc -f null - >/dev/null 2>&1 && echo NVENC_OK' 2>&1 || true)
    jq -n --arg o "$out" '{dev:($o|contains("DEV_OK")),smi:($o|contains("SMI_OK")),nvenc:($o|contains("NVENC_OK"))}' >"$t/gpu.json"
  fi

  kubectl -n kyverno get deploy -o json | jq '[.items[]|{name:.metadata.name,ready:((.status.readyReplicas//0)==(.spec.replicas//0))}]' >"$t/kyv.json"
  { kubectl get vpol,mpol,gpol -o json; kubectl get cpol -o json 2>/dev/null; } | jq -s '[.[].items[]|select((((.status.conditionStatus.ready) // ((.status.conditions//[])|map(select(.type=="Ready" and .status=="True"))|length>0)) // false)|not)|.metadata.name]' >"$t/pols.json"

  jq -n --slurpfile ns "$t/ns.json" --slurpfile w "$t/w.json" --slurpfile p "$t/p.json" --slurpfile codes "$t/codes.json" --slurpfile gpu "$t/gpu.json" --slurpfile kyv "$t/kyv.json" --slurpfile pols "$t/pols.json" '
    {
      at: (now|todate),
      workloads: [ $w[0].items[] | select(.metadata.namespace as $n | $ns[0]|index($n))
        | { key: "\(.metadata.namespace)/\(.kind)/\(.metadata.name)",
            want: (if .kind=="DaemonSet" then (.status.desiredNumberScheduled//0) else (.spec.replicas//1) end),
            ready: (if .kind=="DaemonSet" then (.status.numberReady//0) else (.status.readyReplicas//0) end) } ],
      badpods: [ $p[0].items[] | select(.metadata.namespace as $n | $ns[0]|index($n))
        | select( ((.status.phase=="Running") and (all(.status.containerStatuses[]?; .ready))) | not )
        | select(.status.phase!="Succeeded")
        | { key: "\(.metadata.namespace)/\((.metadata.ownerReferences[0].name // .metadata.name) | sub("-[a-z0-9]{5,10}$";"") | sub("-[a-z0-9]{5,10}$";""))",
            pod: .metadata.name, phase: .status.phase } ],
      urls: $codes[0],
      gpu: $gpu[0],
      kyverno_deployments: $kyv[0],
      kyverno_policies_notready: $pols[0]
    }'
  rm -rf "$t"
}

if [[ $mode == snapshot ]]; then
  collect >"$file" || exit 1
  echo "snapshot written to $file: $(jq -r '[(.workloads|length),(.badpods|length),(.urls|length)]|@tsv' "$file" | tr '\t' ' ') (workloads, bad pods, urls)"
  exit 0
fi

[[ -s $file ]] || { echo "no snapshot at $file" >&2; exit 2; }
now=$(mktemp)
trap 'rm -f "$now"' EXIT
collect >"$now" || exit 1

fail=0
say() { echo "REGRESSION: $*"; fail=1; }

# 1. workloads
while IFS=$'\t' read -r key want ready; do
  [[ $ready == "$want" ]] && continue
  if jq -e --arg k "$key" '.workloads[]|select(.key==$k and .ready!=.want)' "$file" >/dev/null; then
    echo "pre-existing (also in snapshot): $key ready $ready/$want"
  else
    say "$key ready $ready/$want"
  fi
done < <(jq -r '.workloads[]|[.key,.want,.ready]|@tsv' "$now")
# workloads that disappeared
while read -r key; do
  jq -e --arg k "$key" '.workloads[]|select(.key==$k)' "$now" >/dev/null || say "$key is gone"
done < <(jq -r '.workloads[].key' "$file")

# 2. pods not healthy that were not unhealthy before (by controller group)
while IFS=$'\t' read -r key pod phase; do
  if jq -e --arg k "$key" '.badpods[]|select(.key==$k)' "$file" >/dev/null; then
    echo "pre-existing (also in snapshot): $key pod $pod $phase"
  else
    say "pod $pod ($key) is $phase and the group was healthy before"
  fi
done < <(jq -r '.badpods[]|[.key,.pod,.phase]|@tsv' "$now")

# 3. URLs
while IFS=$'\t' read -r ns host code; do
  before=$(jq -r --arg h "$host" '.urls[]|select(.host==$h)|.code' "$file" | head -1)
  if [[ $code == 000 || $code == 5* ]]; then
    if [[ $before == "$code" ]]; then echo "pre-existing (also in snapshot): https://$host/ -> $code"; else say "https://$host/ ($ns) -> $code (was ${before:-n/a})"; fi
  elif [[ -n $before && ${code:0:1} != "${before:0:1}" ]]; then
    say "https://$host/ ($ns) -> $code (was $before)"
  fi
done < <(jq -r '.urls[]|[.ns,.host,.code]|@tsv' "$now")

# 4. jellyfin hardware transcoding
if [[ $(jq -r '.gpu' "$now") != null ]]; then
  for k in dev smi nvenc; do
    [[ $(jq -r ".gpu.$k" "$now") == true ]] || say "jellyfin hardware transcoding: $k check failed (dev=/dev/nvidia*, smi=nvidia-smi sees GPU 0, nvenc=h264_nvenc encode)"
  done
fi

# 5. kyverno
while read -r n; do say "kyverno deployment $n is not ready"; done < <(jq -r '.kyverno_deployments[]|select(.ready|not)|.name' "$now")
while read -r n; do
  jq -e --arg n "$n" '.kyverno_policies_notready[]|select(.==$n)' "$file" >/dev/null && echo "pre-existing (also in snapshot): policy $n not Ready" || say "kyverno policy $n is not Ready"
done < <(jq -r '.kyverno_policies_notready[]' "$now")

if ((fail)); then echo "SMOKE TEST FAILED"; exit 1; fi
echo "SMOKE TEST OK ($(jq '.workloads|length' "$now") workloads, $(jq '.urls|length' "$now") urls)"
