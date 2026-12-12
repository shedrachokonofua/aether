#!/usr/bin/env bash
# Deploy the aether-yuba-ci CloudFormation stack (IAM Roles Anywhere role &
# profile for protected `main` yuba CI runs on management-stack).
#
# Prerequisites:
#   - `aether-bootstrap-tofu` (bootstrap/bootstrap.sh) + config/tofu-state.config
#   - `aether-step-ca-trust` CloudFormation stack
#   - Human AWS credentials (e.g. `task login`)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_CFG="${ROOT_DIR}/config/tofu-state.config"
AWS_REGION="${AWS_REGION:-us-east-1}"

if [ ! -s "$STATE_CFG" ]; then
  echo "missing $STATE_CFG — run sh ./scripts/create-tofu-state-config.sh first" >&2
  exit 1
fi

STATE_BUCKET="$(awk -F'"' '/^bucket/ {print $2}' "$STATE_CFG")"
KMS_KEY_ARN="$(awk -F'"' '/^kms_key_id/ {print $2}' "$STATE_CFG")"
LOCK_TABLE="$(awk -F'"' '/^dynamodb_table/ {print $2}' "$STATE_CFG")"
TRUST_ANCHOR_ARN="$(aws cloudformation describe-stacks \
  --region "$AWS_REGION" \
  --stack-name aether-step-ca-trust \
  --query "Stacks[0].Outputs[?OutputKey=='TrustAnchorArn'].OutputValue" \
  --output text)"

aws cloudformation deploy \
  --region "$AWS_REGION" \
  --template-file "${ROOT_DIR}/bootstrap/cf/yuba-ci.yaml" \
  --stack-name aether-yuba-ci \
  --parameter-overrides \
    "pTrustAnchorArn=${TRUST_ANCHOR_ARN}" \
    "pStateBucket=${STATE_BUCKET}" \
    "pKmsKeyArn=${KMS_KEY_ARN}" \
    "pLockTable=${LOCK_TABLE}" \
  --capabilities CAPABILITY_NAMED_IAM \
  --tags Project=aether Component=yuba-ci \
  --no-fail-on-empty-changeset

PROFILE_ARN="$(aws cloudformation describe-stacks \
  --region "$AWS_REGION" \
  --stack-name aether-yuba-ci \
  --query "Stacks[0].Outputs[?OutputKey=='ProfileArn'].OutputValue" \
  --output text)"
ROLE_ARN="$(aws cloudformation describe-stacks \
  --region "$AWS_REGION" \
  --stack-name aether-yuba-ci \
  --query "Stacks[0].Outputs[?OutputKey=='RoleArn'].OutputValue" \
  --output text)"

cat <<EOF
Set these protected CI/CD variables on so/aether:
  YUBA_LEDGER_BUCKET=${STATE_BUCKET}
  YUBA_LEDGER_KMS_KEY=${KMS_KEY_ARN}
  YUBA_CI_TRUST_ANCHOR_ARN=${TRUST_ANCHOR_ARN}
  YUBA_CI_PROFILE_ARN=${PROFILE_ARN}
  YUBA_CI_ROLE_ARN=${ROLE_ARN}
EOF
