#!/usr/bin/env bash
# Validate the rendered otel-daemonset node collector configuration against the
# pinned Helm chart and the exact otelcol-k8s binary from local.otel_image.
#
# Runs with no credentials, state, or secrets:
# 1. Evaluates locals from tofu/k8s-platform/otel_collector.tf via tofu console.
# 2. Renders the Helm chart (including all presets) via helm template.
# 3. Extracts otelcol-k8s from local.otel_image digest via crane.
# 4. Runs otelcol-k8s validate on the rendered node config with harmless
#    placeholders for /hostfs, the service account token, and a throwaway CA cert.
# 5. Runs four negative controls that must fail validation:
#    - unknown k8sattributes metadata field
#    - invalid statement in transform/obi_client_address
#    - invalid condition in filter/obi_db_http
#    - invalid statement in transform/obi_tls_conn
# 6. Runs Collector 0.167.0 against an isolated OTLP sink:
#    - baseline (no filter): all 5 marked filter-control spans arrive
#    - rendered filter/obi_db_http: only the false OBI SERVER HTTP port-5432
#      POST /v1/goals span disappears; all 4 retention controls arrive
#    - TLS baseline (no transform/obi_tls_conn): all 34 TLS fixtures retain
#      suspect fields
#    - rendered transform/obi_tls_conn (pass 1): all 19 matching spans lose
#      only prescribed fields; distinct hosts and all 15 controls (including
#      all 5 host-and-port exceptions) survive
#    - rendered transform/obi_tls_conn (pass 2): idempotent replay changes nothing
#    - wrong-order control (server.port deleted first): leaves peer attributes
#      and loopback server.address intact
#    - rendered filter/obi_db_http + transform/obi_tls_conn +
#      transform/obi_client_address: all 4 existing client-address spans arrive
#      with only incoming-obi-server rewritten
# 7. Sends fake OTLP log records through the rendered transform/redact_pod_env
#    and asserts every body exactly. The same records sent without the processor
#    must keep their fake values.
# 8. Sends the 16 contract log lines through the rendered transform/redact_logs
#    (and without it) and asserts every body exactly. Prints both outputs.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTEL_TF="${REPO_ROOT}/tofu/k8s-platform/otel_collector.tf"
TMP="$(mktemp -d)"

CREATED_HOSTFS=0
CREATED_SA_DIR=0
CREATED_SA_TOKEN=0
CREATED_SA_CA=0
COLLECTOR_PID=""
SINK_PID=""

cleanup() {
  local rc=$?
  if [ -n "$COLLECTOR_PID" ] && kill -0 "$COLLECTOR_PID" 2>/dev/null; then
    kill -TERM "$COLLECTOR_PID" 2>/dev/null || true
    wait "$COLLECTOR_PID" 2>/dev/null || true
  fi
  if [ -n "$SINK_PID" ] && kill -0 "$SINK_PID" 2>/dev/null; then
    kill -TERM "$SINK_PID" 2>/dev/null || true
    wait "$SINK_PID" 2>/dev/null || true
  fi
  if [ "$CREATED_SA_CA" -eq 1 ]; then
    rm -f /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  fi
  if [ "$CREATED_SA_TOKEN" -eq 1 ]; then
    rm -f /var/run/secrets/kubernetes.io/serviceaccount/token
  fi
  if [ "$CREATED_SA_DIR" -eq 1 ]; then
    rmdir /var/run/secrets/kubernetes.io/serviceaccount 2>/dev/null || true
  fi
  if [ "$CREATED_HOSTFS" -eq 1 ]; then
    rmdir /hostfs 2>/dev/null || true
  fi
  rm -rf "$TMP"
  exit "$rc"
}
trap cleanup EXIT

echo "=== Tool versions ==="
# Capture full output instead of piping to head -n 1 (SIGPIPE/141 under pipefail).
tofu_version="$(tofu version)"
printf '%s\n' "${tofu_version%%$'\n'*}"
printf 'helm: %s\n' "$(helm version --short)"
printf 'crane: %s\n' "$(crane version)"
yq --version
jq --version
python3 --version
curl_version="$(curl --version)"
printf '%s\n' "${curl_version%%$'\n'*}"
openssl version

echo "=== Extract repo values via tofu console ==="
# Mirror the module's depth so ../../config/vm.yml resolves to the checkout's copy.
EVAL_DIR="$TMP/tofu/k8s-platform"
mkdir -p "$EVAL_DIR" "$TMP/config"
cp "$(dirname "$OTEL_TF")/../../config/vm.yml" "$TMP/config/vm.yml"

awk '
  /^locals \{/ { in_locals = 1; count++ }
  in_locals { print }
  in_locals && /^}$/ { in_locals = 0 }
  END {
    if (count < 2 || in_locals != 0) {
      exit 1
    }
  }
' "$OTEL_TF" > "$EVAL_DIR/locals.tf"

CONSTANTS_TF="${REPO_ROOT}/tofu/k8s-platform/platform_constants.tf"
GAME_SERVER_VIP="$(sed -nE 's/^[[:space:]]*game_server_vip[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$CONSTANTS_TF" | awk 'NR == 1 { print }')"
test -n "$GAME_SERVER_VIP"

cat > "$EVAL_DIR/stubs.tf" <<EOF
# Stand-ins for the locals declared outside otel_collector.tf so tofu
# console can evaluate local.otel_daemonset_values without remote state.
locals {
  cluster_name              = "ci-cluster"
  node_agent_priority_class = "aether-node-agent"
  trivy_operator_namespace  = "trivy-system"
  game_server_vip           = "${GAME_SERVER_VIP}"
}
EOF

RESOURCE_HEADER="$(awk '
  /^resource "helm_release" "otel_collector_daemonset" \{/ { in_res = 1 }
  in_res { print }
  in_res && /^  values =/ { exit }
' "$OTEL_TF")"

extract_string_attr() {
  local key="$1"
  # Drain all matching lines so sed does not receive SIGPIPE (exit 141) under pipefail.
  printf '%s\n' "$RESOURCE_HEADER" | sed -nE "s/^  ${key}[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" | awk 'NR == 1 { print }'
}

RELEASE_NAME="$(extract_string_attr name)"
CHART_REPO="$(extract_string_attr repository)"
CHART_NAME="$(extract_string_attr chart)"
test -n "$RELEASE_NAME"
test -n "$CHART_REPO"
test -n "$CHART_NAME"

META_JSON="$(
  printf 'jsonencode({chart_version = local.otel_chart_version, image = local.otel_image})\n' \
    | tofu -chdir="$EVAL_DIR" console -no-color \
    | jq -r .
)"
CHART_VERSION="$(printf '%s' "$META_JSON" | jq -er '.chart_version')"
IMAGE_REPO="$(printf '%s' "$META_JSON" | jq -er '.image.repository')"
IMAGE_TAG="$(printf '%s' "$META_JSON" | jq -er '.image.tag')"
IMAGE_DIGEST="$(printf '%s' "$META_JSON" | jq -er '.image.digest')"
IMAGE_REF="docker.io/${IMAGE_REPO}@${IMAGE_DIGEST}"

echo "chart_repo=${CHART_REPO}"
echo "chart_name=${CHART_NAME}"
echo "chart_version=${CHART_VERSION}"
echo "release_name=${RELEASE_NAME}"
echo "image_repo=${IMAGE_REPO}"
echo "image_tag=${IMAGE_TAG}"
echo "image_digest=${IMAGE_DIGEST}"
echo "image_ref=${IMAGE_REF}"

printf 'base64encode(yamlencode(local.otel_daemonset_values))\n' \
  | tofu -chdir="$EVAL_DIR" console -no-color \
  | jq -r . \
  | base64 -d > "$TMP/values.yaml"
test -s "$TMP/values.yaml"
echo "PASS: evaluated local.otel_daemonset_values from otel_collector.tf"

echo "=== Render node collector config with pinned Helm chart ==="
export HELM_CACHE_HOME="$TMP/helm-cache"
export HELM_CONFIG_HOME="$TMP/helm-config"
export HELM_DATA_HOME="$TMP/helm-data"
mkdir -p "$HELM_CACHE_HOME" "$HELM_CONFIG_HOME" "$HELM_DATA_HOME"

helm template "$RELEASE_NAME" "$CHART_NAME" \
  --repo "$CHART_REPO" \
  --version "$CHART_VERSION" \
  --namespace observability \
  -f "$TMP/values.yaml" > "$TMP/rendered.yaml"

CONFIGMAP_COUNT="$(yq -r 'select(.kind == "ConfigMap" and (.data.relay // "") != "") | .metadata.name' "$TMP/rendered.yaml" | wc -l | tr -d ' ')"
if [ "$CONFIGMAP_COUNT" -ne 1 ]; then
  echo "FAIL: expected exactly 1 ConfigMap with non-empty data.relay, got ${CONFIGMAP_COUNT}" >&2
  exit 1
fi

yq -r 'select(.kind == "ConfigMap" and (.data.relay // "") != "") | .data.relay' "$TMP/rendered.yaml" > "$TMP/node-config.yaml"
test -s "$TMP/node-config.yaml"

# Confirm the expected contract fields are present in the rendered output.
yq -e '.processors.k8sattributes.extract.metadata | contains(["k8s.pod.ip"])' "$TMP/node-config.yaml" >/dev/null
yq -e '.service.pipelines.traces.processors[-1] == "transform/obi_client_address"' "$TMP/node-config.yaml" >/dev/null
yq -o=json '.service.pipelines.traces.processors' "$TMP/node-config.yaml" \
  | jq -e '. == ["memory_limiter", "k8sattributes", "resource", "transform/k8s_labels", "transform/redact_traces", "filter/obi_db_http", "transform/obi_tls_conn", "transform/obi_client_address"]' >/dev/null
yq -e '[.service.pipelines.traces.processors[] | select(. == "transform/obi_tls_conn")] | length == 1' "$TMP/node-config.yaml" >/dev/null
yq -e '(.service.pipelines | to_entries | map(select(.key != "traces" and ((.value.processors // []) | contains(["transform/obi_tls_conn"])))) | length) == 0' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_tls_conn".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_tls_conn".trace_statements[0].context == "span"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_tls_conn".trace_statements[0].statements | length == 4' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_tls_conn".trace_statements[0].statements[3] | test("^delete_key\\(attributes, \"server\\.port\"\\)")' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."filter/obi_db_http".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."filter/obi_db_http".traces.span | length == 1' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/k8s_labels".metric_statements[0].statements | contains(["delete_key(attributes, \"k8s.pod.ip\")"])' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/k8s_otlp_metrics".metric_statements[0].statements | contains(["delete_key(attributes, \"k8s.pod.ip\")"])' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_client_address".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/redact_pod_env".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
yq -e '[.service.pipelines | to_entries | .[] | select(.value.processors | contains(["transform/redact_pod_env"])) | .key] | join(",") == "logs"' \
  "$TMP/node-config.yaml" >/dev/null
echo "PASS: only the node logs pipeline uses transform/redact_pod_env"
yq -e '.processors."transform/redact_logs".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/redact_logs".log_statements[0].context == "log"' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/redact_logs".log_statements[0].statements | length == 4' "$TMP/node-config.yaml" >/dev/null
yq -e '[.service.pipelines | to_entries | .[] | select(.value.processors | contains(["transform/redact_logs"])) | .key] | join(",") == "logs"' \
  "$TMP/node-config.yaml" >/dev/null
yq -o=json '.service.pipelines.logs.processors' "$TMP/node-config.yaml" \
  | jq -e '. == ["memory_limiter", "k8sattributes", "resource", "transform/k8s_labels", "transform/redact_pod_env", "transform/cnpg_log_severity", "transform/redact_logs"]' >/dev/null
echo "PASS: only the node logs pipeline uses transform/redact_logs (after transform/cnpg_log_severity)"
echo "PASS: rendered node config from chart ${CHART_VERSION} with presets and contract fields"

echo "=== Extract collector binary from local.otel_image digest ==="
case "$(uname -m)" in
  x86_64)  ARCH="amd64" ;;
  aarch64) ARCH="arm64" ;;
  *)
    echo "FAIL: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac
IMAGE_PLATFORM="linux/${ARCH}"
echo "image_platform=${IMAGE_PLATFORM}"

ENTRYPOINT="$(crane config --platform "$IMAGE_PLATFORM" "$IMAGE_REF" | jq -er '.config.Entrypoint[0]')"
case "$ENTRYPOINT" in
  /*) BIN_REL="${ENTRYPOINT#/}" ;;
  *)
    echo "FAIL: unexpected image entrypoint: ${ENTRYPOINT}" >&2
    exit 1
    ;;
esac
echo "image_entrypoint=${ENTRYPOINT}"

crane export --platform "$IMAGE_PLATFORM" "$IMAGE_REF" "$TMP/rootfs.tar"
# Read the full listing so tar does not receive SIGPIPE (exit 141) under pipefail.
BIN_MEMBER="$(tar -tf "$TMP/rootfs.tar" | awk -v rel="$BIN_REL" '!found && ($0 == rel || $0 == "./" rel) { print; found = 1 }')"
if [ -z "$BIN_MEMBER" ]; then
  echo "FAIL: entrypoint binary ${BIN_REL} not found in image tarball" >&2
  exit 1
fi
mkdir -p "$TMP/bin"
tar -xf "$TMP/rootfs.tar" -C "$TMP/bin" --no-same-owner "$BIN_MEMBER"
COLLECTOR_BIN="$TMP/bin/${BIN_MEMBER#./}"
test -x "$COLLECTOR_BIN" || chmod +x "$COLLECTOR_BIN"

COLLECTOR_VERSION="$("$COLLECTOR_BIN" --version 2>&1)"
echo "collector_version=${COLLECTOR_VERSION}"
if ! printf '%s' "$COLLECTOR_VERSION" | grep -Fq "$IMAGE_TAG"; then
  echo "FAIL: extracted collector version does not match local.otel_image.tag (${IMAGE_TAG})" >&2
  exit 1
fi
echo "PASS: extracted ${BIN_REL} from ${IMAGE_REF}"

echo "=== Validate rendered node config with placeholders ==="
if [ ! -e /hostfs ]; then
  mkdir -p /hostfs
  CREATED_HOSTFS=1
  echo "placeholder: created /hostfs"
fi
SA_DIR="/var/run/secrets/kubernetes.io/serviceaccount"
SA_TOKEN="${SA_DIR}/token"
SA_CA="${SA_DIR}/ca.crt"
if [ ! -e "$SA_TOKEN" ] || [ ! -e "$SA_CA" ]; then
  if [ ! -d "$SA_DIR" ]; then
    mkdir -p "$SA_DIR"
    CREATED_SA_DIR=1
  fi
  if [ ! -e "$SA_TOKEN" ]; then
    printf 'ci-placeholder-token\n' > "$SA_TOKEN"
    CREATED_SA_TOKEN=1
    echo "placeholder: created ${SA_TOKEN}"
  fi
  if [ ! -e "$SA_CA" ]; then
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -nodes -days 1 -subj "/CN=ci-placeholder-ca" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -keyout "$TMP/ca.key" -out "$SA_CA" 2>"$TMP/openssl.err"; then
      cat "$TMP/openssl.err" >&2
      exit 1
    fi
    rm -f "$TMP/ca.key"
    CREATED_SA_CA=1
    echo "placeholder: created ${SA_CA}"
  fi
fi

# Provide placeholder env vars referenced by the rendered config.
validate_node_config() {
  local cfg="$1"
  MY_POD_IP="127.0.0.1" \
  K8S_NODE_NAME="ci-node" \
  K8S_NODE_IP="127.0.0.1" \
    "$COLLECTOR_BIN" validate --config="$cfg"
}

if validate_node_config "$TMP/node-config.yaml"; then
  echo "PASS: otelcol-k8s validate accepted full rendered node config"
else
  echo "FAIL: otelcol-k8s validate rejected full rendered node config" >&2
  exit 1
fi

echo "=== Negative control 1: unknown k8sattributes metadata field ==="
yq '.processors.k8sattributes.extract.metadata += ["k8s.pod.unknown_ci_field"]' \
  "$TMP/node-config.yaml" > "$TMP/neg-unknown-metadata.yaml"
yq -e '.processors.k8sattributes.extract.metadata | contains(["k8s.pod.unknown_ci_field"])' \
  "$TMP/neg-unknown-metadata.yaml" >/dev/null

set +e
NEG1_OUT="$(validate_node_config "$TMP/neg-unknown-metadata.yaml" 2>&1)"
NEG1_RC=$?
set -e
if [ "$NEG1_RC" -eq 0 ]; then
  echo "FAIL: negative control 1 (unknown k8sattributes metadata field) unexpectedly passed validate" >&2
  exit 1
fi
echo "PASS: negative control 1 rejected unknown k8sattributes metadata field (exit ${NEG1_RC})"
printf 'negative_control_1_error=%s\n' "$(printf '%s' "$NEG1_OUT" | tr '\n' ' ')"

echo "=== Negative control 2: invalid transform/obi_client_address statement ==="
yq '.processors."transform/obi_client_address".trace_statements[0].statements = ["invalid_ottl_statement("]' \
  "$TMP/node-config.yaml" > "$TMP/neg-invalid-statement.yaml"
yq -e '.processors."transform/obi_client_address".trace_statements[0].statements[0] == "invalid_ottl_statement("' \
  "$TMP/neg-invalid-statement.yaml" >/dev/null

set +e
NEG2_OUT="$(validate_node_config "$TMP/neg-invalid-statement.yaml" 2>&1)"
NEG2_RC=$?
set -e
if [ "$NEG2_RC" -eq 0 ]; then
  echo "FAIL: negative control 2 (invalid transform/obi_client_address statement) unexpectedly passed validate" >&2
  exit 1
fi
echo "PASS: negative control 2 rejected invalid transform/obi_client_address statement (exit ${NEG2_RC})"
printf 'negative_control_2_error=%s\n' "$(printf '%s' "$NEG2_OUT" | tr '\n' ' ')"

echo "=== Negative control 3: invalid filter/obi_db_http span condition ==="
yq '.processors."filter/obi_db_http".traces.span = ["invalid_ottl_condition("]' \
  "$TMP/node-config.yaml" > "$TMP/neg-invalid-filter.yaml"
yq -e '.processors."filter/obi_db_http".traces.span[0] == "invalid_ottl_condition("' \
  "$TMP/neg-invalid-filter.yaml" >/dev/null

set +e
NEG3_OUT="$(validate_node_config "$TMP/neg-invalid-filter.yaml" 2>&1)"
NEG3_RC=$?
set -e
if [ "$NEG3_RC" -eq 0 ]; then
  echo "FAIL: negative control 3 (invalid filter/obi_db_http condition) unexpectedly passed validate" >&2
  exit 1
fi
echo "PASS: negative control 3 rejected invalid filter/obi_db_http condition (exit ${NEG3_RC})"
printf 'negative_control_3_error=%s\n' "$(printf '%s' "$NEG3_OUT" | tr '\n' ' ')"

echo "=== Negative control 4: invalid transform/obi_tls_conn statement ==="
yq '.processors."transform/obi_tls_conn".trace_statements[0].statements = ["invalid_ottl_statement("]' \
  "$TMP/node-config.yaml" > "$TMP/neg-invalid-tls.yaml"
yq -e '.processors."transform/obi_tls_conn".trace_statements[0].statements[0] == "invalid_ottl_statement("' \
  "$TMP/neg-invalid-tls.yaml" >/dev/null

set +e
NEG4_OUT="$(validate_node_config "$TMP/neg-invalid-tls.yaml" 2>&1)"
NEG4_RC=$?
set -e
if [ "$NEG4_RC" -eq 0 ]; then
  echo "FAIL: negative control 4 (invalid transform/obi_tls_conn statement) unexpectedly passed validate" >&2
  exit 1
fi
echo "PASS: negative control 4 rejected invalid transform/obi_tls_conn statement (exit ${NEG4_RC})"
printf 'negative_control_4_error=%s\n' "$(printf '%s' "$NEG4_OUT" | tr '\n' ' ')"

# Run a single OTLP JSON batch through an isolated collector instance and sink.
# Sets the OTLP receiver and otlphttp exporter endpoints in the caller's config
# YAML, validates it, posts to /v1/<signal> (traces by default, or logs), waits
# for expected_count spans or log records (or timeout), then stops the collector
# so any buffered data flushes before assertions.
run_collector_case() {
  local label="$1"
  local cfg_template="$2"
  local input_json="$3"
  local out_jsonl="$4"
  local expected_count="$5"
  local log_file="$6"
  local signal="${7:-traces}"
  local records
  case "$signal" in
    traces) records='.resourceSpans[]?.scopeSpans[]?.spans[]?' ;;
    logs)   records='.resourceLogs[]?.scopeLogs[]?.logRecords[]?' ;;
  esac

  local ports otlp_port sink_port cfg_file ready code received
  ports="$(python3 -c '
import socket
s1 = socket.socket(); s1.bind(("127.0.0.1", 0))
s2 = socket.socket(); s2.bind(("127.0.0.1", 0))
print(s1.getsockname()[1], s2.getsockname()[1])
s1.close(); s2.close()
')"
  otlp_port="${ports%% *}"
  sink_port="${ports##* }"

  : > "$out_jsonl"
  : > "$log_file"

  python3 - "$sink_port" "$out_jsonl" "/v1/${signal}" <<'PY' &
import http.server
import sys

port = int(sys.argv[1])
out_path = sys.argv[2]
signal_path = sys.argv[3]

class Handler(http.server.BaseHTTPRequestHandler):
    def _read_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            chunks = []
            while True:
                line = self.rfile.readline().strip()
                if not line:
                    continue
                size = int(line.split(b";", 1)[0], 16)
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            return b"".join(chunks).decode("utf-8")
        length = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(length).decode("utf-8")

    def do_POST(self):
        body = self._read_body()
        if self.path == signal_path and body:
            with open(out_path, "a", encoding="utf-8") as f:
                f.write(body.replace("\n", " ") + "\n")
                f.flush()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b"{}")
            return
        self.send_response(404)
        self.end_headers()

    def log_message(self, format, *args):
        return

http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
  SINK_PID=$!

  cfg_file="$TMP/runtime-${label}.yaml"
  OTLP_ENDPOINT="127.0.0.1:${otlp_port}" SINK_ENDPOINT="http://127.0.0.1:${sink_port}" \
    yq '
      .receivers.otlp.protocols.http.endpoint = strenv(OTLP_ENDPOINT) |
      .exporters.otlphttp.endpoint = strenv(SINK_ENDPOINT)
    ' "$cfg_template" > "$cfg_file"

  "$COLLECTOR_BIN" validate --config="$cfg_file"
  "$COLLECTOR_BIN" --config="$cfg_file" > "$log_file" 2>&1 &
  COLLECTOR_PID=$!

  ready=0
  for _ in $(seq 1 30); do
    if ! kill -0 "$COLLECTOR_PID" 2>/dev/null; then
      echo "FAIL: [${label}] collector exited before binding OTLP HTTP listener" >&2
      cat "$log_file" >&2
      exit 1
    fi
    code="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${otlp_port}/v1/${signal}" || true)"
    if [ "$code" = "405" ] || [ "$code" = "400" ] || [ "$code" = "415" ]; then
      ready=1
      break
    fi
    sleep 0.5
  done
  if [ "$ready" -ne 1 ]; then
    echo "FAIL: [${label}] collector did not bind http://127.0.0.1:${otlp_port}/v1/${signal} in time" >&2
    cat "$log_file" >&2
    exit 1
  fi

  curl -fsS -X POST "http://127.0.0.1:${otlp_port}/v1/${signal}" \
    -H 'Content-Type: application/json' \
    --data-binary "@$input_json" >/dev/null

  received=0
  for _ in $(seq 1 40); do
    received="$(jq -s "[.[] | ${records}] | length" "$out_jsonl" 2>/dev/null || echo 0)"
    if [ "$received" -ge "$expected_count" ]; then
      break
    fi
    sleep 0.5
  done

  # Stop collector first so any buffered state flushes before stopping the sink.
  kill -TERM "$COLLECTOR_PID" 2>/dev/null || true
  wait "$COLLECTOR_PID" 2>/dev/null || true
  COLLECTOR_PID=""
  kill -TERM "$SINK_PID" 2>/dev/null || true
  wait "$SINK_PID" 2>/dev/null || true
  SINK_PID=""

  if [ -s "$log_file" ]; then
    echo "--- ${label} collector log ---"
    cat "$log_file"
    echo "--- end ${label} collector log ---"
  fi
}

extract_spans_json() {
  local out_jsonl="$1"
  jq -s '
    [.[] | .resourceSpans[]?.scopeSpans[]?.spans[]?]
    | sort_by(.spanId)
    | map({
        traceId: .traceId,
        spanId: .spanId,
        name: .name,
        kind: .kind,
        attrs: (
          (.attributes // [])
          | map({
              (.key): (
                if (.value | has("stringValue")) then .value.stringValue
                elif (.value | has("intValue")) then (.value.intValue | tonumber)
                elif (.value | has("doubleValue")) then .value.doubleValue
                elif (.value | has("boolValue")) then .value.boolValue
                else null
                end
              )
            })
          | add // {}
        )
      })
  ' "$out_jsonl"
}

FILTER_PROC_YAML="$TMP/obi-db-http-filter.yaml"
TLS_PROC_YAML="$TMP/obi-tls-conn.yaml"
CLIENT_ADDR_PROC_YAML="$TMP/obi-client-address.yaml"
yq '.processors."filter/obi_db_http"' "$TMP/node-config.yaml" > "$FILTER_PROC_YAML"
yq '.processors."transform/obi_tls_conn"' "$TMP/node-config.yaml" > "$TLS_PROC_YAML"
yq '.processors."transform/obi_client_address"' "$TMP/node-config.yaml" > "$CLIENT_ADDR_PROC_YAML"

cat > "$TMP/filter-traces.json" <<'EOF'
{
  "resourceSpans": [
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-ebpf-instrumentation"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "a0000000000000000000000000000001",
              "spanId": "a000000000000001",
              "name": "POST /v1/goals",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "http.request.method", "value": {"stringValue": "POST"}},
                {"key": "network.peer.port", "value": {"intValue": "5432"}}
              ]
            },
            {
              "traceId": "a0000000000000000000000000000002",
              "spanId": "a000000000000002",
              "name": "POST /v1/goals",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "http.request.method", "value": {"stringValue": "POST"}},
                {"key": "network.peer.port", "value": {"intValue": "49152"}}
              ]
            },
            {
              "traceId": "a0000000000000000000000000000003",
              "spanId": "a000000000000003",
              "name": "GET /cache",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "http.request.method", "value": {"stringValue": "GET"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "a0000000000000000000000000000004",
              "spanId": "a000000000000004",
              "name": "SELECT goals",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "db.system.name", "value": {"stringValue": "postgresql"}},
                {"key": "network.peer.port", "value": {"intValue": "5432"}}
              ]
            }
          ]
        }
      ]
    },
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-sdk-go"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "a0000000000000000000000000000005",
              "spanId": "a000000000000005",
              "name": "POST /v1/goals",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "http.request.method", "value": {"stringValue": "POST"}},
                {"key": "network.peer.port", "value": {"intValue": "5432"}}
              ]
            }
          ]
        }
      ]
    }
  ]
}
EOF

echo "=== Runtime check 1 (false-success baseline): 5 marked filter spans without filter ==="
yq -n '
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = [] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/cfg-filter-baseline.yaml"

run_collector_case "filter-baseline" "$TMP/cfg-filter-baseline.yaml" "$TMP/filter-traces.json" "$TMP/filter-baseline.jsonl" 5 "$TMP/filter-baseline.log"
BASELINE_JSON="$(extract_spans_json "$TMP/filter-baseline.jsonl")"
BASELINE_IDS="$(jq -c 'map(.spanId) | sort' <<<"$BASELINE_JSON")"
echo "filter_baseline_spans=${BASELINE_JSON}"
echo "filter_baseline_span_ids=${BASELINE_IDS}"

if ! jq -e '
  (map(.spanId) | sort) == [
    "a000000000000001",
    "a000000000000002",
    "a000000000000003",
    "a000000000000004",
    "a000000000000005"
  ]
  and ((map(select(.spanId == "a000000000000001"))[0].attrs["network.peer.port"] | tostring) == "5432")
  and (map(select(.spanId == "a000000000000001"))[0].attrs["http.request.method"] == "POST")
' <<<"$BASELINE_JSON" >/dev/null; then
  echo "FAIL: baseline run did not export all 5 marked spans" >&2
  cat "$TMP/filter-baseline.jsonl" >&2
  exit 1
fi
echo "PASS: baseline exported all 5 marked spans including false span a000000000000001"

echo "=== Runtime check 2 (active filter): rendered filter/obi_db_http drops only false span ==="
FILTER_FILE="$FILTER_PROC_YAML" yq -n '
  .processors."filter/obi_db_http" = load(strenv(FILTER_FILE)) |
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = ["filter/obi_db_http"] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/cfg-filter-active.yaml"

run_collector_case "filter-active" "$TMP/cfg-filter-active.yaml" "$TMP/filter-traces.json" "$TMP/filter-active.jsonl" 4 "$TMP/filter-active.log"
FILTERED_JSON="$(extract_spans_json "$TMP/filter-active.jsonl")"
FILTERED_IDS="$(jq -c 'map(.spanId) | sort' <<<"$FILTERED_JSON")"
echo "filter_active_spans=${FILTERED_JSON}"
echo "filter_active_span_ids=${FILTERED_IDS}"

if ! jq -e '
  (map(.spanId) | sort) == [
    "a000000000000002",
    "a000000000000003",
    "a000000000000004",
    "a000000000000005"
  ]
  and (map(select(.spanId == "a000000000000001")) | length == 0)
  and ((map(select(.spanId == "a000000000000002"))[0].attrs["network.peer.port"] | tostring) == "49152")
  and ((map(select(.spanId == "a000000000000003"))[0].attrs["network.peer.port"] | tostring) == "6379")
  and ((map(select(.spanId == "a000000000000004"))[0].attrs["network.peer.port"] | tostring) == "5432")
  and ((map(select(.spanId == "a000000000000004"))[0].attrs | has("http.request.method")) | not)
  and ((map(select(.spanId == "a000000000000005"))[0].attrs["network.peer.port"] | tostring) == "5432")
' <<<"$FILTERED_JSON" >/dev/null; then
  echo "FAIL: active filter assertions did not match expected span IDs" >&2
  cat "$TMP/filter-active.jsonl" >&2
  exit 1
fi
echo "PASS: dropped false OBI SERVER HTTP span a000000000000001 (POST /v1/goals, peer port 5432)"
echo "PASS: retained a000000000000002 (OBI SERVER HTTP, peer port 49152)"
echo "PASS: retained a000000000000003 (OBI CLIENT HTTP, peer port 6379)"
echo "PASS: retained a000000000000004 (DB span, peer port 5432, no http.request.method)"
echo "PASS: retained a000000000000005 (non-OBI SERVER HTTP, peer port 5432)"

echo "=== Runtime check 3: TLS spans through transform/obi_tls_conn (34 fixtures) ==="
cat > "$TMP/tls-traces.json" <<'EOF'
{
  "resourceSpans": [
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-ebpf-instrumentation"}},
          {"key": "service.name", "value": {"stringValue": "aiometadata"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "b0000000000000000000000000000001",
              "spanId": "b000000000000001",
              "name": "match-6379-int-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "http.request.method", "value": {"stringValue": "GET"}},
                {"key": "server.address", "value": {"stringValue": "api.example.org"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000002",
              "spanId": "b000000000000002",
              "name": "match-6379-str-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "cdn.example.org"}},
                {"key": "server.port", "value": {"stringValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.0.99"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000003",
              "spanId": "b000000000000003",
              "name": "match-53-int-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "api53.example.org"}},
                {"key": "server.port", "value": {"intValue": "53"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.96.0.10"}},
                {"key": "network.peer.port", "value": {"intValue": "53"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000004",
              "spanId": "b000000000000004",
              "name": "match-3000-int-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "api3000.example.org"}},
                {"key": "server.port", "value": {"intValue": "3000"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.5"}},
                {"key": "network.peer.port", "value": {"intValue": "3000"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000005",
              "spanId": "b000000000000005",
              "name": "match-8080-str-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "api8080.example.org"}},
                {"key": "server.port", "value": {"stringValue": "8080"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.6"}},
                {"key": "network.peer.port", "value": {"intValue": "8080"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000006",
              "spanId": "b000000000000006",
              "name": "match-32768-int-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "api32768.example.org"}},
                {"key": "server.port", "value": {"intValue": "32768"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.7"}},
                {"key": "network.peer.port", "value": {"intValue": "32768"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000007",
              "spanId": "b000000000000007",
              "name": "match-54321-int-distinct",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "apihigh.example.org"}},
                {"key": "server.port", "value": {"intValue": "54321"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.8"}},
                {"key": "network.peer.port", "value": {"intValue": "54321"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000008",
              "spanId": "b000000000000008",
              "name": "match-6379-equal-peer",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "10.244.2.50"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.50"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000009",
              "spanId": "b000000000000009",
              "name": "match-6379-ipv4-loopback",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.51"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000a",
              "spanId": "b00000000000000a",
              "name": "match-6379-ipv6-loopback",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "::1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.52"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000b",
              "spanId": "b00000000000000b",
              "name": "match-6379-ipv4-loopback-no-peer",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000c",
              "spanId": "b00000000000000c",
              "name": "match-53443-unrelated-host",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "other.example.org"}},
                {"key": "server.port", "value": {"intValue": "53443"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.53"}},
                {"key": "network.peer.port", "value": {"intValue": "53443"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000d",
              "spanId": "b00000000000000d",
              "name": "match-47990-unrelated-host",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "other.example.org"}},
                {"key": "server.port", "value": {"intValue": "47990"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.54"}},
                {"key": "network.peer.port", "value": {"intValue": "47990"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000e",
              "spanId": "b00000000000000e",
              "name": "match-6379-ns2-wrong-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns2.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.55"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b000000000000000000000000000000f",
              "spanId": "b00000000000000f",
              "name": "match-47984-unrelated-host",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "other.example.org"}},
                {"key": "server.port", "value": {"intValue": "47984"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.56"}},
                {"key": "network.peer.port", "value": {"intValue": "47984"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000010",
              "spanId": "b000000000000010",
              "name": "match-6379-ns1-wrong-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns1.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.57"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000011",
              "spanId": "b000000000000011",
              "name": "match-6379-ns3-wrong-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns3.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.58"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000012",
              "spanId": "b000000000000012",
              "name": "match-6379-sunshine-wrong-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "10.0.3.13"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.2.59"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "b0000000000000000000000000000013",
              "spanId": "b000000000000013",
              "name": "match-6379-missing-server-addr",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000001",
              "spanId": "c000000000000001",
              "name": "keep-443",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "api443.example.org"}},
                {"key": "server.port", "value": {"intValue": "443"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "443"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000002",
              "spanId": "c000000000000002",
              "name": "keep-1080",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "proxy.example.org"}},
                {"key": "server.port", "value": {"intValue": "1080"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.3.1"}},
                {"key": "network.peer.port", "value": {"intValue": "1080"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000003",
              "spanId": "c000000000000003",
              "name": "keep-6901",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "vnc.example.org"}},
                {"key": "server.port", "value": {"intValue": "6901"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.3.2"}},
                {"key": "network.peer.port", "value": {"intValue": "6901"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000004",
              "spanId": "c000000000000004",
              "name": "keep-32767",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "border.example.org"}},
                {"key": "server.port", "value": {"intValue": "32767"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.3.3"}},
                {"key": "network.peer.port", "value": {"intValue": "32767"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000005",
              "spanId": "c000000000000005",
              "name": "keep-redis-6379",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "db.system.name", "value": {"stringValue": "redis"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000006",
              "spanId": "c000000000000006",
              "name": "keep-http-6379",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "http"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000007",
              "spanId": "c000000000000007",
              "name": "keep-server-6379",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000008",
              "spanId": "c000000000000008",
              "name": "keep-missing-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c0000000000000000000000000000009",
              "spanId": "c000000000000009",
              "name": "keep-malformed-port",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"stringValue": "not-a-port"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            },
            {
              "traceId": "c000000000000000000000000000000a",
              "spanId": "c00000000000000a",
              "name": "keep-exception-ns1-53443",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns1.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "53443"}},
                {"key": "network.peer.address", "value": {"stringValue": "192.168.2.236"}},
                {"key": "network.peer.port", "value": {"intValue": "53443"}}
              ]
            },
            {
              "traceId": "c000000000000000000000000000000b",
              "spanId": "c00000000000000b",
              "name": "keep-exception-ns2-53443",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns2.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "53443"}},
                {"key": "network.peer.address", "value": {"stringValue": "192.168.2.237"}},
                {"key": "network.peer.port", "value": {"intValue": "53443"}}
              ]
            },
            {
              "traceId": "c000000000000000000000000000000c",
              "spanId": "c00000000000000c",
              "name": "keep-exception-ns3-53443",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "ns3.dns.home.shdr.ch"}},
                {"key": "server.port", "value": {"intValue": "53443"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.3.0.10"}},
                {"key": "network.peer.port", "value": {"intValue": "53443"}}
              ]
            },
            {
              "traceId": "c000000000000000000000000000000d",
              "spanId": "c00000000000000d",
              "name": "keep-exception-sunshine-47984",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "10.0.3.13"}},
                {"key": "server.port", "value": {"intValue": "47984"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.0.3.13"}},
                {"key": "network.peer.port", "value": {"intValue": "47984"}}
              ]
            },
            {
              "traceId": "c000000000000000000000000000000e",
              "spanId": "c00000000000000e",
              "name": "keep-exception-sunshine-47990",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "10.0.3.13"}},
                {"key": "server.port", "value": {"intValue": "47990"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.0.3.13"}},
                {"key": "network.peer.port", "value": {"intValue": "47990"}}
              ]
            }
          ]
        }
      ]
    },
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-sdk-go"}},
          {"key": "service.name", "value": {"stringValue": "other-service"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "c000000000000000000000000000000f",
              "spanId": "c00000000000000f",
              "name": "keep-non-obi-6379",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "url.scheme", "value": {"stringValue": "https"}},
                {"key": "server.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "server.port", "value": {"intValue": "6379"}},
                {"key": "network.peer.address", "value": {"stringValue": "127.0.0.1"}},
                {"key": "network.peer.port", "value": {"intValue": "6379"}}
              ]
            }
          ]
        }
      ]
    }
  ]
}
EOF

echo "=== Runtime check 3a (false-success baseline): 34 TLS spans without transform ==="
yq -n '
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = [] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/cfg-tls-baseline.yaml"

run_collector_case "tls-baseline" "$TMP/cfg-tls-baseline.yaml" "$TMP/tls-traces.json" "$TMP/tls-baseline.jsonl" 34 "$TMP/tls-baseline.log"
TLS_BASELINE_JSON="$(extract_spans_json "$TMP/tls-baseline.jsonl")"
echo "tls_baseline_count=$(jq 'length' <<<"$TLS_BASELINE_JSON")"
if ! jq -e '
  length == 34
  and (map(select(.name == "match-6379-int-distinct"))[0].attrs | has("network.peer.address") and has("network.peer.port") and has("server.port"))
  and (map(select(.name == "match-6379-ipv4-loopback"))[0].attrs["server.address"] == "127.0.0.1")
  and (map(select(.name == "match-53443-unrelated-host"))[0].attrs["server.port"] == 53443)
  and (map(select(.name == "match-47984-unrelated-host"))[0].attrs["server.port"] == 47984)
  and (map(select(.name == "match-47990-unrelated-host"))[0].attrs["server.port"] == 47990)
' <<<"$TLS_BASELINE_JSON" >/dev/null; then
  echo "FAIL: tls baseline did not retain expected suspect fields across all 34 fixtures" >&2
  exit 1
fi
echo "PASS: baseline exported all 34 TLS fixtures with suspect fields intact"

echo "=== Runtime check 3b (active transform/obi_tls_conn, pass 1): 34 TLS spans ==="
TLS_FILE="$TLS_PROC_YAML" yq -n '
  .processors."transform/obi_tls_conn" = load(strenv(TLS_FILE)) |
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = ["transform/obi_tls_conn"] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/cfg-tls-active.yaml"

run_collector_case "tls-active-p1" "$TMP/cfg-tls-active.yaml" "$TMP/tls-traces.json" "$TMP/tls-active-p1.jsonl" 34 "$TMP/tls-active-p1.log"
TLS_P1_JSON="$(extract_spans_json "$TMP/tls-active-p1.jsonl")"
TLS_BASE_IDS="$(jq -c 'map({traceId, spanId})' <<<"$TLS_BASELINE_JSON")"
TLS_P1_IDS="$(jq -c 'map({traceId, spanId})' <<<"$TLS_P1_JSON")"
if [ "$TLS_BASE_IDS" != "$TLS_P1_IDS" ]; then
  echo "FAIL: traceId/spanId mismatch between baseline and active pass 1" >&2
  exit 1
fi
echo "tls_active_p1_spans=${TLS_P1_JSON}"

if ! jq -e '
  length == 34
  and (map(select(.name == "match-6379-int-distinct"))[0].attrs == {"url.scheme": "https", "http.request.method": "GET", "server.address": "api.example.org"})
  and (map(select(.name == "match-6379-str-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "cdn.example.org"})
  and (map(select(.name == "match-53-int-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "api53.example.org"})
  and (map(select(.name == "match-3000-int-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "api3000.example.org"})
  and (map(select(.name == "match-8080-str-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "api8080.example.org"})
  and (map(select(.name == "match-32768-int-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "api32768.example.org"})
  and (map(select(.name == "match-54321-int-distinct"))[0].attrs == {"url.scheme": "https", "server.address": "apihigh.example.org"})
  and (map(select(.name == "match-6379-equal-peer"))[0].attrs == {"url.scheme": "https"})
  and (map(select(.name == "match-6379-ipv4-loopback"))[0].attrs == {"url.scheme": "https"})
  and (map(select(.name == "match-6379-ipv6-loopback"))[0].attrs == {"url.scheme": "https"})
  and (map(select(.name == "match-6379-ipv4-loopback-no-peer"))[0].attrs == {"url.scheme": "https"})
  and (map(select(.name == "match-53443-unrelated-host"))[0].attrs == {"url.scheme": "https", "server.address": "other.example.org"})
  and (map(select(.name == "match-47990-unrelated-host"))[0].attrs == {"url.scheme": "https", "server.address": "other.example.org"})
  and (map(select(.name == "match-47984-unrelated-host"))[0].attrs == {"url.scheme": "https", "server.address": "other.example.org"})
  and (map(select(.name == "match-6379-ns1-wrong-port"))[0].attrs == {"url.scheme": "https", "server.address": "ns1.dns.home.shdr.ch"})
  and (map(select(.name == "match-6379-ns2-wrong-port"))[0].attrs == {"url.scheme": "https", "server.address": "ns2.dns.home.shdr.ch"})
  and (map(select(.name == "match-6379-ns3-wrong-port"))[0].attrs == {"url.scheme": "https", "server.address": "ns3.dns.home.shdr.ch"})
  and (map(select(.name == "match-6379-sunshine-wrong-port"))[0].attrs == {"url.scheme": "https", "server.address": "10.0.3.13"})
  and (map(select(.name == "match-6379-missing-server-addr"))[0].attrs == {"url.scheme": "https"})
  and (map(select(.name == "keep-443"))[0].attrs == {"url.scheme": "https", "server.address": "api443.example.org", "server.port": 443, "network.peer.address": "127.0.0.1", "network.peer.port": 443})
  and (map(select(.name == "keep-1080"))[0].attrs == {"url.scheme": "https", "server.address": "proxy.example.org", "server.port": 1080, "network.peer.address": "10.244.3.1", "network.peer.port": 1080})
  and (map(select(.name == "keep-6901"))[0].attrs == {"url.scheme": "https", "server.address": "vnc.example.org", "server.port": 6901, "network.peer.address": "10.244.3.2", "network.peer.port": 6901})
  and (map(select(.name == "keep-32767"))[0].attrs == {"url.scheme": "https", "server.address": "border.example.org", "server.port": 32767, "network.peer.address": "10.244.3.3", "network.peer.port": 32767})
  and (map(select(.name == "keep-redis-6379"))[0].attrs == {"db.system.name": "redis", "server.address": "127.0.0.1", "server.port": 6379, "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
  and (map(select(.name == "keep-http-6379"))[0].attrs == {"url.scheme": "http", "server.address": "127.0.0.1", "server.port": 6379, "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
  and (map(select(.name == "keep-server-6379"))[0].attrs == {"url.scheme": "https", "server.address": "127.0.0.1", "server.port": 6379, "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
  and (map(select(.name == "keep-missing-port"))[0].attrs == {"url.scheme": "https", "server.address": "127.0.0.1", "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
  and (map(select(.name == "keep-malformed-port"))[0].attrs == {"url.scheme": "https", "server.address": "127.0.0.1", "server.port": "not-a-port", "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
  and (map(select(.name == "keep-exception-ns1-53443"))[0].attrs == {"url.scheme": "https", "server.address": "ns1.dns.home.shdr.ch", "server.port": 53443, "network.peer.address": "192.168.2.236", "network.peer.port": 53443})
  and (map(select(.name == "keep-exception-ns2-53443"))[0].attrs == {"url.scheme": "https", "server.address": "ns2.dns.home.shdr.ch", "server.port": 53443, "network.peer.address": "192.168.2.237", "network.peer.port": 53443})
  and (map(select(.name == "keep-exception-ns3-53443"))[0].attrs == {"url.scheme": "https", "server.address": "ns3.dns.home.shdr.ch", "server.port": 53443, "network.peer.address": "10.3.0.10", "network.peer.port": 53443})
  and (map(select(.name == "keep-exception-sunshine-47984"))[0].attrs == {"url.scheme": "https", "server.address": "10.0.3.13", "server.port": 47984, "network.peer.address": "10.0.3.13", "network.peer.port": 47984})
  and (map(select(.name == "keep-exception-sunshine-47990"))[0].attrs == {"url.scheme": "https", "server.address": "10.0.3.13", "server.port": 47990, "network.peer.address": "10.0.3.13", "network.peer.port": 47990})
  and (map(select(.name == "keep-non-obi-6379"))[0].attrs == {"url.scheme": "https", "server.address": "127.0.0.1", "server.port": 6379, "network.peer.address": "127.0.0.1", "network.peer.port": 6379})
' <<<"$TLS_P1_JSON" >/dev/null; then
  echo "FAIL: active transform/obi_tls_conn assertions failed" >&2
  exit 1
fi
echo "PASS: all 19 matching TLS spans corrected and all 15 controls (incl. all 5 exceptions) preserved"

echo "=== Runtime check 3c (idempotency pass 2): replay corrected spans ==="
jq -s '{resourceSpans: map(.resourceSpans[]?)}' "$TMP/tls-active-p1.jsonl" > "$TMP/tls-pass2-input.json"
run_collector_case "tls-active-p2" "$TMP/cfg-tls-active.yaml" "$TMP/tls-pass2-input.json" "$TMP/tls-active-p2.jsonl" 34 "$TMP/tls-active-p2.log"
TLS_P2_JSON="$(extract_spans_json "$TMP/tls-active-p2.jsonl")"
if [ "$TLS_P1_JSON" != "$TLS_P2_JSON" ]; then
  echo "FAIL: second pass over corrected spans changed output" >&2
  exit 1
fi
echo "PASS: second pass over corrected spans is idempotent (0 diffs across 34 spans)"

echo "=== Runtime check 3d (wrong-order control): server.port deleted first leaves suspect fields ==="
yq '.trace_statements[0].statements = (.trace_statements[0].statements | [.[3], .[0], .[1], .[2]])' \
  "$TLS_PROC_YAML" > "$TMP/obi-tls-conn-wrong-order.yaml"
TLS_FILE="$TMP/obi-tls-conn-wrong-order.yaml" yq -n '
  .processors."transform/obi_tls_conn" = load(strenv(TLS_FILE)) |
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = ["transform/obi_tls_conn"] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/cfg-tls-wrong-order.yaml"
run_collector_case "tls-wrong-order" "$TMP/cfg-tls-wrong-order.yaml" "$TMP/tls-traces.json" "$TMP/tls-wrong-order.jsonl" 34 "$TMP/tls-wrong-order.log"
TLS_WO_JSON="$(extract_spans_json "$TMP/tls-wrong-order.jsonl")"
if ! jq -e '
  (map(select(.name == "match-6379-ipv4-loopback"))[0].attrs["server.address"] == "127.0.0.1")
  and (map(select(.name == "match-6379-ipv4-loopback"))[0].attrs["network.peer.address"] == "10.244.2.51")
  and ((map(select(.name == "match-6379-ipv4-loopback"))[0].attrs | has("server.port")) | not)
' <<<"$TLS_WO_JSON" >/dev/null; then
  echo "FAIL: wrong-order control did not demonstrate why server.port must be deleted last" >&2
  exit 1
fi
echo "PASS: deleting server.port first leaves peer attrs and loopback server.address intact"

echo "=== Runtime check 4: client-address spans through filter/obi_db_http + transform/obi_tls_conn + transform/obi_client_address ==="
FILTER_FILE="$FILTER_PROC_YAML" TLS_FILE="$TLS_PROC_YAML" PROC_FILE="$CLIENT_ADDR_PROC_YAML" yq -n '
  .processors."filter/obi_db_http" = load(strenv(FILTER_FILE)) |
  .processors."transform/obi_tls_conn" = load(strenv(TLS_FILE)) |
  .processors."transform/obi_client_address" = load(strenv(PROC_FILE)) |
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.traces.receivers = ["otlp"] |
  .service.pipelines.traces.processors = ["filter/obi_db_http", "transform/obi_tls_conn", "transform/obi_client_address"] |
  .service.pipelines.traces.exporters = ["otlphttp"]
' > "$TMP/runtime-config.yaml"

BATCHES_FILE="$TMP/received-batches.jsonl"

cat > "$TMP/input-traces.json" <<'EOF'
{
  "resourceSpans": [
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-ebpf-instrumentation"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "01010101010101010101010101010101",
              "spanId": "0101010101010101",
              "name": "incoming-obi-server",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "client.address", "value": {"stringValue": "db-backup-immich.immich"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.121"}}
              ]
            },
            {
              "traceId": "02020202020202020202020202020202",
              "spanId": "0202020202020202",
              "name": "outgoing-obi-client",
              "kind": 3,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "client.address", "value": {"stringValue": "caller.example"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.122"}}
              ]
            },
            {
              "traceId": "04040404040404040404040404040404",
              "spanId": "0404040404040404",
              "name": "incoming-obi-server-no-peer",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "client.address", "value": {"stringValue": "no-peer.example"}}
              ]
            }
          ]
        }
      ]
    },
    {
      "resource": {
        "attributes": [
          {"key": "telemetry.distro.name", "value": {"stringValue": "opentelemetry-sdk-go"}}
        ]
      },
      "scopeSpans": [
        {
          "scope": {"name": "ci-probe"},
          "spans": [
            {
              "traceId": "03030303030303030303030303030303",
              "spanId": "0303030303030303",
              "name": "other-sdk-server",
              "kind": 2,
              "startTimeUnixNano": "1700000000000000000",
              "endTimeUnixNano": "1700000000010000000",
              "attributes": [
                {"key": "client.address", "value": {"stringValue": "other.example"}},
                {"key": "network.peer.address", "value": {"stringValue": "10.244.1.123"}}
              ]
            }
          ]
        }
      ]
    }
  ]
}
EOF

run_collector_case "client-address" "$TMP/runtime-config.yaml" "$TMP/input-traces.json" "$BATCHES_FILE" 4 "$TMP/collector.log"

RESULT_JSON="$(extract_spans_json "$BATCHES_FILE")"

echo "observed_spans=${RESULT_JSON}"

if ! jq -e '
  length == 4
  and (map(select(.name == "incoming-obi-server")) | length == 1)
  and (map(select(.name == "outgoing-obi-client")) | length == 1)
  and (map(select(.name == "other-sdk-server")) | length == 1)
  and (map(select(.name == "incoming-obi-server-no-peer")) | length == 1)
  and ((map(select(.name == "incoming-obi-server"))[0].attrs["client.address"]) == "10.244.1.121")
  and ((map(select(.name == "incoming-obi-server"))[0].attrs["network.peer.address"]) == "10.244.1.121")
  and ((map(select(.name == "outgoing-obi-client"))[0].attrs["client.address"]) == "caller.example")
  and ((map(select(.name == "outgoing-obi-client"))[0].attrs["network.peer.address"]) == "10.244.1.122")
  and ((map(select(.name == "other-sdk-server"))[0].attrs["client.address"]) == "other.example")
  and ((map(select(.name == "other-sdk-server"))[0].attrs["network.peer.address"]) == "10.244.1.123")
  and ((map(select(.name == "incoming-obi-server-no-peer"))[0].attrs["client.address"]) == "no-peer.example")
  and ((map(select(.name == "incoming-obi-server-no-peer"))[0].attrs | has("network.peer.address")) | not)
' <<<"$RESULT_JSON" >/dev/null; then
  echo "FAIL: span assertions did not match expected results" >&2
  echo "raw_batches:" >&2
  cat "$BATCHES_FILE" >&2
  exit 1
fi

echo "PASS: span 1 incoming-obi-server client.address=10.244.1.121 (rewritten from db-backup-immich.immich)"
echo "PASS: span 2 outgoing-obi-client client.address=caller.example (unchanged)"
echo "PASS: span 3 other-sdk-server client.address=other.example (unchanged)"
echo "PASS: span 4 incoming-obi-server-no-peer client.address=no-peer.example (unchanged, no network.peer.address)"
echo "PASS: all 4 spans arrived and only incoming-obi-server changed"

echo "=== Runtime check: fake pod specs through rendered transform/redact_pod_env ==="
# Every value that must be masked holds the marker FAKE; kept text never does.
# "want" is the input with each literal value set to ****, so names, Secret
# references and JSON structure must survive byte for byte.
jq -n '
  def mask: (.. | objects | select(has("name") and has("value")) | .value) = "****";
  def spec: {env: [
    {name: "PLAIN", value: "FAKE-not-real"},
    {name: "QUOTES", value: "FAKE \"quoted\" FAKE-tail"},
    {name: "BACKSLASHES", value: "FAKE\\path\\\"FAKE-tail\\"},
    {name: "NEWLINES", value: "FAKE-line1\nFAKE-line2\tFAKE-tab"},
    {name: "EMPTY", value: ""},
    {name: "NAME\"QUOTE", value: "FAKE-quoted-name"},
    {name: "NAME\\SLASH\\", value: "FAKE-slashed-name"},
    {name: "REF", valueFrom: {secretKeyRef: {name: "s", key: "k"}}},
    {name: "LAST", value: "FAKE-{\"name\":\"x\",\"value\":\"FAKE-inner\"}"}
  ]};
  def annotated: {
    metadata: {annotations: {"kubectl.kubernetes.io/last-applied-configuration": ((spec | tojson) + "\n")}},
    spec: spec
  };
  def annotated_want:
    annotated
    | .metadata.annotations[] |= ((fromjson | mask | tojson) + "\n")
    | .spec |= mask;
  def text($case; $body; $want):
    {case: $case, body: {stringValue: $body}, want: {stringValue: $want}};
  def same($case; $body): text($case; $body; $body);
  "I0101 00:00:00.000000 1 reconciler.go:1] \"Waiting for detach\" pod=" as $prefix
  | [
      text("json"; spec | tojson; spec | mask | tojson),
      text("annotation"; annotated | tojson; annotated_want | tojson),
      text("annotation-only"; {a: (spec | tojson)} | tojson; {a: (spec | mask | tojson)} | tojson),
      text("prefixed"; $prefix + (spec | tojson); $prefix + (spec | mask | tojson)),
      text("cut-off"; "{\"env\":[{\"name\":\"A\",\"value\":\"FAKE-cut"; "{\"env\":[{\"name\":\"A\",\"value\":\"****"),
      text("cut-off-nested";
        {a: ({env: [{name: "A", value: "FAKE\"cut"}]} | tojson)} | tojson | .[:index("cut")];
        {a: ({env: [{name: "A", value: "****"}]} | tojson)} | tojson | .[:index("****") + 4]),
      # Go writes < as \u003c, which jq does not.
      text("unicode-name";
        "{\"env\":[{\"name\":\"A\\u003cB\",\"value\":\"FAKE\"}]}";
        "{\"env\":[{\"name\":\"A\\u003cB\",\"value\":\"****\"}]}"),
      text("unicode-name-nested";
        "{\"a\":\"{\\\"env\\\":[{\\\"name\\\":\\\"A\\\\u003cB\\\",\\\"value\\\":\\\"FAKE\\\"}]}\"}";
        "{\"a\":\"{\\\"env\\\":[{\\\"name\\\":\\\"A\\\\u003cB\\\",\\\"value\\\":\\\"****\\\"}]}\"}"),
      same("secret-ref"; {env: [{name: "A", valueFrom: {secretKeyRef: {name: "s", key: "k"}}}]} | tojson),
      same("no-env"; {labels: [{name: "a", value: "kept"}]} | tojson),
      same("ordinary"; "volume env detach: name=a value=kept \"quoted\" \\ $1"),
      ({kvlistValue: {values: [{key: "env", value: {stringValue: "{\"env\":[{\"name\":\"A\",\"value\":\"kept\"}]}"}}]}} as $map
        | {case: "non-string", body: $map, want: $map})
    ]
' > "$TMP/log-cases.json"
jq '{resourceLogs: [{scopeLogs: [{logRecords: map({
      body: .body,
      attributes: [{key: "case", value: {stringValue: .case}}]
    })}]}]}' "$TMP/log-cases.json" > "$TMP/input-logs.json"
LOG_COUNT="$(jq length "$TMP/log-cases.json")"

# observed_bodies BATCHES -> {case: body}
observed_bodies() {
  jq -s '[.[] | .resourceLogs[]?.scopeLogs[]?.logRecords[]?
    | {key: (.attributes[] | select(.key == "case") | .value.stringValue), value: .body}]
    | {count: length, bodies: from_entries}' "$1"
}

# assert_bodies BATCHES FIELD [CASES_FILE]: every record arrived once with the FIELD body.
assert_bodies() {
  local cases_file="${3:-$TMP/log-cases.json}"
  local observed
  observed="$(observed_bodies "$1")"
  if ! jq -e --argjson observed "$observed" --arg field "$2" '
    $observed.count == length
    and $observed.bodies == (map({key: .case, value: .[$field]}) | from_entries)
  ' "$cases_file" >/dev/null; then
    echo "FAIL: log bodies differ from the expected ${2} bodies" >&2
    printf 'observed=%s\n' "$observed" >&2
    exit 1
  fi
}

yq -n '
  .exporters.otlphttp.encoding = "json" |
  .exporters.otlphttp.compression = "none" |
  .exporters.otlphttp.sending_queue.enabled = false |
  .exporters.otlphttp.retry_on_failure.enabled = false |
  .service.telemetry.logs.level = "warn" |
  .service.telemetry.metrics.level = "none" |
  .service.pipelines.logs.receivers = ["otlp"] |
  .service.pipelines.logs.processors = [] |
  .service.pipelines.logs.exporters = ["otlphttp"]
' > "$TMP/cfg-logs-control.yaml"
NODE_CONFIG="$TMP/node-config.yaml" yq '
  .processors."transform/redact_pod_env" = (load(strenv(NODE_CONFIG)) | .processors."transform/redact_pod_env") |
  .service.pipelines.logs.processors = ["transform/redact_pod_env"]
' "$TMP/cfg-logs-control.yaml" > "$TMP/cfg-logs-masked.yaml"

run_collector_case "logs-control" "$TMP/cfg-logs-control.yaml" "$TMP/input-logs.json" "$TMP/control-logs.jsonl" "$LOG_COUNT" "$TMP/logs-control.log" logs
assert_bodies "$TMP/control-logs.jsonl" body
grep -q FAKE "$TMP/control-logs.jsonl"
echo "PASS: without the processor all ${LOG_COUNT} records keep their fake values"

run_collector_case "logs-masked" "$TMP/cfg-logs-masked.yaml" "$TMP/input-logs.json" "$TMP/masked-logs.jsonl" "$LOG_COUNT" "$TMP/logs-masked.log" logs
assert_bodies "$TMP/masked-logs.jsonl" want
if grep -q FAKE "$TMP/masked-logs.jsonl"; then
  echo "FAIL: a fake value remains after transform/redact_pod_env" >&2
  exit 1
fi
observed_bodies "$TMP/masked-logs.jsonl" | jq -e '.bodies
  | (.json.stringValue | fromjson),
    (.annotation.stringValue | fromjson | .metadata.annotations[] | fromjson),
    (."annotation-only".stringValue | fromjson | .a | fromjson)
  | type == "object"' >/dev/null
echo "PASS: no fake value remains; JSON and annotations parse; names, Secret references and control bodies are unchanged"

echo "=== Runtime check: 16 fake contract lines through rendered transform/redact_logs ==="
jq -n '
  def text($case; $body; $want):
    {case: $case, body: {stringValue: $body}, want: {stringValue: $want}};
  def same($case; $body): text($case; $body; $body);
  [
    text("query";
      "redaction-canary query http://example.test/xmltv.php?username=u&password=FAKE-not-real";
      "redaction-canary query http://example.test/xmltv.php?username=u&password=[REDACTED]"),
    text("movie";
      "redaction-canary movie http://example.test/movie/FAKE-user/FAKE-not-real/123.mkv";
      "redaction-canary movie http://example.test/movie/[REDACTED]/[REDACTED]/123.mkv"),
    text("timeshift";
      "redaction-canary timeshift http://example.test/timeshift/FAKE-user/FAKE-not-real/60/start/1.ts";
      "redaction-canary timeshift http://example.test/timeshift/[REDACTED]/[REDACTED]/60/start/1.ts"),
    text("m3u";
      "redaction-canary m3u http://example.test/m3u-stream/live/FAKE-user/FAKE-not-real/7";
      "redaction-canary m3u http://example.test/m3u-stream/live/[REDACTED]/[REDACTED]/7"),
    text("tuliprox";
      "redaction-canary tuliprox https://tuliprox.home.shdr.ch/FAKE-user/FAKE-not-real/456";
      "redaction-canary tuliprox https://tuliprox.home.shdr.ch/[REDACTED]/[REDACTED]/456"),
    text("logo";
      "redaction-canary logo https://tuliprox.home.shdr.ch/resource/m3u/FAKE-user/FAKE-not-real/7/logo";
      "redaction-canary logo https://tuliprox.home.shdr.ch/resource/m3u/[REDACTED]/[REDACTED]/7/logo"),
    text("xtream-resource";
      "redaction-canary xtream-resource https://tuliprox.home.shdr.ch/resource/live/FAKE-user/FAKE-not-real/7/logo";
      "redaction-canary xtream-resource https://tuliprox.home.shdr.ch/resource/live/[REDACTED]/[REDACTED]/7/logo"),
    text("epg-resource";
      "redaction-canary epg-resource https://tuliprox.home.shdr.ch/resource/epg/FAKE-user/FAKE-not-real/xFAKEICON";
      "redaction-canary epg-resource https://tuliprox.home.shdr.ch/resource/epg/[REDACTED]/[REDACTED]/xFAKEICON"),
    text("hls";
      "redaction-canary hls https://tuliprox.home.shdr.ch/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART";
      "redaction-canary hls https://tuliprox.home.shdr.ch/hls/[REDACTED]/[REDACTED]/1/2/7/xFAKEPART"),
    same("gw-m3u";
      "{\"canary\":\"redaction-canary gw-m3u\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"/m3u-stream/FAKE-user/FAKE-not-real/7.ts\"}}"),
    same("gw-live";
      "{\"canary\":\"redaction-canary gw-live\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"/live/FAKE-user/FAKE-not-real/7\"}}"),
    same("gw-bare";
      "{\"canary\":\"redaction-canary gw-bare\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"/FAKE-user/FAKE-not-real/7\"}}"),
    same("gw-logo";
      "{\"canary\":\"redaction-canary gw-logo\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"/resource/m3u/FAKE-user/FAKE-not-real/7/logo\"}}"),
    same("gw-hls";
      "{\"canary\":\"redaction-canary gw-hls\",\"request\":{\"host\":\"tuliprox.home.shdr.ch\",\"uri\":\"/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART\"}}"),
    same("control";
      "redaction-canary control https://example.test/3/movie/550/images/1 get.php?type=m3u_plus pwd=/home/x"),
    same("gw-control";
      "{\"canary\":\"redaction-canary gw-control\",\"request\":{\"host\":\"example.test\",\"uri\":\"/live/FAKE-user/FAKE-visible/7\"}}")
  ]
' > "$TMP/redact-logs-cases.json"
jq '{resourceLogs: [{scopeLogs: [{logRecords: map({
      body: .body,
      attributes: [{key: "case", value: {stringValue: .case}}]
    })}]}]}' "$TMP/redact-logs-cases.json" > "$TMP/input-redact-logs.json"
REDACT_LOG_COUNT="$(jq length "$TMP/redact-logs-cases.json")"
test "$REDACT_LOG_COUNT" -eq 16

NODE_CONFIG="$TMP/node-config.yaml" yq '
  .processors."transform/redact_logs" = (load(strenv(NODE_CONFIG)) | .processors."transform/redact_logs") |
  .service.pipelines.logs.processors = ["transform/redact_logs"]
' "$TMP/cfg-logs-control.yaml" > "$TMP/cfg-redact-logs.yaml"

run_collector_case "redact-logs-control" "$TMP/cfg-logs-control.yaml" "$TMP/input-redact-logs.json" "$TMP/redact-logs-control.jsonl" "$REDACT_LOG_COUNT" "$TMP/redact-logs-control.log" logs
echo "--- redact_logs control output (without processor) ---"
observed_bodies "$TMP/redact-logs-control.jsonl" | jq -S .
echo "--- end redact_logs control output ---"
assert_bodies "$TMP/redact-logs-control.jsonl" body "$TMP/redact-logs-cases.json"
echo "PASS: without transform/redact_logs all ${REDACT_LOG_COUNT} contract lines equal their inputs"

run_collector_case "redact-logs-masked" "$TMP/cfg-redact-logs.yaml" "$TMP/input-redact-logs.json" "$TMP/redact-logs-masked.jsonl" "$REDACT_LOG_COUNT" "$TMP/redact-logs-masked.log" logs
echo "--- redact_logs masked output (with transform/redact_logs) ---"
observed_bodies "$TMP/redact-logs-masked.jsonl" | jq -S .
echo "--- end redact_logs masked output ---"
assert_bodies "$TMP/redact-logs-masked.jsonl" want "$TMP/redact-logs-cases.json"
echo "PASS: transform/redact_logs masked all 9 address lines and preserved all 5 gateway lines and 2 controls byte for byte"
