#!/usr/bin/env bash
# CI only (job offsite-bundle): upload a full-history git bundle of this repo
# to the offsite S3 bucket.
#
# No AWS key is stored anywhere. The job proves who it is to step-ca with its
# GitLab identity token, gets a short-lived certificate whose CN is the
# token's `sub` (project and branch), and uses that certificate to assume the
# git-bundle-ci role through IAM Roles Anywhere. The role can only write under
# git-bundles/ and only accepts the main branch of this project
# (ansible/playbooks/backup_stack/cf/git-bundle-ci.yaml).
set -euo pipefail

: "${STEP_TOKEN:?job needs id_tokens.STEP_TOKEN}"
: "${STEP_CA_URL:?}" "${STEP_CA_FINGERPRINT:?}"
: "${GIT_BUNDLE_TRUST_ANCHOR_ARN:?}" "${GIT_BUNDLE_PROFILE_ARN:?}" "${GIT_BUNDLE_ROLE_ARN:?}"
: "${CI_REPOSITORY_URL:?}" "${CI_PROJECT_PATH:?}" "${CI_COMMIT_REF_NAME:?}"

BUCKET="${AETHER_BUNDLE_BUCKET:-aether-home-offsite-backup}"
KEY="${AETHER_BUNDLE_KEY:-git-bundles/aether.bundle}"
REGION="${AWS_REGION:-us-east-1}"

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export STEPPATH="$work/step"

# 1. Certificate. For a branch pipeline the token's sub is
#    project_path:<path>:ref_type:branch:ref:<branch>, and step-ca issues the
#    certificate with exactly that CN whatever the request asks for.
#    The CA's sign API is called directly: `step ca certificate --token` reads
#    the GitLab token's `sha` claim (the commit id) as a CA root fingerprint
#    and fails.
subject="project_path:${CI_PROJECT_PATH}:ref_type:branch:ref:${CI_COMMIT_REF_NAME}"
step ca root "$work/root.pem" --ca-url "$STEP_CA_URL" --fingerprint "$STEP_CA_FINGERPRINT" --force >/dev/null 2>&1
step certificate create "$subject" "$work/csr.pem" "$work/key.pem" --csr \
  --kty EC --curve P-384 --no-password --insecure --force >/dev/null 2>&1
jq -n --rawfile csr "$work/csr.pem" --arg ott "$STEP_TOKEN" '{csr: $csr, ott: $ott}' > "$work/sign-request.json"
if ! curl -sS --fail-with-body --cacert "$work/root.pem" -H 'Content-Type: application/json' \
    --data-binary "@$work/sign-request.json" -o "$work/sign-response.json" "$STEP_CA_URL/1.0/sign"; then
  echo "ERROR: step-ca refused to sign: $(jq -c '{status, message}' "$work/sign-response.json" 2>/dev/null || cat "$work/sign-response.json")" >&2
  exit 1
fi
rm -f "$work/sign-request.json"
jq -r '.crt' "$work/sign-response.json" > "$work/cert-1.pem"
jq -r '.certChain[1:][]? // empty' "$work/sign-response.json" > "$work/intermediates.pem"
[ -s "$work/intermediates.pem" ] || jq -r '.ca' "$work/sign-response.json" > "$work/intermediates.pem"
echo "certificate: $(step certificate inspect "$work/cert-1.pem" --format json | jq -r '.subject.common_name[0] // .subject_dn'), valid until $(step certificate inspect "$work/cert-1.pem" --format json | jq -r .validity.end)"

# 2. Temporary AWS credentials for the git-bundle-ci role.
creds="$(aws_signing_helper credential-process \
  --certificate "$work/cert-1.pem" --private-key "$work/key.pem" \
  --intermediates "$work/intermediates.pem" \
  --trust-anchor-arn "$GIT_BUNDLE_TRUST_ANCHOR_ARN" \
  --profile-arn "$GIT_BUNDLE_PROFILE_ARN" \
  --role-arn "$GIT_BUNDLE_ROLE_ARN" \
  --region "$REGION")"
AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId <<<"$creds")"
AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey <<<"$creds")"
AWS_SESSION_TOKEN="$(jq -r .SessionToken <<<"$creds")"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset creds
export RCLONE_S3_PROVIDER=AWS RCLONE_S3_ENV_AUTH=true RCLONE_S3_REGION="$REGION" RCLONE_S3_NO_CHECK_BUCKET=true

# 3. Bundle: every branch and tag as GitLab has them right now. HEAD is
#    included so that a clone of the bundle checks out the default branch.
[ -n "${CI_SERVER_TLS_CA_FILE:-}" ] && export GIT_SSL_CAINFO="$CI_SERVER_TLS_CA_FILE"
git clone --quiet --mirror "$CI_REPOSITORY_URL" "$work/mirror.git"
bundle="$work/aether.bundle"
git -C "$work/mirror.git" bundle create "$bundle" HEAD --branches --tags >/dev/null 2>&1
git -C "$work/mirror.git" bundle verify "$bundle" >/dev/null 2>&1
size="$(wc -c < "$bundle" | tr -d ' ')"
head_sha="$(git -C "$work/mirror.git" rev-parse HEAD)"

# 4. Upload. rclone checks the stored object's checksum against what it sent.
rclone copyto "$bundle" ":s3:$BUCKET/$KEY"
remote_size="$(rclone lsf --format s ":s3:$BUCKET/$KEY")"
if [ "$remote_size" != "$size" ]; then
  echo "ERROR: uploaded object is $remote_size bytes, expected $size" >&2
  exit 1
fi
echo "uploaded: s3://$BUCKET/$KEY, $size bytes, HEAD $head_sha"
