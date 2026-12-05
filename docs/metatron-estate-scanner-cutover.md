# Metatron Vantage Cutover Runbook (Retiring Legacy `estate-scanner`)

**Status:** Staged — do not retire legacy `estate-scanner` until every parity and canary gate below passes on live runs.

## Purpose & Scope

Replaces the legacy Babashka + Kestra estate scanner on LXC `1036` (`10.0.2.13` on `neo`) with the static Rust `metatron-vantage` daemon configured in flat `nix/hosts/metatron-vantage/`.

**Legacy artifacts retired ONLY after parity passes:**
- `nix/hosts/neo/estate-scanner/` (including `aether-scan.bb`, `nuclei-dns-shim.bb`, `nuclei-fixture-http.py`)
- `estate-scanner` entry in `flake.nix`
- `kestra/flows/estate-scan-home.yaml`
- `resource "kestra_flow" "estate_scan_home"` in `tofu/home/kestra-flows/main.tf`
- `kubernetes_secret_v1.kestra_estate_scan` & `aether.shdr.ch/kestra-estate-scan-sha` annotation in `tofu/home/kubernetes/kestra.tf`
- `config/ssh/kestra-estate-scanner.pub`

**Why cut over:**
- Daily runtime drops from **4h18m → <90m** by sweeping the five `/24` VLANs in parallel (`max_parallel_cidrs = 5`) while respecting per-VLAN rate ceilings (`iot: 5pps`, `gigahub: 5pps`, `cidr-personal: 25pps`, `cidr-media: 15pps`, `cidr-guest: 15pps`).
- Adds active PQ TLS KEX / SSH KEX / OIDC JWKS probing into `metatron.crypto_posture` (CycloneDX 1.7 CBOM active layer).
- Adds lockout-safe `legba` default/banned credential checks (`1 attempt/target`, `<15 MiB` RAM).
- Consolidates scheduling and orchestration into `so/metatron` instead of a 337-line SSH-polled Kestra DAG.

---

## 1. Pre-Cutover Parity & Canary Gates (ALL Must Pass)

Before removing any legacy artifact, run at least **3 consecutive daily runs** of `metatron-vantage` and verify every gate against ClickHouse (`monitoring-stack`, `10.0.2.3:8123`):

1. **Wall-clock duration `< 90 minutes`:**
   ```sql
   SELECT
       run_id,
       vantage,
       scanner_revision,
       status,
       started_at,
       finished_at,
       dateDiff('minute', started_at, finished_at) AS duration_min,
       target_count,
       error_count,
       coverage_ratio
   FROM estate_scan.scan_runs FINAL
   WHERE started_at >= now() - INTERVAL 7 DAY
   ORDER BY started_at DESC
   LIMIT 10;
   ```
   **Pass criteria:** `status = 'succeeded'`, `duration_min < 90`, `coverage_ratio >= 0.98`, `error_count = 0`.

2. **Fixture canary proof (`fixture_canary == 1`):**
   ```sql
   SELECT
       run_id,
       countIf(template_id = 'aether-estate-scan-fixture') AS fixture_hits,
       count() AS total_findings
   FROM estate_scan.findings FINAL
   WHERE first_seen_at >= now() - INTERVAL 7 DAY
   GROUP BY run_id
   ORDER BY max(last_seen_at) DESC
   LIMIT 10;
   ```
   **Pass criteria:** `fixture_hits = 1` on every succeeded run (proving `metatron-vantage-fixture-http.service` + Nuclei execution + ClickHouse write path end-to-end).

3. **Asset & listener count parity vs legacy baseline:**
   Baseline verified 2026-12-03 (`run_id` `5TQgg6wsPuHW2Rm7cfyhgI`): 93 declared + 62 CT-only assets, 94 listeners, 40 HTTP fingerprinted, 126 URLs, 30 findings.
   ```sql
   SELECT
       countIf(declared = 1) AS declared_assets,
       countIf(declared = 0) AS undeclared_assets,
       count() AS total_assets
   FROM estate_scan.assets FINAL
   WHERE last_seen_at >= now() - INTERVAL 48 HOUR;

   SELECT count() AS active_listeners
   FROM estate_scan.services FINAL
   WHERE resolved_at IS NULL
     AND last_seen_at >= now() - INTERVAL 48 HOUR;
   ```
   **Pass criteria:** `declared_assets >= 90` and `active_listeners` within ±5% of the previous 7-day `estate-scanner` median (with any delta explained by real host additions/removals).

4. **Post-quantum CBOM active probes landing cleanly:**
   ```sql
   SELECT
       source_tool,
       crypto_role,
       count() AS rows,
       countIf(nist_quantum_level >= 3) AS pq_rows,
       countIf(nist_quantum_level = 0) AS classical_rows
   FROM metatron.crypto_posture
   WHERE detection_layer = 'active_probe'
     AND observed_at >= now() - INTERVAL 48 HOUR
   GROUP BY source_tool, crypto_role
   ORDER BY source_tool, crypto_role;
   ```
   **Pass criteria:** Non-zero rows for TLS KEX (`pq-prober`), SSH KEX (`ssh-audit`), and OIDC JWKS (`jwks-scraper`).

5. **Zero IDS / VyOS alert storm:**
   ```sql
   SELECT
       signature,
       count() AS hits
   FROM suricata.alert
   WHERE Timestamp >= now() - INTERVAL 48 HOUR
     AND src_ip = toIPv4('10.0.2.13')
   GROUP BY signature
   ORDER BY hits DESC
   LIMIT 20;
   ```
   **Pass criteria:** No new rate-limit or DoS signatures beyond accepted baseline probes, and zero lockouts triggered by `legba`.

---

## 2. Cutover Sequence (Explicit User Approval Required)

1. **Pause legacy Kestra schedule:**
   In Kestra UI (`https://kestra.home.shdr.ch`), disable the `daily` and `weekly` triggers on `aether.estate/estate-scan-home` so no run overlaps the switch.
2. **Stage credentials & pinned binary on `10.0.2.13`:**
   - Copy `/etc/estate-scanner/clickhouse-password` → `/etc/metatron-vantage/clickhouse-password` (`0640 root:metatron-vantage`).
   - Install the SHA-256-verified `metatron-vantage` binary to `/usr/local/bin/metatron-vantage` (`0755 root:root`).
3. **Switch NixOS configuration in place on LXC `1036` (`10.0.2.13`):**
   ```bash
   nix develop --command nixos-rebuild switch \
     --flake .#metatron-vantage \
     --target-host aether@10.0.2.13 \
     --use-remote-sudo \
     --build-host aether@10.0.2.12
   ```
4. **Verify units & canary locally on `10.0.2.13`:**
   ```bash
   ssh aether@10.0.2.13 '
     systemctl is-active metatron-vantage-fixture-http.service metatron-vantage.service &&
     curl -fsS http://127.0.0.1:18080/
   '
   ```
5. **Run 3 consecutive daily runs and verify all 5 Parity Gates above.**

---

## 3. Legacy Teardown Checklist (Post-Soak)

Once all 5 Parity Gates pass across 3 consecutive daily runs, land one cleanup MR:
1. Delete `nix/hosts/neo/estate-scanner/` and remove `estate-scanner` from `flake.nix`.
2. Delete `kestra/flows/estate-scan-home.yaml` and remove `resource "kestra_flow" "estate_scan_home"` from `tofu/home/kestra-flows/main.tf` (apply via Bell runner `apply:tofu:kestra-flows`).
3. Remove `kubernetes_secret_v1.kestra_estate_scan`, its `kestra-estate-scan-sha` annotation, and `ENV_ESTATE_SCANNER_*` env vars from `tofu/home/kubernetes/kestra.tf`.
4. Delete `config/ssh/kestra-estate-scanner.pub` and `ansible/playbooks/estate_scanner/` (update `Taskfile.yml` targets to point to `metatron-vantage`).
5. Update `config/vm.yml` (`estate_scanner` → `metatron_vantage`, keeping VMID `1036` and IP `10.0.2.13`) and `config/updates.yml` (remove legacy `estate-scanner` entry).
6. Update alert descriptions in `tofu/home/kubernetes/grafana/alerting/rules/journal-forwarder.yml` (`estate-scan-run-stale`, `estate-scan-run-failed`) to reference `metatron-vantage` instead of Kestra `aether.estate/estate-scan-home`.

---

## 4. Rollback Plan

If any Parity Gate fails during soak:
1. Stop `metatron-vantage.service` on `10.0.2.13`.
2. Switch back to the previous NixOS generation (`nixos-rebuild switch --rollback`) or rebuild `.#estate-scanner`:
   ```bash
   nix develop --command nixos-rebuild switch \
     --flake .#estate-scanner \
     --target-host aether@10.0.2.13 \
     --use-remote-sudo \
     --build-host aether@10.0.2.12
   ```
3. Re-enable the `daily` and `weekly` triggers on Kestra `aether.estate/estate-scan-home`.
