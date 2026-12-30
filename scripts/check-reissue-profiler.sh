#!/bin/sh
# Runs ansible/playbooks/reissue_nixos_vm_machine_cert.yml unmodified across
# the 13 reissue-profiler-ci-cases using real ansible-playbook and real
# systemd-analyze with local stubs and a disposable loopback HTTPS endpoint.
#
# Never contacts real hosts or step-ca, decrypts secrets, issues certificates,
# or writes under /etc. POSIX sh only (AGENTS.md rule 8).
set -eu

PLAYBOOK="${PLAYBOOK:-ansible/playbooks/reissue_nixos_vm_machine_cert.yml}"
if [ $# -gt 0 ]; then
  PLAYBOOK="$1"
fi

if [ ! -f "$PLAYBOOK" ]; then
  echo "FAIL: playbook not found: $PLAYBOOK" >&2
  exit 1
fi

for tool in ansible-playbook systemd-analyze openssl curl jq awk sed grep; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL: missing required tool: $tool" >&2
    exit 1
  fi
done

REAL_SYSTEMD_ANALYZE="$(command -v systemd-analyze)"
BASE_PATH="$PATH"

WORK="$(mktemp -d)"
TARGET_NAME="dummy-profiler-ci-$$"
CERT_LOCAL_DIR="/tmp/${TARGET_NAME}-cert-reissue"
SERVER_PID=""

cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK" "$CERT_LOCAL_DIR"
}
trap cleanup EXIT INT TERM

# Empty common role and empty ansible.cfg so the real role and ansible/ansible.cfg never load.
mkdir -p "$WORK/roles/common/tasks" "$WORK/stubs" "$WORK/wrap" "$WORK/tls" "$WORK/www" "$WORK/cases"
: >"$WORK/ansible.cfg"
: >"$WORK/roles/common/tasks/main.yml"
printf 'localhost ansible_connection=local\n' >"$WORK/inventory"
printf 'dummy-root-ca\n' >"$WORK/www/roots.pem"
printf 'present\n' >"$WORK/present-marker"

# Runtime-only self-signed certificate for loopback HTTPS.
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$WORK/tls/key.pem" \
  -out "$WORK/tls/cert.pem" \
  -days 1 \
  -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1

# Start disposable loopback HTTPS server serving dummy roots.pem.
HTTPS_PORT=""
port_base=$((18000 + ($$ % 10000)))
attempt=0
while [ "$attempt" -lt 25 ]; do
  cand=$((port_base + attempt))
  (
    cd "$WORK/www"
    exec openssl s_server \
      -accept "127.0.0.1:${cand}" \
      -cert "$WORK/tls/cert.pem" \
      -key "$WORK/tls/key.pem" \
      -WWW \
      </dev/null >"$WORK/tls/server.log" 2>&1
  ) &
  pid=$!
  ready=0
  tries=0
  while [ "$tries" -lt 20 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    if curl -skf --max-time 1 "https://127.0.0.1:${cand}/roots.pem" >/dev/null 2>&1; then
      ready=1
      break
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  if [ "$ready" -eq 1 ]; then
    SERVER_PID="$pid"
    HTTPS_PORT="$cand"
    break
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  attempt=$((attempt + 1))
done

if [ -z "$HTTPS_PORT" ]; then
  echo "FAIL: could not start disposable loopback HTTPS server" >&2
  exit 1
fi

jq -n \
  --arg name "$TARGET_NAME" \
  --argjson port "$HTTPS_PORT" \
  '{
    vm_key: "dummy_target",
    vm: {
      step_ca: { ip: "127.0.0.1", ports: { https: $port } },
      dummy_target: { name: $name, ip: "192.0.2.10" }
    },
    secrets: {
      step_ca: { provisioner_password: "dummy-ci-password" }
    }
  }' >"$WORK/vars.json"

# Stubs: step, scp, ssh, install, systemctl.
cat >"$WORK/stubs/step" <<'EOF'
#!/bin/sh
printf 'STEP %s\n' "$*" >>"$CASE_LOG_DIR/events.log"
if [ "${1:-}" = "ca" ] && [ "${2:-}" = "certificate" ] && [ -n "${4:-}" ] && [ -n "${5:-}" ]; then
  printf 'dummy-cert\n' >"$4"
  printf 'dummy-key\n' >"$5"
fi
exit 0
EOF

cat >"$WORK/stubs/scp" <<'EOF'
#!/bin/sh
printf 'SCP %s\n' "$*" >>"$CASE_LOG_DIR/events.log"
exit 0
EOF

cat >"$WORK/stubs/ssh" <<'EOF'
#!/bin/sh
last=""
for arg in "$@"; do
  last="$arg"
done
exec sh -c "$last"
EOF

cat >"$WORK/stubs/install" <<'EOF'
#!/bin/sh
printf 'INSTALL %s\n' "$*" >>"$CASE_LOG_DIR/events.log"
exit 0
EOF

cat >"$WORK/stubs/systemctl" <<'EOF'
#!/bin/sh
set -u

record_and_exit() {
  _rc="$1"
  shift
  printf 'SYSTEMCTL rc=%s %s\n' "$_rc" "$*" >>"$CASE_LOG_DIR/events.log"
  printf 'rc=%s systemctl %s\n' "$_rc" "$*" >>"$CASE_LOG_DIR/systemctl.log"
  exit "$_rc"
}

sub="${1:-}"
case "$sub" in
  stop)
    record_and_exit 0 "$@"
    ;;
  restart)
    _rc=0
    for _arg in "$@"; do
      if [ "$_arg" = "otel-profiler.service" ] && [ "${CASE_RESTART_RC:-0}" -ne 0 ]; then
        _rc="$CASE_RESTART_RC"
      fi
    done
    if [ "$_rc" -ne 0 ]; then
      printf 'Job for otel-profiler.service failed.\n' >&2
    fi
    record_and_exit "$_rc" "$@"
    ;;
  is-active)
    shift
    for _unit in "$@"; do
      printf 'active\n'
    done
    record_and_exit 0 is-active "$@"
    ;;
  cat)
    _unit="${2:-}"
    if [ "$_unit" = "vault-agent.service" ]; then
      record_and_exit 1 "$@"
    fi
    if [ "$_unit" = "otel-profiler.service" ] && [ "${CASE_LOAD_STATE:-loaded}" = "loaded" ]; then
      record_and_exit 0 "$@"
    fi
    if [ "$_unit" = "otel-profiler.service" ]; then
      record_and_exit 1 "$@"
    fi
    record_and_exit 0 "$@"
    ;;
  show)
    _has_value=0
    _want_load=0
    _want_active=0
    _want_cond=0
    _unit=""
    for _arg in "$@"; do
      case "$_arg" in
        show) ;;
        --value) _has_value=1 ;;
        --property=*)
          _props="${_arg#--property=}"
          case ",$_props," in *,LoadState,*) _want_load=1 ;; esac
          case ",$_props," in *,ActiveState,*) _want_active=1 ;; esac
          case ",$_props," in *,ConditionResult,*) _want_cond=1 ;; esac
          ;;
        -*) ;;
        *) _unit="$_arg" ;;
      esac
    done

    if [ "$_unit" = "vault-agent.service" ]; then
      if [ "$_has_value" -eq 1 ]; then
        if [ "$_want_load" -eq 1 ]; then printf 'not-found\n'; fi
        if [ "$_want_active" -eq 1 ]; then printf 'inactive\n'; fi
        if [ "$_want_cond" -eq 1 ]; then printf 'no\n'; fi
      else
        if [ "$_want_load" -eq 1 ]; then printf 'LoadState=not-found\n'; fi
        if [ "$_want_active" -eq 1 ]; then printf 'ActiveState=inactive\n'; fi
        if [ "$_want_cond" -eq 1 ]; then printf 'ConditionResult=no\n'; fi
      fi
      record_and_exit 0 "$@"
    fi

    if [ "$_unit" = "otel-profiler.service" ]; then
      if [ "$_has_value" -eq 1 ] && [ "$_want_load" -eq 1 ] && [ "$_want_active" -eq 0 ] && [ "$_want_cond" -eq 0 ]; then
        if [ "${CASE_INSTALL_QUERY_RC:-0}" -ne 0 ]; then
          printf 'Failed to get properties: stub install query error\n' >&2
          record_and_exit "$CASE_INSTALL_QUERY_RC" "$@"
        fi
        printf '%s\n' "$CASE_LOAD_STATE"
        record_and_exit 0 "$@"
      fi
      if [ "$_want_load" -eq 1 ] && [ "$_want_active" -eq 1 ]; then
        if [ "${CASE_VERIFY_QUERY_RC:-0}" -ne 0 ]; then
          printf 'Failed to get properties: stub verify query error\n' >&2
          record_and_exit "$CASE_VERIFY_QUERY_RC" "$@"
        fi
      fi
      if [ "$_has_value" -eq 1 ]; then
        if [ "$_want_load" -eq 1 ]; then printf '%s\n' "$CASE_LOAD_STATE"; fi
        if [ "$_want_active" -eq 1 ]; then printf '%s\n' "$CASE_ACTIVE_STATE"; fi
        if [ "$_want_cond" -eq 1 ] && [ "${CASE_STALE_COND_NO:-0}" -eq 1 ]; then printf 'no\n'; fi
      else
        if [ "$_want_load" -eq 1 ]; then printf 'LoadState=%s\n' "$CASE_LOAD_STATE"; fi
        if [ "$_want_active" -eq 1 ]; then printf 'ActiveState=%s\n' "$CASE_ACTIVE_STATE"; fi
        if [ "$_want_cond" -eq 1 ] && [ "${CASE_STALE_COND_NO:-0}" -eq 1 ]; then printf 'ConditionResult=no\n'; fi
      fi
      record_and_exit 0 "$@"
    fi

    if [ "$_has_value" -eq 1 ]; then
      if [ "$_want_load" -eq 1 ]; then printf 'loaded\n'; fi
      if [ "$_want_active" -eq 1 ]; then printf 'active\n'; fi
    else
      if [ "$_want_load" -eq 1 ]; then printf 'LoadState=loaded\n'; fi
      if [ "$_want_active" -eq 1 ]; then printf 'ActiveState=active\n'; fi
    fi
    record_and_exit 0 "$@"
    ;;
  *)
    printf 'unexpected systemctl call: %s\n' "$*" >&2
    record_and_exit 1 "$@"
    ;;
esac
EOF

# Pass-through wrapper for real systemd-analyze: never alters stdout, stderr, or exit status.
cat >"$WORK/wrap/systemd-analyze" <<EOF
#!/bin/sh
set -u
_rc=0
"$REAL_SYSTEMD_ANALYZE" "\$@" >"\$CASE_LOG_DIR/analyze.out" 2>"\$CASE_LOG_DIR/analyze.err" || _rc=\$?
printf '%s\n' "\$_rc" >"\$CASE_LOG_DIR/analyze.rc"
cat "\$CASE_LOG_DIR/analyze.out"
cat "\$CASE_LOG_DIR/analyze.err" >&2
exit "\$_rc"
EOF

chmod 0755 "$WORK/stubs/"* "$WORK/wrap/systemd-analyze"

# Build a PATH that contains no systemd-analyze binary at all for analyze-missing.
NO_ANALYZE_PATH=""
old_ifs="$IFS"
IFS=":"
idx=0
for dir in $BASE_PATH; do
  [ -n "$dir" ] || continue
  if [ -e "$dir/systemd-analyze" ] || [ -L "$dir/systemd-analyze" ]; then
    filtered="$WORK/no-analyze-bin-$idx"
    mkdir -p "$filtered"
    for entry in "$dir"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name="${entry##*/}"
      if [ "$name" != "systemd-analyze" ]; then
        ln -s "$entry" "$filtered/$name"
      fi
    done
    dir="$filtered"
    idx=$((idx + 1))
  fi
  if [ -z "$NO_ANALYZE_PATH" ]; then
    NO_ANALYZE_PATH="$dir"
  else
    NO_ANALYZE_PATH="$NO_ANALYZE_PATH:$dir"
  fi
done
IFS="$old_ifs"

sanitize_line() {
  printf '%s' "$1" | tr '\r\n"' "  '" | sed 's/  */ /g; s/^ //; s/ $//'
}

contains() {
  case "$1" in
    *"$2"*) return 0 ;;
    *) return 1 ;;
  esac
}

extract_fatal_info() {
  _file="$1"
  awk '
    /^TASK \[.*\]/ {
      t = $0
      sub(/^TASK \[/, "", t)
      sub(/\].*$/, "", t)
      current = t
    }
    /^fatal: \[/ {
      count++
      last_task = current
      last_line = $0
    }
    END {
      if (count == 0) {
        print "0|none|"
      } else {
        print count "|" last_task "|" last_line
      }
    }
  ' "$_file"
}

extract_fatal_stderr() {
  _line="$1"
  _json="${_line#*=> }"
  if [ "$_json" != "$_line" ]; then
    printf '%s' "$_json" | jq -r '([.stderr, .msg] | map(select(. != null and . != "")) | join(" "))' 2>/dev/null || printf '%s' "$_json"
  fi
}

setup_unit_dir() {
  _dir="$1"
  _mode="$2"
  mkdir -p "$_dir"
  if [ "$_mode" = "none" ]; then
    return 0
  fi
  cat >"$_dir/multi-user.target" <<'EOF'
[Unit]
Description=Dummy multi-user target
EOF
  case "$_mode" in
    unmet-wanted)
      cat >"$_dir/otel-profiler.service" <<EOF
[Unit]
Description=Dummy profiler
ConditionPathExists=$WORK/does-not-exist-condition
[Service]
ExecStart=/bin/true
EOF
      mkdir -p "$_dir/multi-user.target.wants"
      ln -s ../otel-profiler.service "$_dir/multi-user.target.wants/otel-profiler.service"
      ;;
    unmet-unreferenced)
      cat >"$_dir/otel-profiler.service" <<EOF
[Unit]
Description=Dummy profiler
ConditionPathExists=$WORK/does-not-exist-condition
[Service]
ExecStart=/bin/true
EOF
      ;;
    met-wanted)
      cat >"$_dir/otel-profiler.service" <<EOF
[Unit]
Description=Dummy profiler
ConditionPathExists=$WORK/present-marker
[Service]
ExecStart=/bin/true
EOF
      mkdir -p "$_dir/multi-user.target.wants"
      ln -s ../otel-profiler.service "$_dir/multi-user.target.wants/otel-profiler.service"
      ;;
    met-unreferenced)
      cat >"$_dir/otel-profiler.service" <<EOF
[Unit]
Description=Dummy profiler
ConditionPathExists=$WORK/present-marker
[Service]
ExecStart=/bin/true
EOF
      ;;
    assert-only)
      cat >"$_dir/otel-profiler.service" <<EOF
[Unit]
Description=Dummy profiler
ConditionPathExists=$WORK/present-marker
AssertPathExists=$WORK/does-not-exist-assert
[Service]
ExecStart=/bin/true
EOF
      ;;
  esac
}

REPORT_FILE="$WORK/report.txt"
: >"$REPORT_FILE"
passed=0
failed=0

# run_case <id> <load_state> <active_state> <install_q_rc> <verify_q_rc> <restart_rc> <stale_cond> <unit_mode> <hide_analyze>
run_case() {
  _id="$1"
  _load="$2"
  _active="$3"
  _iq_rc="$4"
  _vq_rc="$5"
  _r_rc="$6"
  _stale="$7"
  _unit_mode="$8"
  _hide_analyze="$9"

  CASE_LOG_DIR="$WORK/cases/$_id"
  mkdir -p "$CASE_LOG_DIR"
  : >"$CASE_LOG_DIR/events.log"
  : >"$CASE_LOG_DIR/systemctl.log"
  : >"$CASE_LOG_DIR/analyze.out"
  : >"$CASE_LOG_DIR/analyze.err"

  _unit_dir="$CASE_LOG_DIR/units"
  setup_unit_dir "$_unit_dir" "$_unit_mode"

  if [ "$_hide_analyze" -eq 1 ]; then
    _case_path="$WORK/stubs:$NO_ANALYZE_PATH"
  else
    _case_path="$WORK/stubs:$WORK/wrap:$BASE_PATH"
  fi

  _play_exit=0
  PATH="$_case_path" \
  CASE_LOG_DIR="$CASE_LOG_DIR" \
  CASE_LOAD_STATE="$_load" \
  CASE_ACTIVE_STATE="$_active" \
  CASE_INSTALL_QUERY_RC="$_iq_rc" \
  CASE_VERIFY_QUERY_RC="$_vq_rc" \
  CASE_RESTART_RC="$_r_rc" \
  CASE_STALE_COND_NO="$_stale" \
  SYSTEMD_UNIT_PATH="$_unit_dir" \
  ANSIBLE_CONFIG="$WORK/ansible.cfg" \
  ANSIBLE_ROLES_PATH="$WORK/roles" \
  ANSIBLE_LOCAL_TEMP="$CASE_LOG_DIR/ansible-tmp" \
  ANSIBLE_HOST_KEY_CHECKING=False \
  ANSIBLE_RETRY_FILES_ENABLED=False \
  ANSIBLE_STDOUT_CALLBACK=default \
  ANSIBLE_NOCOLOR=1 \
  ANSIBLE_FORCE_COLOR=0 \
  ansible-playbook -i "$WORK/inventory" -e "@$WORK/vars.json" "$PLAYBOOK" \
    >"$CASE_LOG_DIR/play.out" 2>&1 || _play_exit=$?

  _fatal_raw="$(extract_fatal_info "$CASE_LOG_DIR/play.out")"
  _fatal_count="${_fatal_raw%%|*}"
  _fatal_rest="${_fatal_raw#*|}"
  _failed_task="${_fatal_rest%%|*}"
  _fatal_line="${_fatal_rest#*|}"

  _restarts="$(awk '
    $1 == "SYSTEMCTL" && $3 == "restart" {
      for (i = 4; i <= NF; i++) {
        if ($i == "otel-profiler.service") c++
      }
    }
    END { print c + 0 }
  ' "$CASE_LOG_DIR/events.log")"

  _installs="$(awk '
    $1 == "INSTALL" {
      if ($0 ~ /\/etc\/ssl\/certs\/machine\.crt/ ||
          $0 ~ /\/etc\/ssl\/private\/machine\.key/ ||
          $0 ~ /\/etc\/ssl\/certs\/step-ca-root\.crt/) c++
    }
    END { print c + 0 }
  ' "$CASE_LOG_DIR/events.log")"

  _restart_after_installs="$(awk '
    $1 == "INSTALL" {
      if ($0 ~ /\/etc\/ssl\/certs\/machine\.crt/) seen_crt = 1
      if ($0 ~ /\/etc\/ssl\/private\/machine\.key/) seen_key = 1
      if ($0 ~ /\/etc\/ssl\/certs\/step-ca-root\.crt/) seen_ca = 1
      if ($0 ~ /\/etc\/ssl\/certs\/machine\.crt/ ||
          $0 ~ /\/etc\/ssl\/private\/machine\.key/ ||
          $0 ~ /\/etc\/ssl\/certs\/step-ca-root\.crt/) {
        inst++
        last_inst = NR
      }
    }
    $1 == "SYSTEMCTL" && $3 == "restart" {
      for (i = 4; i <= NF; i++) {
        if ($i == "otel-profiler.service" && first_restart == 0) first_restart = NR
      }
    }
    END {
      if (inst == 3 && seen_crt && seen_key && seen_ca && first_restart > last_inst) print 1; else print 0
    }
  ' "$CASE_LOG_DIR/events.log")"

  _analyze_exit="none"
  if [ -f "$CASE_LOG_DIR/analyze.rc" ]; then
    _analyze_exit="$(cat "$CASE_LOG_DIR/analyze.rc")"
  fi
  _analyze_text="$(cat "$CASE_LOG_DIR/analyze.out" "$CASE_LOG_DIR/analyze.err")"
  _fatal_stderr="$(extract_fatal_stderr "$_fatal_line")"
  _sys_fail_line="$(awk '/^rc=[1-9]/ && /otel-profiler\.service/ { sub(/^rc=/, ""); rc=$1; $1=""; sub(/^ /, ""); line=$0 " exit " rc } END { print line }' "$CASE_LOG_DIR/systemctl.log")"

  # Pick the diagnostic evidence line per case contract.
  _evidence=""
  case "$_id" in
    present)
      _evidence="installs=${_installs} restart_after_installs=${_restart_after_installs}"
      ;;
    absent)
      _evidence="LoadState=not-found restarts=${_restarts}"
      ;;
    query-error-install|query-error-verify|restart-error)
      _evidence="$_sys_fail_line"
      [ -n "$_evidence" ] || _evidence="$_fatal_stderr"
      ;;
    condition-skip-wanted|condition-skip-unreferenced)
      _evidence="$_analyze_text"
      ;;
    activating|condition-met-inactive-wanted|condition-met-inactive-unreferenced|analyze-missing|assert-only|stale-condition-result)
      _evidence="$_fatal_stderr"
      ;;
  esac
  _evidence="$(sanitize_line "$_evidence")"
  [ -n "$_evidence" ] || _evidence="none"

  _ok=1
  _reasons=""
  fail_reason() {
    _ok=0
    if [ -z "$_reasons" ]; then
      _reasons="$1"
    else
      _reasons="$_reasons, $1"
    fi
  }

  case "$_id" in
    present)
      [ "$_play_exit" -eq 0 ] || fail_reason "play_exit=$_play_exit!=0"
      [ "$_fatal_count" -eq 0 ] || fail_reason "fatal_count=$_fatal_count!=0"
      [ "$_failed_task" = "none" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      [ "$_restart_after_installs" -eq 1 ] || fail_reason "restart_not_after_three_installs"
      ;;
    absent)
      [ "$_play_exit" -eq 0 ] || fail_reason "play_exit=$_play_exit!=0"
      [ "$_fatal_count" -eq 0 ] || fail_reason "fatal_count=$_fatal_count!=0"
      [ "$_failed_task" = "none" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 0 ] || fail_reason "restarts=$_restarts!=0"
      ;;
    query-error-install)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Install the fresh machine identity" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 0 ] || fail_reason "restarts=$_restarts!=0"
      contains "$_evidence" "systemctl show" || fail_reason "evidence_missing_systemctl_show"
      contains "$_evidence" "exit 42" || fail_reason "evidence_missing_exit_42"
      ;;
    query-error-verify)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Verify the optional profiler is active or intentionally skipped" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      contains "$_evidence" "systemctl show" || fail_reason "evidence_missing_systemctl_show"
      contains "$_evidence" "exit 42" || fail_reason "evidence_missing_exit_42"
      ;;
    restart-error)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Install the fresh machine identity" ] || fail_reason "failed_task=$_failed_task"
      contains "$_evidence" "systemctl restart otel-profiler.service" || fail_reason "evidence_missing_systemctl_restart"
      contains "$_evidence" "exit $_r_rc" || fail_reason "evidence_missing_exit_${_r_rc}"
      ;;
    activating)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Verify the optional profiler is active or intentionally skipped" ] || fail_reason "failed_task=$_failed_task"
      contains "$_evidence" "unexpected ActiveState=activating" || fail_reason "evidence_missing_unexpected_activating"
      ;;
    condition-skip-wanted|condition-skip-unreferenced)
      [ "$_play_exit" -eq 0 ] || fail_reason "play_exit=$_play_exit!=0"
      [ "$_fatal_count" -eq 0 ] || fail_reason "fatal_count=$_fatal_count!=0"
      [ "$_failed_task" = "none" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      [ "$_analyze_exit" = "1" ] || fail_reason "analyze_exit=$_analyze_exit!=1"
      contains "$_evidence" "Conditions failed." || fail_reason "evidence_missing_conditions_failed"
      ;;
    condition-met-inactive-wanted|condition-met-inactive-unreferenced|stale-condition-result)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Verify the optional profiler is active or intentionally skipped" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      [ "$_analyze_exit" = "0" ] || fail_reason "analyze_exit=$_analyze_exit!=0"
      contains "$_evidence" "rc=0" || fail_reason "evidence_missing_rc_0"
      contains "$_evidence" "Conditions succeeded." || fail_reason "evidence_missing_conditions_succeeded"
      ;;
    analyze-missing)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Verify the optional profiler is active or intentionally skipped" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      [ "$_analyze_exit" = "none" ] || fail_reason "analyze_exit=$_analyze_exit!=none"
      contains "$_evidence" "rc=127" || fail_reason "evidence_missing_rc_127"
      ;;
    assert-only)
      [ "$_play_exit" -ne 0 ] || fail_reason "play_exit=0"
      [ "$_fatal_count" -eq 1 ] || fail_reason "fatal_count=$_fatal_count!=1"
      [ "$_failed_task" = "Verify the optional profiler is active or intentionally skipped" ] || fail_reason "failed_task=$_failed_task"
      [ "$_restarts" -eq 1 ] || fail_reason "restarts=$_restarts!=1"
      [ "$_analyze_exit" = "1" ] || fail_reason "analyze_exit=$_analyze_exit!=1"
      contains "$_evidence" "Asserts failed." || fail_reason "evidence_missing_asserts_failed"
      ! contains "$_evidence" "Conditions failed." || fail_reason "evidence_has_conditions_failed"
      ;;
  esac

  if [ "$_ok" -eq 1 ]; then
    _result="PASS"
    passed=$((passed + 1))
  else
    _result="FAIL"
    failed=$((failed + 1))
    echo "=== FAIL OUTPUT: ${_id} (${_reasons}) ==="
    cat "$CASE_LOG_DIR/play.out"
    if [ -s "$CASE_LOG_DIR/systemctl.log" ]; then
      echo "--- systemctl calls ---"
      cat "$CASE_LOG_DIR/systemctl.log"
    fi
    echo "=== END FAIL OUTPUT: ${_id} ==="
  fi

  printf 'CASE %s result=%s play_exit=%s failed_task="%s" restarts=%s analyze_exit=%s evidence="%s"\n' \
    "$_id" "$_result" "$_play_exit" "$_failed_task" "$_restarts" "$_analyze_exit" "$_evidence" \
    >>"$REPORT_FILE"
}

run_case present                             loaded    active     0  0 0 0 none               0
run_case absent                              not-found inactive   0  0 0 0 none               0
run_case query-error-install                 loaded    active     42 0 0 0 none               0
run_case query-error-verify                  loaded    active     0  42 0 0 none              0
run_case restart-error                       loaded    active     0  0 5 0 none               0
run_case activating                          loaded    activating 0  0 0 0 none               0
run_case condition-skip-wanted               loaded    inactive   0  0 0 0 unmet-wanted       0
run_case condition-skip-unreferenced         loaded    inactive   0  0 0 0 unmet-unreferenced 0
run_case condition-met-inactive-wanted       loaded    inactive   0  0 0 0 met-wanted         0
run_case condition-met-inactive-unreferenced loaded    inactive   0  0 0 0 met-unreferenced   0
run_case analyze-missing                     loaded    inactive   0  0 0 0 met-wanted         1
run_case assert-only                         loaded    inactive   0  0 0 0 assert-only        0
run_case stale-condition-result              loaded    inactive   0  0 0 1 met-wanted         0

cat "$REPORT_FILE"
printf 'TOTAL cases=13 passed=%s failed=%s\n' "$passed" "$failed"

if [ "$failed" -ne 0 ]; then
  exit 1
fi
