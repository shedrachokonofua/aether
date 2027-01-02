# Networking

## WAN

Assigned by Bell Gigahub via PPPoE. 3Gbps up/down.

## LAN

Bell Gigahub LAN Base: 192.168.2.0/24
VyOS LAN Base: 10.0.0.0/16

### VLANs

| VLAN | Name           | Subnet         | Gateway     | DHCP Range | Description                                                        |
| ---- | -------------- | -------------- | ----------- | ---------- | ------------------------------------------------------------------ |
| 1    | Gigahub        | 192.168.2.0/24 | 192.168.2.1 | 2 - 200    | Gigahub LAN (Direct access, rack hardware)                         |
| 2    | Infrastructure | 10.0.2.0/24    | 10.0.2.1    | 240 - 254  | Core infrastructure services (NFS, DNS, monitoring, backups)       |
| 3    | Services       | 10.0.3.0/24    | 10.0.3.1    | 240 - 254  | Application services and workloads (GitLab, game servers, etc.)    |
| 4    | Personal       | 10.0.4.0/24    | 10.0.4.1    | 2 - 254    | Primary network for trusted devices with full management access    |
| 5    | Media          | 10.0.5.0/24    | 10.0.5.1    | 2 - 254    | Home entertainment devices with access to internet and service VMs |
| 6    | IoT            | 10.0.6.0/24    | 10.0.6.1    | 2 - 254    | Home IoT devices with access to internet                           |
| 7    | Guest          | 10.0.7.0/24    | 10.0.7.1    | 2 - 254    | Guest network with internet access only                            |

```mermaid
graph TB
    ISP[Bell ISP] ---|PPPoE| GH[Bell Gigahub<br/>192.168.2.0/24]

    subgraph VyOS["VyOS Router"]
        eth0[eth0 - Gigahub]
        pppoe0[pppoe0 - WAN]
        eth1[eth1 - Trunk]
    end

    GH --- eth0 --- pppoe0

    subgraph VLANs["VLANs (10.0.0.0/16)"]
        V2[V2 - Infrastructure]
        V3[V3 - Services]
        V4[V4 - Personal]
        V5[V5 - Media]
        V6[V6 - IoT]
        V7[V7 - Guest]
    end

    eth1 --- VLANs

    subgraph Proxmox["Proxmox Cluster"]
        Nodes[Oracle · Trinity · Smith<br/>Neo · Niobe]
    end

    Proxmox ---|Untagged V1| GH
    Proxmox -.->|Tagged V2-V7| VLANs
```

### Firewall

| VLAN | Name           | Zone      | Internet | Infrastructure (V2)            | Services (V3)                 | Personal (V4)                 | Media (V5)            | IoT (V6)                 | Guest (V7) | Router Access              | Gigahub |
| ---- | -------------- | --------- | -------- | ------------------------------ | ----------------------------- | ----------------------------- | --------------------- | ------------------------ | ---------- | -------------------------- | ------- |
| 2    | Infrastructure | TRUSTED   | ✅       | ✅ (Full)                      | ✅ (Full)                     | ✅ (Full)                     | ✅ (Full)             | ✅ (Full)                | ✅ (Full)  | ✅ (Full)                  | ✅      |
| 3    | Services       | SERVICES  | ✅       | ✅ (DNS, NFS, monitoring only) | ✅ (Full)                     | ❌ (Cannot initiate)          | ✅ (To serve content) | ✅ (For automation/mgmt) | ❌         | ✅ (DNS, DHCP only)        | ❌      |
| 4    | Personal       | TRUSTED   | ✅       | ✅ (Full)                      | ✅ (Full)                     | ✅ (Full)                     | ✅ (Full)             | ✅ (Full)                | ✅ (Full)  | ✅ (Full)                  | ✅      |
| 5    | Media          | MEDIA     | ✅       | ❌ (Can receive from trusted)  | ✅ (For media servers)        | ❌ (Can receive from trusted) | ✅ (Full)             | ❌                       | ❌         | ✅ (DNS, DHCP, mDNS, ping) | ❌      |
| 6    | IoT            | UNTRUSTED | ✅       | ❌ (Can receive from trusted)  | ❌ (Can receive from trusted) | ❌ (Can receive from trusted) | ❌                    | ✅ (Full)                | ❌         | ✅ (DNS, DHCP only)        | ❌      |
| 7    | Guest          | UNTRUSTED | ✅       | ❌ (Can receive from trusted)  | ❌ (Can receive from trusted) | ❌ (Can receive from trusted) | ❌                    | ❌                       | ✅ (Full)  | ✅ (DNS, DHCP only)        | ❌      |

### Kubernetes workload authentication

OpenBao's `kubernetes-aether` auth backend uses the Talos API VIP
`https://10.0.3.20:6443`, not the bootstrap node's kubeconfig endpoint.
Its explicit issuer is the cluster's `https://oidc.k8s.home.shdr.ch`;
issuer validation stays enabled. Both values come from the cluster locals
through the Kubernetes module, so a node outage or projected-token issuer
change cannot silently restore the legacy defaults on the next apply.

On 2026-11-17, the backend still named `10.0.3.16:6443` and an empty issuer,
blocking daimyo's grant minting with 403. The existing reviewer service
account successfully performed TokenReview through the VIP; after aligning
the backend, the same workload identity logged in with its unchanged
`daimyo-server` policy. No role, audience, CA or policy widening was needed.
The OpenBao 2.4.4 config endpoint replaces the whole config: an operator repair
must retain the CA, reviewer JWT and validation flags, not post only a host.

### OpenTofu's Kubernetes endpoint

The `kubernetes`, `helm` and `kubectl` providers reach the API through the same
VIP (`local.kubernetes_provider_host` in `tofu/home/main.tf`). Until 2026-11-17
they took their host from the generated kubeconfig, which names
`10.0.3.16:6443` (talos-trinity). That day `kube-apiserver-talos-trinity` was
crash-looping while the other two API servers and the VIP stayed up, and a plan
run during an outage could not read the cluster: it proposed creating the
Cilium, cert-manager and Kyverno releases, which exist. `task k8s:auth` still
writes a kubeconfig that names the node, so `kubectl` and `helm` on a
workstation keep that dependency (pass `--server=https://10.0.3.20:6443` when
the node is down).

## DNS

DNS resolution and ad blocking run on **Technitium DNS Server** as a single
three-node cluster. Two NixOS LXC resolvers at home mean a rebuild or failed
container on one Proxmox node never removes LAN DNS; a third node runs offsite
on Oracle Cloud over the WireGuard fabric. The cluster keeps every node's
blocklists, DNS zones, rewrites, and upstreams in sync from one source, so a
change made once reaches all three.

> The two home LXCs keep the hostnames `adguard` / `adguard-secondary` (and
> their ClickHouse log `ServiceName` values) from the retired AdGuard Home deployment — they run
> Technitium now. "Primary/Secondary" below is the **cluster** role.

### Cluster nodes

| Node  | Flake target / host   | Location     | Address       | Cluster role |
| ----- | --------------------- | ------------ | ------------- | ------------ |
| `ns1` | `.#adguard`           | Oracle LXC   | 192.168.2.236 | Secondary    |
| `ns2` | `.#adguard-secondary` | Trinity LXC  | 192.168.2.237 | **Primary**  |
| `ns3` | `rama` (OCI)          | Oracle Cloud | 10.3.0.10     | Secondary    |

Answer data lives in `config/technitium-settings.json`, reconciled by
`scripts/technitium-apply.sh` so blocklists/zones/upstreams never drift.
Cluster replication runs over two paths from the primary: the catalog + member
zone transfer via **DNS AXFR/IXFR (TCP `:53`, TSIG)**, and the HTTPS cluster
API/heartbeat on **`:53443`**. Inter-node calls are DANE-validated — each node
serves the peers' `_53443._tcp.<node>` `TLSA` records from the
`dns.home.shdr.ch` cluster zone, so an offsite member must hold that zone (both
fabric legs open) or its heartbeat fails.

### Client resolution path (anycast HA, 2026-07-18)

Clients keep asking their VLAN gateway (`10.0.x.1:53`); the router DNATs those
queries to the anycast service IP **`10.53.0.1`**, which all three nodes bind
on loopback (each node also binds its own address for cluster traffic — never
a wildcard: a `0.0.0.0` UDP socket answers from the wrong source and clients
discard the reply). Client source addresses survive end to end, so per-client
querylog attribution keeps working from any node. Routing to the anycast IP is
health-driven, three layers deep:

1. **VRRP VIP `192.168.2.238`** (keepalived on ns1/ns2, unicast peering —
   multicast VRRP does not survive the oracle↔trinity L2). ns2 is MASTER
   (prio 150); the health check is a real `dig` SOA against localhost, so the
   2026-07-16 "accepting but stalling" mode fails over too. Node dies →
   VIP moves in ~3 s; sick-but-up → withdrawn in ~6 s.
2. **VyOS preferred route + kernel-native backup**: `protocols failover` owns
   only the preferred `10.53.0.1/32` route via the home VIP (metric 10, ARP
   check — VIP presence == some home node passed its dig). An ordinary static
   interface route to the same prefix over `wg12` (the router's direct tunnel
   to rama; `wg10` through link until 2026-12-07) remains in the RIB at
   distance 20. When the tracked home route disappears, FRR promotes that
   always-present route and WireGuard selects rama through its
   `10.53.0.1/32` AllowedIPs entry. `CLOUD-to-MEDIA` admits only established
   and related return traffic; without that reverse zone binding, OCI answered
   over the tunnel but VyOS dropped the replies before VLAN delivery.
3. **Rama health gate**: a systemd timer digs localhost; 3 consecutive
   failures insert an nft reject on `:53` (loopback exempted so the gate can
   observe recovery), making a failed resolver explicit.

Verified during the 2026-08-09 home-pair outage: the home route was withdrawn,
the distance-20 `wg10` route became best, OCI returned DNS answers, and VLAN 5
recorded no unanswered queries after the `CLOUD-to-MEDIA` return policy was
applied. Failback remains automatic when keepalived advertises the home VIP.
VyOS pdns forwarding still listens on the `10.0.x.1` addresses as the shadow
fallback if the DNAT rules are ever deleted.

### Offsite node (OCI, `rama`)

`rama` (WireGuard `10.3.0.10`) is the offsite cluster secondary (`ns3`),
deployed by `task configure:oci-dns`. It is a rootful-podman Technitium bound
only to its WireGuard address, joins the cluster over the fabric, and answers
`*.home.shdr.ch → 10.0.2.2`. Like the other cloud sites it is agent-free:
the central OTel Collector scrapes its exporters (`site-node-exporter`,
`site-wireguard-exporter`) into ClickHouse; its journal — including per-client
query logs (Log Exporter → journal) — is pulled into ClickHouse by the monitoring-stack forwarder, and
it is covered by the `Site Exporter Down` and `DNS Query Log Stream Stale`
alerts. The `:53`/`:53443` cluster mesh runs over the router's direct tunnel
to rama (`wg12`, rama's `wg-home`; through link until 2026-12-07) and is gated
across the VyOS `MGMT-to-CLOUD`/`CLOUD-to-MGMT` zones and rama's
`site_wireguard_service_allow`.

Its admin UI is published at **`https://dns.oci.shdr.ch`** — the home gateway
Caddy reverse-proxies to `10.3.0.10:5380` over the fabric (mirrors the home
nodes' `dns.home.shdr.ch`). Reachability is gated end-to-end: the
`dns.oci.shdr.ch → 10.0.2.2` rewrite, a Caddy vhost, and a
`10.0.2.2 → 10.3.0.10:5380/tcp` allow across the VyOS `TRUSTED-to-CLOUD` zone
and OCI `site_wireguard_service_allow`.

Console login on all nodes is **native Technitium OIDC SSO** (>= 15.0) against
Keycloak (`technitium-dns` client in `tofu/home/keycloak.tf`; realm role
`dns_admin` maps to the Technitium `Administrators` group). The config is
pushed by `scripts/technitium-apply.sh` on the cluster primary (secret seeded
root-only at `/var/lib/technitium-apply/sso_client.secret`, sops key
`technitium.sso_client_secret`) and cluster-syncs to ns1/rama. `dns.home.shdr.ch`
proxies the VRRP VIP, so the portal follows the healthy node. Break-glass:
local Technitium accounts + direct node `:5380` from TRUSTED/MGMT.

### Upstream Resolvers

| Provider   | Protocol |
| ---------- | -------- |
| Quad9      | DoH      |
| Cloudflare | DoH      |
| Google     | DoH      |

### DNS Rewrites

Internal services resolve to the home gateway for reverse proxy routing:

| Domain                  | Target       |
| ----------------------- | ------------ |
| \*.home.shdr.ch         | Gateway IP   |
| home.shdr.ch            | Gateway IP   |
| ca.shdr.ch              | step-ca IP   |
| ssh.gitlab.home.shdr.ch | GitLab IP    |
| smtp.home.shdr.ch       | Messaging IP |

`auth.shdr.ch` is intentionally left to public DNS so guest and untrusted VLANs
reach the Cloudflare/public-gateway path instead of a LAN-only gateway address.

```mermaid
graph LR
    subgraph Clients
        C1[Personal Devices]
        C2[Services VMs]
        C3[Media Devices]
        C4[IoT Devices]
    end

    subgraph VyOS
        DNS1[DNS Forwarder<br/>10.0.x.1]
    end

    subgraph Technitium Cluster
        ADG1[ns1 / adguard<br/>192.168.2.236:53]
        ADG2[ns2 / adguard-secondary<br/>192.168.2.237:53]
        ADG3[ns3 / rama offsite<br/>10.3.0.10:53]
    end

    subgraph DoH Upstreams
        Q9[Quad9]
        CF[Cloudflare]
        GG[Google]
    end

    subgraph DNS Rewrites
        R1[*.home.shdr.ch → Gateway]
        R2[ca.shdr.ch → step-ca]
        R3[ssh.gitlab.home.shdr.ch → GitLab]
    end

    C1 & C2 & C3 & C4 -->|Query| DNS1
    DNS1 -->|Forward| ADG1 & ADG2
    ADG2 -.->|Cluster Sync| ADG1 & ADG3
    ADG1 & ADG2 & ADG3 -->|Rewrite Match| R1 & R2 & R3
    ADG1 & ADG2 & ADG3 -->|External Query| Q9 & CF & GG
```

## Reverse Proxy

Caddy handles TLS termination and reverse proxying for all internal services. Runs on the Gateway Stack.

### Log scrubbing

Caddy's access log records every request header and the full URL, and both
gateways ship those lines to ClickHouse `otel.otel_logs`, which every read-only
log identity can query. Caddy only hides `Authorization`, `Cookie`,
`Set-Cookie` and `Proxy-Authorization` by itself. The `(log_scrub)` snippet at
the top of both Caddyfiles (`home_gateway_stack/caddy/Caddyfile.j2` and
`public_gateway_stack/caddy/Caddyfile.j2`, kept identical) is imported by every
logger. It deletes the headers that carry credentials (`X-Vault-Token`,
GitLab's `Private-Token`, `Runner-Token` and `Job-Token`, `X-ClickHouse-Key`,
`X-Auth-Token`, `X-Amz-Security-Token` and others) and replaces with
`REDACTED` the key in a Kestra webhook path and the value of query parameters
such as `token`, `ApiKey`, `access_token`, `code` and the presigned-URL
signature, in the URL, the `Referer` and a redirect's `Location`.

It also masks Turmeric ingest credentials, in the logged URL only (`Referer`
and `Location` keep the rules above):

- Every nonempty `t` or `%74` value on `/_turmeric/r` and `/_turmeric/e`,
  however often it repeats. A `t` on any other path (`/watch?t=120`) stays.
- A `tmt1.` token on any path and under any name, with any of the prefix
  characters or the dot percent-encoded.

The path, other query parameters (`c=gzip`), `status` and `ts` stay, so the
Turmeric alert (`grafana_assets/alerting/rules/turmeric.yml`) still matches.
The four route rules in the snippet depend on their order. Keep them together.

Merging changes neither gateway. Deploy each one: `task
configure:home-gateway-stack` for home, and `task ansible:playbook --
public_gateway_stack/caddy/site.yml` for public. Then check each one with
made-up values only, never a real token:

```sh
curl -sk "https://<a Turmeric app host>/_turmeric/e?c=gzip&t=probe-one&t=probe-two&%74=probe-three"
curl -sk "https://<any host>/probe?value=%74mt1%2Eprobe-four%2Esig&t=120"
```

The gateway output (below) must show `REDACTED` for `probe-one` to
`probe-four`, and must still show `c=gzip` and `t=120`. The first request may
fail upstream. Its status must be logged all the same.

A new service that takes a credential in a header or URL parameter not on
that list needs a line there. To check, send a request with a made-up value
and look for it in the gateway's own output (`podman logs caddy` on the home
gateway, `journalctl -u caddy` and `/var/log/caddy/access.log` on the public
one).

### Features

- Automatic HTTPS via ACME DNS validation (Cloudflare)
- Wildcard certificate for `*.home.shdr.ch`
- Auth integration with Keycloak (forward auth)
- HAProxy frontend for high-availability upstreams

The `auth.shdr.ch`, `k8s.seven30.xyz`, and `mars.seven30.xyz` /
`*.mars.seven30.xyz` routes import `home_acme_dns`, which uses `1.1.1.1` and
`8.8.8.8` for ACME DNS-01 lookups. Keep this override: internal split-horizon
DNS exposes `auth.shdr.ch`, `k8s.seven30.xyz`, and `mars.seven30.xyz` zones,
but the Cloudflare zones are `shdr.ch` and `seven30.xyz`. Without public zone
discovery, Caddy cannot renew these certificates (`expected 1 zone, got 0`);
`task login` fails once `auth.shdr.ch` expires, and kubectl / `s30 pg` /
Foundry / Kestra fail once the seven30 names expire.

### IoT Services Listener

Alternate Caddy port `caddy_iot` (**10443**, alongside `caddy_public_tls` 9444)
exposing a curated vhost set to the IoT VLAN. VyOS admits `10.0.6.0/24` to
this port only (`UNTRUSTED-to-TRUSTED` rule 20); the `:443` vhost surface
stays unreachable from VLAN 6. Like the public-edge `:9444` listener it terminates TLS itself
(hostnames in the site address; LE certs). Current tenants:

| Hostname | Consumer |
| --- | --- |
| `immichframe.home.shdr.ch:10443` | Lenovo Smart Frame (`10.0.6.14`, DHCP static-mapped) — ImmichFrame slideshow, backed by the `frame` Immich user's albums |

### Public Access

Public traffic flows: Cloudflare → AWS Public Gateway (CrowdSec + Caddy) → routed WireGuard → Home Gateway → Caddy → Service

The hop from the public gateway to home Caddy is TLS (since 2026-12-07): link proxies to `https://10.0.2.2:9444` (`caddy_public_tls`), checking home Caddy's `*.home.shdr.ch` certificate as `public-edge.home.shdr.ch`; VyOS `CLOUD-to-TRUSTED` rule 21 admits only link to that port. Before, the stretch from VyOS to home Caddy (`:9443`) was plain HTTP on the home LAN. Home Caddy dropped the plain `:9443` listener and its firewall port on 2026-12-08; VyOS rules 20/30, which admitted link and vigilant to it, are removed after the owner's go.

```mermaid
graph TB
    subgraph Internet
        User[User]
        CF[Cloudflare]
    end

    subgraph AWS["AWS Public Gateway"]
        NFT[nftables]
        CAD1[Caddy]
        CS[CrowdSec + AppSec]
    end

    subgraph WireGuard["Routed WireGuard"]
        WG1[AWS 10.1.0.10]
        WG2[Home VyOS]
    end

    subgraph Home
        CAD2[Caddy]
        SVC[Service]
    end

    User -->|"*.shdr.ch"| CF
    User -->|"tv.shdr.ch / nextcloud.shdr.ch (direct)"| NFT
    CF --> NFT
    NFT -->|blocked IPs| CS
    NFT --> CAD1
    CAD1 <-->|check| CS
    CAD1 --> WG1
    WG1 ---|Encrypted| WG2
    WG2 --> CAD2
    CAD2 --> SVC
```

## CrowdSec

Intrusion detection and prevention system on the AWS public gateway, analyzing Caddy access logs for malicious traffic.

| Component        | Purpose                             |
| ---------------- | ----------------------------------- |
| CrowdSec Agent   | Log analysis and threat detection   |
| Firewall Bouncer | nftables IP blocking                |
| AppSec WAF       | Application-layer attack prevention |

The centralized `aether-home` allowlist contains the current home WAN egress
address. Kestra flow `aether.network/crowdsec-home-ip-sync` reconciles it every
five minutes over routed WireGuard using a forced-command SSH account. The
gateway validates one IPv4 address and adds the replacement before removing the
previous entry.

### Site-fabric metrics

The OTel Collector on `monitoring-stack` scrapes services attached to the
`aether` fabric over routed WireGuard:

| Job | Sites | Port | Service |
| --- | --- | --- | --- |
| `site-node-exporter` | `aws`, `gcp`, `oci` | 9100 | Prometheus `node-exporter` |
| `site-wireguard-exporter` | `aws`, `gcp`, `oci` | 9586 | Digest-pinned upstream `prometheus_wireguard_exporter` 3.6.6 |
| `site-crowdsec` | `aws` | 6060 | CrowdSec's built-in Prometheus endpoint |

Every target is labeled by `fabric`, `site`, `host`, `service`, and
`topology_role`. WireGuard peer series also expose `peer_site` and `peer_host`.
On vigilant and rama the WireGuard exporter also reports the direct tunnel to
home (`wg-home`). `WireGuard Tunnel Not Handshaking` fires when a peer's last
handshake has been older than 180 s for 2 minutes (healthy tunnels stay under
~135 s: 25 s keepalives, a re-handshake every 2 minutes). Home scrapes each
site host over that host's own tunnel from the router, so a dead home tunnel
stops the host's samples rather than aging them: `Site Exporter Down` covers
the three home tunnels, and the handshake alert covers link to vigilant and
link to rama.
See [Infrastructure Naming Ontology](naming.md) for the identity contract.

The exporters bind their site-fabric addresses rather than public interfaces.
`task configure:site-metrics` reconciles the fabric, exporters, firewall paths,
and central collector scrape configuration (`otel_config.yml.j2`).

**Detection Collections**:

- SSH brute force and sudo abuse
- HTTP CVE exploits
- Scanners and bad user agents
- HTTP flood attacks

**AppSec Rules**:

- CRS (Core Rule Set)
- CVE virtual patches
- WordPress-specific protections

## Rotating Proxy

SOCKS5 proxy for anonymized outbound traffic. HAProxy load balances across multiple WireProxy backends connected to ProtonVPN. Usage is opt-in—services must explicitly configure the proxy endpoint.

### Architecture

| Component | Purpose                           |
| --------- | --------------------------------- |
| HAProxy   | TCP load balancer (random)        |
| WireProxy | WireGuard to SOCKS5 bridge        |
| ProtonVPN | VPN provider (WireGuard protocol) |

```mermaid
graph LR
    subgraph Consumers
        QB[qBittorrent]
        SX[SearXNG]
        DP[Deskplane]
        PW[Prowlarr]
    end

    subgraph RotatingProxy["Rotating Proxy Pod"]
        HAP[HAProxy<br/>:1080]
        subgraph Pool["WireProxy Pool"]
            subgraph CA["Canada (:1081-1083, :1088-1090)"]
                WCA[Toronto 1-3<br/>Vancouver<br/>Montreal 1-2]
            end
            subgraph US["USA (:1084-1087)"]
                WUS[Seattle · Chicago<br/>NY 1-2]
            end
        end
    end

    subgraph ProtonVPN
        VPN1[CA Servers]
        VPN2[US Servers]
    end

    QB & SX & DP & PW -->|SOCKS5| HAP
    HAP -->|Random| Pool
    WCA -->|WireGuard| VPN1
    WUS -->|WireGuard| VPN2
```

### Endpoint

- SOCKS5: `proxy.home.shdr.ch:1080`

### Consumers

| Service     | Purpose                       |
| ----------- | ----------------------------- |
| qBittorrent | Torrent traffic anonymization |
| SearXNG     | Search query privacy          |
| Prowlarr    | Indexer access                |
| Deskplane   | Web-engine browser proxy `aether-rotating` (the only entry, so `proxy=auto` uses it) |

## Physical Infrastructure

### Rack Switch

**Device Name**: QNAP QSW-M3216R-8S8T-US

**Specs**:

- 8x 10Gbps Ethernet ports
- 8x 10Gbps SFP+ ports

| Port | Type     | Device                                                | VLAN Untagged | VLAN Tagged      | Speed   |
| ---- | -------- | ----------------------------------------------------- | ------------- | ---------------- | ------- |
| 1    | Ethernet | Bell Gigahub                                          | 1             | -                | 10Gbps  |
| 2    | Ethernet | Access Point                                          | 2             | -                | 2.5Gbps |
| 3    | Ethernet | Niobe                                                 | 1             | 2, 3, 4, 5, 6, 7 | 2.5Gbps |
| 4    | Ethernet | UPS                                                   | 1             | -                | 100Mbps |
| 5    | Ethernet | Office Switch                                         | 1             | 3, 4, 5          | 2.5Gbps |
| 6    | Ethernet | JetKVM                                                | 1             | -                | 1Gbps   |
| 7    | Ethernet | MoCA Adapter (Uplink to unmanaged living room switch) | 5             | -                | 2.5Gbps |
| 9    | SFP+     | Oracle                                                | 1             | 2, 3, 4, 5, 6, 7 | 10Gbps  |
| 10   | SFP+     | Trinity                                               | 1             | 2, 3, 4, 5, 6, 7 | 10Gbps  |
| 11   | SFP+     | Smith                                                 | 1             | 2, 3, 4, 5, 6, 7 | 10Gbps  |
| 12   | SFP+     | Neo                                                   | 1             | 2, 3, 4, 5, 6, 7 | 10Gbps  |
| 13   | SFP+     | Pi Switch                                             | 1             | 3                | 1Gbps   |

- VLAN 1: Bell Gigahub LAN (192.168.2.0/24) - Direct access, bypasses VyOS firewall

#### Proxmox HA during rack switch restarts

Use `disarm-ha` for planned rack switch restarts. Protecting against unplanned
switch power loss requires a second independent network path, which is an open
hardware decision below. Do not handle a switch restart with node maintenance
mode or by stopping HA services.

**Observed case (2026-12-27, UTC):** `trinity` runs HA VMs 1006 (GitLab) and
1040 (home gateway). The timings below come from the `trinity` journal, as
recorded by the intent investigation. Its link to the rack switch was down for
about 45 s (09:53:27.9 to 09:54:12.97). The watchdog warning
`client watchdog is about to expire` appeared at 09:54:13. That is the warning
time, not the reset deadline. The deadline was about 09:54:23.8. `trinity`
refreshed its watchdog at 09:54:19, with about 4 to 5 s left. As upstream
behavior (`pve-ha-manager` `src/watchdog-mux.c`), the watchdog limit is 60 s
and the warning fires 10 s before expiry.

**Planned switch restart:**

1. Confirm five-host quorum and healthy Ceph storage.
2. Run `ha-manager crm-command disarm-ha freeze`.
3. Wait until `ha-manager status` shows fencing as disarmed and the watchdogs
   as released. Do not restart the switch while the state is disarming.
4. Restart the switch.
5. Confirm quorum, stable links and healthy Ceph.
6. Run `ha-manager crm-command arm-ha` and confirm that HA is armed.

VM network and storage stop during the restart. HA does not recover failures
while disarmed. No run of this procedure on this cluster is on record.

**Version requirement (upstream behavior, `pve-ha-manager` `debian/changelog`):**
`disarm-ha` and `arm-ha` exist from 5.1.3. Version 5.2.4 fixes disarm cases
that can hang, so all five hosts need 5.2.4 or later. The installed version is
not confirmed. Check it on all five hosts before using disarm, for example with
`dpkg -l pve-ha-manager`.

**Unplanned switch power loss (design gap):**

- A planned disarm step cannot protect against an unplanned switch cold boot.
- A longer Corosync (cluster messaging) timeout does not extend the 60 s
  watchdog.
- A second cable to the same switch is not protection.
- Protection needs a second switch and a second Corosync link on all five
  hosts, including a new wired port for `niobe`. As upstream behavior,
  Corosync 3.1.9 rejects a multi-link configuration unless every node has an
  address on each link.
- The owner has not decided to buy this hardware. This is an open hardware
  decision, not an existing or planned setup. Protection is not proven because
  nothing has tested a second link.

### Pi Switch

**Device Name**: Netgear GS308EPP

**Management**:

- IP: `192.168.2.224`
- Domain: `pi-switch.home.shdr.ch`
- Management VLAN: 1
- Rack switch uplink: port 13

| Port | Type     | Device         | VLAN Untagged | VLAN Tagged | Speed |
| ---- | -------- | -------------- | ------------- | ----------- | ----- |
| 1    | Ethernet | Rack Switch    | 1             | 3           | 1Gbps |
| 2    | Ethernet | ARM worker     | 3             | -           | 1Gbps |
| 3    | Ethernet | ARM worker     | 3             | -           | 1Gbps |
| 4    | Ethernet | ARM worker     | 3             | -           | 1Gbps |
| 5    | Ethernet | ARM worker     | 3             | -           | 1Gbps |
| 6    | Ethernet | Unassigned     | 1             | -           | 1Gbps |
| 7    | Ethernet | Unassigned     | 1             | -           | 1Gbps |
| 8    | Ethernet | Unassigned     | 1             | -           | 1Gbps |

Static VLAN/PVID configuration:

| Port | Mode   | PVID | VLAN 1 | VLAN 3 |
| ---- | ------ | ---- | ------ | ------ |
| 1    | Trunk  | 1    | U      | T      |
| 2    | Access | 3    | -      | U      |
| 3    | Access | 3    | -      | U      |
| 4    | Access | 3    | -      | U      |
| 5    | Access | 3    | -      | U      |
| 6    | Access | 1    | U      | -      |
| 7    | Access | 1    | U      | -      |
| 8    | Access | 1    | U      | -      |

ARM worker IP/MAC mapping observed from the rack:

| Node           | IP        | MAC               |
| -------------- | --------- | ----------------- |
| `tank`         | 10.0.3.23 | D8:3A:DD:EE:47:E6 |
| `dozer`        | 10.0.3.24 | 2C:CF:67:02:B6:2C |
| `mouse`        | 10.0.3.25 | 2C:CF:67:AC:E1:EF |
| `sparks`       | 10.0.3.26 | 2C:CF:67:78:73:CE |

### Office Switch

**Device Name**: Nicgiga 8-Port 2.5Gbps Switch 10Gbps SFP Uplink

**Specs**:

- 1x 10Gbps SFP+ port
- 8x 2.5Gbps Ethernet ports

| Port | Type     | Device             | VLAN Untagged | VLAN Tagged | Speed   |
| ---- | -------- | ------------------ | ------------- | ----------- | ------- |
| 1    | Ethernet | Google TV Streamer | 5             | -           | 1Gbps   |
| 2    | Ethernet | Mac Mini     | 4             | -           | 1Gbps   |
| 3    | Ethernet | Laptop Dock        | 4             | -           | 2.5Gbps |
| 5    | Ethernet | Unassigned         | 3             | -           | 1Gbps   |
| 6    | Ethernet | Unassigned         | 3             | -           | 1Gbps   |
| 7    | Ethernet | Unassigned         | 3             | -           | 1Gbps   |
| 8    | Ethernet | Unassigned         | 3             | -           | 1Gbps   |
| 9    | SFP+     | Rack Switch        | 1             | 3, 4, 5     | 10Gbps  |

Static VLAN/PVID configuration:

| Port | Mode   | PVID | VLAN 1 | VLAN 3 | VLAN 4 | VLAN 5 |
| ---- | ------ | ---- | ------ | ------ | ------ | ------ |
| 1    | Access | 5    | -      | -      | -      | U      |
| 2    | Access | 4    | -      | -      | U      | -      |
| 3    | Access | 4    | -      | -      | U      | -      |
| 4    | Access | 4    | -      | -      | U      | -      |
| 5    | Access | 3    | -      | U      | -      | -      |
| 6    | Access | 3    | -      | U      | -      | -      |
| 7    | Access | 3    | -      | U      | -      | -      |
| 8    | Access | 3    | -      | U      | -      | -      |
| 9    | Trunk  | 1    | U      | T      | T      | T      |

Legend: `U` = untagged member, `T` = tagged member. Ports 5-8 remain available as untagged VLAN 3 access ports; the SFP+ uplink to the rack carries VLAN 3 tagged.

### Access Point

**Device Name**: Ubiquiti Unifi U7 Pro

**Specs**:

- 2.5Gbps PoE+

| SSID                 | VLAN | Bands   |
| -------------------- | ---- | ------- |
| Ruby Nexus           | 4    | 5 + 6   |
| Sienna Helix         | 5    | 5       |
| Indigo Tide          | 6    | 5       |
| Indigo Tide - 2.4Ghz | 6    | 2.4     |
| Moss Cove            | 7    | 5       |
| Silver Plain         | 6    | 2.4     |

`Silver Plain` is the Canon TS3420 compatibility WLAN: WPA2-only, PMF disabled,
and wireless client isolation disabled. Verified live on 2026-11-07; the
printer associated successfully before the WLAN was renamed from `Canon Setup`.

Radio tuning (applied live in the controller 2026-08-13; UniFi WLAN/radio
config is controller-owned — MongoDB on `home-gateway-stack` — not IaC):

- 2.4 GHz: TX power **medium** (radio override, was auto/max 23 dBm),
  min data rate **6 Mbps** on `Indigo Tide - 2.4Ghz`. Rationale: 2.4 band ran
  ~75% airtime, mostly neighbor noise; 4 VAPs beaconing at 1 Mbps were cut to 1.
- 5 GHz / 6 GHz: auto power, 80 / 160 MHz, channels auto (Radio AI nightly).
- Multicast enhancement enabled on `Sienna Helix` (Chromecast/TV streams).
- Config snapshot before these changes: `~/.aether-toolbox/unifi-backup/`.
