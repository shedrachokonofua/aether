#!/usr/bin/env bash
# =============================================================================
# Metatron `morpheus` Stateless Outside-In Vantage Runner
# =============================================================================
# Modes:
#   invariants  — 15m Hurl "closed means closed" + direct-to-origin guard
#   hourly      — signed manifest pull -> IPv4+IPv6 ports, PQ TLS/SSH/JWKS,
#                 dnsx/baddns/DMARC/SPF, unexempt CrowdSec canary
#   daily       — signed manifest pull -> daily signed nuclei + prowler (OCI+CF)
#
# Trust invariants:
#   - Zero home credentials, zero SSH keys, zero WireGuard.
#   - OCI Object Storage auth uses Instance Principal ONLY:
#       * metatron-morpheus-in  (read-only)
#       * metatron-morpheus-out (OBJECT_CREATE write-only, --no-overwrite)
#   - Every manifest MUST carry a valid FIPS 204 ML-DSA-87 or ML-DSA-65
#     detached signature verified against the pinned key. Classical ES256/RS256
#     signatures and unsigned manifests are unconditionally rejected.
set -euo pipefail

MODE="${1:-}"
if [[ "$MODE" != "invariants" && "$MODE" != "hourly" && "$MODE" != "daily" ]]; then
  echo "usage: metatron-vantage <invariants|hourly|daily>" >&2
  exit 64
fi

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(cat /proc/sys/kernel/random/uuid)"
DATE_PATH="$(date -u +%Y/%m/%d)"
WORK_DIR="$(mktemp -d "/run/metatron-vantage/run-${MODE}-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

MANIFEST_PUBKEY="${METATRON_MANIFEST_PUBKEY:-/etc/metatron/manifest-verify-mldsa.pub}"
INVARIANTS_HURL="${METATRON_INVARIANTS_HURL:-/etc/metatron/invariants.hurl}"

# Resolve non-secret OCI bucket coordinates from IMDSv2 (preferred) or env.
imds_meta() {
  local key="$1"
  curl -fsS --max-time 3 -H "Authorization: Bearer Oracle" \
    "http://169.254.169.254/opc/v2/instance/metadata/${key}" 2>/dev/null || true
}

IN_BUCKET="${METATRON_IN_BUCKET:-$(imds_meta metatron_in_bucket)}"
OUT_BUCKET="${METATRON_OUT_BUCKET:-$(imds_meta metatron_out_bucket)}"
OCI_NAMESPACE="${METATRON_OCI_NAMESPACE:-$(imds_meta metatron_namespace)}"

IN_BUCKET="${IN_BUCKET:-metatron-morpheus-in}"
OUT_BUCKET="${OUT_BUCKET:-metatron-morpheus-out}"

upload_result() {
  local object_name="$1"
  local file_path="$2"
  local content_type="${3:-application/json}"
  local ns_args=()
  if [[ -n "$OCI_NAMESPACE" ]]; then
    ns_args=(--namespace "$OCI_NAMESPACE")
  fi
  # Write-only OBJECT_CREATE upload: unique run-id key + --no-overwrite guarantees
  # morpheus never requires OBJECT_OVERWRITE or OBJECT_DELETE.
  oci --auth instance_principal os object put \
    "${ns_args[@]}" \
    --bucket-name "$OUT_BUCKET" \
    --name "$object_name" \
    --file "$file_path" \
    --content-type "$content_type" \
    --no-overwrite >/dev/null
}

download_in_object() {
  local object_name="$1"
  local dest_path="$2"
  local ns_args=()
  if [[ -n "$OCI_NAMESPACE" ]]; then
    ns_args=(--namespace "$OCI_NAMESPACE")
  fi
  oci --auth instance_principal os object get \
    "${ns_args[@]}" \
    --bucket-name "$IN_BUCKET" \
    --name "$object_name" \
    --file "$dest_path" >/dev/null
}

verify_pq_manifest() {
  local manifest_file="$1"
  local sig_envelope="$2"

  if [[ ! -s "$MANIFEST_PUBKEY" ]]; then
    echo "ERROR: pinned ML-DSA manifest verification key missing: $MANIFEST_PUBKEY" >&2
    return 1
  fi

  local alg expires_at now_epoch sig_b64
  alg="$(jq -r '.alg // ""' "$sig_envelope")"
  expires_at="$(jq -r '.expires_at // 0' "$sig_envelope")"
  sig_b64="$(jq -r '.signature_b64 // ""' "$sig_envelope")"
  now_epoch="$(date -u +%s)"

  # Strictly enforce FIPS 204 ML-DSA-87 / ML-DSA-65 — ZERO classical ES256/RS256.
  if [[ "$alg" != "ml-dsa-87" && "$alg" != "ml-dsa-65" ]]; then
    echo "ERROR: rejected non-PQC manifest signature algorithm: ${alg:-<empty>}" >&2
    return 1
  fi
  if (( expires_at <= now_epoch )); then
    echo "ERROR: rejected expired manifest (expires_at=$expires_at <= now=$now_epoch)" >&2
    return 1
  fi
  if [[ -z "$sig_b64" ]]; then
    echo "ERROR: empty manifest signature" >&2
    return 1
  fi

  printf '%s' "$sig_b64" | base64 -d >"$WORK_DIR/manifest.sig.bin"
  openssl pkeyutl -verify -rawin \
    -pubin -inkey "$MANIFEST_PUBKEY" \
    -in "$manifest_file" \
    -sigfile "$WORK_DIR/manifest.sig.bin" >/dev/null
}

# Verify any L7 auth header passed via manifest uses ONLY PQC algorithms.
validate_l7_auth_header() {
  local hdr="$1"
  if [[ -z "$hdr" ]]; then
    return 0
  fi
  if [[ ! "$hdr" =~ ^v1\.(blake3-mac-256|ml-dsa-65|ml-dsa-87)\.[A-Za-z0-9_-]+\.[0-9]+\.[A-Za-z0-9_-]+$ ]]; then
    echo "ERROR: refused non-PQC or malformed X-Metatron-Auth header (ES256/RS256 forbidden)" >&2
    return 1
  fi
}

run_invariants() {
  local report_dir="$WORK_DIR/hurl-report"
  mkdir -p "$report_dir"
  local hurl_rc=0
  hurl --test --report-json "$report_dir" "$INVARIANTS_HURL" >"$WORK_DIR/hurl.stdout" 2>"$WORK_DIR/hurl.stderr" || hurl_rc=$?

  # Optional direct-to-origin Cloudflare bypass check if a link IP is pinned.
  local direct_status="skipped"
  local link_ip="${METATRON_LINK_IP:-}"
  if [[ -n "$link_ip" ]]; then
    local http_code
    http_code="$(curl -skS --max-time 10 -o /dev/null -w '%{http_code}' \
      --resolve "shdr.ch:443:${link_ip}" "https://shdr.ch/" || echo "000")"
    if [[ "$http_code" == "403" ]]; then
      direct_status="pass_403"
    else
      direct_status="fail_${http_code}"
      hurl_rc=1
    fi
  fi

  jq -n \
    --arg run_id "$RUN_ID" \
    --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson exit_code "$hurl_rc" \
    --arg direct_origin_guard "$direct_status" \
    --rawfile stdout "$WORK_DIR/hurl.stdout" \
    --rawfile stderr "$WORK_DIR/hurl.stderr" \
    --slurpfile report "$report_dir/report.json" \
    '{
      run_id: $run_id,
      vantage: "morpheus-oci",
      mode: "invariants",
      observed_at: $observed_at,
      passed: ($exit_code == 0),
      exit_code: $exit_code,
      direct_origin_guard: $direct_origin_guard,
      report: ($report[0] // null),
      stdout: $stdout,
      stderr: $stderr
    }' >"$WORK_DIR/invariants-result.json"

  upload_result "invariants/${DATE_PATH}/${RUN_ID}.json" "$WORK_DIR/invariants-result.json"
  return "$hurl_rc"
}

run_hourly() {
  local manifest="$WORK_DIR/manifest.json"
  local manifest_sig="$WORK_DIR/manifest.json.sig"

  if ! download_in_object "manifest/hourly.json" "$manifest" || \
     ! download_in_object "manifest/hourly.json.sig" "$manifest_sig"; then
    echo "INFO: no signed hourly manifest present in ${IN_BUCKET}; skipping sweep." >&2
    return 0
  fi

  verify_pq_manifest "$manifest" "$manifest_sig"

  local l7_auth_header
  l7_auth_header="$(jq -r '.l7_auth_header // ""' "$manifest")"
  validate_l7_auth_header "$l7_auth_header"

  # 1. IPv4 + IPv6 external port sweeps (rate-capped; respects Metatron Core L4 lease window).
  jq -r '.ipv4_port_targets[]? // empty' "$manifest" >"$WORK_DIR/targets-v4.txt"
  if [[ -s "$WORK_DIR/targets-v4.txt" ]]; then
    nmap -Pn -sT --top-ports 100 --max-rate 50 -T3 \
      -iL "$WORK_DIR/targets-v4.txt" -oX "$WORK_DIR/nmap-v4.xml" >/dev/null || true
  fi

  jq -r '.ipv6_port_targets[]? // empty' "$manifest" >"$WORK_DIR/targets-v6.txt"
  if [[ -s "$WORK_DIR/targets-v6.txt" ]]; then
    nmap -6 -Pn -sT --top-ports 100 --max-rate 50 -T3 \
      -iL "$WORK_DIR/targets-v6.txt" -oX "$WORK_DIR/nmap-v6.xml" >/dev/null || true
  fi

  # 2. Active PQ TLS / SSH / JWKS probes (Layer 2 CBOM).
  local pq_args=(--out "$WORK_DIR/pq-probe.jsonl")
  while IFS= read -r t; do [[ -n "$t" ]] && pq_args+=(--tls "$t"); done < <(jq -r '.pq_tls_targets[]? // empty' "$manifest")
  while IFS= read -r t; do [[ -n "$t" ]] && pq_args+=(--ssh "$t"); done < <(jq -r '.pq_ssh_targets[]? // empty' "$manifest")
  while IFS= read -r u; do [[ -n "$u" ]] && pq_args+=(--jwks "$u"); done < <(jq -r '.pq_jwks_urls[]? // empty' "$manifest")
  if [[ -n "$l7_auth_header" ]]; then
    pq_args+=(--auth-header "$l7_auth_header")
  fi
  metatron-pq-probe "${pq_args[@]}"

  # 3. DNS hygiene: dnsx + baddns + SPF/DMARC checks.
  jq -r '.dns_domains[]? // empty' "$manifest" >"$WORK_DIR/dns-domains.txt"
  if [[ -s "$WORK_DIR/dns-domains.txt" ]]; then
    dnsx -silent -json -a -aaaa -cname -mx -txt -ns -l "$WORK_DIR/dns-domains.txt" \
      >"$WORK_DIR/dnsx.jsonl" 2>/dev/null || true
    while IFS= read -r dom; do
      [[ -z "$dom" ]] && continue
      baddns -j "$dom" >>"$WORK_DIR/baddns.jsonl" 2>/dev/null || true
      jq -n \
        --arg domain "$dom" \
        --arg spf "$(dig +short TXT "$dom" 2>/dev/null | grep -i 'v=spf1' | tr '\n' ' ')" \
        --arg dmarc "$(dig +short TXT "_dmarc.${dom}" 2>/dev/null | grep -i 'v=DMARC1' | tr '\n' ' ')" \
        '{domain: $domain, spf: $spf, dmarc: $dmarc}' >>"$WORK_DIR/mail-auth.jsonl"
    done <"$WORK_DIR/dns-domains.txt"
  fi

  # 4. Unexempt canary probe (deliberately omits X-Metatron-Auth) proving
  #    CrowdSec/AppSec WAF still blocks unauthenticated offensive patterns.
  local canary_url canary_code="skipped"
  canary_url="$(jq -r '.canary_block_url // ""' "$manifest")"
  if [[ -n "$canary_url" ]]; then
    canary_code="$(curl -skS --max-time 10 -o /dev/null -w '%{http_code}' \
      -A "metatron-unexempt-canary/1" \
      "${canary_url}" || echo "000")"
  fi

  # Bundle hourly outputs and upload write-only to Out bucket.
  jq -n \
    --arg run_id "$RUN_ID" \
    --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg canary_url "$canary_url" \
    --arg canary_http_code "$canary_code" \
    --argjson canary_blocked "$( [[ "$canary_code" == "403" || "$canary_code" == "429" ]] && echo true || echo false )" \
    '{
      run_id: $run_id,
      vantage: "morpheus-oci",
      mode: "hourly",
      observed_at: $observed_at,
      canary: {
        url: $canary_url,
        http_code: $canary_http_code,
        blocked: $canary_blocked
      }
    }' >"$WORK_DIR/summary.json"

  local tar_files=(summary.json)
  for f in pq-probe.jsonl dnsx.jsonl baddns.jsonl mail-auth.jsonl nmap-v4.xml nmap-v6.xml; do
    [[ -f "$WORK_DIR/$f" ]] && tar_files+=("$f")
  done
  tar -C "$WORK_DIR" -cf - "${tar_files[@]}" \
    | gzip -c >"$WORK_DIR/hourly-bundle.tar.gz"

  upload_result "sweeps/hourly/${DATE_PATH}/${RUN_ID}.tar.gz" "$WORK_DIR/hourly-bundle.tar.gz" "application/gzip"
}

run_daily() {
  local manifest="$WORK_DIR/manifest.json"
  local manifest_sig="$WORK_DIR/manifest.json.sig"

  if ! download_in_object "manifest/daily.json" "$manifest" || \
     ! download_in_object "manifest/daily.json.sig" "$manifest_sig"; then
    echo "INFO: no signed daily manifest present in ${IN_BUCKET}; skipping sweep." >&2
    return 0
  fi

  verify_pq_manifest "$manifest" "$manifest_sig"

  local l7_auth_header
  l7_auth_header="$(jq -r '.l7_auth_header // ""' "$manifest")"
  validate_l7_auth_header "$l7_auth_header"

  # 1. Daily signed Nuclei sweep against manifest-declared public targets.
  jq -r '.nuclei_targets[]? // empty' "$manifest" >"$WORK_DIR/nuclei-targets.txt"
  if [[ -s "$WORK_DIR/nuclei-targets.txt" ]]; then
    local nuclei_hdr_args=()
    if [[ -n "$l7_auth_header" ]]; then
      nuclei_hdr_args=(-H "X-Metatron-Auth: ${l7_auth_header}")
    fi
    HOME="$WORK_DIR/nuclei-home" nuclei \
      -no-stdin -duc -disable-update-check -auth=false -no-interactsh \
      -l "$WORK_DIR/nuclei-targets.txt" \
      -etags dos,fuzz,intrusive \
      -rl 20 -c 10 \
      "${nuclei_hdr_args[@]}" \
      -jsonl -o "$WORK_DIR/nuclei.jsonl" >/dev/null 2>"$WORK_DIR/nuclei.stderr" || true
  fi

  # 2. Prowler OCI + Cloudflare posture sweeps (strictly read-only when enabled & installed).
  mkdir -p "$WORK_DIR/prowler-out"
  if [[ "$(jq -r '.prowler.oci_enabled // false' "$manifest")" == "true" ]] && command -v prowler >/dev/null 2>&1; then
    prowler oci --output-formats json-ocsf --output-directory "$WORK_DIR/prowler-out" \
      >"$WORK_DIR/prowler-oci.log" 2>&1 || true
  fi
  if [[ "$(jq -r '.prowler.cloudflare_enabled // false' "$manifest")" == "true" && -n "${CLOUDFLARE_API_TOKEN:-}" ]] && command -v prowler >/dev/null 2>&1; then
    prowler cloudflare --output-formats json-ocsf --output-directory "$WORK_DIR/prowler-out" \
      >"$WORK_DIR/prowler-cf.log" 2>&1 || true
  fi

  jq -n \
    --arg run_id "$RUN_ID" \
    --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      run_id: $run_id,
      vantage: "morpheus-oci",
      mode: "daily",
      observed_at: $observed_at
    }' >"$WORK_DIR/summary.json"

  local tar_files=(summary.json prowler-out)
  for f in nuclei.jsonl nuclei.stderr prowler-oci.log prowler-cf.log; do
    [[ -f "$WORK_DIR/$f" ]] && tar_files+=("$f")
  done
  tar -C "$WORK_DIR" -cf - "${tar_files[@]}" \
    | gzip -c >"$WORK_DIR/daily-bundle.tar.gz"

  upload_result "sweeps/daily/${DATE_PATH}/${RUN_ID}.tar.gz" "$WORK_DIR/daily-bundle.tar.gz" "application/gzip"
}

case "$MODE" in
  invariants) run_invariants ;;
  hourly)     run_hourly ;;
  daily)      run_daily ;;
esac
