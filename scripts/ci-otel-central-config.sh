#!/usr/bin/env bash
# Prove the log masking in the central collector config that Nix generates for
# monitoring-stack. Needs no credentials, state or secrets:
# 1. Builds otel-central.yaml and the pinned otelcol-contrib from the committed
#    tree, and keeps the config at report/otel-central.yaml.
# 2. Runs `otelcol-contrib validate` on that file.
# 3. Asserts where transform/redact_logs runs and the order of its two gateway
#    statements.
# 4. Sends fake log records through the processor read from that file: without
#    it, with it, and with the two gateway statements in their old order.
# 5. On a merge request pipeline, prints the central pipelines that differ from
#    the target branch. A difference does not fail the job.
set -euo pipefail

cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
COLLECTOR_PID=""
cleanup() {
  if [ -n "$COLLECTOR_PID" ]; then
    kill "$COLLECTOR_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

HOST='nixosConfigurations.monitoring-stack'
CONFIG_ATTR="${HOST}.config.environment.etc.\"otel-central/config.yaml\".source"
PACKAGE_ATTR="${HOST}.pkgs.opentelemetry-collector-contrib"

# render REV NAME: build the central config of a commit to $TMP/NAME.yaml.
render() {
  local rev="$1" name="$2" built
  mkdir "$TMP/$name"
  git archive "$rev" | tar -x -C "$TMP/$name"
  built="$(nix build --no-link --print-out-paths "path:$TMP/$name#${CONFIG_ATTR}")"
  cp "$built" "$TMP/$name.yaml"
  yq -o=json . "$TMP/$name.yaml" > "$TMP/$name.json"
}

echo "=== Render the monitoring-stack central collector config ==="
render HEAD head
mkdir -p report
rm -f report/otel-central.yaml
cp "$TMP/head.yaml" report/otel-central.yaml
CONFIG="$TMP/head.json"
echo "PASS: wrote report/otel-central.yaml ($(wc -l < report/otel-central.yaml) lines)"

echo "=== Validate it with the collector that flake.nix pins ==="
PACKAGE="$(nix build --no-link --print-out-paths "path:$TMP/head#${PACKAGE_ATTR}")"
COLLECTOR="$PACKAGE/bin/otelcol-contrib"
"$COLLECTOR" --version
echo "release checksum: $(nix eval --raw "path:$TMP/head#${PACKAGE_ATTR}.src.outputHash")"
CLICKHOUSE_PASSWORD=ci-placeholder "$COLLECTOR" validate --config=report/otel-central.yaml
echo "PASS: otelcol-contrib validate accepts report/otel-central.yaml"

echo "=== Assert the place and order of transform/redact_logs ==="
jq -e '
  [.service.pipelines | to_entries[]
    | select(.value.processors // [] | index("transform/redact_logs")) | .key] == ["logs"]
' "$CONFIG" >/dev/null || {
  echo "FAIL: transform/redact_logs must be in the logs pipeline and in no other" >&2
  exit 1
}
jq -e '
  .service.pipelines.logs.processors
  | index("transform/redact_logs") as $mask | index("batch") as $batch
  | $mask != null and $batch != null and $mask < $batch
' "$CONFIG" >/dev/null || {
  echo "FAIL: transform/redact_logs must stand before batch in the logs pipeline" >&2
  exit 1
}
# Only the gateway statements name the `host` field. The resource one holds
# /resource/ and the playback one holds m3u-stream.
# shellcheck disable=SC2016
GATEWAY_DEFS='
  def gateway($route): [to_entries[]
    | select(.value | contains("\\\"host\\\"") and contains($route)) | .key]
    | if length == 1 then .[0] else error("expected one gateway statement with " + $route) end;
'
jq -e "$GATEWAY_DEFS"'
  [.processors."transform/redact_logs".log_statements[].statements[]]
  | gateway("/resource/") < gateway("m3u-stream")
' "$CONFIG" >/dev/null || {
  echo "FAIL: the gateway resource statement must precede the gateway playback statement" >&2
  exit 1
}
echo "PASS: only the logs pipeline uses transform/redact_logs, before batch, gateway resource before gateway playback"

# The fake records. `want` is the body after masking.
jq -n '
  def text($case; $body; $want):
    {case: $case, body: {stringValue: $body}, want: {stringValue: $want}};
  def same($case; $body): text($case; $body; $body);
  # An address or gateway line: the fake login or password becomes [REDACTED].
  def masked($case; $body):
    text($case; $body; $body
      | gsub("1?FAKE-user/FAKE-not-real"; "[REDACTED]/[REDACTED]")
      | gsub("password=FAKE-not-real"; "password=[REDACTED]"));
  def gateway($case; $canary; $uri):
    masked($case; "{\"canary\":\"redaction-canary \($canary)\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"\($uri)\"}}");
  [
    masked("query"; "redaction-canary query http://example.test/xmltv.php?username=u&password=FAKE-not-real"),
    masked("movie"; "redaction-canary movie http://example.test/movie/FAKE-user/FAKE-not-real/123.mkv"),
    masked("timeshift"; "redaction-canary timeshift http://example.test/timeshift/FAKE-user/FAKE-not-real/60/start/1.ts"),
    masked("m3u"; "redaction-canary m3u http://example.test/m3u-stream/live/FAKE-user/FAKE-not-real/7"),
    masked("tuliprox"; "redaction-canary tuliprox https://tuliprox.home.shdr.ch/FAKE-user/FAKE-not-real/456"),
    masked("logo"; "redaction-canary logo https://tuliprox.home.shdr.ch/resource/m3u/FAKE-user/FAKE-not-real/7/logo"),
    masked("xtream-resource"; "redaction-canary xtream-resource https://tuliprox.home.shdr.ch/resource/live/FAKE-user/FAKE-not-real/7/logo"),
    masked("epg-resource"; "redaction-canary epg-resource https://tuliprox.home.shdr.ch/resource/epg/FAKE-user/FAKE-not-real/xFAKEICON"),
    masked("hls"; "redaction-canary hls https://tuliprox.home.shdr.ch/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART"),
    gateway("gw-m3u"; "gw-m3u"; "/m3u-stream/FAKE-user/FAKE-not-real/7.ts"),
    gateway("gw-live"; "gw-live"; "/live/FAKE-user/FAKE-not-real/7"),
    gateway("gw-bare"; "gw-bare"; "/FAKE-user/FAKE-not-real/7"),
    gateway("gw-logo"; "gw-logo"; "/resource/m3u/FAKE-user/FAKE-not-real/7/logo"),
    gateway("gw-hls"; "gw-hls"; "/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART"),
    same("control";
      "redaction-canary control https://example.test/3/movie/550/images/1 get.php?type=m3u_plus pwd=/home/x"),
    same("gw-control";
      "{\"canary\":\"redaction-canary gw-control\",\"request\":{\"host\":\"example.test\",\"uri\":\"/live/FAKE-user/FAKE-visible/7\"}}"),
    gateway("gw-logo-digit"; "gw-logo"; "/resource/m3u/1FAKE-user/FAKE-not-real/7/logo"),
    ({kvlistValue: {values: [{key: "url", value: {stringValue: "http://example.test/x?password=FAKE-visible"}}]}} as $map
      | {case: "non-string", body: $map, want: $map})
  ]
' > "$TMP/cases.json"
test "$(jq length "$TMP/cases.json")" -eq 18
jq '{resourceLogs: [{scopeLogs: [{logRecords: map({
      body: .body,
      attributes: [{key: "case", value: {stringValue: .case}}]
    })}]}]}' "$TMP/cases.json" > "$TMP/input.json"

PORT=14319
# run_case NAME PROCESSOR_JSON: send the records through a collector that runs
# only PROCESSOR_JSON ({} for none), and print what it exports to $TMP/NAME.out.
run_case() {
  local name="$1" processor="$2" sent=""
  jq -n --argjson processor "$processor" --arg out "$TMP/$name.jsonl" --arg endpoint "127.0.0.1:$PORT" '{
    receivers: {otlp: {protocols: {http: {endpoint: $endpoint}}}},
    processors: $processor,
    exporters: {file: {path: $out}},
    service: {
      telemetry: {logs: {level: "warn"}, metrics: {level: "none"}},
      pipelines: {logs: {receivers: ["otlp"], processors: ($processor | keys), exporters: ["file"]}}
    }
  }' > "$TMP/$name.yaml"
  "$COLLECTOR" --config="$TMP/$name.yaml" > "$TMP/$name.log" 2>&1 &
  COLLECTOR_PID=$!
  # The request is sent once: only a refused connection is retried.
  if curl -fsS -o /dev/null --retry 60 --retry-delay 1 --retry-connrefused \
    -H 'Content-Type: application/json' --data-binary "@$TMP/input.json" \
    "http://127.0.0.1:$PORT/v1/logs" 2> "$TMP/$name.curl"; then
    sent=1
  fi
  # A clean stop flushes the file exporter.
  if ! kill "$COLLECTOR_PID" || ! wait "$COLLECTOR_PID" || [ -z "$sent" ]; then
    echo "FAIL: the collector run '$name' did not complete" >&2
    cat "$TMP/$name.curl" "$TMP/$name.log" >&2
    exit 1
  fi
  COLLECTOR_PID=""
  jq -s '[.[].resourceLogs[].scopeLogs[].logRecords[]
    | {case: (.attributes[] | select(.key == "case") | .value.stringValue), body}]' \
    "$TMP/$name.jsonl" > "$TMP/$name.out"
  echo "--- output: $name ---"
  jq -c '.[]' "$TMP/$name.out"
  echo "--- end output: $name ---"
}

# assert_bodies NAME EXPECTED_JSON: exactly one record per case, with the
# expected body.
assert_bodies() {
  jq -e --slurpfile expected "$2" 'sort_by(.case) == ($expected[0] | sort_by(.case))' \
    "$TMP/$1.out" >/dev/null || {
    echo "FAIL: run '$1' lost, duplicated or changed a body. Records that differ:" >&2
    jq -c --slurpfile expected "$2" '{unexpected: (. - $expected[0]), missing: ($expected[0] - .)}' "$TMP/$1.out" >&2
    exit 1
  }
}
jq 'map({case, body})' "$TMP/cases.json" > "$TMP/expect-inputs.json"
jq 'map({case, body: .want})' "$TMP/cases.json" > "$TMP/expect-masked.json"
# The old order lets the gateway playback rule read /resource/m3u/1... as a
# login, so only the digit-leading line differs: its login stays readable.
jq 'map(if .case == "gw-logo-digit"
    then .body.stringValue |= sub("/resource/m3u/\\[REDACTED\\]/\\[REDACTED\\]/";
      "/[REDACTED]/[REDACTED]/1FAKE-user/FAKE-not-real/")
    else . end)' "$TMP/expect-masked.json" > "$TMP/expect-old-order.json"

PROCESSOR="$(jq -c '{"transform/redact_logs": .processors."transform/redact_logs"}' "$CONFIG")"
# Move the gateway resource statement behind all others, where it first stood.
OLD_ORDER="$(jq -c "$GATEWAY_DEFS"'
  ."transform/redact_logs".log_statements[0].statements
  |= (gateway("/resource/") as $i | del(.[$i]) + [.[$i]])
' <<< "$PROCESSOR")"

echo "=== Run the fake records without the processor ==="
run_case without-processor '{}'
assert_bodies without-processor "$TMP/expect-inputs.json"
echo "PASS: without the processor all 18 bodies equal their inputs"

echo "=== Run the fake records with the rendered processor ==="
run_case with-processor "$PROCESSOR"
assert_bodies with-processor "$TMP/expect-masked.json"
if jq -e 'any(.[]; .body.stringValue // "" | contains("FAKE-not-real"))' "$TMP/with-processor.out" >/dev/null; then
  echo "FAIL: a text body still holds FAKE-not-real" >&2
  exit 1
fi
echo "PASS: address and gateway lines are masked; both controls and the non-string body are unchanged"

echo "=== Run the fake records with the old rule order ==="
run_case old-order "$OLD_ORDER"
assert_bodies old-order "$TMP/expect-old-order.json"
echo "PASS: the old rule order leaves the login of the digit-leading line readable"

if [ "${CI_PIPELINE_SOURCE:-}" = merge_request_event ]; then
  target="${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:?}"
  echo "=== Central pipelines that differ from ${target} ==="
  git fetch --quiet --depth=1 origin "$target"
  render FETCH_HEAD target
  # A pipeline differs when its component list or a component's settings do.
  jq -rn --slurpfile head "$CONFIG" --slurpfile target "$TMP/target.json" '
    def expanded: . as $c | .service.pipelines | map_values(
      with_entries(.key as $kind | .value |= map(. as $id
        | {$id, settings: ($c[$kind][$id] // $c.connectors[$id])})));
    ($head[0] | expanded) as $new | ($target[0] | expanded) as $old
    | [($new + $old | keys[]) | select($new[.] != $old[.])] as $names
    | if $names == [] then "no central pipeline differs"
      else $names[]
        | "differs: \(.)",
          "  target processors: \($target[0].service.pipelines[.].processors | tojson)",
          "  head processors:   \($head[0].service.pipelines[.].processors | tojson)"
      end'
fi
