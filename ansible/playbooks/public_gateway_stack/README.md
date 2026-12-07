# Public Gateway Stack

This playbook is for configuring the public gateway stack VPS. The public gateway stack is an AWS Lightsail VPS running Amazon Linux 2023 that serves as a public entry point to expose specific internal home network applications to the internet. It acts as a DMZ, bridging the public internet with the private tailscale network.

The stack hosts the following applications:

- Caddy: Reverse proxy with Cloudflare DNS plugin that handles SSL/TLS termination and proxies public traffic to specific internal applications via tailscale
- Tailscale: Connects the public gateway to the private tailscale network, enabling secure access to internal applications

## Usage

```bash
task configure:link
```

## Sub-Playbooks

### Deploy Tailscale

```bash
task ansible:playbook -- public_gateway_stack/tailscale/site.yml
```

### Deploy Caddy

```bash
task ansible:playbook -- public_gateway_stack/caddy/site.yml
```

### Deploy Metatron PQC L7 Auth & WG L4 Lease

```bash
task ansible:playbook -- public_gateway_stack/metatron/site.yml
```

- **Caddy >= 2.11.2 (`CVE-2026-30851`):** `caddy/build-caddy.sh` defaults to `v2.11.2` and `caddy/site.yml` fails closed if the binary is `< 2.11.2`.
- **PQC L7 auth (`metatron-pqc-auth.service`, `127.0.0.1:9455`):** verifies short-lived (`<= 10m`) `blake3-mac-256`, `ml-dsa-65`, or `ml-dsa-87` `X-Metatron-Auth` headers (zero classical `ES256`/`RS256`) and appends un-spoofable `log_append metatron_verified "true"` for Caddy logs and CrowdSec.
- **Internal WG L4 lease (`metatron-l4-lease.service`, `10.1.0.10:9456`):** WG-only control plane adding scanned IPs to a kernel-expiring `nftables` timeout set (`table inet metatron_l4_lease`, `timeout 15m`, `max_ttl=900s`). Its WireGuard input allow on link renders only when `metatron_l4_lease_enabled` is true (off since 2026-12-07, held with metatron's other link changes, like `metatron_pqc_guard_enabled` in `caddy/site.yml`).
- **Unexempt canary check:** `/usr/local/bin/metatron-canary-verify` verifies both PQC classical-algorithm rejection and that unexempt probes without `X-Metatron-Auth` remain blocked by CrowdSec/AppSec.
