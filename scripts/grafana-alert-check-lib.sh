# Shared setup for the Grafana alert checks (check-grafana-*-alerts.sh): a
# throwaway Grafana on loopback, the ClickHouse service and the rules API.
# Source it after "set -eu" and after REPO_ROOT is set.
#
# shellcheck shell=sh

GRAFANA_TF="${GRAFANA_TF:-$REPO_ROOT/tofu/k8s-platform/grafana.tf}"
CH_HOST="${CH_HOST:-clickhouse}"
CH_PORT="${CH_PORT:-8123}"
CH_USER="${CH_USER:-ci_reader}"
CH_PASSWORD="${CH_PASSWORD:-ci_ephemeral_clickhouse}"
CH_BASE_URL="http://${CH_HOST}:${CH_PORT}"
GRAFANA_HOME="${GRAFANA_HOME:-/usr/share/grafana}"
GRAFANA_CONFIG="${GRAFANA_CONFIG:-/etc/grafana/grafana.ini}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"
GRAFANA_URL="http://127.0.0.1:${GRAFANA_PORT}"
EXPECTED_GRAFANA_VERSION="${EXPECTED_GRAFANA_VERSION:-13.4.0}"
EVAL_TIMEOUT_SEC="${EVAL_TIMEOUT_SEC:-150}"
# Optional filter for the rules API, such as "?rule_uid=a&rule_uid=b".
RULES_QUERY=""

WORKDIR=""
GRAFANA_PID=""

cleanup() {
  if [ -n "$GRAFANA_PID" ] && kill -0 "$GRAFANA_PID" 2>/dev/null; then
    kill "$GRAFANA_PID" 2>/dev/null || true
    wait "$GRAFANA_PID" 2>/dev/null || true
  fi
  if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ]; then
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT INT TERM

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [ -n "$WORKDIR" ] && [ -f "$WORKDIR/last_rules.json" ]; then
    printf '%s\n' '--- Last /api/prometheus/grafana/api/v1/rules response ---' >&2
    cat "$WORKDIR/last_rules.json" >&2 || true
    printf '\n' >&2
  fi
  if [ -n "$WORKDIR" ] && [ -f "$WORKDIR/grafana.log" ]; then
    printf '%s\n' '--- Grafana log tail ---' >&2
    tail -n 80 "$WORKDIR/grafana.log" >&2 || true
  fi
  exit 1
}

log() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"
}

detect_http_client() {
  if command -v curl >/dev/null 2>&1; then
    HTTP_CLIENT="curl"
  elif command -v wget >/dev/null 2>&1; then
    HTTP_CLIENT="wget"
  else
    fail "Neither curl nor wget is available in this container."
  fi
  log "Using HTTP client: $HTTP_CLIENT"
}

http_get() {
  url="$1"
  if [ "$HTTP_CLIENT" = "curl" ]; then
    curl -fsS --max-time 20 "$url"
  else
    wget -qO- -T 20 "$url"
  fi
}

ch_query() {
  sql="$1"
  if [ "$HTTP_CLIENT" = "curl" ]; then
    curl -fsS --max-time 30 \
      -H "X-ClickHouse-User: $CH_USER" \
      -H "X-ClickHouse-Key: $CH_PASSWORD" \
      --data-binary "$sql" \
      "${CH_BASE_URL}/"
  else
    wget -qO- -T 30 \
      --header="X-ClickHouse-User: $CH_USER" \
      --header="X-ClickHouse-Key: $CH_PASSWORD" \
      --post-data="$sql" \
      "${CH_BASE_URL}/"
  fi
}

# Flattens arbitrary JSON on stdin into tab-separated "path<TAB>value" lines.
# Handles minified/pretty JSON, nested objects/arrays, escapes, booleans, nulls, numbers.
json_flatten() {
  awk '
  function unescape(s,    out, i, c, n) {
    out = ""
    n = length(s)
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == "\\" && i < n) {
        i++
        c = substr(s, i, 1)
        if (c == "n") out = out "\n"
        else if (c == "t") out = out "\t"
        else if (c == "r") out = out "\r"
        else if (c == "b") out = out "\b"
        else if (c == "f") out = out "\f"
        else out = out c
      } else {
        out = out c
      }
    }
    return out
  }
  function push_path(p, seg) {
    return (p == "" ? seg : p "." seg)
  }
  function next_val_path(    cur_t, cur_p, idx) {
    cur_t = st_type[depth]
    cur_p = st_path[depth]
    if (cur_t == "obj") {
      return push_path(cur_p, st_key[depth])
    }
    if (cur_t == "arr") {
      idx = st_idx[depth]
      st_idx[depth] = idx + 1
      return cur_p "[" idx "]"
    }
    return cur_p
  }
  BEGIN {
    buf = ""
  }
  {
    buf = buf $0 "\n"
  }
  END {
    len = length(buf)
    pos = 1
    depth = 0
    st_type[0] = "root"
    st_path[0] = ""
    st_expect[0] = "val"
    st_key[0] = ""
    st_idx[0] = 0

    while (pos <= len) {
      ch = substr(buf, pos, 1)
      if (ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "," || ch == ":") {
        pos++
        continue
      }
      if (ch == "{") {
        p = next_val_path()
        depth++
        st_type[depth] = "obj"
        st_path[depth] = p
        st_expect[depth] = "key"
        st_key[depth] = ""
        st_idx[depth] = 0
        pos++
        continue
      }
      if (ch == "[") {
        p = next_val_path()
        depth++
        st_type[depth] = "arr"
        st_path[depth] = p
        st_expect[depth] = "val"
        st_key[depth] = ""
        st_idx[depth] = 0
        pos++
        continue
      }
      if (ch == "}" || ch == "]") {
        if (st_type[depth] == "arr" && st_idx[depth] == 0) {
          printf "%s\t[]\n", st_path[depth]
        } else if (st_type[depth] == "obj" && st_expect[depth] == "key") {
          printf "%s\t{}\n", st_path[depth]
        }
        depth--
        if (st_type[depth] == "obj") st_expect[depth] = "key"
        pos++
        continue
      }
      if (ch == "\"") {
        pos++
        start = pos
        raw = ""
        while (pos <= len) {
          c = substr(buf, pos, 1)
          if (c == "\\") {
            raw = raw substr(buf, pos, 2)
            pos += 2
            continue
          }
          if (c == "\"") {
            pos++
            break
          }
          raw = raw c
          pos++
        }
        str = unescape(raw)
        if (st_type[depth] == "obj" && st_expect[depth] == "key") {
          st_key[depth] = str
          st_expect[depth] = "val"
        } else {
          p = next_val_path()
          gsub(/\n/, " ", str)
          gsub(/\t/, " ", str)
          printf "%s\t%s\n", p, str
          if (st_type[depth] == "obj") st_expect[depth] = "key"
        }
        continue
      }
      # number, true, false, null
      tok = ""
      while (pos <= len) {
        c = substr(buf, pos, 1)
        if (c == "," || c == "}" || c == "]" || c == " " || c == "\t" || c == "\n" || c == "\r") break
        tok = tok c
        pos++
      }
      p = next_val_path()
      printf "%s\t%s\n", p, tok
      if (st_type[depth] == "obj") st_expect[depth] = "key"
    }
  }'
}

parse_clickhouse_plugin_version() {
  awk '
    /grafana_plugins[[:space:]]*=[[:space:]]*\{/ { in_block = 1; next }
    in_block && /^[[:space:]]*\}/ { in_block = 0 }
    in_block && /grafana-clickhouse-datasource/ {
      n = split($0, parts, "\"")
      if (n >= 2 && length(parts[2]) > 0) {
        print parts[2]
        exit
      }
    }
  ' "$GRAFANA_TF"
}

write_datasource_file() {
  dst="$1"
  cat > "$dst" <<EOF
apiVersion: 1

datasources:
  - name: ClickHouse
    uid: clickhouse
    type: grafana-clickhouse-datasource
    orgId: 1
    access: proxy
    isDefault: true
    editable: false
    jsonData:
      host: ${CH_HOST}
      port: ${CH_PORT}
      protocol: http
      secure: false
      defaultDatabase: otel
      queryTimeout: "30"
      username: ${CH_USER}
      logs:
        defaultDatabase: otel
        defaultTable: otel_logs
        otelEnabled: true
        otelVersion: latest
      traces:
        defaultDatabase: otel
        defaultTable: otel_traces
        otelEnabled: true
        otelVersion: latest
        durationUnit: nanoseconds
    secureJsonData:
      password: ${CH_PASSWORD}
EOF
}

# Creates WORKDIR with a provisioning tree that holds the ClickHouse datasource.
# The caller adds its rule files to $WORKDIR/provisioning/alerting.
prepare_grafana_check() {
  [ -f "$GRAFANA_TF" ] || fail "grafana.tf not found: $GRAFANA_TF"
  detect_http_client
  plugin_version="$(parse_clickhouse_plugin_version)"
  [ -n "$plugin_version" ] || fail "Could not parse grafana-clickhouse-datasource version from $GRAFANA_TF"
  log "Using grafana-clickhouse-datasource version from grafana.tf: $plugin_version"

  WORKDIR="$(mktemp -d /tmp/grafana-alert-check.XXXXXX)"
  mkdir -p "$WORKDIR/tmp" "$WORKDIR/data" "$WORKDIR/logs" "$WORKDIR/plugins" \
    "$WORKDIR/provisioning/alerting" "$WORKDIR/provisioning/datasources"
  # Runner sets TMPDIR=/ci/tmp, which uid 472 (grafana) cannot write.
  TMPDIR="$WORKDIR/tmp"
  export TMPDIR
  write_datasource_file "$WORKDIR/provisioning/datasources/datasources.yml"
}

wait_for_clickhouse() {
  log "Waiting for ClickHouse at ${CH_BASE_URL}..."
  deadline=$(( $(date +%s) + 90 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if http_get "${CH_BASE_URL}/ping" 2>/dev/null | grep -q '^Ok\.'; then
      log "ClickHouse is ready."
      return 0
    fi
    sleep 2
  done
  fail "Timed out waiting for ClickHouse at ${CH_BASE_URL}/ping"
}

start_grafana() {
  plugin_url="https://grafana.com/api/plugins/grafana-clickhouse-datasource/versions/${plugin_version}/download"
  log "Installing grafana-clickhouse-datasource ${plugin_version} from grafana.com..."
  GF_PATHS_HOME="$GRAFANA_HOME" \
  GF_PATHS_DATA="$WORKDIR/data" \
  GF_PATHS_LOGS="$WORKDIR/logs" \
  GF_PATHS_PLUGINS="$WORKDIR/plugins" \
  grafana cli --homepath="$GRAFANA_HOME" --pluginsDir "$WORKDIR/plugins" --pluginUrl "$plugin_url" plugins install grafana-clickhouse-datasource

  log "Starting Grafana ${EXPECTED_GRAFANA_VERSION}..."
  GF_PATHS_HOME="$GRAFANA_HOME" \
  GF_PATHS_DATA="$WORKDIR/data" \
  GF_PATHS_LOGS="$WORKDIR/logs" \
  GF_PATHS_PLUGINS="$WORKDIR/plugins" \
  GF_PATHS_PROVISIONING="$WORKDIR/provisioning" \
  GF_DATABASE_WAL=true \
  GF_SERVER_HTTP_ADDR=127.0.0.1 \
  GF_SERVER_HTTP_PORT="$GRAFANA_PORT" \
  GF_AUTH_ANONYMOUS_ENABLED=true \
  GF_AUTH_ANONYMOUS_ORG_ROLE=Admin \
  GF_ANALYTICS_REPORTING_ENABLED=false \
  GF_ANALYTICS_CHECK_FOR_UPDATES=false \
  GF_LOG_MODE=console \
  GF_LOG_FILTERS=ngalert:info \
  GF_PATHS_CONFIG="$GRAFANA_CONFIG" \
  grafana server --homepath="$GRAFANA_HOME" > "$WORKDIR/grafana.log" 2>&1 &
  GRAFANA_PID=$!

  # A first start runs all SQLite migrations, so its time follows the disk sync speed.
  # It took 105s, and once more than 120s, on a sandbox with 33ms per synced write.
  # WAL mode needs fewer syncs for this throwaway database.
  deadline=$(( $(date +%s) + 300 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    kill -0 "$GRAFANA_PID" 2>/dev/null || fail "Grafana exited prematurely."
    if health_json="$(http_get "${GRAFANA_URL}/api/health" 2>/dev/null)"; then
      gver="$(printf '%s' "$health_json" | json_flatten | awk -F'\t' '$1 == "version" { print $2; exit }')"
      log "Grafana is healthy. Reported version: ${gver}"
      if [ "$gver" != "$EXPECTED_GRAFANA_VERSION" ]; then
        fail "Expected Grafana version ${EXPECTED_GRAFANA_VERSION}, got ${gver}."
      fi
      return 0
    fi
    sleep 2
  done
  fail "Timed out waiting for Grafana /api/health."
}

fetch_rules_flat() {
  http_get "${GRAFANA_URL}/api/prometheus/grafana/api/v1/rules${RULES_QUERY}" > "$WORKDIR/last_rules.json" \
    || fail "Could not read rule states from the Grafana API."
  json_flatten < "$WORKDIR/last_rules.json" > "$WORKDIR/last_rules.tsv"
}

# Prints "<health>\t<lastEvaluation>\t<lastError>\t<wait seconds>" for a rule by
# exact rule name.
get_rule_meta() {
  rule_name="$1"
  awk -F'\t' -v want="$rule_name" '
    $1 ~ /\.rules\[[0-9]+\]\.name$/ && $2 == want {
      prefix = $1
      sub(/\.name$/, "", prefix)
      target = prefix
    }
    { kv[$1] = $2 }
    END {
      if (target == "") exit 1
      printf "%s\t%s\t%s\t%s\n", kv[target ".health"], kv[target ".lastEvaluation"], kv[target ".lastError"], kv[target ".duration"]
    }
  ' "$WORKDIR/last_rules.tsv"
}

wait_for_rule_tick() {
  rule_name="$1"
  prev_eval="$2"
  min_eval_iso="${3:-}"
  deadline=$(( $(date +%s) + EVAL_TIMEOUT_SEC ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    fetch_rules_flat
    meta="$(get_rule_meta "$rule_name" || true)"
    if [ -n "$meta" ]; then
      health="$(printf '%s' "$meta" | cut -f1)"
      cur_eval="$(printf '%s' "$meta" | cut -f2)"
      last_err="$(printf '%s' "$meta" | cut -f3)"
      if [ "$health" = "err" ] || [ "$health" = "error" ]; then
        fail "Rule '$rule_name' reported execution error (health=$health): $last_err"
      fi
      # Grafana reports year 0001 as lastEvaluation before a rule first evaluates.
      if [ -n "$cur_eval" ] && [ "$cur_eval" != "$prev_eval" ] && [ "${cur_eval#0001-}" = "$cur_eval" ]; then
        cur_eval_sec="$(printf '%s' "$cur_eval" | sed 's/\.[0-9]*Z$/Z/')"
        if [ -z "$min_eval_iso" ] || awk -v a="$cur_eval_sec" -v b="$min_eval_iso" 'BEGIN { exit (a > b ? 0 : 1) }'; then
          # shellcheck disable=SC2034 # read by the caller
          LAST_EVAL_TS="$cur_eval"
          # shellcheck disable=SC2034 # read by the caller
          LAST_EVAL_HEALTH="$health"
          log "Observed eval rule='$rule_name' lastEvaluation='$cur_eval' health='$health'"
          return 0
        fi
      fi
    fi
    sleep 3
  done
  fail "Timed out waiting for next evaluation of rule '$rule_name' (prev=$prev_eval, min=$min_eval_iso)."
}

# Prints one field (such as "state" or "labels.channel") of the alert instance
# of a rule that carries all the given "label value" pairs. Grafana lists Normal
# instances in alerts[] too. An absent instance means that the rule query
# returned no row for it, so it must not pass as "Normal".
get_instance_field() {
  lookup_rule="$1"
  lookup_field="$2"
  shift 2
  awk -F'\t' -v want_rule="$lookup_rule" -v field="$lookup_field" -v pairs="$*" '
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
      n = split(pairs, want, " ")
      count = 0
      for (k in kv) {
        if (index(k, rprefix ".alerts[") != 1) continue
        if (substr(k, length(rprefix) + 1) !~ /^\.alerts\[[0-9]+\]\.state$/) continue
        ap = k
        sub(/\.state$/, "", ap)
        match_all = 1
        for (i = 1; i < n; i += 2) {
          if (kv[ap ".labels." want[i]] != want[i + 1]) match_all = 0
        }
        if (match_all) {
          count++
          found = kv[ap "." field]
        }
      }
      if (count > 1) {
        print "DUPLICATE(" count ")"
      } else if (count == 1) {
        print found
      } else {
        print "NoInstance"
      }
    }
  ' "$WORKDIR/last_rules.tsv"
}

# assert_instance_state STEP RULE EXPECTED [LABEL VALUE]...
# EXPECTED is an exact state, or several states separated by "|". A state with a
# reason, such as "Pending (NoData)", matches none of the plain state names.
assert_instance_state() {
  assert_step="$1"
  assert_rule="$2"
  assert_expected="$3"
  shift 3
  observed="$(get_instance_field "$assert_rule" state "$@")"
  case "|${assert_expected}|" in
    *"|${observed}|"*)
      log "PASS [$assert_step] rule='$assert_rule' instance='$*' expected='$assert_expected' observed='$observed'"
      ;;
    *)
      fail "[$assert_step] rule='$assert_rule' instance='$*' expected='$assert_expected' observed='$observed'"
      ;;
  esac
}
