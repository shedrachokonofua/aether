#!/usr/bin/env bash
# Source from GitLab CI `yuba` jobs on the `management-stack` runner.
# Exchanges short-lived GitLab OIDC id_tokens for:
#   1. OpenBao VAULT_TOKEN (via auth/jwt-gitlab/login, role $AETHER_OPENBAO_JWT_ROLE)
#   2. AWS STS credentials (via step-ca + IAM Roles Anywhere when YUBA_CI_*_ARN
#      variables are configured, or uses pre-set AWS_* CI variables).
#
# Zero standing credentials on disk.
set -euo pipefail

if [ -s config/tofu-state.config ]; then
  export YUBA_LEDGER_BUCKET="${YUBA_LEDGER_BUCKET:-$(awk -F'"' '/^bucket/ {print $2}' config/tofu-state.config)}"
  export YUBA_LEDGER_KMS_KEY="${YUBA_LEDGER_KMS_KEY:-$(awk -F'"' '/^kms_key_id/ {print $2}' config/tofu-state.config)}"
fi
: "${YUBA_LEDGER_BUCKET:?set YUBA_LEDGER_BUCKET CI variable or generate config/tofu-state.config}"
: "${YUBA_LEDGER_KMS_KEY:?set YUBA_LEDGER_KMS_KEY CI variable or generate config/tofu-state.config}"
export YUBA_RUNNER_MANAGEMENT_STACK_HOST="${YUBA_RUNNER_MANAGEMENT_STACK_HOST:-$(yq '.management_stack.ip.gigahub' config/vm.yml)}"
export AWS_REGION="${AWS_REGION:-us-east-1}"

# 1. OpenBao short-lived token via GitLab OIDC id_token.
# Always talk to https://bao.home.shdr.ch using the system CA bundle (unset
# VAULT_CACERT if the runner set it to step-ca-only for 10.0.2.9:8200, since
# Tofu's vault provider targets https://bao.home.shdr.ch with a Let's Encrypt cert).
if declare -F mark_phase >/dev/null; then mark_phase openbao; fi
if [ -n "${BAO_TOKEN:-}" ]; then
  unset VAULT_CACERT
  export VAULT_ADDR="https://bao.home.shdr.ch"
  ROLE="${AETHER_OPENBAO_JWT_ROLE:-aether-yuba-apply}"
  VAULT_TOKEN="$(bao write -field=token auth/jwt-gitlab/login role="$ROLE" jwt="$BAO_TOKEN")"
  export VAULT_TOKEN
  echo "✓ OpenBao OIDC login succeeded (role=$ROLE)"
elif [ -z "${VAULT_TOKEN:-}" ]; then
  echo "ERROR: neither BAO_TOKEN (id_token) nor VAULT_TOKEN is set" >&2
  return 1 2>/dev/null || exit 1
fi

if declare -F mark_phase >/dev/null; then mark_phase aws; fi
# 2. AWS short-lived STS via step-ca + IAM Roles Anywhere (if configured)
if [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  if [ -n "${STEP_TOKEN:-}" ] && [ -n "${YUBA_CI_TRUST_ANCHOR_ARN:-}" ] && [ -n "${YUBA_CI_PROFILE_ARN:-}" ] && [ -n "${YUBA_CI_ROLE_ARN:-}" ]; then
    _work="$(mktemp -d)"
    trap 'rm -rf -- "$_work"' EXIT
    export STEPPATH="$_work/step"
    _subject="project_path:${CI_PROJECT_PATH}:ref_type:branch:ref:${CI_COMMIT_REF_NAME}"
    step ca root "$_work/root.pem" --ca-url "${STEP_CA_URL:-https://ca.shdr.ch}" \
      --fingerprint "${STEP_CA_FINGERPRINT:?}" --force >/dev/null 2>&1
    step certificate create "$_subject" "$_work/csr.pem" "$_work/key.pem" --csr \
      --kty EC --curve P-384 --no-password --insecure --force >/dev/null 2>&1
    jq -n --rawfile csr "$_work/csr.pem" --arg ott "$STEP_TOKEN" '{csr: $csr, ott: $ott}' > "$_work/sign-request.json"
    curl -sS --fail-with-body --cacert "$_work/root.pem" -H 'Content-Type: application/json' \
      --data-binary "@$_work/sign-request.json" -o "$_work/sign-response.json" \
      "${STEP_CA_URL:-https://ca.shdr.ch}/1.0/sign"
    jq -r '.crt' "$_work/sign-response.json" > "$_work/cert.pem"
    jq -r '.certChain[1:][]? // empty' "$_work/sign-response.json" > "$_work/intermediates.pem"
    [ -s "$_work/intermediates.pem" ] || jq -r '.ca' "$_work/sign-response.json" > "$_work/intermediates.pem"
    _creds="$(aws_signing_helper credential-process \
      --certificate "$_work/cert.pem" --private-key "$_work/key.pem" \
      --intermediates "$_work/intermediates.pem" \
      --trust-anchor-arn "$YUBA_CI_TRUST_ANCHOR_ARN" \
      --profile-arn "$YUBA_CI_PROFILE_ARN" \
      --role-arn "$YUBA_CI_ROLE_ARN" \
      --region "$AWS_REGION")"
    AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId <<<"$_creds")"
    AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey <<<"$_creds")"
    AWS_SESSION_TOKEN="$(jq -r .SessionToken <<<"$_creds")"
    AWS_CREDENTIAL_EXPIRATION="$(jq -r '.Expiration // empty' <<<"$_creds")"
    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_CREDENTIAL_EXPIRATION
    unset _creds
    echo "✓ AWS IAM Roles Anywhere login succeeded"
  else
    echo "ERROR: AWS credentials not available (configure YUBA_CI_{TRUST_ANCHOR,PROFILE,ROLE}_ARN + STEP_TOKEN or AWS_* CI vars)" >&2
    return 1 2>/dev/null || exit 1
  fi
fi
