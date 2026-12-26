# Tailscale

## Network Configuration

Tailscale provides secure mesh networking for **roaming human access** to home infrastructure (subnet routes via the admin gateway) with policy-based ACLs. Fixed cloud infrastructure (AWS/GCP) now reaches home over the **routed WireGuard fabric** (`10.1/10.2`), not Tailscale — the cloud Tailscale clients were retired.

### Groups and Tags

The tailnet is organized using groups and tags for role-based access control:

| Type       | Name                                | Members/Owners                | Purpose                         |
| ---------- | ----------------------------------- | ----------------------------- | ------------------------------- |
| Group      | group:admin                         | Primary user                  | Explicit admin identity         |
| Autogroup  | autogroup:owner, autogroup:admin    | Tailscale owner/admin roles   | Admin and backup-admin devices  |
| Tag        | tag:home-gateway                    | Admin sources                 | Shared home gateway node        |
| Tag        | tag:admin-gateway                   | Admin sources                 | Admin-only home gateway node    |

### Access Control Rules

ACLs enforce network segmentation and least-privilege access:

| Source                                       | Destination                         | Purpose                                  |
| -------------------------------------------- | ----------------------------------- | ---------------------------------------- |
| group:admin, autogroup:owner, autogroup:admin | tag:home-gateway:\*                 | Admin access to the shared gateway       |
| group:admin, autogroup:owner, autogroup:admin | tag:admin-gateway:\*                | Admin access to the admin gateway        |
| group:admin, autogroup:owner, autogroup:admin | autogroup:self:\*                   | Admin users can reach their own devices  |
| group:admin, autogroup:owner, autogroup:admin | 10.0.0.0/8:\*, 192.168.0.0/16:\*   | Admin access through subnet routes       |
| autogroup:shared                             | tag:home-gateway:443,53,2222        | Shared-device recipients                 |
| tag:home-gateway, tag:admin-gateway          | 10.0.0.0/8:\*, 192.168.0.0/16:\*   | Gateway access to internal networks      |

### DNS

The home gateway stack runs two Tailscale nodes and two authoritative-only dnsmasq listeners:

| Node | Tag | Tailscale IP | Audience | Subnet routes |
| --- | --- | --- | --- | --- |
| `aether-home-gateway` | `tag:home-gateway` | `100.76.131.97` | Shared with cofounders | None |
| `aether-admin-gateway` | `tag:admin-gateway` | `100.99.79.59` | Admin tailnet only | `10.0.0.0/8`, `192.168.0.0/16` |

Admin tailnet split DNS points to the LAN router (`10.0.0.1`) through the admin-only subnet routes. The router/LAN DNS path returns the normal internal records, including the home gateway LAN IP (`10.0.2.2`) for `home.shdr.ch`.

| Domain         | Nameserver | Purpose                                      |
| -------------- | ---------- | -------------------------------------------- |
| home.shdr.ch | `10.0.0.1` | Admin `*.home.shdr.ch` -> LAN DNS records |
| k8s.seven30.xyz | `10.0.0.1` | Admin vcluster API -> LAN DNS records |
| mars.seven30.xyz | `10.0.0.1` | Admin Mars routes -> LAN DNS records |
| arpa.attain.ing | `10.0.0.1` | Admin Attaining private subtree -> LAN DNS records |

Cofounder tailnets use their own split DNS entries pointed at the shared gateway (`100.76.131.97`). The shared dnsmasq listener returns only the shared gateway Tailscale IP, never internal LAN IPs. Caddy binding and the shared catch-all decide what is exposed on `100.76.131.97:443`; internal-only routes do not leak through DNS.

### Subnet Routing

Subnet routing with automatic approval is configured for the admin gateway only:

| Subnet         | Auto-approver    | Description          |
| -------------- | ---------------- | -------------------- |
| 10.0.0.0/8     | tag:admin-gateway | VyOS network         |
| 192.168.0.0/16 | tag:admin-gateway | Bell Gigahub network |

Both gateway nodes run as rootful Podman containers in the **host network
namespace** of the home-gateway-stack VM. Two tailscaled instances in one netns
fight over the same `ts-input`/`ts-forward`/`ts-postrouting` netfilter chains
(last writer wins — this once clobbered the admin router's `tsadmin0` SNAT rule
and silently broke all remote access to `10.0.0.0/8`). The shared node
therefore runs with `--netfilter-mode=off`; the admin node must remain the sole
netfilter manager on that VM.

The flip side: the admin node's CGNAT anti-spoof rule
(`DROP !tsadmin0 src 100.64.0.0/10` in `ts-input`) drops all peer traffic
arriving on the shared node's `tailscale0` — this silently broke every
cofounder-facing service (dnsmasq, Caddy Tailscale binds, GitLab SSH) on
2026-08-12 when a `:latest` image pull restarted `tailscale-admin` and
rewrote the chain. The tailscale playbook installs
`tailscale-shared-accept.service` + a 20-second timer that re-asserts
`iptables -I ts-input 1 -i tailscale0 -j ACCEPT` after every chain rewrite —
the same rule tailscaled itself would install if it managed `tailscale0`
(tailnet ACLs are enforced inside tailscaled, before the interface).

**Restart order and boot (NixOS gateway, since 2026-12-05).** Starting the
shared node's tailscaled removes every `ts-*` chain and its hooks, even with
`--netfilter-mode=off`, and only the admin router rebuilds them. On the Fedora
guest this left both rules missing for 2 min 45 s after the reboot of
2026-12-04. The NixOS guest (`nix/hosts/trinity/home-gateway-stack`) makes the
order correct by construction:

- `tailscale.service` (shared node) only counts as started once its backend is
  `Running` with netfilter off; `tailscale-admin.service` is ordered after it.
- `tailscale-admin.service` only counts as started once its accept rule for
  `tsadmin0` and its masquerade rule exist; it then inserts the accept rule for
  `tailscale0`. If they are missing after 60 s it fails with a `TSGUARD: FATAL`
  line and systemd retries (no start limit).
- A start of the shared node restarts the admin router after it.
- `tailscale-netfilter-guard.timer` checks every 20 s and repairs, logging a
  `TSGUARD` line each time.

Tested with a real reboot on 2026-12-05 01:23Z: both rules present at boot,
one "chains in place" line, no restart of the admin router.

Both containers run Tailscale's **nftables** backend
(`TS_DEBUG_FIREWALL_MODE=nftables`): the NixOS 26.11 kernel has no legacy
iptables modules. The rules are nft rules; check them on the gateway with nft
(it is not on PATH; use the store path):

```bash
N=$(ls -d /nix/store/*-nftables-*/bin/nft | head -1)
sudo $N list chain ip filter ts-input        # iifname "tailscale0" ... accept (shared path)
                                             # iifname "tsadmin0*" ... accept (admin router)
sudo $N list chain ip nat ts-postrouting     # masquerade (admin subnet router)
journalctl -b | grep TSGUARD
```

If a rule is missing for more than a minute the guard is not doing its job
(`journalctl -u tailscale-netfilter-guard.service`); by hand:
`systemctl restart tailscale.service` (it restarts the admin router after it).

The shared node keeps `--netfilter-mode=off` in its saved state
(`/var/lib/tailscale/tailscaled.state`): the flag is applied at first login
only, because the node runs with `TS_AUTH_ONCE`. The shared node's start
check fails if it is not off. Do not replace that state file with an older copy.

### OAuth Clients

| Client | Created by | Scope | Used by |
| ------ | ---------- | ----- | ------- |
| `Aether` | Tailscale console (by hand) | `all` | OpenTofu's Tailscale provider (`tailscale_oauth_client_id` / `_secret` in the secrets file) |
| Admin gateway | `tofu/tailscale.tf` | `auth_keys`, `tag:admin-gateway` | First login of the `tailscale-admin` container |
| Home gateway shared node | `tofu/tailscale.tf` | `auth_keys`, `tag:home-gateway` | First login of the shared `tailscale` container |
| cloud-audit | `tofu/tailscale.tf` | read-only: devices, policy file, auth keys | vigil, which reads it from OpenBao |

Both gateway containers run with `TS_AUTH_ONCE=true`: a node uses its client
only when it has no saved login, so replacing or revoking a client does not
affect a running or restarting node. Deleting the client a node first logged
in with does not deauthorize the node (seen 2026-12-04 for both nodes).

To replace a gateway or cloud-audit client: `tofu apply -replace=<address>`
(the new one is created before the old one is deleted), then run the Tailscale
playbook so the unit file holds the new secret. To replace the `Aether`
client: create a new one in the console, put it in the secrets file, re-create
the three child clients with `-replace`, run the playbook, then delete the old
client (`DELETE /api/v2/tailnet/-/keys/<id>`).

## SSO / OIDC (Keycloak)

> **Status: PLANNED — not yet deployed.** The tailnet currently authenticates
> humans via Tailscale's **default SSO**, not Keycloak. The design below is the
> intended target — it unifies tailnet identity with the `auth.shdr.ch` IdP and
> lets MFA be enforced on admin access — but the steps have **not** been applied.
> Until it is, tailnet login identity, audit, and MFA are governed by the default
> SSO, not Keycloak.

Intended human login to the tailnet is via Keycloak OIDC (owner `s@shdr.ch`), not Google/GitHub. Not Terraformable — manual setup:

- **WebFinger:** the `shdr.ch` Caddy serves `/.well-known/webfinger` returning issuer `https://auth.shdr.ch/realms/aether` for `acct:s@shdr.ch`.
- **Keycloak client** `tailscale-sso` — confidential; scopes `openid`/`profile`/`email`; redirect `https://login.tailscale.com/a/oauth_response`; PKCE disabled (Tailscale doesn't support it).
- **Email override:** the Keycloak user email differs from the WebFinger identity, so a `tailscale_email=s@shdr.ch` user attribute + protocol mapper overrides the `email` claim (see `tofu/home/keycloak.tf`).
- **Users:** backup admin `shedrachokonofua@gmail.com` invited via Google; friends invite via their own IdP into `group:friends` with scoped ACLs.

## Disaster Recovery

The tailnet is a cloud resource and survives infra loss. Rebuild sequence:

1. Log into the Tailscale admin console (via your tailnet SSO — default SSO today; Keycloak once the OIDC above is deployed).
2. Generate a **one-time auth key** for gateway bootstrap (break-glass; not stored anywhere).
3. Rebuild infra; use the one-time key for initial gateway auth.
4. Steady-state gateway auth keys come from the Tofu-provisioned OAuth clients (home/admin gateway).

## Audit collection (vigil)

Tailscale keeps a configuration audit log on every plan (90 days, read
through the API with `logs:configuration:read`), and since 2026-12-05 the
tailnet is on Premium, which adds network flow logs (`logs:network:read`).
Bringing both into ClickHouse through vigil is in progress. Until then
**vigil** diffs state
(`tailscale.state`, every 5 min): devices/keys/ACL snapshots from a
read-only OAuth client (tofu/tailscale.tf `cloud_audit`, secret in Bao
`kv/aether/cloud-audit`), emitting synthetic `device.added/removed/tagged`,
`device.key_expiry_disabled`, `route.approved`, and `acl.changed` events into
ClickHouse `otel.otel_logs`. Alert rules `cloud-audit-tailscale-device-or-route` and
`cloud-audit-tailscale-acl-drift` (warning-first).

### Configuration audit and flow logs (prepared, not deployed)

Prepared on branch `prep/tailscale-logs` (aether and vigil); nothing below is
live until the deploy steps run.

- **vigil `tailscale.config_audit`** reads
  `GET /api/v2/tailnet/{tailnet}/logging/configuration?start=&end=` every
  5 min into `otel.otel_logs` (same envelope as the other collectors;
  `event_name` = Tailscale's `TARGET.ACTION[.PROPERTY]`, e.g.
  `TAILNET.UPDATE.ACL`, `API_KEY.CREATE`, `NODE.APPROVE`).
- **vigil `tailscale.flow_logs`** reads
  `GET /api/v2/tailnet/{tailnet}/logging/network?start=&end=` (30-day
  retention) and ships records with `log.source=tailnet_flow_logs`; the
  central collector routes them to `aether.tailnet_flow_ingest`, and
  `clickhouse/31-tailnet-flow-logs.sql` expands them to one row per flow in
  `aether.tailnet_flow_logs` (90 days), plus `aether.tailnet_node_addresses`
  (tailnet IP to device) and `aether.tailnet_flow_peer_first_seen`.
- **`aether.tailnet_attributed_conn(from, to)`** joins Zeek connections the
  admin subnet router masqueraded to `10.0.2.2` back to the real tailnet
  source in `aether.tailnet_gateway_flows` (destination, ports, 60 s).
  Forward migration `clickhouse/migrations/052_tailnet_attributed_conn.sql`
  normalizes `z.id_orig_h` and `z.id_resp_h` with
  `replaceRegexpOne(toString(...), '^::ffff:', '')` so the view matches on
  both IPv4 and IPv6 Zeek columns.

### Release sequence for Zeek reader compatibility (`052`)

The Grafana alert and dashboard changes (`infra-security.yml`,
`ids-monitoring.json`, `security-triage.json`) ship through the approved
`k8s-platform` Grafana release. The helper and migration bundle ship through
the approved `monitoring-stack` NixOS activation. Do not enable preview stacks
and do not run `task configure:monitoring-stack-schema` (disabled) or
`clickhouse-reconcile.service` (access grants only) to deploy schema changes.

An authorized operator runs these steps from the merged commit after the
approved `monitoring-stack` activation (bundle manifest SHA-256 at this
revision: `ff2ae9a69427ef0fe04291d5d88284dcccb8fc7f2ef83fcbbb476a77a2403409`):

1. Compute the bundle manifest hash from `clickhouse/`:
   `sha256sum migrations/*.sql checks/sample.sql | sha256sum | cut -d' ' -f1`
2. Observe the installed helper CLI, manifest hash, and applied Goose version:
   `ssh root@10.0.2.3 yuba-clickhouse-goose observe`
   Expected output: `v1 <CLI> <MANIFEST> <CURRENT>`.
   Stop if `<MANIFEST>` does not match step 1, if the helper is absent, or if
   history check fails.
3. If `<CURRENT>` is below `52`, apply the exact target:
   `echo '<CLI> <MANIFEST> <CURRENT> 52' | ssh root@10.0.2.3 yuba-clickhouse-goose up`
   Expected output: `ok 52`.
4. Confirm no pending migrations remain:
   `echo '<CLI> <MANIFEST> 52 52' | ssh root@10.0.2.3 yuba-clickhouse-goose status`
   Expected output: `ok 52`.
5. Run the bounded post-migration check:
   `echo '<CLI> <MANIFEST> 52 52' | ssh root@10.0.2.3 yuba-clickhouse-goose sample`
   Expected output: `ok 52`.

An approved apply from baseline `0` or an older version can run these
migrations in order:

- `047_baseline.sql`: verifies the existing `01`–`47` catalog and five legacy
  ledger checksums without replaying historical DDL (live status unverified).
- `048_web_masking.sql`: installs HTTP secret-masking functions from `!275`
  (live status unverified).
- `049_suricata_alert.sql`: adds HTTP/`xff`/`tx_id` fields and updates
  `suricata.alert_mv` from `!220` and `!224` (live status unverified).
- `050_suricata_http.sql`: masks future `suricata.http_mv` rows from `!275`
  (live status unverified).
- `051_zeek_ssh.sql`: includes rotated Zeek SSH logs in `zeek.ssh_mv` from
  `!248` (live status unverified).
- `052_tailnet_attributed_conn.sql`: replaces `aether.tailnet_attributed_conn`
  with IPv4/IPv6-compatible `::ffff:` stripping while keeping the 60-second
  window (pending until applied).

Do not confuse unmerged branches that also claim `052`: `!393` (intent 286,
`052_ztunnel_flow_view.sql`) and `!415` (intent 145, `052_zeek_http_masking.sql`)
are not on `main` at this revision. If another migration lands on `main`
before merge, rebase, renumber, and rerun the rehearsal before applying.
If DDL stops before Goose records `52`, fix the cause and repeat step 3 with
the identical sealed migration bytes. NixOS rollback does not undo ClickHouse
DDL.
- The `cloud_audit` OAuth client gains `logs:configuration:read` and
  `logs:network:read` (updated in place; the secret does not change), and
  `tailscale_tailnet_settings.this` turns network flow logging on.
- Alert rules `cloud-audit-tailscale-config-change` and
  `cloud-audit-tailscale-new-destination` (warning).
- **Exit-node destination logging** cannot be set through the API or the
  provider: it is an admin-console action (Logs → Network flow logs →
  Logging actions → Enable exit node destination logging), and Tailscale
  requires log streaming to be configured first and a sales contract. No
  exit node is declared in this repo.
