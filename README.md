# Aether

Declarative infrastructure as code for a multi-site private cloud spanning a
9-node home rack (Proxmox VE and bare-metal ARM Talos Kubernetes), AWS, Google
Cloud, Oracle Cloud, Cloudflare, and Tailscale.

Built around a four-site WireGuard fabric behind an AWS Lightsail DMZ and
7-VLAN VyOS firewall, a single cryptographic root of trust with zero static
credentials in daily workflows, 96 GB of dedicated inference VRAM, cross-site
failover, and single-store four-signal ClickHouse observability.

**What it powers:**

- **Developer cloud & PaaS:** Self-hosted Git and CI/CD, multiplayer IaC
  (`yuba`), isolated virtual Kubernetes clusters, remote dev workspaces, Nix
  binary caches and on-demand remote builds, static/preview hosting with
  WasmCloud functions (`Pop`), product analytics and session replay
  (`Turmeric`), browser-accessible Linux desktops and web scraping
  (`Deskplane`), code search (`Sourcegull`), managed PostgreSQL, and S3 object
  storage.
- **Private AI & agent execution:** Local LLM, speech, and diffusion image
  generation, unified model (`LiteLLM` + quota-aware `Moira`) and MCP/skills
  (`Meridian`) gateways, unified search/agent RAG (`Delphi`), coding-agent
  session capture (`Seshi`), autonomous software-factory workflows (`Cicada`),
  multi-tenant agents in Kata microVMs and WebAssembly sandboxes (`Daimyo` +
  `Molecule`), and durable workflow orchestration.
- **Self-hosted SecOps & SRE:** Four-signal ClickHouse observability (metrics,
  logs, traces, and fleet-wide continuous eBPF CPU profiles), mirrored network
  IDS and flow analytics, active attack-surface scanning, eBPF runtime
  auditing, multi-cloud control-plane audit ingestion, and automated read-only
  incident triage (`Inquest`).
- **Home, streaming & personal cloud:** Local smart-home automation,
  GPU-accelerated media and game streaming, dedicated game servers, photos,
  documents, knowledge management, password vaulting, and federated encrypted
  messaging.

[Architecture](#architecture) · [Hardware & Topology](#hardware--topology) ·
[Highlights](#highlights) ·
[Failure Domains & Known Limits](#failure-domains--known-limits) ·
[Operator Quickstart](#operator-quickstart) ·
[Repository Layout](#repository-layout) · [Documentation](#documentation)

<p align="center">
  <img src="docs/rack.jpg" alt="Aether home server rack" width="380"><br>
  <sub>Home rack — 5 x86 Proxmox hosts, 4 bare-metal ARM Talos workers, 10 GbE core, RTX Pro 6000 (96 GB) + GTX 1660 Super (6 GB), and UPS.</sub>
</p>

> **Public mirror note:** The canonical repository lives on private self-hosted
> GitLab. Every push to `main` runs [`scripts/public-export.sh`](scripts/public-export.sh)
> in GitLab CI to strip encrypted secrets, static SSH keys, and internal
> operational logs, enforce a content deny-list and `gitleaks`, and publish a
> clean squashed snapshot to GitHub.

---

## Architecture

Aether links four sites (`home`, `aws`, `gcp`, `oci`) over a routed WireGuard
fabric governed by a formal identity ontology (`fabric → site → host → service`)
that decouples stable naming from routing topology. Public traffic enters
through Cloudflare into a hardened **AWS Lightsail DMZ** (`aws/link`, Caddy +
CrowdSec) so home WAN never accepts unsolicited inbound connections; roaming
access rides a dual-node Tailscale gateway; internal workloads sit behind a
**7-VLAN VyOS stateful zone firewall**, a cross-site 3-node Technitium anycast
DNS cluster, and Cilium Gateway API.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/architecture-dark.png">
    <img src="docs/diagrams/architecture.png" alt="Aether multi-site topology across Cloudflare, the AWS DMZ, GCP, Oracle Cloud, and the nine-node home rack behind a 7-VLAN VyOS firewall" width="900">
  </picture>
</p>

## Hardware & Topology

Nine physical machines form the home site: five x86 Proxmox VE cluster hosts
and four bare-metal ARM Raspberry Pi nodes running Talos Linux directly on
hardware.

| Host | Platform | Role | CPU / SoC | Cores / Threads | RAM | Storage | GPU | Link |
| --- | --- | --- | --- | ---: | ---: | --- | --- | --- |
| `neo` | Proxmox VE | GPU compute & K8s CP | Ryzen 9 9950X | 16 / 32 | 128 GB | 10 TB NVMe | RTX Pro 6000 Blackwell (96 GB) | 10 GbE |
| `smith` | Proxmox VE | Bulk storage & GPU worker | Ryzen 7 3700X | 8 / 16 | 128 GB | 8 TB NVMe · 56 TB HDD | GTX 1660 Super (6 GB) | 10 GbE |
| `trinity` | Proxmox VE | General compute & K8s CP | Core i9-13900H | 14 / 20 | 64 GB | 9 TB NVMe | — | 10 GbE |
| `niobe` | Proxmox VE | Compute, telemetry & K8s CP | Ryzen 9 6900HX | 8 / 16 | 64 GB | 512 GB NVMe | — | 2.5 GbE |
| `oracle` | Proxmox VE | Core infra, firewall & edge | Core i5-12600H | 12 / 16 | 16 GB | 1 TB NVMe | — | 10 GbE |
| `dozer`, `tank` | Talos Linux | Bare-metal ARM workers | 2× Raspberry Pi 5 | 8 / 8 | 8 GB | 2× 256 GB microSD | — | 1 GbE |
| `mouse` | Talos Linux | Bare-metal ARM worker | Raspberry Pi 4 | 4 / 4 | 4 GB | 256 GB microSD | — | 1 GbE |
| `sparks` | Talos Linux | Bare-metal ARM worker | Raspberry Pi CM4 | 4 / 4 | 4 GB | 32 GB microSD | — | 1 GbE |
| **Home rack total** | **9 physical nodes** | **5 x86 + 4 ARM** | | **74 / 116** | **416 GB** | **28.5 TB NVMe · 56 TB HDD · 800 GB microSD** | **2 GPUs (96 GB + 6 GB VRAM)** | **10 GbE core** |

Three offsite cloud nodes (`aws/link`, `gcp/vigilant`, `oci/rama`) add 6 vCPUs
and 14 GB RAM across the WireGuard fabric. A fourth, `oci/morpheus` (1 OCPU /
4 GB ARM), sits deliberately off the fabric as Metatron's stateless outside-in
scan vantage: isolated VCN, zero inbound rules, and no SSH, WireGuard, or home
credentials.

**Kubernetes topology (`aether-k8s`):** Kubernetes `v1.36.5` on immutable Talos
Linux `v1.14.2` across 8 nodes — three x86 control-plane VMs (`talos-trinity`,
`talos-neo`, `talos-niobe`), one x86 worker VM (`talos-smith`), and the four
bare-metal ARM workers, with Cilium `1.20.2` and Istio Ambient `1.30.5`. Both
GPUs are passed through via PCIe to `talos-neo` and `talos-smith`. API access
uses Talos's native VIP (`10.0.3.20`); ingress uses a Cilium L2 LoadBalancer
VIP (`10.0.3.19`).

Full hardware notes live in [Hosts](docs/hosts.md); every guest's placement,
sizing, and port map is declared in [`config/vm.yml`](config/vm.yml).

## Highlights

### 1. Networking, DMZ & Access Planes

Public ingress, inter-site transit, roaming access, and local VLANs are
separated into four explicit planes so the residential WAN never accepts
unsolicited inbound traffic and no single tunnel failure disrupts local
operations.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/access-planes-dark.png">
    <img src="docs/diagrams/access-planes.png" alt="Access planes, double-walled perimeter tunnels, and 7-VLAN trust zones across AWS DMZ, Guest and Admin Tailscale Gateways, WireGuard fabric, VyOS firewall, and Bell Gigahub VLAN 1 through VLAN 7" width="900">
  </picture>
</p>

- **Hardened AWS Lightsail DMZ & flattened WireGuard fabric:** External
  traffic enters through Cloudflare (Strict TLS + OpenTofu-managed
  **Authenticated Origin Pulls mTLS**, keeping `tv` and `nextcloud` direct)
  into `aws/link` (Caddy with `trusted_proxies_strict`, CrowdSec AppSec WAF,
  HTTP 403 on direct IP access, and forced-command 5-minute home-WAN allowlist
  sync), then traverses WireGuard to a dedicated TLS `:9444` public listener on
  the home gateway that explicitly 404s internal hostnames. `gcp/vigilant` and
  `oci/rama` connect to home over **direct WireGuard tunnels** (`aws/link`
  carries only its own traffic), and public SSH is closed on both `link` and
  `rama` (managed strictly over WireGuard).
- **Dual-node Tailscale (`Admin Tailscale Gateway` & `Guest Tailscale Gateway`):**
  `aether-admin-gateway` runs as a **subnet router** advertising `10.0.0.0/8`
  and `192.168.0.0/16` with `nftables` `table inet tsflow` pre-SNAT flow
  logging, while `aether-home-gateway` runs as a **proxy-only** gateway
  (`--netfilter-mode=off`, no subnet routes) exposing only ACL-allowlisted
  endpoints on `:443`, `:53`, and `:2222` with split DNS that never leaks
  internal LAN IPs.
- **7-VLAN VyOS firewall & zero-SSH drift checks:** Virtualized VyOS on
  `oracle` terminates 3 Gbps symmetrical fiber PPPoE over the **Bell Gigahub
  (`VLAN 1`, `192.168.2.0/24`)** management underlay and enforces directional
  stateful zone policies across `TRUSTED` (`VLAN 2` Infra, `VLAN 4` Personal),
  `SERVICES` (`VLAN 3`), `MEDIA` (`VLAN 5`), `UNTRUSTED` (`VLAN 6` IoT with
  isolated `:10443` HTTPS, `VLAN 7` Guest, plus an opt-in multi-tunnel
  WireProxy/HAProxy SOCKS5 pool), and `CLOUD` WireGuard zones. Hourly outbound
  router config snapshots land in ClickHouse so nightly Kestra drift checks
  diff live vs. declared intent without SSH access to the router.
- **Three-layer cross-site anycast DNS (`10.53.0.1`):** A three-node
  **Technitium DNS** cluster (`ns2` primary on `trinity`, `ns1` on `oracle`,
  `ns3` offsite on `oci/rama`, synced via TSIG AXFR/IXFR) fails over across
  three layers: home VRRP (`keepalived` live `dig` checks, 3–6 s) → VyOS FRR
  route promotion (metric-10 home route withdrawn in favor of the distance-20
  `wg12` route over the direct tunnel to `oci/rama`, verified live during the 2026-08-09 home-pair
  outage) → local health gate on `rama`.

**VyOS 7-VLAN stateful zone policy** *(initiator → destination, sorted most dangerous to most trusted; `·` = `DROP`, `↩` = `ESTABLISHED/RELATED` return only)*:

| Source Zone · VLAN | Subnet | WAN | VLAN 7 Guest | VLAN 6 IoT | VLAN 5 Media | VLAN 3 Services | VLAN 2 Infra | VLAN 4 Personal | VLAN 1 Gigahub | VyOS Router |
| --- | --- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **UNTRUSTED** · VLAN 7 Guest | `10.0.7.0/24` | Allow | Self | · | · | · | · | · | · | DNS · DHCP |
| **UNTRUSTED** · VLAN 6 IoT | `10.0.6.0/24` | Allow | · | Self | · | `↩` | `:10443` / `↩` | `↩` | · | DNS · DHCP |
| **MEDIA** · VLAN 5 Media | `10.0.5.0/24` | Allow | · | · | Self | Media | `↩` | `↩` | · | DNS · mDNS |
| **SERVICES** · VLAN 3 Services | `10.0.3.0/24` | Allow | · | Auto | Serve | Self | DNS · NFS · OTel | · | CA · Ceph · UPS · DNS | DNS · DHCP |
| **CLOUD** · WireGuard (`aws`/`gcp`/`oci`) | `wg10`–`wg12` | — | · | · | `↩` DNS | · | Scoped | · | DNS (`ns1`/`ns2`) | WG · DNS |
| **TRUSTED** · VLAN 2 Infra, VLAN 4 Personal, Admin GW | `10.0.2/4.0/24` | Allow | Full | Full | Full | Full | Full | Full | Full | Full |

<sub><code>VLAN 1</code> (<code>192.168.2.0/24</code>) is the Bell Gigahub underlay and Proxmox management network: fully open to <code>TRUSTED</code>, scoped from <code>SERVICES</code> (step-ca, Ceph, UPS, DNS) and <code>CLOUD</code> (zone transfers to <code>ns1</code>/<code>ns2</code>).</sub>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/dns-failover-dark.png">
    <img src="docs/diagrams/dns-failover.png" alt="Three-layer cross-site anycast DNS failover from LAN clients through VyOS FRR to home VRRP Technitium nodes and Oracle Cloud" width="880">
  </picture>
</p>

See [Networking](docs/networking.md), [Naming Ontology](docs/naming.md),
[Cloudflare](docs/cloudflare.md), and [Tailscale](docs/tailscale.md).

### 2. Zero-Static-Secrets Trust Plane

One cryptographic root (`step-ca`) and one identity provider (`Keycloak`)
anchor human logins, host certificates, cloud IAM sessions, and Kubernetes
workload identities — eliminating standing static keys from daily workflows.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/trust-plane-dark.png">
    <img src="docs/diagrams/trust-plane.png" alt="Aether cryptographic trust plane chaining step-ca and Keycloak across human logins, machine X.509 certificates, Istio Ambient SPIFFE workloads, cloud IAM, and OpenBao" width="880">
  </picture>
</p>

- **One-shot keyless operator login:** `task login` runs a single Keycloak OIDC
  device-auth flow and mints short-lived credentials for AWS STS, Google WIF,
  Oracle Cloud UPST, OpenBao, Ceph RGW, and an SSH user certificate.
- **Machine identity, ambient mTLS & least-privilege auth:** Hosts hold
  auto-renewing `step-ca` X.509 certificates bound to **per-host OpenBao cert
  auth roles** (no wildcard secret paths), OpenBao KMS auto-unseal, and AWS IAM
  Roles Anywhere; **Keycloak** enforces explicit least-privilege client role
  scopes (`full_scope_allowed=false`) and audit events across all three realms.
  Inside `aether-k8s`, sidecarless **Istio Ambient** (`ztunnel`) issues SPIFFE
  identities with `istiod`'s built-in CA disabled and chained through
  `cert-manager` → `step-issuer` → `step-ca`. Anonymous OIDC discovery at
  `https://oidc.k8s.home.shdr.ch` lets pods authenticate natively to SeaweedFS
  STS and per-namespace OpenBao `kubernetes-aether` roles (wired to the Talos
  API VIP rather than a single node).
- **Keyless CI & layered SOPS encryption:** GitLab CI exchanges GitLab OIDC
  tokens for branch-pinned `step-ca` certificates and AWS IAM Roles Anywhere
  sessions to upload offsite git bundles without stored AWS keys. SOPS encrypts
  with **OpenBao Transit** as primary, **AWS KMS** as fallback, and an
  air-gapped Age break-glass bundle outside git.

See [Trust Model](docs/trust-model.md) and [Secrets](docs/secrets.md).

### 3. Self-Healing Heterogeneous Kubernetes Platform

One immutable Talos cluster spans amd64 VMs and bare-metal arm64 Raspberry Pis;
automated node fencing, manifest-aware mixed-arch scheduling, and contract-driven
admission rules keep cluster operations uniform without babysitting individual
nodes.

- **eBPF networking & automated node remediation:** **Cilium** replaces
  `kube-proxy`, talks to local Talos KubePrism (`127.0.0.1:7445`), announces L2
  LoadBalancer VIPs, and serves Gateway API ingress with L7 TLS SNI vCluster
  isolation. **Medik8s `NodeHealthCheck`** triggers automated `out-of-service`
  node remediation (bounded by `minHealthy` floors and storm cooldowns) so dead
  nodes release stuck RWO Ceph RBD volumes without manual intervention.
- **Three-stage mixed-arch scheduling:** `aether-k8s-arch-labeler` (a mutating
  webhook inspecting OCI image manifests for `linux/arm64` support), Kyverno
  scheduler-time `Pod/binding` guardrails protecting the 4 GB Pis, and an
  ARM-scoped Descheduler pack eligible lightweight pods onto ARM while leaving
  amd64 headroom for heavy workloads.
- **Contract-driven namespace governance (Kyverno `v1.20` pure CEL):** One
  registry ([`tofu/k8s-platform/namespace_contracts.tf`](tofu/k8s-platform/namespace_contracts.tf))
  drives Pod Security Standards, Istio Ambient membership, OpenBao roles,
  4-tier PriorityClasses with preemption ceilings, synthetic blackbox probes,
  and alert routing. All legacy `ClusterPolicy` rules are retired in favor of
  `policies.kyverno.io/v1` CEL policies enforcing an **image registry
  allow-list (`Deny`)**, per-namespace `HTTPRoute` hostname ownership,
  controller pod-security guards, `require-kata` on untrusted workloads, and
  `tier=unclassified` quarantine for out-of-band namespaces.
- **Shared mTLS event fabric & multi-runtime execution:** One `step-ca` mTLS
  **NATS JetStream** cluster (`aether-nats`) links `gitlab-stream` (Go Postgres
  `pgoutput` logical replication + Container Registry notifications), `Daimyo`,
  `Turmeric`, `Delphi`, and **wasmCloud** WebAssembly components — including
  event-driven **`aether-k8s-roller`** (replacing polling Keel with instant
  registry-push rollouts) and scheduled `aether-comfyui-reaper` (flushing idle
  GPU VRAM). Alongside containers, Kata microVMs, and wasmCloud, `aether-k8s`
  runs **vCluster** isolated virtual control planes, **CloudNativePG**
  PostgreSQL 17/18 clusters, **Goldilocks / VPA**, and a **4-node rootless mTLS
  BuildKit** StatefulSet feeding `privileged=false` GitLab CI runners.

See [PaaS](docs/paas.md) and [Namespace Strategy](docs/namespace-strategy.md).

### 4. Local AI, Multimodal GPU Serving & Agent Control Plane

Local LLM inference, image generation, speech, embeddings, tool routing, and
multi-tenant AI agents run on-premises behind explicit GPU, policy, and
identity boundaries — serving 96 GB of dedicated Blackwell VRAM alongside
dedicated model, MCP/skills, and agent control planes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/ai-platform-dark.png">
    <img src="docs/diagrams/ai-platform.png" alt="Aether AI platform linking Orion, OpenWebUI, and the Daimyo agent control plane through LiteLLM (model gateway) and Meridian (MCP and skills gateway) to the 96 GB RTX Pro 6000 running llama-swap and ComfyUI" width="900">
  </picture>
</p>

- **Multimodal GPU serving & image generation:** `talos-neo` passes through an
  **RTX Pro 6000 Blackwell (96 GB VRAM)** with 12 NVIDIA time slices and a
  dedicated 500 GB local NVMe PV for fast model loads; `talos-smith` passes
  through a **GTX 1660 Super (6 GB VRAM)** with 3 slices for media transcoding.
  **`llama-swap`** spawns `llama-server` (GGUF + MTP speculative decoding),
  `audio.cpp` (local Qwen3 STT/TTS), and `sd.cpp` on demand with TTL VRAM
  unloading while keeping core chat, embeddings, and reranker models resident.
  **ComfyUI** serves SDXL, Flux, ControlNet, and LoRA image generation (paired
  with the scheduled `wasmCloud` VRAM reaper to flush idle weights), while
  **DCGM Exporter** ships live GPU metrics into ClickHouse.
- **Separate model & MCP/skills gateways (`LiteLLM` + `Moira` & `Meridian`):**
  **LiteLLM** acts as the unified OpenAI-compatible **model gateway** routing
  across local `llama-swap` models and cloud APIs with virtual keys, spend
  budgets, and **Moira** for quota-aware routing decisions. **Meridian** is the
  dedicated **MCP `2026-07-28` and Agent Skills gateway** — exposing one
  per-caller endpoint over cluster apps, home automation, and in-house services
  while exchanging caller tokens via RFC 8693 (through Keycloak for
  OpenWebUI/human clients and through Daimyo per-org issuers for agents,
  signing nothing itself). Both gateways serve **OpenWebUI** (chat, JupyterLab,
  SearXNG) and **Orion** (the personal AI workspace at `home.shdr.ch` driven by
  Daimyo agents).
- **Multi-tenant AI agent control plane ([Daimyo](https://github.com/shedrachokonofua/daimyo)):**
  **[Daimyo](https://github.com/shedrachokonofua/daimyo)** is a self-hosted,
  multi-tenant Rust agent control plane running on `aether-k8s` (`daimyo-server`
  composing `api`, `engine`, `controller`, and `outbox` roles). Every `Org`,
  `Project`, `Agent`, `ConfigBundle`, `SandboxClass`, `Workflow`, `Schedule`,
  and Cedar `Policy` is declared as a Kubernetes CRD and compiled into
  immutable, content-fingerprinted revisions:
  - **Protocols, orchestration & durable state:** Serves **REST/SSE** (OpenAPI
    3.1, CloudEvents 1.0), stateless **MCP `2026-07-28`** (Tasks and
    Events/Webhooks), and **A2A `0.3.0`** over 2-instance CNPG PostgreSQL 17
    (per-org RLS + `pgvector`), 3-node NATS JetStream, and SeaweedFS S3.
    Orchestrates crash-recoverable tasks, Ceph-RBD-backed warm/S3-cold-resumed
    multi-turn sessions (`SandboxWarmPool`, rewind, fork, monthly budget checks,
    background jobs), multi-step workflows (CEL branching, human approval forms,
    timers, loops), cron schedules, and versioned per-org Markdown memory stores
    with nightly consolidation and `pgvector` + local Qwen3 reranked recall.
  - **Identity, Cedar authz & zero-key execution:** `daimyo-server`
    authenticates to OpenBao via projected Kubernetes JWT (no standing token),
    mints per-org ES256 workload tokens via OpenBao Transit (`daimyo-<org>`)
    with RFC 8693 token exchange, enforces non-overridable baseline + org
    **Cedar** policies, and writes per-org hash-chained audit logs. Each agent
    chooses its execution runtime — either a dedicated **Kata microVM** (Cloud
    Hypervisor tuned with 4 KiB guest page reporting dropping post-build RSS
    from `914 Mi` to `439 Mi`, static musl `/nix` backed by `ncps`/`Attic`, and
    `daimyo-sidecar` loopback proxy across ports `15000–15009` keeping raw keys
    out of the agent and parking `ask`-gated calls for human approval) or the
    high-density **[Molecule](https://github.com/shedrachokonofua/molecule)
    WebAssembly pool** (`daimyo-molecule`, fresh Wasmtime instances per run at
    ~0.39 MiB idle inside a `kata`-isolated runner) — behind synchronized
    default-deny Cilium L7 DNS and `:443` `toFQDNs` allowlists.

- **Agent-native internal platform & tools:** Every layer of the in-house
  software stack is also exposed to agents over Meridian MCP and OIDC:
  **Delphi** (single-binary Go + CNPG PostgreSQL 18 `pgvector`/`pg_textsearch`
  unified search, agent RAG, associative graph, and recommendations),
  **Deskplane** (Kubernetes-native browser-accessible Linux desktop sessions
  and self-hosted web scraping/data platform), **Cicada** (autonomous
  software-factory work reconciler and ledger), **Seshi** (coding-agent session
  capture, redaction, and search), **Pop** (static/preview site hosting serving
  `shdr.ch` with wildcard CI/LAN routing, WasmCloud serverless functions, forms,
  document DB, Barnacle visual feedback, Turmeric edge analytics, and browser
  OTLP relay),
  **Turmeric** (multi-tenant product analytics, encrypted session replay, and
  AI frontend debugging on ClickHouse + NATS JetStream), plus knowledge and
  utility services (**Pharos**, **Sourcegull**, **Acta**, **Mnemo**, and
  **Siren**/**Lute**).

See [AI/ML](docs/ai-ml.md), [Daimyo](docs/daimyo.md), and [Orion](docs/orion.md).

### 5. Failure-Domain Storage & 3-2-1 Backups

Storage placement isolates control-plane boot and alerting from shared-storage
maintenance, and backup jobs are engineered not to starve `etcd` or telemetry
writes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/storage-backups-dark.png">
    <img src="docs/diagrams/storage-backups.png" alt="Tiered storage across node-local NVMe, 3x Ceph NVMe, and ZFS/SeaweedFS feeding local PBS/dumps and offsite Restic backups to AWS Glacier Deep Archive" width="900">
  </picture>
</p>

- **Tiered placement:** Node-local NVMe (with QEMU `native` AIO on local Talos
  disks to avoid host kernel `io_uring` memory leaks) hosts control-plane VMs,
  Talos roots/`etcd`, CI scratch, and GPU model weights. 3× replicated **Ceph
  NVMe** (6× 4 TB across `trinity`, `neo`, `smith` — 24 TB raw, ~8 TB usable)
  provides HA VM disks (RBD), Kubernetes PVCs, and CephFS. The **ZFS RAID10
  `hdd` pool** on `smith` (4× 14 TB HDD — 56 TB raw, 28 TB usable) holds a
  dataset per role: `hdd/data` (NFS/SMB, `talos-etcd` snapshots),
  `hdd/seaweedfs` (**SeaweedFS S3** with OIDC/STS, ARM-hosted `ncps` and
  `Attic` Nix caches, the `aether-db-dumps` bucket), `hdd/db-dumps` (daily
  mirror of that bucket, no snapshots), and `hdd/backups-vm` (the local
  **Proxmox Backup Server** datastore).
- **Battle-tested 3-2-1 backups:** Talos system disks exclude `vzdump`
  (`backup=0`, `freeze-fs-on-backup=0` — eliminating a 47-minute
  copy-before-write `etcd` stall) in favor of daily `talosctl etcd` snapshots;
  PBS uses Ceph-backed **backup fleecing** so heavy telemetry VMs do not lock
  during nightly runs. Preflighted **CSI RBD VolumeSnapshots** protect stateful
  PVCs alongside CNPG Barman WAL archiving. Daily **Restic + Backrest** syncs
  refresh AWS IAM Roles Anywhere sessions via `rclone` into versioned S3
  protected by **30-day S3 Object Lock (`GOVERNANCE`)** and permanent
  version-erasure deny (transitioning `data/` packs to **Glacier Deep Archive**
  after 1 day), paired with full-history git bundles pushed on every `main`
  commit.

See [Storage](docs/storage.md) and [Backups](docs/backups.md).

### 6. Single-Store Four-Signal ClickStack Observability

Metrics, logs, distributed traces, continuous eBPF CPU profiles, network
observations, and crash diagnostics all land in one **ClickHouse** store on
`monitoring-stack` (2 TiB XFS telemetry disk) fed by a central **OpenTelemetry
Collector** — retiring Prometheus, Loki, and Tempo.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/observability-dark.png">
    <img src="docs/diagrams/observability.png" alt="ClickStack telemetry pipeline from hosts, Kubernetes, IDS, and cloud sites through OTel Collector into ClickHouse, Grafana, HyperDX, and Inquest v2 autonomous triage" width="900">
  </picture>
</p>

- **Fleet-wide four-signal capture:** Continuous **eBPF CPU profiling** streams
  from all 8 Talos nodes (including Kata hypervisor scope), all 5 Proxmox
  hypervisors (covering shared-kernel LXCs once with zero double-sampling),
  NixOS KVM VMs, Fedora GitLab, and OCI ARM64 `rama` over WireGuard mTLS
  (`:14319`) into `otel_private.otel_profiles` (isolated from Viewer RBAC via
  viewer-readable `otel.profile_coverage_census_minute`). **OBI v1.0.1** eBPF
  auto-instrumentation and the **OpenTelemetry Operator** cover opaque and
  third-party Kubernetes workloads alongside native SDKs (including shared
  `rust-otel-kit` across Rust services) and **Caddy edge tracing** on both
  `home-gateway-stack` and `aws/link` (lightweight core `otelcol` over TLS 1.3
  mTLS `:14321`), with central OTTL secret redaction before ClickHouse ingest.
- **Query, tenancy & automated triage:** Kubernetes **Grafana** evaluates SQL
  dashboards and contract-routed alerts against the single `clickhouse`
  datasource with fail-closed tenant row-level security; **HyperDX** provides
  admin log and trace exploration over the same tables. **Fleet** (osquery)
  handles live VM introspection, **Hubble** (`aether.k8s_flows`) and
  **Tailscale** network flow logs land in ClickHouse for pod and tailnet
  attribution, external **Uptime Kuma** on GCP monitors public endpoints and
  the WireGuard dead-man heartbeat, and firing alerts fan out through
  **Inquest v2** (replacing retired HolmesGPT with an autonomous **Daimyo** +
  **Meridian** + **Cicada** + **Orion** read-only triage pipeline) before human
  action.
- **Agent-free host & kernel crash capture:** Proxmox hypervisors ship journals
  pull-based over **ghostunnel** mTLS (dedicated `pki-journal-client` OpenBao
  intermediate), every Talos node streams off-node `kmsg` over TCP, and
  `talos-neo` captures QEMU `serial0` kernel panics into the Proxmox host
  journal so crashes survive node reboots.

See [Monitoring](docs/monitoring.md) and
[Observability Inventory](docs/observability-inventory.md).

### 7. Security Operations: Detection, Posture & Automated Response

Security controls span edge, network, host, cluster, and cloud control planes,
with every new page-class rule promoted through a 14-day digest soak and all
suppressions versioned in SQL rather than live UI mutes.

- **Metatron security control plane:** A self-built Rust service
  (`metatron-server` + `metatron-edge`, deployed from its own OCI Helm chart via
  [`tofu/k8s-apps/metatron.tf`](tofu/k8s-apps/metatron.tf)) that
  turns the telemetry below into decisions:
  - **Detection:** correlated NDR alerts over Zeek/Suricata, Certificate
    Transparency and SBOM monitoring, and self-hosted Interactsh out-of-band
    detection.
  - **Posture & prioritization:** an attack-path graph with ranked chokepoint
    fixes, agentless patch and CVE triage prioritized by CISA KEV and EPSS, and
    post-quantum crypto posture (CBOM) from wire telemetry and active probes.
  - **Validation:** purple-team drills and a pre-change dry-run simulator
    checked against declared invariants; scanning runs from dedicated LAN and
    OCI WAN vantage hosts under per-host write locks.
  - **Autonomous pentesting:** nightly scoped, non-destructive engagements run
    by CaMeL dual-LLM Daimyo agents inside a Kali sandbox class and scoped
    **Deskplane** browser sandboxes (sandbox network policies, Cedar policy),
    with traffic captured by Metatron's L7 recording proxy. Findings count only
    after deterministic non-LLM proof oracles (differential, out-of-band,
    timing, CORS, redirect) replay and confirm them; a Kali-based
    assumed-breach probe runs inside the cluster.
  - **Response:** Daimyo agent swarms draft remediations as merge requests
    behind human approval.
- **Edge WAF, dual-sensor IDS & deception:** **CrowdSec** and Cloudflare
  Authenticated Origin Pulls mTLS protect the AWS Lightsail DMZ, while
  `ids-stack` runs **Suricata 8**, a LAN-bound **`sshesame` SSH honeypot
  canary**, and **dual Zeek 7.2 sensors** (one on the virtual bridge and a
  second on the physical rack-switch mirror of the fiber uplink via a dedicated
  X710 `vmbr_span` port), streaming alerts and typed flow, DNS, and TLS
  metadata into ClickHouse alongside **`certspotter`** Certificate Transparency
  monitoring and `nix-builder` **SBOM (`sbomnix`)** publishing.
- **Host & cluster runtime visibility:** ClickHouse materialized views detect
  new-source SSH logins and unexpected `sudo` directly from shipped host
  journals (90-day baseline); inside `aether-k8s`, **Tetragon** captures eBPF
  runtime events, **Trivy Operator** tracks vulnerability, config, and RBAC
  posture, and **Kyverno** enforces admission and namespace contracts.
- **Active surface scanning & multi-cloud audit:** A dedicated NixOS **estate
  scanner** runs scheduled **Naabu**, **Nmap**, **httpx**, and **Nuclei** scans
  against declared inventory into ClickHouse, paired with keyless multi-cloud
  control-plane, **Cloudflare WAF**, and **Tailscale** config-audit and flow-log
  ingestion (`vigil`) across AWS, GCP, OCI, Tailscale, and Cloudflare.

### 8. Multiplayer Declarative IaC (`yuba`) & Leak-Guarded Delivery

One Nix flake pins the entire operator toolchain and every infrastructure layer
is owned by the tool that fits it best, so operators, multiple machines, CI,
and agents can plan and converge hypervisors, cloud edges, NixOS guests, and
Kubernetes workloads safely without racing or snowflaking hosts.

- **5-stack OpenTofu DAG coordinated by `yuba`:** Infrastructure is split into
  five independent OpenTofu root stacks declared in [`yuba.yml`](yuba.yml)
  (`identity` → `core` → `k8s-platform` → `k8s-apps` / `kestra-flows`),
  coordinated by **`yuba`** with an S3 CAS ledger, WIP leases, drift/ancestry
  checks, and server-side remote execution on `management-stack` over `step-ca`
  SSH certificates with zero standing credentials (`core` stays pinned local to
  protect `management-stack` from modifying itself).
- **NixOS & Ansible host convergence:** **NixOS** (`26.11`) declaratively
  builds eighteen configurations (`home-gateway-stack`, `monitoring-stack`,
  `management-stack`, `keycloak`, `openbao`, `step-ca`, `adguard`,
  `adguard-secondary`, `bastion`, `ids-stack`, `seaweedfs`, `estate-scanner`,
  `metatron-vantage`, `morpheus`, `notifications-stack`, `network-file-server`,
  `iot-management-stack`, and an on-demand `nix-builder` VM that powers down
  when idle) accelerated by in-cluster `ncps` and `Attic` caches. **Ansible**
  converges hypervisors, VyOS, cloud edges, and remaining guests through scoped
  per-subsystem targets (deliberately no `configure:all`).
- **Automated CI/CD, Renovate & public mirror:** GitLab CI runs automatic
  `yuba apply --changed --skip-local --defer-wip` with a manual-deploy MR gate
  for `core`/Nix/Dockerfiles, builds container images across the **4-node
  rootless mTLS BuildKit** cluster, and runs a self-hosted **Renovate** CronJob
  across all `so/*` repos (with dual-arch `.terraform.lock.hcl` auto-locking
  and CI-gated non-major automerge on app repos while keeping `so/aether`
  manual). Every push to `main` also runs
  [`scripts/public-export.sh`](scripts/public-export.sh), publishing a
  deny-list and `gitleaks`-verified GitHub snapshot in parallel with offsite
  full-history git bundles.

See [Yuba](docs/yuba.md), [NixOS](docs/nixos.md), [Operations](docs/operations.md),
and [GitLab Kubernetes Runner](docs/gitlab-k8s-runner.md).

---

## Failure Domains & Known Limits

Two nodes (`oracle` and `aws/link`) are deliberate single points of failure;
every other host survives an outage with bounded degradation:

| Component Lost | What Degrades or Stops | What Survives & Measured Failover |
| --- | --- | --- |
| **`oracle`** *(SPOF)* | VyOS router (WAN/VLAN routing), home gateway (Caddy + Tailscale), Keycloak, `step-ca`, OpenBao, bastion, Suricata/Zeek IDS, `ns1` DNS | `etcd` (3/3 on `trinity`/`neo`/`niobe`), Ceph (3/3), `ns2` DNS on `trinity`, SOPS via AWS KMS fallback, existing 24 h machine certs until expiry |
| **`aws/link`** *(SPOF)* | Public `*.shdr.ch` DMZ ingress and public cloud OIDC JWKS checks (AWS STS / OCI UPST token renewal via `auth.shdr.ch`) | Local LAN/VLAN routing, split-horizon `auth.shdr.ch` (local SSO/OpenBao/SSH), home VRRP DNS (`ns1`/`ns2`), roaming Tailscale (independent of WG hub), `aether-k8s`, storage, local telemetry |
| **`smith`** | 56 TB ZFS HDD shares, SeaweedFS S3 (Nix caches, DB dump mirror), local PBS/Backrest, `talos-smith` (GTX 1660 Super) | Ceph (`min_size=2` on `trinity` + `neo`), `etcd` (3/3), 96 GB GPU inference (`talos-neo`), offsite AWS S3/Glacier backups |
| **`neo`** | 96 GB RTX Pro 6000 inference, `nix-builder`, `estate-scanner`, 1/3 `etcd` & Ceph | `aether-k8s` control plane (2/3 quorum), Ceph (`min_size=2`), networking, identity, telemetry |
| **`niobe`** | `monitoring-stack` (ClickHouse + OTel Collector), Home Assistant, notifications, 1/3 `etcd` | External GCP Uptime Kuma dead-man alert fires; `aether-k8s` (2/3 quorum), Ceph (3/3), routing, DNS, identity |
| **`trinity`** | Self-hosted GitLab, `ns2` VRRP master DNS, 1/3 `etcd` & Ceph | DNS fails over to `ns1` (`oracle`) in 3–6 s (and VyOS distance-20 failover to `oci/rama` if both home nodes drop); `aether-k8s` (2/3), Ceph (`min_size=2`), offsite S3 git bundles + GitHub mirror |

---

<details>
<summary><strong>Full Technology Stack</strong></summary>

| Layer | Components |
| --- | --- |
| **Virtualization & OS** | Proxmox VE, Talos Linux, NixOS (`26.11`), VyOS, Fedora |
| **Kubernetes Platform** | Kubernetes, Cilium (eBPF CNI, Gateway API, L2 VIP, KubePrism, Hubble flow export), Istio Ambient (SPIFFE mTLS), Kata Containers, vCluster, wasmCloud (`aether-k8s-roller`, `aether-comfyui-reaper`), shared mTLS `aether-nats` JetStream, `gitlab-stream` CDC, Medik8s `NodeHealthCheck`, CloudNativePG (PG 17/18), Ceph & NFS CSI (`VolumeSnapshot`), Kyverno `v1.20` (pure CEL `v1`), External Secrets, cert-manager (`step-issuer`, `istio-csr`), Goldilocks / VPA, rootless mTLS BuildKit, Headlamp, Hubble UI |
| **Network & Edge** | VyOS (7-VLAN zone firewall, FRR), AWS Lightsail DMZ, 4-site WireGuard fabric, Technitium DNS (3-node anycast HA), Caddy, WireProxy / HAProxy, Cloudflare, Tailscale, CrowdSec |
| **Storage & Backup** | Ceph (RBD, CephFS, RGW), ZFS RAID10, SeaweedFS S3 (STS/OIDC), `ncps` & `Attic` Nix caches, NFS, SMB, Proxmox Backup Server (Ceph fleecing), Restic, Backrest, AWS S3 (30d Object Lock `GOVERNANCE`) → Glacier Deep Archive |
| **Identity & Secrets** | `step-ca` (root CA, X.509, SSH CA), Keycloak (OIDC/MFA), AWS IAM Roles Anywhere, Google WIF, OCI UPST, OpenBao (Raft, Transit, KMS auto-unseal, K8s auth), SOPS, offline Age break-glass |
| **Observability** | ClickHouse (ClickStack `otel` + `otel_private` DBs, Hubble `k8s_flows`, Tailscale flows, Zeek/Suricata), OpenTelemetry Collector (`otel-central`, `otel-daemonset`, `otel-cluster`, edge `otelcol`), continuous eBPF CPU profiler (fleet-wide), OBI v1.0.1 eBPF auto-instrumentation, OpenTelemetry Operator, `rust-otel-kit`, Kubernetes Grafana (SQL + RLS), HyperDX, Fleet (osquery), Uptime Kuma, Inquest v2 (Daimyo + Meridian + Cicada + Orion triage), `ghostunnel` mTLS journal forwarder |
| **Security** | Metatron (100% Rust — attack-path graph, CBOM, autonomous pentesting, L7 recording proxy, NDR), Cloudflare AOP mTLS, CrowdSec, Suricata 8, dual-sensor Zeek 7.2, `sshesame` SSH canary, `certspotter` CT monitor, `sbomnix`, Tetragon, Trivy Operator, Kyverno `v1` CEL, Kata Containers, active estate scanner (Naabu, Nmap, httpx, Nuclei), `vigil` multi-cloud/WAF/Tailscale audit |
| **GPU, AI & Agents** | RTX Pro 6000 Blackwell (96 GB) & GTX 1660 Super (6 GB) PCIe passthrough + time-slicing, DCGM Exporter, `llama-swap` (`llama-server` + `audio.cpp` + `sd.cpp`), ComfyUI (SDXL/Flux/ControlNet/LoRAs), LiteLLM + Moira (quota-aware model gateway), Meridian (MCP & Agent Skills gateway, RFC 8693 token exchange), Delphi (Go + PG 18 search, agent RAG & recommendations), Deskplane (K8s Linux desktops & web data), Cicada (autonomous software-factory reconciler), Seshi (agent session capture & redaction), OpenWebUI, Orion, JupyterLab, SearXNG, [Daimyo](https://github.com/shedrachokonofua/daimyo) (CRD agent control plane, REST/MCP/A2A, Cedar, Kata & [Molecule](https://github.com/shedrachokonofua/molecule) Wasmtime runtimes, sidecar proxy, OpenBao Transit, CNPG `pgvector`, NATS JetStream) |
| **Self-Hosted Apps** | GitLab, Pop (static/preview PaaS + WasmCloud functions), Turmeric (product analytics & session replay), Sourcegull, Pharos, Acta, Mnemo, Siren/Lute, Matrix, Home Assistant (Z-Wave, Matter), Jellyfin, Sunshine, Nextcloud, Immich, Vaultwarden |
| **Cloud Providers** | AWS (DMZ gateway, S3/Glacier, KMS, SES, IAM Roles Anywhere, state backend, budgets), Google Cloud (uptime monitor, WIF, Maps API, budgets), Oracle Cloud (offsite DNS `rama`, UPST federation), Cloudflare (DNS, ACME, CDN), Tailscale (roaming mesh) |
| **IaC & Delivery** | `yuba` (multiplayer 5-stack OpenTofu DAG + S3 CAS ledger + remote `management-stack` runner), OpenTofu, Ansible, Nix flakes, NixOS (`quadlet-nix`, `disko`), Renovate (self-hosted), rootless mTLS BuildKit, `aether-k8s-roller` (wasmCloud), go-task, GitLab CI/CD |

</details>

---

## Operator Quickstart

[Nix](https://nixos.org/) is the sole host prerequisite — [`flake.nix`](flake.nix)
pins every CLI tool in the workspace:

```bash
nix develop                       # enter the pinned toolchain (direnv loads automatically)
task login                        # Keycloak device auth -> AWS, GCP, OCI, OpenBao, RGW, SSH cert
task login:status                 # verify cached short-lived credentials
yuba status                       # check 5-stack IaC state, WIP leases, and drift
yuba plan --fast k8s-platform     # run a remote OpenTofu plan on management-stack
kubectl config current-context    # expect: admin@aether-k8s (reset via: unset KUBECONFIG && task k8s:auth)
task --list-all                   # discover all supported compound workflows
```

Full operator workflows — OpenTofu state layout, scoped Ansible and NixOS
configuration targets, SOPS secret management, public mirror checks, and
blank-environment bootstrap — live in **[Operations](docs/operations.md)**.
Read **[`AGENTS.md`](AGENTS.md)** before mutating infrastructure for remote
state-lock rules, live-patching approval gates, and SSH agent socket setup.

## Repository Layout

| Path | What lives there |
| --- | --- |
| [`yuba.yml`](yuba.yml) | Multiplayer 5-stack OpenTofu DAG, remote runner, and safety gates |
| [`config/vm.yml`](config/vm.yml) | Shared VM, LXC, and Talos placement, sizing, and port facts |
| [`tofu/identity/`](tofu/identity) | `identity` stack: Keycloak realms/clients/scopes and shared OpenBao mounts/PKI |
| [`tofu/`](tofu) | `core` stack: Proxmox VMs/LXCs, Talos cluster, AWS/GCP/OCI/Cloudflare/Tailscale |
| [`tofu/k8s-platform/`](tofu/k8s-platform) | `k8s-platform` stack: Cilium, Istio, CNPG, Kyverno, OTel/OBI, Grafana, HyperDX, Kestra, namespaces |
| [`tofu/k8s-apps/`](tofu/k8s-apps) | `k8s-apps` stack: Kubernetes workloads, OCI app charts, app DB backups, SeaweedFS IAM |
| [`tofu/home/kestra-flows/`](tofu/home/kestra-flows) | `kestra-flows` stack: Aether-owned Kestra YAML flows |
| [`ansible/`](ansible) | Host, router, and service playbooks; inventory at [`inventory/hosts.yml`](ansible/inventory/hosts.yml) |
| [`nix/`](nix) | Declarative NixOS guest configs, reusable modules, and Proxmox base images |
| [`bootstrap/`](bootstrap) | Remote OpenTofu backend CloudFormation bootstrap stack |
| [`scripts/`](scripts) | Unified login, DNS reconciliation, router drift, backup, and public-export tooling |
| [`flake.nix`](flake.nix) | Pinned CLI dev shell and exposed `nixosConfigurations` |
| [`Taskfile.yml`](Taskfile.yml) | Supported compound workflows and environment setup |
| [`docs/`](docs) | Architecture, diagrams, and operations documentation |

## Documentation

Code is the source of truth; docs orient. Confirm operational details against
current IaC before acting.

### Infrastructure

| Doc | Scope |
| --- | --- |
| [Hosts](docs/hosts.md) | Physical hardware inventory and host roles |
| [Virtual Machines](docs/virtual-machines.md) | VM/LXC placement and declared capacity |
| [Networking](docs/networking.md) | VLANs, firewall zones, Technitium anycast DNS, gateways, and routing |
| [Naming Ontology](docs/naming.md) | Multi-site `fabric → site → host → service` identity model |
| [Storage](docs/storage.md) | Ceph, ZFS, SeaweedFS, NFS, SMB, and placement rules |
| [Backups](docs/backups.md) | PBS fleecing, database dumps, `etcd` snapshots, Restic/Backrest, and S3/Glacier |
| [PaaS](docs/paas.md) | Talos Kubernetes platform, upgrades, `aether-k8s-roller`, and resource sizing |
| [Namespace Strategy](docs/namespace-strategy.md) | Namespace ownership and Kyverno policy contracts |
| [NixOS](docs/nixos.md) | Declarative guests, on-demand remote builder, and `ncps`/`Attic` caches |
| [UPS](docs/ups.md) | Power monitoring and shutdown behavior |

### Operations & Workloads

| Doc | Scope |
| --- | --- |
| [Operations](docs/operations.md) | Operator runbook: OpenTofu, scoped Ansible/NixOS deploys, SOPS, and bootstrap |
| [Yuba](docs/yuba.md) | Multiplayer 5-stack IaC orchestration, WIP leases, drift/ancestry checks, and remote runner |
| [Monitoring](docs/monitoring.md) | Four-signal ClickStack (ClickHouse, OTel, eBPF profiling, OBI, Grafana SQL, HyperDX) and alert routing |
| [Observability Inventory](docs/observability-inventory.md) | Fleet-wide four-signal instrumentation catalog and coverage census |
| [AI/ML](docs/ai-ml.md) | GPU passthrough, `llama-swap`, ComfyUI, LiteLLM, Meridian, and local inference |
| [Daimyo](docs/daimyo.md) | Multi-tenant AI agent control plane: CRDs, REST/MCP/A2A, Cedar, Kata/Wasm runtimes, and L7 egress |
| [Orion](docs/orion.md) | Personal AI workspace powered by Daimyo, Meridian, and LiteLLM |
| [Communication](docs/communication.md) | Matrix, notification routing, and SES mail relay |
| [GitLab Kubernetes Runner](docs/gitlab-k8s-runner.md) | Runner architecture and local scratch storage |
| [Bastion](docs/bastion.md) | Administrative access path |

### Trust & External Cloud

| Doc | Scope |
| --- | --- |
| [Trust Model](docs/trust-model.md) | `step-ca`, Keycloak, IAM Roles Anywhere, and Istio Ambient SPIFFE mTLS |
| [Secrets](docs/secrets.md) | OpenBao Transit, AWS KMS fallback, offline Age recovery, and public mirror |
| [AWS](docs/aws.md) | Public DMZ gateway, IAM Roles Anywhere, offsite S3/Glacier, KMS, SES, and budgets |
| [Google Cloud](docs/google-cloud.md) | Uptime monitor, Workload Identity Federation, Maps API, and budgets |
| [Cloudflare](docs/cloudflare.md) | DNS zones, ACME validation, and edge routing |
| [Tailscale](docs/tailscale.md) | Roaming admin/shared mesh, split DNS, and ACLs |

[`docs/exploration/`](docs/exploration) holds historical design notes and
architecture explorations rather than guaranteed current state.
