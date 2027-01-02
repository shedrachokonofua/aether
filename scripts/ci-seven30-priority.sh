#!/usr/bin/env bash
# Validate the Seven30 priority class admission exception in
# tofu/k8s-platform/kyverno.tf without credentials, state, or cluster context:
# 1. Resolve the namespace-priority-class-allowed policy YAML via tofu console.
# 2. Evaluate the resolved policy with the Kyverno CLI on nine requests, letting
#    the CLI generate the StatefulSet autogen copy.
# 3. Fail on any mismatch, skipped result, or missing result.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KYVERNO_TF="${REPO_ROOT}/tofu/k8s-platform/kyverno.tf"
PRIORITY_TF="${REPO_ROOT}/tofu/k8s-platform/priority_classes.tf"
SECURITY_TF="${REPO_ROOT}/tofu/k8s-platform/security_observability.tf"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "=== Resolve namespace-priority-class-allowed via tofu console ==="
RESOURCE="$(awk '
  /^resource "kubectl_manifest" "kyverno_namespace_priority_class_allowed" \{/ { in_res = 1 }
  in_res { print }
  in_res && /^\}/ { exit }
' "$KYVERNO_TF")"
test -n "$RESOURCE"

EVAL_DIR="$TMP/eval"
mkdir -p "$EVAL_DIR"
awk '
  /^locals \{/ { in_locals = 1 }
  in_locals { print }
  in_locals && /^\}/ { in_locals = 0 }
' "$PRIORITY_TF" > "$EVAL_DIR/priority_classes.tf"

NODE_AGENT_PRIORITY_CLASS="$(sed -nE 's/^[[:space:]]*node_agent_priority_class[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$SECURITY_TF" | awk 'NR == 1 { print }')"
test -n "$NODE_AGENT_PRIORITY_CLASS"
cat > "$EVAL_DIR/stubs.tf" <<EOF
locals {
  node_agent_priority_class = "${NODE_AGENT_PRIORITY_CLASS}"
}
EOF

{
  echo 'locals {'
  echo '  seven30_priority_policy = yamlencode({'
  printf '%s\n' "$RESOURCE" | awk '
    /^  yaml_body = yamlencode\(\{$/ { in_body = 1; next }
    /^  \}\)$/ { in_body = 0 }
    in_body { print }
  '
  echo '  })'
  echo '}'
} > "$EVAL_DIR/policy.tf"

printf 'base64encode(local.seven30_priority_policy)\n' \
  | tofu -chdir="$EVAL_DIR" console -no-color \
  | jq -r . \
  | base64 -d > "$TMP/policy.yaml"
test -s "$TMP/policy.yaml"
if ! grep -q 'namespace-priority-class-allowed' "$TMP/policy.yaml"; then
  echo "FAIL: resolved policy is not namespace-priority-class-allowed" >&2
  exit 1
fi
echo "Resolved policy namespace-priority-class-allowed from tofu/k8s-platform/kyverno.tf"

TEST_DIR="$TMP/test"
mkdir -p "$TEST_DIR"
cp "$TMP/policy.yaml" "$TEST_DIR/policy.yaml"

cat > "$TEST_DIR/resources.yaml" <<'EOF'
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: seven30
  namespace: vc-seven30
spec:
  serviceName: seven30
  selector:
    matchLabels:
      app: vcluster
  template:
    metadata:
      labels:
        app: vcluster
        app.kubernetes.io/name: seven30
      annotations:
        vcluster.loft.sh/control-plane: "seven30"
    spec:
      priorityClassName: aether-app
      serviceAccountName: vc-seven30
      containers:
      - name: syncer
        image: example.invalid/vcluster:example
---
apiVersion: v1
kind: Pod
metadata:
  name: seven30-0
  namespace: vc-seven30
  labels:
    app: vcluster
    app.kubernetes.io/name: seven30
  annotations:
    vcluster.loft.sh/control-plane: "seven30"
  ownerReferences:
  - apiVersion: apps/v1
    kind: StatefulSet
    name: seven30
    controller: true
    blockOwnerDeletion: true
spec:
  priorityClassName: aether-app
  serviceAccountName: vc-seven30
  containers:
  - name: syncer
    image: example.invalid/vcluster:example
---
apiVersion: v1
kind: Pod
metadata:
  name: guest-sandbox
  namespace: vc-seven30
  ownerReferences:
  - apiVersion: v1
    kind: Service
    name: seven30
    controller: true
spec:
  priorityClassName: aether-sandbox
  containers:
  - name: guest
    image: example.invalid/guest:example
---
apiVersion: v1
kind: Pod
metadata:
  name: guest-service-owner
  namespace: vc-seven30
  labels:
    app: vcluster
    app.kubernetes.io/name: seven30
  annotations:
    vcluster.loft.sh/control-plane: "seven30"
  ownerReferences:
  - apiVersion: v1
    kind: Service
    name: seven30
    controller: true
spec:
  priorityClassName: aether-app
  serviceAccountName: vc-seven30
  containers:
  - name: guest
    image: example.invalid/guest:example
---
apiVersion: v1
kind: Pod
metadata:
  name: guest-claims-statefulset
  namespace: vc-seven30
  labels:
    app: vcluster
    app.kubernetes.io/name: seven30
  annotations:
    vcluster.loft.sh/control-plane: "seven30"
  ownerReferences:
  - apiVersion: apps/v1
    kind: StatefulSet
    name: seven30
    controller: true
spec:
  priorityClassName: aether-app
  serviceAccountName: vc-seven30
  containers:
  - name: guest
    image: example.invalid/guest:example
---
apiVersion: v1
kind: Pod
metadata:
  name: other-tenant-pod
  namespace: vc-other
  ownerReferences:
  - apiVersion: apps/v1
    kind: StatefulSet
    name: seven30
    controller: true
spec:
  priorityClassName: aether-app
  containers:
  - name: syncer
    image: example.invalid/vcluster:example
EOF

cat > "$TEST_DIR/values.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: Value
metadata:
  name: seven30-values
namespaces:
- apiVersion: v1
  kind: Namespace
  metadata:
    name: vc-seven30
    labels:
      aether.shdr.ch/tier: tenant
- apiVersion: v1
  kind: Namespace
  metadata:
    name: vc-other
    labels:
      aether.shdr.ch/tier: tenant
EOF

cat > "$TEST_DIR/userinfo-admin.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: UserInfo
metadata:
  name: seven30-admin
userInfo:
  username: admin
  groups:
  - system:masters
EOF

cat > "$TEST_DIR/userinfo-statefulset-controller.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: UserInfo
metadata:
  name: seven30-statefulset-controller
userInfo:
  username: system:serviceaccount:kube-system:statefulset-controller
  groups:
  - system:serviceaccounts
  - system:serviceaccounts:kube-system
  - system:authenticated
EOF

cat > "$TEST_DIR/userinfo-syncer.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: UserInfo
metadata:
  name: seven30-syncer
userInfo:
  username: system:serviceaccount:vc-seven30:vc-seven30
  groups:
  - system:serviceaccounts
  - system:serviceaccounts:vc-seven30
  - system:authenticated
EOF

cat > "$TEST_DIR/admin-test.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: Test
metadata:
  name: seven30-priority-admin
policies:
- policy.yaml
resources:
- resources.yaml
variables: values.yaml
userinfo: userinfo-admin.yaml
results:
- isValidatingPolicy: true
  kind: StatefulSet
  operation: UPDATE
  policy: namespace-priority-class-allowed
  resources:
  - seven30
  result: pass
EOF

cat > "$TEST_DIR/statefulset-controller-test.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: Test
metadata:
  name: seven30-priority-statefulset-controller
policies:
- policy.yaml
resources:
- resources.yaml
variables: values.yaml
userinfo: userinfo-statefulset-controller.yaml
results:
- isValidatingPolicy: true
  kind: Pod
  operation: CREATE
  policy: namespace-priority-class-allowed
  resources:
  - seven30-0
  result: pass
- isValidatingPolicy: true
  kind: Pod
  operation: CREATE
  policy: namespace-priority-class-allowed
  resources:
  - other-tenant-pod
  result: fail
EOF

cat > "$TEST_DIR/syncer-test.yaml" <<'EOF'
apiVersion: cli.kyverno.io/v1alpha1
kind: Test
metadata:
  name: seven30-priority-syncer
policies:
- policy.yaml
resources:
- resources.yaml
variables: values.yaml
userinfo: userinfo-syncer.yaml
results:
- isValidatingPolicy: true
  kind: Pod
  operation: UPDATE
  policy: namespace-priority-class-allowed
  resources:
  - seven30-0
  result: pass
- isValidatingPolicy: true
  kind: Pod
  operation: CREATE
  policy: namespace-priority-class-allowed
  resources:
  - guest-sandbox
  result: pass
- isValidatingPolicy: true
  kind: Pod
  operation: CREATE
  policy: namespace-priority-class-allowed
  resources:
  - guest-service-owner
  result: fail
- isValidatingPolicy: true
  kind: Pod
  operation: UPDATE
  policy: namespace-priority-class-allowed
  resources:
  - guest-service-owner
  result: fail
- isValidatingPolicy: true
  kind: Pod
  operation: CREATE
  policy: namespace-priority-class-allowed
  resources:
  - guest-claims-statefulset
  result: fail
- isValidatingPolicy: true
  kind: StatefulSet
  operation: UPDATE
  policy: namespace-priority-class-allowed
  resources:
  - seven30
  result: fail
EOF

run_kyverno_test() {
  local manifest="$1" expected_resources="$2"
  local output="$TEST_DIR/${manifest}.out"
  if ! kyverno test "$TEST_DIR" -f "$manifest" -o json --remove-color > "$output"; then
    cat "$output" >&2
    echo "FAIL: kyverno test failed for ${manifest}" >&2
    exit 1
  fi
  local json
  json="$(awk '/^\[$/ { found = 1 } found { print } found && /^\]$/ { exit }' "$output")"
  if [ -z "$json" ]; then
    cat "$output" >&2
    echo "FAIL: kyverno test returned no JSON results for ${manifest}" >&2
    exit 1
  fi
  if ! printf '%s\n' "$json" | jq -e --argjson expected "$expected_resources" '
    ([.[].RESOURCE] | sort) == ($expected | sort) and
    all(.[]; .POLICY == "namespace-priority-class-allowed" and .RESULT == "Pass" and .REASON == "Ok")
  ' >/dev/null; then
    cat "$output" >&2
    echo "FAIL: kyverno test had a skipped, failed, or missing result for ${manifest}" >&2
    exit 1
  fi
}

run_kyverno_test admin-test.yaml \
  '["apps/v1/StatefulSet/vc-seven30/seven30"]'
run_kyverno_test statefulset-controller-test.yaml \
  '["v1/Pod/vc-seven30/seven30-0","v1/Pod/vc-other/other-tenant-pod"]'
run_kyverno_test syncer-test.yaml \
  '["v1/Pod/vc-seven30/seven30-0","v1/Pod/vc-seven30/guest-sandbox","v1/Pod/vc-seven30/guest-service-owner","v1/Pod/vc-seven30/guest-service-owner","v1/Pod/vc-seven30/guest-claims-statefulset","apps/v1/StatefulSet/vc-seven30/seven30"]'

echo "=== Seven30 priority admission results ==="
printf '%s\n' \
  'PASS (1) allowed: UPDATE StatefulSet/vc-seven30/seven30 at aether-app as admin in system:masters' \
  'PASS (2) allowed: CREATE Pod/vc-seven30/seven30-0 at aether-app as system:serviceaccount:kube-system:statefulset-controller' \
  'PASS (3) allowed: UPDATE Pod/vc-seven30/seven30-0 at aether-app as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (4) allowed: CREATE Pod/vc-seven30/guest-sandbox at aether-sandbox as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (5) denied at aether-app: CREATE Pod/vc-seven30/guest-service-owner with v1 Service seven30 owner and copied labels, annotations, and service account as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (6) denied at aether-app: UPDATE Pod/vc-seven30/guest-service-owner as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (7) denied at aether-app: CREATE Pod/vc-seven30/guest-claims-statefulset owned by apps/v1 StatefulSet seven30 as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (8) denied at aether-app: UPDATE StatefulSet/vc-seven30/seven30 as system:serviceaccount:vc-seven30:vc-seven30' \
  'PASS (9) denied at aether-app: CREATE Pod/vc-other/other-tenant-pod with apps/v1 StatefulSet seven30 owner as system:serviceaccount:kube-system:statefulset-controller'
