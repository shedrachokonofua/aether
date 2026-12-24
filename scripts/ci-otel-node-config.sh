#!/usr/bin/env bash
# Validate the rendered otel-daemonset node collector configuration against the
# pinned Helm chart and the exact otelcol-k8s binary from local.otel_image.
#
# Runs with no credentials, state, or secrets:
# 1. Evaluates locals from tofu/k8s-platform/otel_collector.tf via tofu console.
# 2. Renders the Helm chart (including all presets) via helm template.
# 3. Extracts otelcol-k8s from local.otel_image digest via crane.
# 4. Runs otelcol-k8s validate on the rendered node config with harmless
#    placeholders for /hostfs and the service account token.
# 5. Runs two negative controls that must fail validation:
#    - unknown k8sattributes metadata field
#    - invalid statement in transform/obi_client_address
# 6. Starts 0.167.0 with the rendered transform/obi_client_address processor,
#    sends four OTLP spans, and asserts all four arrive with only the incoming
#    OBI server span carrying network.peer.address rewritten.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTEL_TF="${REPO_ROOT}/tofu/k8s-platform/otel_collector.tf"
TMP="$(mktemp -d)"

CREATED_HOSTFS=0
CREATED_SA_DIR=0
CREATED_SA_TOKEN=0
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
tofu version | head -n 1
printf 'helm: %s\n' "$(helm version --short)"
printf 'crane: %s\n' "$(crane version)"
yq --version
jq --version
python3 --version
curl --version | head -n 1

echo "=== Extract repo values via tofu console ==="
EVAL_DIR="$TMP/eval"
mkdir -p "$EVAL_DIR"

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

cat > "$EVAL_DIR/stubs.tf" <<'EOF'
# Stand-ins for the two locals declared outside otel_collector.tf so tofu
# console can evaluate local.otel_daemonset_values without remote state.
locals {
  cluster_name              = "ci-cluster"
  node_agent_priority_class = "aether-node-agent"
}
EOF

RESOURCE_HEADER="$(awk '
  /^resource "helm_release" "otel_collector_daemonset" \{/ { in_res = 1 }
  in_res { print }
  in_res && /^  values =/ { exit }
' "$OTEL_TF")"

extract_string_attr() {
  local key="$1"
  printf '%s\n' "$RESOURCE_HEADER" | sed -nE "s/^  ${key}[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" | head -n 1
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
yq -e '.processors."transform/k8s_labels".metric_statements[0].statements | contains(["delete_key(attributes, \"k8s.pod.ip\")"])' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/k8s_otlp_metrics".metric_statements[0].statements | contains(["delete_key(attributes, \"k8s.pod.ip\")"])' "$TMP/node-config.yaml" >/dev/null
yq -e '.processors."transform/obi_client_address".error_mode == "ignore"' "$TMP/node-config.yaml" >/dev/null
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
BIN_MEMBER="$(tar -tf "$TMP/rootfs.tar" | awk -v rel="$BIN_REL" '$0 == rel || $0 == "./" rel { print; exit }')"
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
if [ ! -e "$SA_TOKEN" ]; then
  if [ ! -d "$SA_DIR" ]; then
    mkdir -p "$SA_DIR"
    CREATED_SA_DIR=1
  fi
  printf 'ci-placeholder-token\n' > "$SA_TOKEN"
  CREATED_SA_TOKEN=1
  echo "placeholder: created ${SA_TOKEN}"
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

echo "=== Runtime check: four OTLP spans through rendered transform/obi_client_address ==="
PORTS="$(python3 -c '
import socket
s1 = socket.socket(); s1.bind(("127.0.0.1", 0))
s2 = socket.socket(); s2.bind(("127.0.0.1", 0))
print(s1.getsockname()[1], s2.getsockname()[1])
s1.close(); s2.close()
')"
OTLP_PORT="${PORTS%% *}"
SINK_PORT="${PORTS##* }"

BATCHES_FILE="$TMP/received-batches.jsonl"
: > "$BATCHES_FILE"

python3 - "$SINK_PORT" "$BATCHES_FILE" <<'PY' &
import http.server
import sys

port = int(sys.argv[1])
out_path = sys.argv[2]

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
        if self.path == "/v1/traces" and body:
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

# Copy the rendered processor verbatim; only receivers, exporter, and telemetry are test wiring.
PROC_YAML="$TMP/obi-processor.yaml"
yq '.processors."transform/obi_client_address"' "$TMP/node-config.yaml" > "$PROC_YAML"
OTLP_ENDPOINT="127.0.0.1:${OTLP_PORT}" SINK_ENDPOINT="http://127.0.0.1:${SINK_PORT}" PROC_FILE="$PROC_YAML" \
  yq -n '
    .receivers.otlp.protocols.http.endpoint = strenv(OTLP_ENDPOINT) |
    .processors."transform/obi_client_address" = load(strenv(PROC_FILE)) |
    .exporters.otlphttp.endpoint = strenv(SINK_ENDPOINT) |
    .exporters.otlphttp.encoding = "json" |
    .exporters.otlphttp.compression = "none" |
    .exporters.otlphttp.sending_queue.enabled = false |
    .exporters.otlphttp.retry_on_failure.enabled = false |
    .service.telemetry.logs.level = "warn" |
    .service.telemetry.metrics.level = "none" |
    .service.pipelines.traces.receivers = ["otlp"] |
    .service.pipelines.traces.processors = ["transform/obi_client_address"] |
    .service.pipelines.traces.exporters = ["otlphttp"]
  ' > "$TMP/runtime-config.yaml"

"$COLLECTOR_BIN" validate --config="$TMP/runtime-config.yaml"
"$COLLECTOR_BIN" --config="$TMP/runtime-config.yaml" > "$TMP/collector.log" 2>&1 &
COLLECTOR_PID=$!

# Wait for the OTLP HTTP receiver to bind (bounded loop).
READY=0
for _ in $(seq 1 30); do
  if ! kill -0 "$COLLECTOR_PID" 2>/dev/null; then
    echo "FAIL: collector exited before binding OTLP HTTP listener" >&2
    cat "$TMP/collector.log" >&2
    exit 1
  fi
  CODE="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${OTLP_PORT}/v1/traces" || true)"
  if [ "$CODE" = "405" ] || [ "$CODE" = "400" ] || [ "$CODE" = "415" ]; then
    READY=1
    break
  fi
  sleep 0.5
done
if [ "$READY" -ne 1 ]; then
  echo "FAIL: collector did not bind http://127.0.0.1:${OTLP_PORT}/v1/traces in time" >&2
  cat "$TMP/collector.log" >&2
  exit 1
fi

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

curl -fsS -X POST "http://127.0.0.1:${OTLP_PORT}/v1/traces" \
  -H 'Content-Type: application/json' \
  --data-binary "@$TMP/input-traces.json" >/dev/null

RECEIVED=0
for _ in $(seq 1 40); do
  RECEIVED="$(jq -s '[.[] | .resourceSpans[]?.scopeSpans[]?.spans[]?] | length' "$BATCHES_FILE" 2>/dev/null || echo 0)"
  if [ "$RECEIVED" -ge 4 ]; then
    break
  fi
  sleep 0.5
done

# Stop collector so any buffered state flushes before final assertions.
kill -TERM "$COLLECTOR_PID" 2>/dev/null || true
wait "$COLLECTOR_PID" 2>/dev/null || true
COLLECTOR_PID=""
kill -TERM "$SINK_PID" 2>/dev/null || true
wait "$SINK_PID" 2>/dev/null || true
SINK_PID=""

if [ -s "$TMP/collector.log" ]; then
  echo "--- collector log ---"
  cat "$TMP/collector.log"
  echo "--- end collector log ---"
fi

RESULT_JSON="$(jq -s '
  [.[] | .resourceSpans[]?.scopeSpans[]?.spans[]?]
  | map({
      name: .name,
      kind: .kind,
      attrs: ((.attributes // []) | map({(.key): (.value.stringValue // null)}) | add // {})
    })
' "$BATCHES_FILE")"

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
