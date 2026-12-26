#!/usr/bin/env bash
# Deploy the aether-yuba-ro-mcp CloudFormation stack (read-only IAM user
# restricted strictly to the yuba/ CAS ledger prefix — never *.tfstate) and
# seed Secret/yuba-ro in the `mcp` Kubernetes namespace without committing any
# bucket name, KMS ARN, or AWS credential to Git.
#
# Prerequisites:
#   - `aether-bootstrap-tofu` stack deployed (exports bucket + KMS key ARN)
#   - Human AWS credentials (e.g. `source ~/.aether-toolbox/aws-env`)
#   - `kubectl` pointing at the cluster
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AWS_REGION="${AWS_REGION:-us-east-1}"
AWS_BIN="${AWS_BIN:-aws}"
KUBECTL_BIN="${KUBECTL_BIN:-kubectl}"
STACK_NAME="aether-yuba-ro-mcp"
IAM_USER="aether-yuba-ro-mcp"
NAMESPACE="mcp"
SECRET_NAME="yuba-ro"

STATE_BUCKET="$("$AWS_BIN" cloudformation describe-stacks \
  --region "$AWS_REGION" \
  --stack-name aether-bootstrap-tofu \
  --query "Stacks[0].Outputs[?OutputKey=='OpenTofuBackendBucketName'].OutputValue" \
  --output text)"
KMS_KEY_ARN="$("$AWS_BIN" cloudformation describe-stacks \
  --region "$AWS_REGION" \
  --stack-name aether-bootstrap-tofu \
  --query "Stacks[0].Outputs[?OutputKey=='OpenTofuBackendKMSKeyArn'].OutputValue" \
  --output text)"

"$AWS_BIN" cloudformation deploy \
  --region "$AWS_REGION" \
  --template-file "${ROOT_DIR}/bootstrap/cf/yuba-ro-mcp.yaml" \
  --stack-name "$STACK_NAME" \
  --parameter-overrides \
    "pStateBucket=${STATE_BUCKET}" \
    "pKmsKeyArn=${KMS_KEY_ARN}" \
    "pLedgerPrefix=yuba/" \
  --capabilities CAPABILITY_NAMED_IAM \
  --tags Project=aether Component=yuba-ro-mcp \
  --no-fail-on-empty-changeset

if [ "${ROTATE_KEY:-0}" = "1" ] || ! "$KUBECTL_BIN" -n "$NAMESPACE" get secret "$SECRET_NAME" >/dev/null 2>&1; then
  KEY_COUNT="$("$AWS_BIN" iam list-access-keys --user-name "$IAM_USER" --query 'length(AccessKeyMetadata)' --output text)"
  if [ "$KEY_COUNT" -ge 2 ]; then
    echo "IAM user $IAM_USER already has $KEY_COUNT access keys; delete an old key before rotating." >&2
    exit 1
  fi
  umask 077
  TMP_KEY="$(mktemp)"
  trap 'rm -f "$TMP_KEY"' EXIT
  "$AWS_BIN" iam create-access-key --user-name "$IAM_USER" --output json > "$TMP_KEY"
  ACCESS_KEY_ID="$(jq -r '.AccessKey.AccessKeyId' "$TMP_KEY")"
  SECRET_ACCESS_KEY="$(jq -r '.AccessKey.SecretAccessKey' "$TMP_KEY")"
  "$KUBECTL_BIN" -n "$NAMESPACE" create secret generic "$SECRET_NAME" \
    --from-literal="AWS_ACCESS_KEY_ID=${ACCESS_KEY_ID}" \
    --from-literal="AWS_SECRET_ACCESS_KEY=${SECRET_ACCESS_KEY}" \
    --from-literal="AWS_REGION=${AWS_REGION}" \
    --from-literal="AWS_DEFAULT_REGION=${AWS_REGION}" \
    --from-literal="YUBA_LEDGER_BUCKET=${STATE_BUCKET}" \
    --from-literal="YUBA_LEDGER_KMS_KEY=${KMS_KEY_ARN}" \
    --dry-run=client -o yaml | "$KUBECTL_BIN" apply -f -
  rm -f "$TMP_KEY"
  trap - EXIT
  echo "Created/updated secret ${NAMESPACE}/${SECRET_NAME}."
else
  echo "Secret ${NAMESPACE}/${SECRET_NAME} already exists; set ROTATE_KEY=1 to rotate."
fi
