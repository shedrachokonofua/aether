#!/usr/bin/env bash
# Run the volume snapshot scheduler script through its failure scenarios.
#
# Needs no credentials, state, or cluster. Needs tofu, jq, busybox, and GNU
# coreutils.
# 1. Renders local.volume_snapshot_scheduler_script from the checked-out
#    external_snapshotter.tf with tofu console.
# 2. Runs that script with BusyBox sh (production uses /bin/sh from
#    alpine/k8s) and a private PATH: BusyBox applets and a stand-in kubectl
#    that keeps its objects and a call log on disk.
# 3. Runs all scenarios concurrently in real time and prints one PASS line per
#    scenario. The 180 s readiness timeout is the slowest wait.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SNAPSHOT_TF="${REPO_ROOT}/tofu/k8s-platform/external_snapshotter.tf"
TMP="$(mktemp -d)"
cleanup() {
  local pids
  pids="$(jobs -p)"
  # shellcheck disable=SC2086
  [ -z "$pids" ] || kill $pids 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---- Render -----------------------------------------------------------------
# Only the locals block that defines the script: other blocks in the file need
# data sources.
mkdir "$TMP/eval"
awk '
  /^locals \{/ { in_locals = 1; block = "" }
  in_locals { block = block $0 "\n" }
  in_locals && /^\}/ {
    in_locals = 0
    if (block ~ /volume_snapshot_scheduler_script[ \t]*=/) printf "%s", block
  }
' "$SNAPSHOT_TF" > "$TMP/eval/locals.tf"
SCRIPT="$TMP/snapshot.sh"
printf 'base64encode(local.volume_snapshot_scheduler_script)\n' |
  tofu -chdir="$TMP/eval" console -no-color | jq -r . | base64 -d > "$SCRIPT"
[ "$(head -n 1 "$SCRIPT")" = "#!/bin/sh" ] || { echo "FAIL: could not render the snapshot script" >&2; exit 1; }

# ---- Private PATH -----------------------------------------------------------
BUSYBOX="$(command -v busybox)" || { echo "FAIL: busybox is not on PATH" >&2; exit 1; }
BIN="$TMP/bin"
mkdir "$BIN"
"$BUSYBOX" --install -s "$BIN"
rm -f "$BIN/kubectl"

# The stand-in kubectl. State under $STUB_DIR:
#   ns/NAME              backup tier of the namespace
#   mounts/NS            claim names that pods mount
#   pvc/NS/NAME          "storageClass phase labels..."
#   snap/NS/NAME         one VolumeSnapshot: "key=value" lines
#   calls                one line per call: microseconds, phase, outcome, detail
# Faults: reject/PHASE[@CLAIM] and save-error/create@CLAIM hold the number of
# calls to fail (-1: every call), pause-at names the phase that starts a 30 s
# outage of every call, never-ready/CLAIM and controller-down are real faults.
{
  printf '#!%s\n' "$BASH"
  cat <<'STUB'
set -euo pipefail
shopt -s nullglob
S="${STUB_DIR:?}"
ARGS=("$@")
NOW=${EPOCHREALTIME/[.,]/}

log() { printf '%s %s\n' "$NOW" "$*" >> "$S/calls"; }
unknown() {
  log unknown unknown "$(printf '%q ' "${ARGS[@]}")"
  : > "$S/unknown"
  echo "stand-in kubectl: unknown call" >&2
  exit 1
}

# consume FILE: succeed while the fault in FILE has failures left.
consume() {
  [ -f "$1" ] || return 1
  local n
  read -r n < "$1"
  [ "$n" -ne 0 ] || return 1
  [ "$n" -lt 0 ] || echo $((n - 1)) > "$1"
}

# gate PHASE [CLAIM]: apply the outage and rejection faults to this call.
gate() {
  local phase="$1" claim="${2:-}" start
  if [ -f "$S/pause-at" ] && [ ! -f "$S/pause-start" ] && [ "$(< "$S/pause-at")" = "$phase" ]; then
    echo "$NOW" > "$S/pause-start"
  fi
  if [ -f "$S/pause-start" ]; then
    start="$(< "$S/pause-start")"
    if [ $((NOW - start)) -lt 30000000 ]; then reject "$phase" "$claim"; fi
  fi
  if consume "$S/reject/$phase" || { [ -n "$claim" ] && consume "$S/reject/$phase@$claim"; }; then
    reject "$phase" "$claim"
  fi
}
reject() {
  log "$1" rejected "$2"
  echo "Error from server (ServiceUnavailable): the server is currently unable to handle the request" >&2
  exit 1
}

# matches SELECTOR LABEL...: Kubernetes equality and existence selectors.
# "key!=value" also matches an object that has no such label.
matches() {
  local selector="$1" term key want label found value terms
  shift
  IFS=, read -r -a terms <<< "$selector"
  for term in "${terms[@]}"; do
    case "$term" in
      '!'*) key="${term#!}" ;;
      *'!='*) key="${term%%!=*}"; want="${term#*!=}" ;;
      *=*) key="${term%%=*}"; want="${term#*=}" ;;
      *) key="$term" ;;
    esac
    found=0 value=""
    for label in "$@"; do
      if [ "${label%%=*}" = "$key" ]; then found=1 value="${label#*=}"; fi
    done
    case "$term" in
      '!'*) [ "$found" = 0 ] || return 1 ;;
      *'!='*) [ "$found" = 0 ] || [ "$value" != "$want" ] || return 1 ;;
      *=*) [ "$found" = 1 ] && [ "$value" = "$want" ] || return 1 ;;
      *) [ "$found" = 1 ] || return 1 ;;
    esac
  done
}

# load FILE: read one snapshot into F_* variables and its labels into LABELS.
load() {
  local key value
  F_schedule="" F_job="" F_source="" F_claim="" F_created="" F_reads=0 LABELS=()
  while IFS='=' read -r key value; do
    printf -v "F_$key" '%s' "$value"
  done < "$1"
  [ -z "$F_schedule" ] || LABELS+=("aether.shdr.ch/snapshot-schedule=$F_schedule")
  [ -z "$F_job" ] || LABELS+=("aether.shdr.ch/snapshot-job=$F_job")
  [ -z "$F_source" ] || LABELS+=("aether.shdr.ch/source-pvc=$F_source")
}

PREFLIGHT_TEMPLATE='{{range .items}}{{if not .status}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{else if not .status.readyToUse}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}{{end}}'
VERIFY_TEMPLATE='{{range .items}}{{.metadata.namespace}} {{.metadata.name}}{{"\n"}}{{end}}'
PRUNE_TEMPLATE='{{range .items}}{{.metadata.namespace}} {{index .metadata.labels "aether.shdr.ch/source-pvc"}} {{.metadata.creationTimestamp}} {{.metadata.name}}{{"\n"}}{{end}}'

case "${1:-} ${2:-}" in
  "get deployment/snapshot-controller")
    [ "$#" = 6 ] && [ "$3 $4 $5" = "-n kube-system -o" ] &&
      [ "$6" = 'jsonpath={.status.conditions[?(@.type=="Available")].status}' ] || unknown
    gate controller
    log controller ok
    if [ -f "$S/controller-down" ]; then printf False; else printf True; fi
    ;;
  "get volumesnapshot")
    [ "$#" = 7 ] && [ "$3 $4 $6" = "-A -l -o" ] || unknown
    selector="$5"
    case "${7}" in
      "go-template=$PREFLIGHT_TEMPLATE") phase=preflight ;;
      "go-template=$VERIFY_TEMPLATE") phase=verify ;;
      "go-template=$PRUNE_TEMPLATE") phase=prune ;;
      *) unknown ;;
    esac
    gate "$phase"
    log "$phase" ok "$selector"
    for file in "$S"/snap/*/*; do
      load "$file"
      matches "$selector" "${LABELS[@]}" || continue
      ns="${file%/*}" ns="${ns##*/}" name="${file##*/}"
      case "$phase" in
        preflight) [ "$F_reads" = 0 ] || echo "$ns/$name" ;;
        verify) echo "$ns $name" ;;
        prune) echo "$ns ${F_source:-<no value>} $F_created $name" ;;
      esac
    done
    ;;
  "get ns")
    [ "$#" = 6 ] && [ "$3 $5" = "-l -o" ] &&
      [ "$6" = 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' ] || unknown
    gate namespaces
    log namespaces ok "$4"
    for file in "$S"/ns/*; do
      if matches "$4" "aether.shdr.ch/backup=$(< "$file")"; then echo "${file##*/}"; fi
    done
    ;;
  "get pods")
    [ "$#" = 6 ] && [ "$3 $5" = "-n -o" ] &&
      [ "$6" = 'jsonpath={range .items[*]}{range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{"\n"}{end}{end}' ] || unknown
    [ -f "$S/ns/$4" ] || unknown
    gate pods
    log pods ok "$4"
    # The empty line is a volume that is not a claim.
    printf '\n'
    printf '%s\n' "$(< "$S/mounts/$4")"
    ;;
  "get pvc")
    [ "$#" = 8 ] && [ "$3 $5 $7" = "-n -l -o" ] &&
      [ "$8" = 'go-template={{range .items}}{{if and (eq .spec.storageClassName "ceph-rbd") (eq .status.phase "Bound")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' ] || unknown
    [ -f "$S/ns/$4" ] || unknown
    gate pvcs
    log pvcs ok "$4"
    for file in "$S/pvc/$4"/*; do
      read -r class phase labels < "$file"
      # shellcheck disable=SC2086
      matches "$6" $labels || continue
      if [ "$class" = ceph-rbd ] && [ "$phase" = Bound ]; then echo "${file##*/}"; fi
    done
    ;;
  "get volumesnapshot/"*)
    [ "$#" = 6 ] && [ "$3 $5" = "-n -o" ] && [ "$6" = 'jsonpath={.status.readyToUse}' ] || unknown
    file="$S/snap/$4/${2#volumesnapshot/}"
    [ -f "$file" ] || unknown
    load "$file"
    gate ready
    if [ "$F_reads" = 0 ]; then
      log ready ok "true $4/${file##*/}"
      printf true
    else
      [ "$F_reads" -lt 0 ] || sed -i "s/^reads=.*/reads=$((F_reads - 1))/" "$file"
      log ready ok "false $4/${file##*/}"
      printf false
    fi
    ;;
  "create -n")
    [ "$#" = 5 ] && [ "$4" = -f ] && [ -f "$S/ns/$3" ] || unknown
    name="" schedule="" job="" source="" claim="" class="" kind=""
    while read -r key value; do
      value="${value#\"}" value="${value%\"}"
      case "$key" in
        kind:) kind="$value" ;;
        name:) name="$value" ;;
        aether.shdr.ch/snapshot-schedule:) schedule="$value" ;;
        aether.shdr.ch/snapshot-job:) job="$value" ;;
        aether.shdr.ch/source-pvc:) source="$value" ;;
        volumeSnapshotClassName:) class="$value" ;;
        persistentVolumeClaimName:) claim="$value" ;;
      esac
    done < "$5"
    [ "$kind" = VolumeSnapshot ] && [ "$class" = ceph-rbd ] && [ -f "$S/pvc/$3/$claim" ] || unknown
    [[ "$name" =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ ]] || unknown
    for value in "$schedule" "$job" "$source"; do
      [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$ ]] || unknown
    done
    gate create "$claim"
    file="$S/snap/$3/$name"
    if [ -f "$file" ]; then
      log create already-exists "$3/$name"
      echo "Error from server (AlreadyExists): volumesnapshots.snapshot.storage.k8s.io \"$name\" already exists" >&2
      exit 1
    fi
    reads=1
    [ ! -f "$S/never-ready/$claim" ] || reads=-1
    TZ=UTC0 printf -v created '%(%Y-%m-%dT%H:%M:%SZ)T' -1
    mkdir -p "$S/snap/$3"
    printf '%s\n' "schedule=$schedule" "job=$job" "source=$source" "claim=$claim" \
      "created=$created" "reads=$reads" > "$file"
    if consume "$S/save-error/create@$claim"; then
      log create saved-error "$3/$name"
      echo "Unable to connect to the server: net/http: TLS handshake timeout" >&2
      exit 1
    fi
    log create ok "$3/$name"
    echo "volumesnapshot.snapshot.storage.k8s.io/$name created"
    ;;
  "delete volumesnapshot")
    [ "$#" = 7 ] && [ "$4 $6 $7" = "-n --wait=false --ignore-not-found" ] || unknown
    gate delete
    rm -f "$S/snap/$5/$3"
    log delete ok "$5/$3"
    ;;
  *) unknown ;;
esac
STUB
} > "$BIN/kubectl"
chmod +x "$BIN/kubectl"

# ---- Fixtures ---------------------------------------------------------------
UID_A=11111111-1111-4111-8111-111111111111
UID_B=22222222-2222-4222-8222-222222222222
UID_OLD=00000000-0000-4000-8000-000000000000
LONG=pharos-media-library-archive-volume-with-a-claim-name-longer-than-a-label
LONG_SOURCE="$(printf '%s' "$LONG" | sha256sum | cut -c1-60)_id"
# The claims that every run must snapshot: namespace, claim, retention label.
ELIGIBLE=(
  "pharos $LONG $LONG_SOURCE"
  "pharos pharos-data pharos-data"
  "vaultwarden vaultwarden-data vaultwarden-data"
  "wordpress wp-db-data wp-db-data"
)

keep_for() { case "$1" in critical) echo 7 ;; standard) echo 4 ;; esac; }

put_snapshot() { # ns name schedule job source claim created reads
  [ -d "$S/snap/$1" ] || mkdir -p "$S/snap/$1"
  printf '%s\n' "schedule=$3" "job=$4" "source=$5" "claim=$6" "created=$7" "reads=$8" > "$S/snap/$1/$2"
}

put_claim() { # ns claim class phase mounted [label]
  mkdir -p "$S/pvc/$1"
  echo "$3 $4 ${6:-}" > "$S/pvc/$1/$2"
  [ "$5" = no ] || echo "$2" >> "$S/mounts/$1"
}

# fixtures TIER: a fresh cluster state in $S. Every eligible claim has two more
# old snapshots than its tier retains. Each skipped claim has one reason.
fixtures() {
  local tier="$1" other=standard keep ns claim source i
  [ "$tier" = critical ] || other=critical
  keep="$(keep_for "$tier")"
  mkdir -p "$S"/{ns,mounts,pvc,snap,reject,save-error,never-ready}
  : > "$S/calls"
  for ns in pharos vaultwarden wordpress; do
    echo "$tier" > "$S/ns/$ns"
    : > "$S/mounts/$ns"
  done
  echo "$other" > "$S/ns/elsewhere"
  : > "$S/mounts/elsewhere"
  for entry in "${ELIGIBLE[@]}"; do
    read -r ns claim source <<< "$entry"
    put_claim "$ns" "$claim" ceph-rbd Bound yes
    for ((i = 1; i <= keep + 2; i++)); do
      put_snapshot "$ns" "old-${claim:0:20}-$i" "$tier" "$UID_OLD" "$source" "$claim" "2020-01-0${i}T00:00:00Z" 0
    done
  done
  put_claim vaultwarden unbound-data ceph-rbd Pending yes
  put_claim vaultwarden unmounted-data ceph-rbd Bound no
  put_claim wordpress nfs-data nfs Bound yes
  put_claim wordpress cnpg-data ceph-rbd Bound yes cnpg.io/cluster=wordpress
  put_claim elsewhere elsewhere-data ceph-rbd Bound yes
  put_snapshot vaultwarden old-unmounted "$tier" "$UID_OLD" unmounted-data unmounted-data 2020-01-01T00:00:00Z 0
  put_snapshot vaultwarden manual "" "" vaultwarden-data vaultwarden-data 2019-01-01T00:00:00Z 0
  for ((i = 1; i <= 9; i++)); do
    put_snapshot elsewhere "old-elsewhere-$i" "$other" "$UID_OLD" elsewhere-data elsewhere-data "2020-01-0${i}T00:00:00Z" 0
  done
}

# ---- Runs and assertions ------------------------------------------------------
fail() {
  echo "ASSERTION FAILED: $*"
  exit 1
}

# run TIER JOB_UID: one pod of one Job. Sets RC and ELAPSED. The hard limit only
# ends a hang: it is far above the longest real run.
LIMIT=600
run() {
  local start=$SECONDS
  RC=0
  mkdir -p "$D/tmp"
  timeout -k 5 "$LIMIT" env -i PATH="$BIN" TMPDIR="$D/tmp" STUB_DIR="$S" \
    SNAPSHOT_TIER="$1" SNAPSHOT_CLASS=ceph-rbd SNAPSHOT_KEEP="$(keep_for "$1")" SNAPSHOT_JOB_UID="$2" \
    "$BIN/sh" "$SCRIPT" >> "$D/output" 2>&1 || RC=$?
  ELAPSED=$((SECONDS - start))
  echo "--- run of Job $2 ended: exit=$RC elapsed=${ELAPSED}s ($S)" >> "$D/output"
  [ "$RC" != 124 ] && [ "$RC" != 137 ] || fail "hard time limit of $LIMIT s reached"
  [ ! -e "$S/unknown" ] || fail "the script made a call that the stand-in kubectl does not know"
}
succeeded() { [ "$RC" = 0 ] || fail "expected exit 0, got $RC"; }
failed() { [ "$RC" != 0 ] || fail "expected a non-zero exit"; }

# calls PHASE [OUTCOME]: number of matching calls in $S.
calls() { awk -v p="$1" -v o="${2:-}" '$2 == p && (o == "" || $3 == o) { n++ } END { print n + 0 }' "$S/calls"; }
saved() { echo $(($(calls create ok) + $(calls create saved-error))); }
no_deletes() { [ "$(calls delete)" = 0 ] || fail "expected no delete call"; }

# new_snapshot NS CLAIM JOB_UID: the one snapshot of that claim from that Job.
new_snapshot() {
  local file found=()
  for file in "$S/snap/$1"/*; do
    if grep -qx "claim=$2" "$file" && grep -qx "job=$3" "$file"; then found+=("${file##*/}"); fi
  done
  [ "${#found[@]}" = 1 ] || fail "expected one snapshot of $1/$2 from Job $3, found ${#found[@]}: ${found[*]:-}"
  echo "${found[0]}"
}

# job_snapshots JOB_UID: number of snapshots that carry this Job's label.
job_snapshots() { { grep -lx "job=$1" "$S"/snap/*/* || true; } | wc -l; }

# final_state TIER JOB_UID: exactly one ready snapshot per eligible claim, read
# as ready, the newest ones retained, and nothing else changed.
final_state() {
  local tier="$1" uid="$2" keep entry ns claim source name file i want got
  keep="$(keep_for "$tier")"
  [ "$(job_snapshots "$uid")" = "${#ELIGIBLE[@]}" ] ||
    fail "expected ${#ELIGIBLE[@]} snapshots from Job $uid, found $(job_snapshots "$uid")"
  for entry in "${ELIGIBLE[@]}"; do
    read -r ns claim source <<< "$entry"
    name="$(new_snapshot "$ns" "$claim" "$uid")" || fail "$name"
    file="$S/snap/$ns/$name"
    grep -qx reads=0 "$file" || fail "$ns/$name is not ready"
    grep -qx "schedule=$tier" "$file" || fail "$ns/$name has a wrong schedule label"
    grep -qx "source=$source" "$file" || fail "$ns/$name has a wrong source label"
    grep -q " ready ok true $ns/$name\$" "$S/calls" || fail "$ns/$name was not read as ready"
    want="$({
      echo "$name"
      for ((i = 4; i <= keep + 2; i++)); do echo "old-${claim:0:20}-$i"; done
    } | sort)"
    got="$({ grep -lx "source=$source" "$S/snap/$ns"/* | xargs grep -lx "schedule=$tier" | sed 's|.*/||'; } | sort)"
    [ "$want" = "$got" ] || fail "wrong retention for $ns/$claim (keep $keep): $got"
  done
  [ -f "$S/snap/vaultwarden/old-unmounted" ] || fail "the last snapshot of an unmounted claim is gone"
  [ -f "$S/snap/vaultwarden/manual" ] || fail "an unscheduled snapshot is gone"
  got=("$S"/snap/elsewhere/*)
  [ "${#got[@]}" = 9 ] || fail "snapshots of the other tier changed"
}

# summary [EXIT_CODES ELAPSED]: the PASS line detail, from the call log.
summary() {
  echo "exit=${1:-$RC} elapsed=${2:-$ELAPSED}s attempts=$(wc -l < "$S/calls") creates=$(saved) deletes=$(calls delete ok)" > "$D/result"
}

# ---- Scenarios ----------------------------------------------------------------
# Each runs in its own subshell with D as its directory and writes $D/result
# only after every assertion held.

one_reject_recovers() {
  fixtures critical
  echo 1 > "$S/reject/create@vaultwarden-data"
  run critical "$UID_A"
  succeeded
  [ "$(calls create rejected)" = 1 ] || fail "the create was not rejected once"
  final_state critical "$UID_A"
  summary
}

second_pod_no_duplicate() {
  local codes elapsed entry ns claim source
  fixtures critical
  # First pod: one create succeeds, one is saved but returns an error, and the
  # third stays rejected.
  echo 1 > "$S/save-error/create@pharos-data"
  echo -1 > "$S/reject/create@vaultwarden-data"
  run critical "$UID_A"
  failed
  no_deletes
  [ "$(calls create saved-error)" = 1 ] && [ "$(job_snapshots "$UID_A")" = 2 ] ||
    fail "the first pod did not stop after two saved creates"
  codes="$RC" elapsed="$ELAPSED"
  rm "$S/reject/create@vaultwarden-data"
  run critical "$UID_A"
  succeeded
  final_state critical "$UID_A"
  codes+=",$RC" elapsed=$((elapsed + ELAPSED))
  run critical "$UID_B"
  succeeded
  codes+=",$RC" elapsed=$((elapsed + ELAPSED))
  for entry in "${ELIGIBLE[@]}"; do
    read -r ns claim source <<< "$entry"
    first="$(new_snapshot "$ns" "$claim" "$UID_A")" || fail "$first"
    second="$(new_snapshot "$ns" "$claim" "$UID_B")" || fail "$second"
    [ "$first" != "$second" ] || fail "two Jobs used the name $first"
  done
  summary "$codes" "$elapsed"
}

persistent_reject_no_prune() {
  local backoff
  fixtures critical
  echo -1 > "$S/reject/create@vaultwarden-data"
  run critical "$UID_A"
  failed
  no_deletes
  backoff="$(awk '$2 == "create" && $3 == "rejected" { if (!first) first = $1; last = $1 }
    END { print int((last - first) / 1000000) }' "$S/calls")"
  [ "$backoff" -ge 60 ] || fail "only ${backoff} s between the first and last rejected create"
  summary
  sed -i "s/\$/ backoff=${backoff}s/" "$D/result"
}

persistent_list_fails() { # phase
  fixtures critical
  echo -1 > "$S/reject/$1"
  run critical "$UID_A"
  failed
  no_deletes
  [ "$(calls "$1" rejected)" -gt 1 ] || fail "the $1 list was not retried"
  summary
}

transient_list_recovers() { # phase
  fixtures critical
  echo 1 > "$S/reject/$1"
  run critical "$UID_A"
  succeeded
  [ "$(calls "$1" rejected)" = 1 ] || fail "the $1 list was not rejected once"
  final_state critical "$UID_A"
  summary
}

preflight_own_job() {
  fixtures critical
  put_snapshot vaultwarden "vaultwarden-data.critical.$UID_A" critical "$UID_A" vaultwarden-data vaultwarden-data \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 1
  # Unready, but not a scheduled snapshot.
  put_snapshot pharos manual-unready "" "" pharos-data pharos-data 2019-01-01T00:00:00Z -1
  run critical "$UID_A"
  succeeded
  [ "$(calls create already-exists)" = 1 ] || fail "the existing snapshot was not reused"
  final_state critical "$UID_A"
  summary
}

preflight_stops() { # job label of the unready snapshot, possibly empty
  fixtures critical
  put_snapshot elsewhere stuck standard "$1" elsewhere-data elsewhere-data 2020-02-01T00:00:00Z -1
  run critical "$UID_A"
  failed
  no_deletes
  [ "$(calls create)" = 0 ] || fail "expected no create call"
  grep -qx 'elsewhere/stuck' "$D/output" || fail "the preflight did not name the stuck snapshot"
  summary
}

api_pause() { # tier phase
  fixtures "$1"
  echo "$2" > "$S/pause-at"
  run "$1" "$UID_A"
  succeeded
  [ -f "$S/pause-start" ] && [ "$(calls "$2" rejected)" -gt 0 ] || fail "the pause did not start at $2"
  [ "$ELAPSED" -ge 29 ] || fail "the run ended after ${ELAPSED} s, before the pause did"
  final_state "$1" "$UID_A"
  summary
}

never_ready() {
  fixtures critical
  : > "$S/never-ready/vaultwarden-data"
  run critical "$UID_A"
  failed
  no_deletes
  [ "$ELAPSED" -ge 179 ] || fail "gave up after ${ELAPSED} s, before the 180 s readiness wait"
  grep -q '^TIMEOUT waiting for vaultwarden/' "$D/output" || fail "did not fail on the unready snapshot"
  summary
}

controller_never_available() {
  fixtures critical
  : > "$S/controller-down"
  run critical "$UID_A"
  failed
  no_deletes
  [ "$(calls create)" = 0 ] || fail "expected no create call"
  [ "$ELAPSED" -ge 119 ] || fail "gave up after ${ELAPSED} s, before the 120 s controller wait"
  summary
}

# ---- Execute ------------------------------------------------------------------
# "check id|scenario|function and arguments"
SCENARIOS=(
  "one-reject-recovers|one rejected create|one_reject_recovers"
  "second-pod-no-duplicate|second pod of one Job, then another Job|second_pod_no_duplicate"
  "persistent-reject-no-prune|create stays rejected|persistent_reject_no_prune"
)
for phase in namespaces pods pvcs; do
  SCENARIOS+=(
    "failed-list-not-success|$phase list fails for good|persistent_list_fails $phase"
    "failed-list-not-success|$phase list fails once|transient_list_recovers $phase"
  )
done
SCENARIOS+=(
  "preflight-own-job-only|unready snapshot of this Job|preflight_own_job"
  "preflight-own-job-only|unready snapshot of another Job|preflight_stops $UID_B"
  "preflight-own-job-only|unready snapshot without a Job label|preflight_stops ''"
)
for tier in critical standard; do
  for phase in controller preflight namespaces pods pvcs create ready prune delete; do
    SCENARIOS+=("api-pause-any-phase|$tier, pause from the $phase call|api_pause $tier $phase")
  done
done
SCENARIOS+=(
  "real-fault-still-fails|snapshot never ready|never_ready"
  "real-fault-still-fails|controller never available|controller_never_available"
)
EXPECTED=32

echo "Running ${#SCENARIOS[@]} snapshot script scenarios (attempts = kubectl calls, creates and deletes = snapshots saved and removed)"
pids=()
for i in "${!SCENARIOS[@]}"; do
  IFS='|' read -r _ _ command <<< "${SCENARIOS[$i]}"
  mkdir "$TMP/$i"
  (
    D="$TMP/$i"
    S="$D/state"
    eval "$command"
  ) > "$TMP/$i/assertions" 2>&1 &
  pids+=("$!")
done

passed=0
for i in "${!SCENARIOS[@]}"; do
  IFS='|' read -r check scenario _ <<< "${SCENARIOS[$i]}"
  status=0
  wait "${pids[$i]}" || status=$?
  if [ "$status" = 0 ] && [ -s "$TMP/$i/result" ]; then
    echo "PASS: $check / $scenario: $(< "$TMP/$i/result")"
    passed=$((passed + 1))
  else
    echo "FAIL: $check / $scenario"
    cat "$TMP/$i/assertions"
    echo "--- script output"
    cat "$TMP/$i/output" 2>/dev/null || true
    echo "--- call log (microseconds, phase, outcome, detail)"
    cat "$TMP/$i/state/calls" 2>/dev/null || true
    echo "--- end of $check / $scenario"
  fi
done

echo "Snapshot script scenarios: expected $EXPECTED, passed $passed"
[ "$passed" = "$EXPECTED" ] && [ "${#SCENARIOS[@]}" = "$EXPECTED" ]
