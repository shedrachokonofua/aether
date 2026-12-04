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

**Restart order.** Restarting the shared node removes every `ts-*` chain and
its hooks, even though it runs with `--netfilter-mode=off`, and the admin
router only rebuilds them when it starts itself. On 2026-12-04 a restart of
the shared node alone left the admin router without its forward and
`MASQUERADE` rules for about 50 seconds, until `tailscale-admin` was restarted;
the accept rule for `tailscale0` then took another 40 seconds to return. The
playbook now restarts the admin router last in every case (also under
`--tags tailscale-shared`), waits for its chains, re-asserts the accept rule,
and fails if either rule is missing at the end. A run of the corrected
playbook leaves the rules missing for about five seconds.

**Boot.** The admin pod's unit is ordered `After=tailscale-pod.service`, but
that alone does not work: systemd counts the shared pod as started as soon as
its container is launched, a second or more before its tailscaled removes the
chains. At the reboot of 2026-12-04 (03:07Z) the admin router built its
chains first, the shared node then removed them, and both rules stayed missing
for 2 min 45 s until the admin router was restarted by hand. Two things now
cover that, both installed by the playbook:

- `/usr/local/sbin/tailscale-wait-shared` runs as `ExecStartPre` of the admin
  pod. It waits until the shared node reports `Running` (at most 60 seconds,
  then starts anyway) so the admin router builds its chains after the wipe.
- `/usr/local/sbin/tailscale-chain-guard` is what the 20-second timer runs.
  If the admin router is active and its chains are missing, it restarts the
  admin router (at most once every two minutes), waits for the chains, and
  then re-asserts the accept rule for `tailscale0`.

Tested on the VM after installing: a restart of the shared node alone removed
the chains within a second and the guard had them back 30 seconds later; a
stop of both pods followed by one `systemctl start` of both (the order used at
boot) kept the chains with no repair needed. Not yet repeated with a real
reboot.

After any restart of either node, or a reboot of the VM, check both rules:

```bash
iptables -C ts-input -i tailscale0 -j ACCEPT              # shared path
iptables -t nat -S ts-postrouting | grep MASQUERADE       # admin subnet router
```

If either is missing for more than a minute the guard is not doing its job
(`journalctl -u tailscale-shared-accept.service`); by hand:
`systemctl restart tailscale-admin-pod`, wait for the chains, then
`systemctl start tailscale-shared-accept.service`.

The shared node keeps `--netfilter-mode=off` in its saved state
(`/var/lib/tailscale/tailscaled.state`): the flag is applied at first login
only, because the node runs with `TS_AUTH_ONCE`. The playbook checks the
setting after every start. Do not replace that state file with an older copy.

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

Tailscale has no audit log, so **vigil** diffs state instead
(`tailscale.state`, every 5 min): devices/keys/ACL snapshots from a
read-only OAuth client (tofu/tailscale.tf `cloud_audit`, secret in Bao
`kv/aether/cloud-audit`), emitting synthetic `device.added/removed/tagged`,
`device.key_expiry_disabled`, `route.approved`, and `acl.changed` events into
ClickHouse `otel.otel_logs`. Alert rules `cloud-audit-tailscale-device-or-route` and
`cloud-audit-tailscale-acl-drift` (warning-first).
