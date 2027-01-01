#!/usr/bin/env bash
# Validate that the pinned trivy-operator chart gives scan jobs a Trivy config
# that reads images from registries only.
#
# Runs with no credentials, state, secrets, or cluster context:
# 1. Takes the chart coordinates and release values from
#    tofu/k8s-platform/security_observability.tf (values via tofu console).
# 2. Renders the chart with those values and reads trivy.configFile from the
#    operator's Trivy ConfigMap. image.source must equal ["remote"].
# 3. Negative control: renders again without trivy.configFile. The entry must
#    be gone, so it cannot come from a chart default.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TRIVY_TF="${REPO_ROOT}/tofu/k8s-platform/security_observability.tf"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "=== Extract repo values via tofu console ==="
RESOURCE="$(awk '
  /^resource "helm_release" "trivy_operator" \{/ { in_res = 1 }
  in_res { print }
  in_res && /^\}/ { exit }
' "$TRIVY_TF")"

extract_string_attr() {
  local key="$1"
  # Drain all matching lines so sed does not receive SIGPIPE (exit 141) under pipefail.
  printf '%s\n' "$RESOURCE" | sed -nE "s/^  ${key}[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" | awk 'NR == 1 { print }'
}

RELEASE_NAME="$(extract_string_attr name)"
CHART_REPO="$(extract_string_attr repository)"
CHART_NAME="$(extract_string_attr chart)"
CHART_VERSION="$(extract_string_attr version)"
test -n "$RELEASE_NAME"
test -n "$CHART_REPO"
test -n "$CHART_NAME"
test -n "$CHART_VERSION"
echo "chart_repo=${CHART_REPO}"
echo "chart_name=${CHART_NAME}"
echo "chart_version=${CHART_VERSION}"

EVAL_DIR="$TMP/eval"
mkdir -p "$EVAL_DIR"
awk '
  /^locals \{/ { in_locals = 1 }
  in_locals { print }
  in_locals && /^\}/ { in_locals = 0 }
' "$TRIVY_TF" > "$EVAL_DIR/locals.tf"

# The release's whole values object, so that a setting placed outside the
# chart's expected block fails the render checks below.
{
  echo 'locals {'
  echo '  trivy_operator_values = {'
  printf '%s\n' "$RESOURCE" | awk '
    /^  values = \[yamlencode\(\{$/ { in_values = 1; next }
    /^  \}\)\]$/ { in_values = 0 }
    in_values { print }
  ' | sed 's/kubernetes_storage_class_v1\.ceph_rbd\.metadata\[0\]\.name/"ci-storage-class"/'
  echo '  }'
  echo '}'
} > "$EVAL_DIR/values.tf"

# Stand-in for the local declared outside security_observability.tf.
cat > "$EVAL_DIR/stubs.tf" <<'STUBS'
locals {
  aether_priority_classes = { batch = "ci-batch" }
}
STUBS

printf 'base64encode(yamlencode(local.trivy_operator_values))\n' \
  | tofu -chdir="$EVAL_DIR" console -no-color \
  | jq -r . \
  | base64 -d > "$TMP/values.yaml"
yq -e '.trivy.mode' "$TMP/values.yaml" >/dev/null
echo "PASS: evaluated helm_release.trivy_operator values"

echo "=== Render with pinned Helm chart ==="
export HELM_CACHE_HOME="$TMP/helm-cache"
export HELM_CONFIG_HOME="$TMP/helm-config"
export HELM_DATA_HOME="$TMP/helm-data"
mkdir -p "$HELM_CACHE_HOME" "$HELM_CONFIG_HOME" "$HELM_DATA_HOME"

# Writes the operator Trivy ConfigMap data of a render to $2 as JSON.
render_trivy_config() {
  local values="$1" out="$2"
  helm template "$RELEASE_NAME" "$CHART_NAME" \
    --repo "$CHART_REPO" \
    --version "$CHART_VERSION" \
    --namespace trivy-system \
    -f "$values" > "$TMP/rendered.yaml"
  yq -o=json -I=0 'select(.kind == "ConfigMap" and .metadata.name == "trivy-operator-trivy-config") | .data' \
    "$TMP/rendered.yaml" > "$out"
  if [ "$(jq -s 'length' "$out")" -ne 1 ]; then
    echo "FAIL: expected exactly 1 ConfigMap trivy-operator-trivy-config in the render" >&2
    exit 1
  fi
}

render_trivy_config "$TMP/values.yaml" "$TMP/config.json"
if ! jq -e 'has("trivy.configFile")' "$TMP/config.json" >/dev/null; then
  echo "FAIL: rendered ConfigMap has no trivy.configFile entry" >&2
  exit 1
fi
ENTRY="$(jq -r '."trivy.configFile"' "$TMP/config.json")"
printf 'trivy.configFile (chart %s):\n%s\n' "$CHART_VERSION" "$ENTRY"
if ! printf '%s\n' "$ENTRY" | yq -o=json '.' | jq -e '.image.source == ["remote"]' >/dev/null; then
  echo 'FAIL: image.source is not ["remote"]' >&2
  exit 1
fi
echo 'PASS: rendered trivy.configFile has image.source = ["remote"]'

echo "=== Negative control: render without trivy.configFile ==="
yq 'del(.trivy.configFile)' "$TMP/values.yaml" > "$TMP/values-without.yaml"
render_trivy_config "$TMP/values-without.yaml" "$TMP/config-without.json"
if jq -e 'has("trivy.configFile")' "$TMP/config-without.json" >/dev/null; then
  echo "FAIL: the render without the value still has trivy.configFile" >&2
  exit 1
fi
echo "PASS: the render without the value has no trivy.configFile entry"
