#!/usr/bin/env bash
# Proves the two profiler loss alerts (otel-profiler-memory-refusals and
# otel-profile-export-loss) by running their provisioned rawSql in ClickHouse:
# on literal rows stepped through time, on rows that a real collector 0.167.0
# produces while losses are forced, and on recorded production rows.
#
# It needs clickhouse, caddy, curl, jq and yq on PATH and nix for the pinned
# collector. It listens on loopback ports PORT_BASE to PORT_BASE+5 only.
#
# It does not exercise the eBPF receiver or the profiler distribution: the
# standard collector stands in for the memory limiter and exporter behavior.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIXTURES=$ROOT/scripts/fixtures/profiler-loss-alerts
RULES=$ROOT/tofu/k8s-platform/grafana_assets/alerting/rules/infra-k8s.yml
WORK=$(mktemp -d)
PORT_BASE=${PORT_BASE:-24300}
CH_PORT=$PORT_BASE
CH_HTTP_PORT=$((PORT_BASE + 1))
OTLP_PORT=$((PORT_BASE + 2))
METRICS_PORT=$((PORT_BASE + 3))
STUB_PORT=$((PORT_BASE + 4))
CH_INTERSERVER_PORT=$((PORT_BASE + 5))
CH_PID=''
CASE_PIDS=()

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

stop_pid() {
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

cleanup() {
  status=$?
  if [ "$status" -ne 0 ] && [ -n "${CASE:-}" ] && [ -d "$WORK/$CASE" ]; then
    for log in "$WORK/$CASE"/*.log; do
      echo "---- $log (tail) ----" >&2
      tail -n 30 "$log" >&2 || true
    done
  fi
  for pid in "${CASE_PIDS[@]}" $CH_PID; do stop_pid "$pid"; done
  rm -rf "$WORK"
}
trap cleanup EXIT

# wait_for <seconds> <what> <command...>: poll a condition with a time limit.
wait_for() {
  local limit=$1 what=$2 end
  shift 2
  end=$((SECONDS + limit))
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || fail "no $what within ${limit}s"
    sleep 0.2
  done
}

# ---------------------------------------------------------------------------
# Rule text, policy and versions
# ---------------------------------------------------------------------------
MEMORY_UID=otel-profiler-memory-refusals
EXPORT_UID=otel-profile-export-loss

rule() { # uid, yq expression relative to the rule
  yq -r ".groups[].rules[] | select(.uid == \"$1\") | $2" "$RULES"
}

declare -A SQL
for uid in "$MEMORY_UID" "$EXPORT_UID"; do
  SQL[$uid]=$(rule "$uid" '.data[] | select(.refId == "A") | .model.rawSql')
  [ -n "${SQL[$uid]}" ] || fail "$uid has no rawSql"
  grep -qF 'now()' <<<"${SQL[$uid]}" || fail "$uid rawSql has no now()"
  ! grep -qiE 'now64|nowInBlock|today\(|yesterday\(|current_?timestamp|current_?date|UTCTimestamp|serverTimestamp' \
    <<<"${SQL[$uid]}" || fail "$uid rawSql reads a clock other than now()"
  # Provisioning rewrites both, see tofu/k8s-platform/otel_grafana.tf.
  ! grep -qE '\$|__FLEET_SQL__' <<<"${SQL[$uid]}" || fail "$uid rawSql contains a dollar sign or __FLEET_SQL__"

  policy=$(rule "$uid" '[.for, .noDataState, .execErrState, .condition, .labels.severity, .labels.domain,
    (.data[] | select(.refId == "A") | .relativeTimeRange.from),
    (.data[] | select(.refId == "C") | .model.conditions[0].evaluator.type),
    (.data[] | select(.refId == "C") | .model.conditions[0].evaluator.params | join(","))] | join(" ")')
  [ "$policy" = '0s OK Error C warning observability 21900 gt 0' ] || fail "$uid policy is '$policy'"
done

for metric in otelcol_exporter_send_failed_profile_samples otelcol_exporter_enqueue_failed_profile_samples; do
  readers=$(METRIC=$metric yq -r '.groups[].rules[] | select([.data[].model.rawSql // ""] | join(" ") | contains(strenv(METRIC))) | .uid' \
    "$ROOT"/tofu/k8s-platform/grafana_assets/alerting/rules/*.yml | grep -v '^---$' | xargs)
  [ "$readers" = "$EXPORT_UID" ] || fail "$metric is read by '$readers', expected only $EXPORT_UID"
done

OTELCOL_PACKAGE=$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
  "$ROOT#nixosConfigurations.monitoring-stack.pkgs.opentelemetry-collector-contrib")
OTELCOL=$OTELCOL_PACKAGE/bin/otelcol-contrib
binary_version=$("$OTELCOL" --version | awk '{print $NF}')
image_version=$(sed -nE 's/.*:([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' "$ROOT/config/otel-collector-image.txt")
profiler_version=$(sed -nE 's/^ *otel_profiler_version *= *"([^"]+)".*/\1/p' "$ROOT/tofu/k8s-platform/otel_profiling.tf")
if [ "$binary_version" != "$image_version" ] || [ "$binary_version" != "$profiler_version" ]; then
  fail "versions differ: binary $binary_version, image $image_version, profiler $profiler_version"
fi
echo "collector $binary_version matches the image pin and otel_profiler_version"

# ---------------------------------------------------------------------------
# ClickHouse with the repository's metric tables, without TTL
# ---------------------------------------------------------------------------
# Queries go over HTTP: starting `clickhouse client` for each one costs seconds.
# ch [query] [url parameters]: without a query, it is read from stdin.
ch() {
  curl -sS --fail-with-body --max-time 120 \
    "http://127.0.0.1:$CH_HTTP_PORT/?session_timezone=UTC&output_format_json_quote_64bit_integers=0&${2:-}" \
    --data-binary "${1:-@-}"
}

mkdir -p "$WORK/clickhouse"
(cd "$WORK/clickhouse" && exec clickhouse server -- --listen_host=127.0.0.1 --tcp_port="$CH_PORT" \
  --http_port="$CH_HTTP_PORT" --interserver_http_port="$CH_INTERSERVER_PORT" --mysql_port=0 --postgresql_port=0 \
  --path="$WORK/clickhouse/" >"$WORK/clickhouse.log" 2>&1) &
CH_PID=$!
ch_ready() { ch 'SELECT 1' >/dev/null 2>&1; }
wait_for 60 'ClickHouse server' ch_ready

# The schema deletes rows after 30 days, which would remove the fixed-date rows.
awk '/^CREATE TABLE IF NOT EXISTS otel\.otel_metrics_/ { take = 1 }
     take && !/^ *TTL / { sub(/, storage_policy = .telemetry./, ""); print }
     take && /;[[:space:]]*$/ { take = 0 }' "$ROOT/clickhouse/20-otel-schema.sql" >"$WORK/schema.sql"
ch 'CREATE DATABASE otel'
clickhouse client --host 127.0.0.1 --port "$CH_PORT" --multiquery <"$WORK/schema.sql"
[ "$(ch "SELECT count() FROM system.tables WHERE database = 'otel'")" = 5 ] || fail 'expected 5 metric tables'
[ "$(ch "SELECT count() FROM system.tables WHERE database = 'otel' AND create_table_query LIKE '% TTL %'")" = 0 ] \
  || fail 'a temporary table still has a TTL'

reset_tables() {
  local table
  for table in $(ch "SELECT name FROM system.tables WHERE database = 'otel'"); do
    ch "TRUNCATE TABLE otel.$table"
  done
}

# run_rule <sql>: result rows as sorted compact JSON, one per line.
run_rule() {
  ch "$1" default_format=JSONEachRow | jq -cS . | sort
}

# run_rule_at <uid> <epoch>: the same SQL with only the text now() replaced.
run_rule_at() {
  local original=${SQL[$1]} literal fixed
  literal="toDateTime('$(date -u -d "@$2" '+%F %T')', 'UTC')"
  fixed=${original//'now()'/"$literal"}
  [ "${fixed//"$literal"/'now()'}" = "$original" ] || fail 'replacing now() changed other text'
  run_rule "$fixed"
}

expect_rows() { # what, actual, expected
  [ "$2" = "$3" ] || fail "$1: expected [${3:-no row}], got [${2:-no row}]"
}

# step_case <name> <uid> <base epoch> <loss offset|-> <expected row> <offsets...>
# The loss is inside the window while loss <= t < loss + 300.
step_case() {
  local name=$1 uid=$2 base=$3 loss=$4 row=$5 offset actual expected seen=0
  shift 5
  for offset in "$@"; do
    expected=''
    if [ "$loss" != - ] && [ "$offset" -ge "$loss" ] && [ "$offset" -lt $((loss + 300)) ]; then
      expected=$row
      seen=$((seen + 1))
    fi
    actual=$(run_rule_at "$uid" $((base + offset)))
    printf '  %s | %s | %s | %s\n' "$name" "$uid" "$(date -u -d "@$((base + offset))" '+%F %T')" "${actual:-no row}"
    expect_rows "$name at $offset s" "$actual" "$expected"
  done
  [ "$loss" = - ] || [ "$seen" -ge 4 ] || fail "$name never held the loss in the window"
  echo "PASS row case: $name ($uid)"
}

# ---------------------------------------------------------------------------
# Row cases: literal rows, one-minute steps
# ---------------------------------------------------------------------------
BASE=$(date -u -d '2026-01-01 00:00:00' +%s)
ROWS=$WORK/rows.values
NODE=talos-a

row() { # metric, offset, value, flags
  local attrs
  case $1 in
    otelcol_exporter_*) attrs="'node','$NODE','exporter','otlp_http/profiles'" ;;
    otelcol_processor_*) attrs="'node','$NODE','processor','memory_limiter'" ;;
    *) attrs="'node','$NODE'" ;;
  esac
  printf "('otelcol-ebpf-profiler',map('service.instance.id','i-1'),'%s',map(%s),toDateTime64(%s,9),%s,%s)\n" \
    "$1" "$attrs" $((BASE + $2)) "$3" "${4:-0}" >>"$ROWS"
}
scrapes() { # metric, first offset, last offset, value
  local t
  for ((t = $2; t <= $3; t += 30)); do row "$1" "$t" "$4"; done
}
uptime() { # first offset, last offset, process start offset
  local t
  for ((t = $1; t <= $2; t += 30)); do row otelcol_process_uptime "$t" $((t - $3)); done
}
load_rows() {
  reset_tables
  { printf 'INSERT INTO otel.otel_metrics_sum (ServiceName,ResourceAttributes,MetricName,Attributes,TimeUnix,Value,Flags) VALUES '
    paste -sd, "$ROWS"; } | ch
  : >"$ROWS"
}

export_row() { # loss_time, value
  jq -cnS --arg node "$NODE" --arg t "$1" --argjson v "$2" \
    '{collector: $node, exporter: "otlp_http/profiles", reason: "send_failed", loss_time: $t, value: $v}'
}
memory_row() { # loss_time, value
  jq -cnS --arg node "$NODE" --arg t "$1" --argjson v "$2" '{node: $node, loss_time: $t, value: $v}'
}

EXPORT=otelcol_exporter_send_failed_profile_samples
REFUSED=otelcol_processor_refused_profile_samples
INCOMING=otelcol_processor_incoming_items
OUTGOING=otelcol_processor_outgoing_items
STEPS=(-45 15 75 135 195 255 315)
GAP_STEPS=(190 250 310 370 400 430 490 550)
: >"$ROWS"

# Memory rows carry the refusal counter and the incoming/outgoing gap for the
# same samples, so a rule that adds them would report twice the value.
memory_loss() { # first offset, last offset, value
  scrapes $REFUSED "$1" "$2" "$3"
  scrapes $INCOMING "$1" "$2" "$3"
  scrapes $OUTGOING "$1" "$2" 0
}

for rule_name in export memory; do
  if [ "$rule_name" = export ]; then uid=$EXPORT_UID; else uid=$MEMORY_UID; fi
  loss() { if [ "$rule_name" = export ]; then scrapes $EXPORT "$@"; else memory_loss "$@"; fi; }
  want() { "${rule_name}_row" "$@"; }

  uptime 0 420 -20
  loss 0 420 7
  load_rows
  step_case 'first scrape' "$uid" "$BASE" 0 "$(want known 7)" "${STEPS[@]}"

  uptime 0 420 -80
  loss 0 420 7
  load_rows
  step_case 'early start' "$uid" "$BASE" 0 "$(want known 7)" "${STEPS[@]}"

  uptime 0 420 -3600
  loss 0 420 7
  load_rows
  step_case 'unknown time' "$uid" "$BASE" 0 "$(want unknown 7)" "${STEPS[@]}"

  uptime -900 0 -3600
  uptime 240 660 -3600
  loss -900 0 0
  loss 240 660 7
  load_rows
  step_case 'scrape gap' "$uid" "$BASE" 240 "$(want unknown 7)" "${GAP_STEPS[@]}"

  uptime -900 420 -3600
  loss -900 420 7
  load_rows
  step_case 'unchanged historical loss' "$uid" "$BASE" - '' "${STEPS[@]}"
done

uptime -900 420 -3600
scrapes $EXPORT 0 420 7
load_rows
step_case 'new series in an old process' "$EXPORT_UID" "$BASE" 0 "$(export_row known 7)" "${STEPS[@]}"

uptime -900 420 -3600
scrapes $EXPORT -900 -30 100
scrapes $EXPORT 0 420 7
load_rows
step_case 'counter reset' "$EXPORT_UID" "$BASE" 0 "$(export_row known 7)" "${STEPS[@]}"

uptime -900 420 -3600
scrapes $EXPORT -900 -30 50
row $EXPORT 0 0 1
scrapes $EXPORT 30 420 50
load_rows
step_case 'stale marker' "$EXPORT_UID" "$BASE" - '' "${STEPS[@]}"

# A stale uptime marker inside a gap is not an observation of the process.
uptime -900 0 -3600
row otelcol_process_uptime 210 0 1
uptime 240 660 -3600
scrapes $EXPORT -900 0 0
scrapes $EXPORT 240 660 7
load_rows
step_case 'stale companion marker in a gap' "$EXPORT_UID" "$BASE" 240 "$(export_row unknown 7)" "${GAP_STEPS[@]}"

# ---------------------------------------------------------------------------
# Collector cases: real memory limiter and exporter, real scrape into ClickHouse
# ---------------------------------------------------------------------------
# start_sender <log name> <limit_mib> <spike_limit_mib> <check_interval> <max_elapsed_time>
start_sender() {
  cat >"$WORK/$CASE/$1.yaml" <<EOF
receivers:
  otlp:
    protocols:
      http: {endpoint: 127.0.0.1:$OTLP_PORT}
processors:
  memory_limiter: {check_interval: $4, limit_mib: $2, spike_limit_mib: $3}
exporters:
  otlp_http/profiles:
    endpoint: http://127.0.0.1:$STUB_PORT
    compression: none
    retry_on_failure: {enabled: true, initial_interval: 300ms, max_interval: 1s, max_elapsed_time: $5}
    sending_queue: {enabled: true, num_consumers: 1, queue_size: 1}
service:
  telemetry:
    resource: {service.name: otelcol-ebpf-profiler}
    logs: {level: info}
    metrics:
      readers:
        - pull: {exporter: {prometheus: {host: 127.0.0.1, port: $METRICS_PORT}}}
  pipelines:
    profiles: {receivers: [otlp], processors: [memory_limiter], exporters: [otlp_http/profiles]}
EOF
  "$OTELCOL" --config "$WORK/$CASE/$1.yaml" --feature-gates=+service.profilesSupport >"$WORK/$CASE/$1.log" 2>&1 &
  SENDER_PID=$!
  CASE_PIDS+=("$SENDER_PID")
  wait_for 60 'sender start' grep -q 'Everything is ready' "$WORK/$CASE/$1.log"
}

start_case() { # name, sender arguments...
  CASE=$1
  shift
  mkdir -p "$WORK/$CASE/stub"
  reset_tables
  cat >"$WORK/$CASE/Caddyfile" <<EOF
{
	admin off
	auto_https off
}
http://127.0.0.1:$STUB_PORT {
	log {
		output file $WORK/$CASE/access.jsonl
	}
	@healthy file {
		root $WORK/$CASE/stub
		try_files /healthy
	}
	handle @healthy {
		respond 200
	}
	handle {
		respond 503
	}
}
EOF
  : >"$WORK/$CASE/access.jsonl"
  caddy run --config "$WORK/$CASE/Caddyfile" --adapter caddyfile >"$WORK/$CASE/caddy.log" 2>&1 &
  CASE_PIDS+=($!)
  cat >"$WORK/$CASE/scraper.yaml" <<EOF
receivers:
  prometheus:
    config:
      scrape_configs:
        - job_name: otel-profiler
          scrape_interval: 1s
          static_configs:
            - targets: [127.0.0.1:$METRICS_PORT]
              labels: {node: ci-node}
exporters:
  clickhouse:
    endpoint: tcp://127.0.0.1:$CH_PORT
    database: otel
    create_schema: false
    async_insert: false
service:
  telemetry:
    metrics: {level: none}
  pipelines:
    metrics: {receivers: [prometheus], exporters: [clickhouse]}
EOF
  start_sender sender "$@"
  "$OTELCOL" --config "$WORK/$CASE/scraper.yaml" >"$WORK/$CASE/scraper.log" 2>&1 &
  CASE_PIDS+=($!)
  # One stored scrape before any loss: it dates the loss.
  wait_scrapes 1
}

stop_case() {
  local pid
  for pid in "${CASE_PIDS[@]}"; do stop_pid "$pid"; done
  CASE_PIDS=()
  echo "PASS collector case: $CASE"
}

scrape_count() {
  ch "SELECT count() FROM otel.otel_metrics_sum WHERE MetricName = 'otelcol_process_uptime' AND bitAnd(Flags, 1) = 0"
}
scraped_at_least() { [ "$(scrape_count)" -ge "$1" ]; }
wait_scrapes() { wait_for 30 "$1 more scrapes" scraped_at_least $(($(scrape_count) + $1)); }

stored() { # metric: latest stored value, 0 when the series does not exist
  ch "SELECT toUInt64(argMax(Value, TimeUnix)) FROM otel.otel_metrics_sum WHERE MetricName = '$1' AND bitAnd(Flags, 1) = 0"
}
stored_is() { [ "$(stored "$1")" = "$2" ]; }
wait_stored() { wait_for 30 "stored $1 = $2" stored_is "$1" "$2"; }

# ClickHouse now() returns whole seconds (DateTime), whereas TimeUnix is DateTime64(9).
# Wait until the stored value is visible to rules that filter TimeUnix <= now().
stored_visible_is() {
  [ "$(ch "SELECT toUInt64(argMax(Value, TimeUnix)) FROM otel.otel_metrics_sum WHERE MetricName = '$1' AND bitAnd(Flags, 1) = 0 AND TimeUnix <= now()")" = "$2" ]
}
wait_stored_visible() { wait_for 30 "stored $1 = $2 (TimeUnix <= now())" stored_visible_is "$1" "$2"; }

# send <samples>: one OTLP profile request. A refused request is part of the
# cases, so the response is printed and the counters are the proof.
send() {
  local body
  body=$(jq -cn --argjson n "$1" '{
    resourceProfiles: [{scopeProfiles: [{profiles: [{samples: [range($n) | {values: ["1"]}]}]}]}],
    dictionary: {mappingTable: [{}], locationTable: [{}], functionTable: [{}], linkTable: [{}],
      attributeTable: [{}], stackTable: [{}], stringTable: [""]}}')
  echo "  send $1 samples -> $(curl -sS --max-time 10 -H 'Content-Type: application/json' \
    --data-binary "$body" "http://127.0.0.1:$OTLP_PORT/v1development/profiles")"
}

access() { jq -r "$1" "$WORK/$CASE/access.jsonl" 2>/dev/null || true; }
stub_has() { [ "$(access "select(.status == $1) | .status" | wc -l)" -ge "$2" ]; }
stub_healthy() { touch "$WORK/$CASE/stub/healthy"; }

live_export_row() { # reason, value
  jq -cnS --arg r "$1" --argjson v "$2" \
    '{collector: "ci-node", exporter: "otlp_http/profiles", reason: $r, loss_time: "known", value: $v}'
}

# The stored counter values of the case, for the job log (0: no such series).
print_counters() {
  local name out=''
  for name in exporter_sent exporter_send_failed exporter_enqueue_failed processor_refused \
    processor_memory_limiter_refused; do
    out+="$name=$(stored "otelcol_${name}_profile_samples") "
  done
  echo "  $CASE | $1 | ${out}incoming=$(stored "$INCOMING") outgoing=$(stored "$OUTGOING")"
}

# Both provisioned rules, unedited.
expect_live() { # expected memory rows, expected export rows
  local memory exported
  print_counters 'after the loss step'
  memory=$(run_rule "${SQL[$MEMORY_UID]}")
  exported=$(run_rule "${SQL[$EXPORT_UID]}")
  echo "  $CASE | memory: ${memory:-no row} | export: ${exported:-no row}"
  expect_rows "$CASE memory rule" "$memory" "$1"
  expect_rows "$CASE export rule" "$exported" "$2"
}

# recovered <loss metric> <loss value> <sent total>: the healthy pipeline sends,
# the failure counters stay flat, and a window that opens after the loss (and
# holds the recovery rows) alerts on nothing.
failure_counters() {
  local metric
  for metric in otelcol_exporter_send_failed_profile_samples otelcol_exporter_enqueue_failed_profile_samples \
    otelcol_processor_refused_profile_samples otelcol_processor_memory_limiter_refused_profile_samples; do
    printf '%s=%s ' "$metric" "$(stored "$metric")"
  done
}

recovered() {
  local counters loss_q at uid actual
  wait_stored otelcol_exporter_sent_profile_samples "$3"
  counters=$(failure_counters)
  wait_scrapes 2
  [ "$counters" = "$(failure_counters)" ] || fail "$CASE: failure counters moved after recovery"
  print_counters 'after recovery'
  loss_q=$(ch "SELECT toUnixTimestamp(min(TimeUnix)) FROM otel.otel_metrics_sum WHERE MetricName = '$1' AND Value = $2 AND bitAnd(Flags, 1) = 0")
  [ "$loss_q" -gt 0 ] || fail "$CASE: no stored loss step"
  at=$((loss_q + 301))
  for uid in "$MEMORY_UID" "$EXPORT_UID"; do
    actual=$(run_rule_at "$uid" "$at")
    echo "  $CASE recovery | $uid | $(date -u -d "@$at" '+%F %T') | ${actual:-no row}"
    expect_rows "$CASE recovery $uid" "$actual" ''
  done
}

# Memory refusal: a limiter that cannot fit the process.
start_case memory-refusal 2 1 100ms 60s
wait_for 30 'memory limiter refusal state' grep -q 'Refusing data' "$WORK/$CASE/sender.log"
send 5
wait_stored $INCOMING 5
wait_scrapes 2
[ "$(stored $OUTGOING)" = 0 ] || fail 'the limiter forwarded refused samples'
[ ! -s "$WORK/$CASE/access.jsonl" ] || fail 'the stub received a refused request'
expect_live "$(jq -cnS '{node: "ci-node", loss_time: "known", value: 5}')" ''
echo '  the refusing process cannot recover; recovery uses a new process with a normal limit'
stop_pid "$SENDER_PID"
stub_healthy
start_sender sender-recovered 900 200 1s 60s
send 4
recovered $INCOMING 5 4
stop_case

# Queue rejection: A holds the only queue slot, so B is refused.
start_case queue-rejection 900 200 1s 60s
send 3
wait_for 30 '503 for A' stub_has 503 1
send 5
wait_stored otelcol_exporter_enqueue_failed_profile_samples 5
stub_healthy
wait_stored otelcol_exporter_sent_profile_samples 3
wait_scrapes 2
[ "$(access '.request.headers["Content-Length"][0]' | sort -u | wc -l)" = 1 ] || fail 'B reached the stub'
[ "$(access 'select(.status == 200) | .status' | wc -l)" = 1 ] || fail 'expected one successful request (A)'
expect_live '' "$(live_export_row enqueue_failed 5)"
# Control: the memory rule of commit 855b06c does not see this loss.
control=$(run_rule "$(cat "$FIXTURES/memory-rule-855b06c.sql")")
echo "  control: memory rule at 855b06c -> ${control:-no row}"
expect_rows 'false success control' "$control" ''
send 4
recovered otelcol_exporter_enqueue_failed_profile_samples 5 7
stop_case

# Exhausted retries: the destination never answers well.
start_case exhausted-retries 900 200 1s 3s
send 4
wait_for 30 'Dropping data log' grep -q 'Dropping data' "$WORK/$CASE/sender.log"
stub_has 503 2 || fail 'expected at least two 503 responses'
wait_stored_visible otelcol_exporter_send_failed_profile_samples 4
expect_live '' "$(live_export_row send_failed 4)"
stub_healthy
send 6
recovered otelcol_exporter_send_failed_profile_samples 4 6
stop_case

# Successful retry: a 503 that a retry repairs is not a loss.
start_case successful-retry 900 200 1s 60s
send 6
wait_for 30 '503 response' stub_has 503 1
stub_healthy
wait_for 30 '200 response' stub_has 200 1
grep -q 'Will retry' "$WORK/$CASE/sender.log" || fail 'the collector did not log a retry'
[ "$(access '.request.headers["Content-Length"][0]' | sort -u | wc -l)" = 1 ] || fail 'the retry differs from the first request'
wait_stored otelcol_exporter_sent_profile_samples 6
wait_scrapes 2
expect_live '' ''
stop_case
CASE=''

# ---------------------------------------------------------------------------
# Production replay: stored rows of the source otel metrics, read with
# clickstack_timeseries. The resource keys server.address and k8s.pod.uid are
# omitted. Nothing else differs.
# ---------------------------------------------------------------------------
load_production() { # file
  [ -s "$1" ] || fail "missing recorded production rows: ${1#"$ROOT"/}"
  reset_tables
  { echo 'INSERT INTO otel.otel_metrics_sum
    (TimeUnix, Value, Flags, StartTimeUnix, ServiceName, MetricName, Attributes, ResourceAttributes)
    FORMAT JSONEachRow'
    cat "$1"; } | ch @- date_time_input_format=best_effort
}
assert_count() { # expected, where clause
  local actual
  actual=$(ch "SELECT count() FROM otel.otel_metrics_sum WHERE $2")
  [ "$actual" = "$1" ] || fail "recorded input: expected $1 rows where $2, got $actual"
}
utc() { date -u -d "$1" +%s; }
minutes() { # first, last: one epoch per minute
  seq "$(utc "$1")" 60 "$(utc "$2")"
}
replay() { # uid, epoch, expected rows
  local actual
  actual=$(run_rule_at "$1" "$2")
  echo "  replay | $1 | $(date -u -d "@$2" '+%F %T') | ${actual:-no row}"
  expect_rows "replay $1 at $(date -u -d "@$2" '+%F %T')" "$actual" "$3"
}

load_production "$FIXTURES/production-talos-neo.jsonl"
process="ServiceName = 'otelcol-ebpf-profiler' AND ResourceAttributes['service.instance.id'] = '7c09ad5d-b902-43a2-bc84-7dd5d60ade41'
  AND TimeUnix >= '2026-12-25 01:00:00' AND TimeUnix < '2026-12-25 01:32:00'"
for metric in otelcol_exporter_send_failed_profile_samples otelcol_exporter_enqueue_failed_profile_samples otelcol_process_uptime; do
  assert_count 58 "$process AND MetricName = '$metric'"
done
# No row between the stored scrapes 01:21:54.130 and 01:25:24.130.
assert_count 0 "$process AND TimeUnix > '2026-12-25 01:21:55' AND TimeUnix < '2026-12-25 01:25:24'"
send_failed="$process AND MetricName = 'otelcol_exporter_send_failed_profile_samples'"
assert_count 0 "$send_failed AND TimeUnix < '2026-12-25 01:21:55' AND Value != 283231"
assert_count 0 "$send_failed AND TimeUnix >= '2026-12-25 01:25:24' AND Value != 290069"
assert_count 0 "$process AND MetricName = 'otelcol_exporter_enqueue_failed_profile_samples' AND Value != 453293"
for at in $(minutes '2026-12-25 01:10:45' '2026-12-25 01:20:45'); do
  replay "$EXPORT_UID" "$at" ''
done
lost=$(jq -cnS '{collector: "talos-neo", exporter: "otlp_http/profiles", reason: "send_failed", loss_time: "unknown", value: 6838}')
replay "$EXPORT_UID" "$(utc '2026-12-25 01:24:45')" ''
for at in $(minutes '2026-12-25 01:25:45' '2026-12-25 01:29:45'); do
  replay "$EXPORT_UID" "$at" "$lost"
done
replay "$EXPORT_UID" "$(utc '2026-12-25 01:30:45')" ''
control=$(fixed="toDateTime('2026-12-25 01:25:45', 'UTC')"
  old=$(cat "$FIXTURES/memory-rule-855b06c.sql")
  run_rule "${old//'now()'/"$fixed"}")
echo "  control: memory rule at 855b06c on talos-neo -> ${control:-no row}"
expect_rows 'production false success control' "$control" ''
echo 'PASS production replay: talos-neo'

load_production "$FIXTURES/production-monitoring-stack.jsonl"
process="ServiceName = 'otelcol-contrib' AND ResourceAttributes['service.instance.id'] = 'd2ed4168-4203-454c-b2c5-1d11ac7bb18e'
  AND TimeUnix >= '2026-12-29 03:35:00' AND TimeUnix < '2026-12-29 03:56:00'"
enqueue="$process AND MetricName = 'otelcol_exporter_enqueue_failed_profile_samples'"
assert_count 42 "$process AND MetricName = 'otelcol_process_uptime'"
assert_count 17 "$enqueue"
assert_count 0 "$enqueue AND TimeUnix < '2026-12-29 03:47:30'"
assert_count 1 "$enqueue AND TimeUnix < '2026-12-29 03:48:00' AND Value = 17097"
assert_count 16 "$enqueue AND TimeUnix >= '2026-12-29 03:48:00' AND Value = 72847"
labels=$(run_rule_at "$EXPORT_UID" "$(utc '2026-12-29 03:47:45')" | jq -cS 'del(.value)')
jq -e '(.collector | contains("monitoring-stack")) and .exporter == "clickhouse"
  and .reason == "enqueue_failed" and .loss_time == "known"' <<<"$labels" >/dev/null \
  || fail "central loss labels are [$labels]"
central() { jq -cS --argjson v "$1" '. + {value: $v}' <<<"$labels"; }
replay "$EXPORT_UID" "$(utc '2026-12-29 03:46:45')" ''
replay "$EXPORT_UID" "$(utc '2026-12-29 03:47:45')" "$(central 17097)"
for at in $(minutes '2026-12-29 03:48:45' '2026-12-29 03:51:45'); do
  replay "$EXPORT_UID" "$at" "$(central 72847)"
done
replay "$EXPORT_UID" "$(utc '2026-12-29 03:52:45')" "$(central 55750)"
replay "$EXPORT_UID" "$(utc '2026-12-29 03:53:45')" ''
echo 'PASS production replay: monitoring-stack'
echo 'PASS profiler loss alerts'
