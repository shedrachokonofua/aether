#!/usr/bin/env bash
# =============================================================================
# Metatron `morpheus` Nightly Self-Upgrade + Automatic Canary Rollback
# =============================================================================
# Pulls a signed upgrade descriptor from `metatron-morpheus-in` (`upgrade/current.json`
# + `.sig`), verifies FIPS 204 ML-DSA-87/65 signature, activates via `nixos-rebuild test`
# (never touching the default boot profile first), runs 3 strict canary assertions:
#   1. Zero non-loopback listening sockets & sshd inactive (0-inbound invariant)
#   2. OCI IMDSv2 healthy
#   3. 15m Hurl invariants pass
# Promotes to default boot (`nixos-rebuild boot`) ONLY if all assertions pass;
# otherwise rolls back immediately to the previous NixOS generation.
set -euo pipefail

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(cat /proc/sys/kernel/random/uuid)"
DATE_PATH="$(date -u +%Y/%m/%d)"
WORK_DIR="$(mktemp -d "/run/metatron-upgrade/run-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

UPGRADE_PUBKEY="${METATRON_UPGRADE_PUBKEY:-/etc/metatron/upgrade-verify-mldsa.pub}"
INVARIANTS_HURL="${METATRON_INVARIANTS_HURL:-/etc/metatron/invariants.hurl}"

imds_meta() {
  curl -fsS --max-time 3 -H "Authorization: Bearer Oracle" \
    "http://169.254.169.254/opc/v2/instance/metadata/$1" 2>/dev/null || true
}

IN_BUCKET="${METATRON_IN_BUCKET:-$(imds_meta metatron_in_bucket)}"
OUT_BUCKET="${METATRON_OUT_BUCKET:-$(imds_meta metatron_out_bucket)}"
OCI_NAMESPACE="${METATRON_OCI_NAMESPACE:-$(imds_meta metatron_namespace)}"
IN_BUCKET="${IN_BUCKET:-metatron-morpheus-in}"
OUT_BUCKET="${OUT_BUCKET:-metatron-morpheus-out}"

upload_receipt() {
  local status="$1"
  local detail="$2"
  local target_ref="${3:-}"
  local ns_args=()
  [[ -n "$OCI_NAMESPACE" ]] && ns_args=(--namespace "$OCI_NAMESPACE")

  jq -n \
    --arg run_id "$RUN_ID" \
    --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg status "$status" \
    --arg detail "$detail" \
    --arg target_ref "$target_ref" \
    --arg current_system "$(readlink -f /run/current-system)" \
    '{
      run_id: $run_id,
      vantage: "morpheus-oci",
      observed_at: $observed_at,
      status: $status,
      detail: $detail,
      target_ref: $target_ref,
      current_system: $current_system
    }' >"$WORK_DIR/receipt.json"

  oci --auth instance_principal os object put \
    "${ns_args[@]}" \
    --bucket-name "$OUT_BUCKET" \
    --name "upgrades/${DATE_PATH}/${RUN_ID}-${status}.json" \
    --file "$WORK_DIR/receipt.json" \
    --content-type "application/json" \
    --no-overwrite >/dev/null || true
}

ns_args=()
[[ -n "$OCI_NAMESPACE" ]] && ns_args=(--namespace "$OCI_NAMESPACE")

if ! oci --auth instance_principal os object get "${ns_args[@]}" \
      --bucket-name "$IN_BUCKET" --name "upgrade/current.json" --file "$WORK_DIR/current.json" >/dev/null 2>&1 || \
   ! oci --auth instance_principal os object get "${ns_args[@]}" \
      --bucket-name "$IN_BUCKET" --name "upgrade/current.json.sig" --file "$WORK_DIR/current.json.sig" >/dev/null 2>&1; then
  echo "INFO: no signed upgrade descriptor published; nothing to do." >&2
  exit 0
fi

if [[ ! -s "$UPGRADE_PUBKEY" ]]; then
  echo "ERROR: pinned ML-DSA upgrade pubkey missing: $UPGRADE_PUBKEY" >&2
  exit 1
fi

alg="$(jq -r '.alg // ""' "$WORK_DIR/current.json.sig")"
expires_at="$(jq -r '.expires_at // 0' "$WORK_DIR/current.json.sig")"
sig_b64="$(jq -r '.signature_b64 // ""' "$WORK_DIR/current.json.sig")"
now_epoch="$(date -u +%s)"

if [[ "$alg" != "ml-dsa-87" && "$alg" != "ml-dsa-65" ]]; then
  upload_receipt "rejected" "non-PQC upgrade signature algorithm: ${alg}"
  exit 1
fi
if (( expires_at <= now_epoch )); then
  upload_receipt "rejected" "expired upgrade descriptor"
  exit 1
fi

printf '%s' "$sig_b64" | base64 -d >"$WORK_DIR/current.sig.bin"
openssl pkeyutl -verify -rawin \
  -pubin -inkey "$UPGRADE_PUBKEY" \
  -in "$WORK_DIR/current.json" \
  -sigfile "$WORK_DIR/current.sig.bin" >/dev/null

target_flake="$(jq -r '.flake_ref // ""' "$WORK_DIR/current.json")"
expected_rev="$(jq -r '.revision // ""' "$WORK_DIR/current.json")"
current_system="$(readlink -f /run/current-system)"

if [[ -z "$target_flake" ]]; then
  upload_receipt "rejected" "missing flake_ref in upgrade descriptor"
  exit 1
fi

if [[ -f /etc/metatron/deployed-revision && "$(cat /etc/metatron/deployed-revision)" == "$expected_rev" && -n "$expected_rev" ]]; then
  echo "INFO: already running revision ${expected_rev}; skipping." >&2
  exit 0
fi

rollback() {
  local reason="$1"
  echo "WARN: canary failed (${reason}); rolling back to ${current_system}" >&2
  "${current_system}/bin/switch-to-configuration" switch || true
  upload_receipt "rollback" "$reason" "$target_flake"
  exit 1
}

# Activate ephemerally first (boot loader still points at known-good generation).
if ! nixos-rebuild test --flake "${target_flake}#morpheus" --no-write-lock-file; then
  rollback "nixos-rebuild test failed"
fi

# Canary 1: Zero non-loopback listening sockets & sshd must remain inactive.
if systemctl is-active --quiet sshd.service; then
  rollback "sshd became active in candidate generation"
fi
non_loopback_listeners="$(ss -H -tuln | awk '$5 !~ /^(127\.0\.0\.|\[::1\]|::1):/' || true)"
if [[ -n "$non_loopback_listeners" ]]; then
  rollback "unexpected non-loopback listeners: ${non_loopback_listeners}"
fi

# Canary 2: OCI IMDSv2 healthy.
if ! curl -fsS --max-time 3 -H "Authorization: Bearer Oracle" \
      "http://169.254.169.254/opc/v2/instance/id" >/dev/null; then
  rollback "OCI IMDSv2 health probe failed"
fi

# Canary 3: Closed-means-closed Hurl invariants still pass.
if ! hurl --test "$INVARIANTS_HURL" >/dev/null 2>&1; then
  rollback "invariants.hurl canary failed"
fi

# All canaries passed -> promote boot entry.
nixos-rebuild boot --flake "${target_flake}#morpheus" --no-write-lock-file
if [[ -n "$expected_rev" ]]; then
  mkdir -p /etc/metatron
  printf '%s\n' "$expected_rev" >/etc/metatron/deployed-revision
fi
upload_receipt "promoted" "all canary assertions passed" "$target_flake"
