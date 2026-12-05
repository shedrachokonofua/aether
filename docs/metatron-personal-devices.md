# Metatron Personal Devices, Tailscale PQ & `PERSONAL_WG` Runbook

Operational guide for **Track C — Hawk NDR, Tailscale PQ (`v1.106.4+`), & Personal Devices (`PERSONAL_WG`)**.

> **Design rule:** No Fleet on Android (Fleet's Android MDM is Google Enterprise only — no osquery, breaks GrapheneOS, zero packet telemetry). Instead, personal devices funnel cleanly through post-quantum tunnels and native OS telemetry into Metatron's unified ClickHouse & UI plane.

---

## 1. Architecture Overview

| Device Class | Tunnel & Zone | Endpoint Security & Telemetry |
| --- | --- | --- |
| **Android daily driver** | **RethinkDNS (`v058`)** → WireGuard (+ 256-bit PQ PSK) → `link:51820` → VyOS `wg20` (**`PERSONAL_WG`** zone, `10.250.0.10/32`) | On-device per-app firewall + Home Technitium DNS (`10.53.0.1`) + Zeek/Suricata + GrapheneOS per-app Network & Auditor + periodic **AndroidQF / MVT v3** + ad-hoc **PCAPdroid** |
| **macOS (Mac mini / Laptop)** | Recommended: **WireGuard + Rosenpass** (`10.250.0.11/32` → `PERSONAL_WG`) + Tailscale `v1.106.4+` (`hybrid-pq`) fallback | **Fleet** (`fleet.home.shdr.ch`, MDM/patching/osquery) + **OSS Santa (`v2026.10` ESF + FAA)** + **LuLu (`v4.6`)** → OTel → ClickHouse + `05-aether-pq-kex.conf` |
| **Linux / NixOS Desktops** | `nix/modules/rosenpass-personal.nix` (WireGuard + Rosenpass Classic McEliece + ML-KEM every 2 min) | Tetragon eBPF + OpenSnitch per-process outbound firewall |

### `PERSONAL_WG` VyOS Zone Boundary (`10.250.0.0/24`)

Zero Bell WAN ports are opened: roaming devices connect to `link`'s already-open **`UDP 51820`** (`wg-site`). Policy table `250` on `link` steers `10.250.0.0/24` through the internal tunnel `wg-personal` (`10.1.0.10:51821` inside `wg10`) directly into VyOS `wg20` (`PERSONAL_WG`):

- **Allowed:** WAN (home PPPoE egress), Home Technitium/AdGuard DNS (`10.53.0.1:53`), and Home Caddy personal web apps (`10.0.2.2:443`).
- **Hard-blocked (default drop + log):** INFRA (`10.0.2.0/24` incl. OpenBao `10.0.2.9`, Monitoring `10.0.2.3`, NFS `10.0.2.4`, SSH `22`), Proxmox/MGMT (`192.168.2.0/24`), Talos/Kubernetes control plane (`10.0.3.0/24`), Media, IoT/Guest, and intra-zone device-to-device traffic (`PERSONAL_WG-INTRA`).

---

## 2. Android Hawk Mode (RethinkDNS `v058` + GrapheneOS + Forensics)

### 2.1 Why RethinkDNS `v058`?

Android enforces a strict single-`VpnService` limit. RethinkDNS `v058` occupies that single slot without root or unlocking Verified Boot and provides:
1. Per-app outbound firewall (block background/metered/unmetered traffic per UID).
2. Native multi-peer WireGuard client with 256-bit PresharedKey (`PSK`) support.
3. Seamless routing of DNS queries to Home Technitium (`10.53.0.1`) inside the tunnel.

### 2.2 Generate Keys & Configure RethinkDNS `v058`

1. Generate the WireGuard keypair and 256-bit PQ preshared key inside `nix develop`:
   ```bash
   wg genkey | tee phone.key | wg pubkey > phone.pub
   wg genpsk > phone.psk
   ```
2. Store `wireguard.personal_phone_public_key` and `wireguard.psk_personal_phone` in `secrets/secrets.yml` via `task se` (alongside `aws_personal_*` / `vyos_personal_*` / `psk_vyos_personal`), then deploy `public_gateway_stack` (`--tags site-wireguard,personal-wg`) and `home_router` (`--tags site-wireguard,personal-wg`).
3. Import this WireGuard profile into **RethinkDNS → Configure → Proxy → Setup WireGuard → Add**:
   ```ini
   [Interface]
   PrivateKey = <phone.key>
   Address = 10.250.0.10/32
   DNS = 10.53.0.1
   MTU = 1300

   [Peer]
   PublicKey = <link wg-site public key>
   PresharedKey = <phone.psk>
   Endpoint = <link public IP>:51820
   AllowedIPs = 0.0.0.0/0
   PersistentKeepalive = 25
   ```
4. In RethinkDNS:
   - Enable **Always-on VPN** and **Block connections without VPN** in Android System Settings → Network & Internet → VPN → RethinkDNS.
   - Set **Configure → DNS → System/WireGuard DNS** so queries hit `10.53.0.1` over the tunnel (no DoH bypass around Home Technitium).
   - Enable **Configure → Firewall → Universal Firewall Rules**: Block newly installed apps by default; block background traffic for untrusted/social apps; bypass VPN **off** for all user apps.
5. **GrapheneOS (Pixel):**
   - Revoke the OS-level **Network** permission toggle for every offline app (calculators, notes, keyboards, local cameras) so they cannot open sockets even if RethinkDNS restarts.
   - Pair the device with **GrapheneOS Auditor** (`attestation.app` or local pairing) for hardware-backed Verified Boot attestation.

### 2.3 Periodic Spyware Forensics — AndroidQF + MVT v3

Run monthly (or immediately after suspicious travel / phishing / anomalous ClickHouse alerts) from a trusted workstation without rooting the phone:

1. **Acquire device telemetry with AndroidQF (`androidqf`):**
   - Enable USB Debugging temporarily (disable immediately after capture).
   - Run `androidqf` on the workstation; approve the ADB RSA prompt on the phone; save capture to an encrypted local directory (e.g., `~/forensics/androidqf-YYYY-MM-DD/`).
   - Disable USB Debugging immediately after acquisition finishes.
2. **Download latest Amnesty Tech STIX2 IOCs and run MVT v3 (`mvt-android`):**
   ```bash
   mvt-android download-iocs
   mvt-android check-androidqf \
     --iocs ~/.local/share/mvt/iocs/ \
     --output ~/forensics/mvt-report-YYYY-MM-DD/ \
     ~/forensics/androidqf-YYYY-MM-DD/
   ```
3. **Review MVT output:**
   - Inspect `timeline.csv`, `packages.json` (unknown/sideloaded APKs not signed by Play/Obtainium/GrapheneOS), `root_binaries.json`, `sms.json` (IOC links), and any `*_detected.json` hits.
   - Never leave unencrypted AndroidQF backups on shared storage; shred or encrypt with age after review.

### 2.4 Ad-Hoc Per-UID Packet Capture — PCAPdroid

When RethinkDNS or Metatron flags a suspicious app domain/IP:
1. Temporarily pause RethinkDNS and start **PCAPdroid** targeting **only the target app UID** (filter → Target apps → select app).
2. Capture to a local `.pcapng` file (with TLS SNI/DNS metadata enabled; do **not** install a permanent system MITM CA on the daily driver).
3. Transfer the `.pcapng` to a workstation and inspect offline with `tshark` or Zeek (`zeek -C -r capture.pcapng local metatron.zeek`) to confirm JA4, SNI, and payload patterns, then re-enable RethinkDNS Always-on VPN immediately.

---

## 3. macOS Hardening & Telemetry (Fleet + OSS Santa `v2026.10` + LuLu `v4.6`)

### 3.1 Push Santa + LuLu Configuration Profile via Fleet

1. Upload `config/fleet/macos-santa-lulu.mobileconfig` to **Fleet** (`https://fleet.home.shdr.ch` → Controls → OS settings → Custom settings) and assign to macOS workstations.
   - Approves North Pole Security Santa (`ZMCG7MLDV9` / `com.northpolesec.santa.daemon`) ESF System Extension + Full Disk Access (PPPC).
   - Approves Objective-See LuLu (`VBG97UB4TA` / `com.objective-see.lulu.extension`) Network Content Filter.
   - Configures Santa `v2026.10` JSON event logging (`/var/db/santa/santa.json`) and File Access Authorization (FAA) watching `~/.ssh`, `~/Library/Keychains`, `/Library/Keychains`, `~/.aws`, `~/.kube`, `~/.config/sops`, and `~/.aether-toolbox` (starts in `AuditOnly = true` + `ClientMode = 1` MONITOR; flip to `AuditOnly = false` / `ClientMode = 2` LOCKDOWN after 2-week baseline soak).
2. Apply macOS Fleet policies & scheduled osquery packs:
   ```bash
   fleetctl apply -f config/fleet/macos-metatron-osquery-pack.yml
   ```

### 3.2 Stream Santa JSON + LuLu Unified Logs into ClickHouse

1. Install the LuLu Unified Log bridge and LaunchDaemon:
   ```bash
   sudo install -m 0755 scripts/macos-lulu-log-bridge.sh /usr/local/sbin/macos-lulu-log-bridge.sh
   sudo install -m 0644 config/fleet/com.aether.metatron.lulu-log-bridge.plist /Library/LaunchDaemons/com.aether.metatron.lulu-log-bridge.plist
   sudo launchctl bootstrap system /Library/LaunchDaemons/com.aether.metatron.lulu-log-bridge.plist
   ```
2. Install OTel Collector (`otelcol-contrib`) with `config/fleet/macos-otel-collector.yaml` shipping `/var/db/santa/santa.json` (`log.source = macos_santa`) and `/var/log/metatron/lulu.ndjson` (`log.source = macos_lulu`) to `https://otel.home.shdr.ch`.
3. Verify arrival in ClickHouse:
   ```sql
   SELECT Timestamp, endpoint_host, telemetry_source, left(event_body, 160)
   FROM metatron.v_macos_endpoint_events
   ORDER BY Timestamp DESC
   LIMIT 20;
   ```

### 3.3 Remediate Mac mini `apple.conf` Classical SSH KEX Override

Audit first (read-only), then apply:
```bash
./scripts/macos-remediate-pq-ssh.sh --check
./scripts/macos-remediate-pq-ssh.sh --dry-run
sudo ./scripts/macos-remediate-pq-ssh.sh --apply
```
Confirm `mlkem768x25519-sha256` appears first in both `ssh -G localhost | grep kexalgorithms` and `sudo /usr/sbin/sshd -T | grep kexalgorithms`. Passive Zeek `metatron.v_pqc_wire_ssh_classical` will also alert immediately if any macOS update ever re-introduces a classical KEX override.

---

## 4. Linux / NixOS Workstations & Rosenpass PQ PSK Rotation

1. On a NixOS laptop/desktop, import `nix/modules/rosenpass-personal.nix` and generate keys:
   ```bash
   sudo mkdir -p /etc/wireguard /etc/rosenpass/keys
   wg genkey | sudo tee /etc/wireguard/personal.key | wg pubkey
   wg genpsk | sudo tee /etc/wireguard/personal.psk
   sudo rosenpass gen-keys /etc/rosenpass/keys/laptop.sk /etc/rosenpass/keys/laptop.pk
   ```
2. Exchange `laptop.pk` ↔ `link.pk` (Classic McEliece + ML-KEM public keys; never secret keys!) and verify 2-minute PSK rotation via:
   ```bash
   sudo wg show wg-personal preshared-keys
   ```
3. Pair with **Tetragon** (eBPF exec/connect telemetry) and **OpenSnitch** (per-process outbound firewall) for full endpoint parity.

---

## 5. Post-Deploy Verification Queries (ClickHouse)

```sql
-- 1. Verify 10 free enrichment dictionaries are LOADED
SELECT database, name, status, element_count, last_successful_update_time
FROM system.dictionaries
WHERE database = 'metatron'
ORDER BY name;

-- 2. Passive non-PQC wire posture (TLS KEX + SSH KEX + X.509 certs)
SELECT * FROM metatron.v_pqc_wire_summary
ORDER BY observed_sessions_24h DESC
LIMIT 25;

-- 3. Tailscale v1.106.4+ hybrid-pq compliance (should return 0 active classical peers)
SELECT * FROM metatron.v_tailscale_classical_fallback;

-- 4. Verify Zeek JA4/JA4D/curve/community_id + Suricata JA4/community_id population
SELECT count(), countIf(curve != '') AS has_curve, countIf(ja4 != '') AS has_ja4, countIf(community_id != '') AS has_cid
FROM zeek.ssl WHERE Timestamp >= now() - INTERVAL 1 HOUR;

SELECT count(), countIf(ja4d != '') AS has_ja4d
FROM zeek.dhcp WHERE Timestamp >= now() - INTERVAL 24 HOUR;

-- 5. Zero-FP canary hits (sshesame + passive Responder -A)
SELECT * FROM metatron.v_canary_hits
WHERE Timestamp >= now() - INTERVAL 24 HOUR
ORDER BY Timestamp DESC;
```
