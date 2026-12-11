# Daimyo (Multi-Tenant AI Agent Control Plane)

**[Daimyo](https://github.com/shedrachokonofua/daimyo)** is a self-hosted,
multi-tenant Rust control plane deployed on `aether-k8s` that orchestrates AI
agents across organizations over **REST/SSE** (OpenAPI 3.1, CloudEvents 1.0),
**MCP `2026-07-28`** (stateless Streamable HTTP with Tasks and
Events/Webhooks), and **A2A `0.3.0`**. Every tenant boundary, agent definition,
versioned skill bundle, sandbox profile, workflow, schedule, and authorization
rule is declared as a Kubernetes custom resource (`Org`, `Project`, `Agent`,
`ConfigBundle`, `SandboxClass`, `Workflow`, `Schedule`, `Policy`) and compiled
into immutable, content-fingerprinted revisions.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="diagrams/daimyo-isolation-dark.png">
    <img src="diagrams/daimyo-isolation.png" alt="Daimyo multi-tenant agent control plane and execution isolation across daimyo-server, OpenBao Transit, Postgres and NATS, Kata/Wasm runtime with daimyo-sidecar proxy, LiteLLM, Meridian MCP, and Cilium L7 DNS plus FQDN allowlists" width="900">
  </picture>
</p>

## Control Plane & Durable State (`daimyo-system`)

- **`daimyo-server`:** Two replicas behind a `PodDisruptionBudget`
  (`minAvailable: 1`) composing four roles (`api`, `engine`, `controller`,
  `outbox`) coordinated via PostgreSQL advisory locks. Schema migrations run in
  an atomic pre-upgrade Job before server pods roll.
- **Orchestration primitives:**
  - **Tasks:** Crash-recoverable, JSON Schema-validated runs with quotas,
    deadlines, cancellation, and S3 execution journals.
  - **Sessions:** Multi-turn conversations that stay warm while active and
    archive workspace checkpoints and transcripts to S3 when idle, supporting
    cold resume, `rewind`, `fork`, file I/O, and background jobs.
  - **Workflows & schedules:** Multi-step orchestration (agent calls, human
    approval forms, event waits, durable timers, CEL branches, `parallel`/`map`,
    loops, sub-workflows) and DST-safe IANA-timezone cron triggers.
  - **Memory & recall:** Per-org versioned Markdown memory stores with
    post-conversation observer notes, nightly consolidation dreams, and hybrid
    `pgvector` + local Qwen3 (`aether/qwen3-embedding:0.6b` and
    `aether/qwen3-reranker-4b`) recall.
- **PostgreSQL 17 (CloudNativePG):** Two instances on `ceph-rbd` (`50Gi`) with
  `primaryUpdateMethod: switchover`, continuous Barman WAL archiving to
  SeaweedFS S3, tuned TCP keepalives (drops dead leader-lock connections in
  ~90 s), `pgvector`, and row-level security separating `daimyo_api` and
  `daimyo_engine` roles per org.
- **NATS JetStream & SeaweedFS S3:** Connects over TLS 1.3 mTLS
  (`verify_and_map: true`, zero static credentials) to the shared 3-node
  `aether-nats` JetStream cluster in namespace `events`
  ([`tofu/home/kubernetes/events_nats.tf`](../tofu/home/kubernetes/events_nats.tf),
  `20Gi` Ceph RBD per replica across distinct x86 Proxmox hosts) using
  auto-rotated 24h `step-ca` client certificates (`DAIMYO`, `personal`,
  `seven30`, `qa`) for per-org `R=3` CloudEvents streams (`TASKS`/`AUDIT` 24h,
  `WORKFLOWS` 30d, `TRIGGERS` 7d work queue) and post-commit wake hints
  (avoiding PostgreSQL `NOTIFY` WAL lock serialization), paired with per-org
  SeaweedFS S3 buckets for zstd archives, artifacts, large `ConfigBundle`
  versions, and incremental session snapshots.

## Identity, Authorization & Audit

- **Keyless OpenBao auth & Transit signing:** `daimyo-server` authenticates to
  OpenBao through the cluster's `kubernetes-aether` auth backend using its
  projected ServiceAccount JWT (audience `https://bao.home.shdr.ch`) — no
  standing vault token lives in the cluster. Each org exposes its own OIDC
  issuer (`/orgs/{org}/.well-known/openid-configuration`, JWKS, and RFC 8693
  token exchange) backed by per-org OpenBao Transit ES256 keys
  (`transit/sign/daimyo-<org>`), and reads org-scoped grant secrets from
  OpenBao KV (`kv/data/orgs/*`).
- **Cedar authorization & hash-chained audit:** Every REST, MCP, A2A, and
  sandbox action is checked against a compiled Cedar schema, a non-overridable
  baseline policy, and org-scoped `Policy` CRs. State changes and authorization
  decisions append to a per-org hash-chained audit log (`daimyoctl audit verify`).

## Execution Runtimes & Zero-Key Brokering

Each `Agent` chooses its isolation runtime while sharing the same CRD surface,
tool policies, and audit trail:

- **Dedicated Kata microVMs (`kata-reclaim`):** Full-Linux harnesses
  (`claude-code`, `omp`, `strands`, `workflow-runner`, custom A2A images) and
  `SandboxClass` dev boxes run on amd64 Talos nodes under Cloud Hypervisor via
  [`tofu/home/kata/configuration-reclaim.toml`](../tofu/home/kata/configuration-reclaim.toml).
  Four overrides over stock Kata — `reclaim_guest_freed_memory = true`,
  `page_reporting.page_reporting_order=0` (4 KiB granularity; measured
  post-Cargo-build RSS dropped `914 Mi → 439 Mi` in 90 s with no slowdown),
  `virtio_fs_cache = "metadata"`, and `--allow-mmap` (for SQLite WAL) — prevent
  idle sandboxes from pinning host RAM. Every Kata task pod also mounts an
  always-on static musl Nix runtime (`/opt/daimyo/nix` + `10Gi` `/nix`
  `emptyDir` outside `/workspace`) pre-wired to in-cluster `ncps` and `Attic`
  binary caches. Pod sessions use thin-provisioned `ceph-rbd` workspace PVCs
  (`20Gi` default, 24h cold-detach grace before CSI `VolumeSnapshot` compaction
  with CoW clone for `fork`/`rewind`), and `personal/dev` sandboxes draw from a
  2-replica `SandboxWarmPool` (`dev-sandbox` in `personal-tasks`).
- **High-density WebAssembly pool ([Molecule](https://github.com/shedrachokonofua/molecule) / `daimyo-molecule`):**
  Lightweight agents run as fresh Wasmtime WebAssembly instances per
  run/command (~0.39 MiB idle, WASI preopen confinement, no raw sockets) across
  a 2-replica `daimyo-molecule` StatefulSet behind a `PodDisruptionBudget`
  (`minAvailable: 1`), each enclosed in a `kata-reclaim` microVM with a `20Gi`
  `ceph-rbd` persistent warm cache PVC, private `:9090/metrics` + OTLP traces,
  and a `CiliumNetworkPolicy` (`daimyo-molecule-network-policy`).
- **Zero-credential proxy (`daimyo-sidecar`):** Agents never receive raw model
  keys, Git tokens, MCP secrets, S3 credentials, or kubeconfigs. In Kata pods,
  `daimyo-sidecar` receives CAS-fenced grants over exec stdin and serves
  loopback proxies (`127.0.0.1:15000–15009`) for model budgets (via LiteLLM),
  scoped Git, Daimyo API JWTs, HTTP/MCP tools (including **Meridian**, which
  exchanges Daimyo task tokens via RFC 8693), S3 prefixes, and read-only
  Kubernetes — enforcing `allow`, `ask`, and `deny` policies and parking `ask`
  calls for up to one hour awaiting human approval.

## Default-Deny L7 Network Isolation

Each org runs its task pods and sandboxes in a dedicated `<org>-tasks`
namespace governed by a bidirectional default-deny `CiliumNetworkPolicy`:

- **Ingress:** Denied by default; only `daimyo-server` pods in `daimyo-system`
  may reach task pods on TCP `:8080`.
- **Egress:** Denied by default; pods may reach only declared internal services
  (LiteLLM `:4000`, Meridian `:8080`, SeaweedFS S3, cluster DNS) and explicitly
  allowlisted HTTPS `:443` destinations.
- **Synchronized DNS + FQDN enforcement:** Both the Cilium L7 DNS `matchName`
  allowlist and the TCP `:443` `toFQDNs` allowlist are generated from the exact
  same hostname list in [`tofu/home/kubernetes/daimyo.tf`](../tofu/home/kubernetes/daimyo.tf),
  so unapproved destinations fail immediately with a DNS refusal rather than
  hanging until a connect timeout.

## Authoritative IaC

| File | Responsibility |
| --- | --- |
| [`tofu/home/kubernetes/daimyo.tf`](../tofu/home/kubernetes/daimyo.tf) | Helm release, CRD ownership, SeaweedFS buckets, `daimyo-molecule` pool, and per-org default-deny `CiliumNetworkPolicy` rules |
| [`tofu/home/openbao_daimyo.tf`](../tofu/home/openbao_daimyo.tf) | OpenBao `transit` mount, per-org ES256 keys (`daimyo-<org>`), KV read policy, and `kubernetes-aether` auth role |
| [`tofu/home/kubernetes/runtime_classes.tf`](../tofu/home/kubernetes/runtime_classes.tf) | `kata` and `kata-reclaim` Kubernetes `RuntimeClass` definitions |
| [`tofu/home/kata/configuration-reclaim.toml`](../tofu/home/kata/configuration-reclaim.toml) | Cloud Hypervisor 4 KiB page-reporting and `virtio-fs` memory-reclaim configuration |
| [`tofu/home/kubernetes/namespace_contracts.tf`](../tofu/home/kubernetes/namespace_contracts.tf) | Governance contracts, Pod Security, and exposure labels for `daimyo-system`, org, and task namespaces |
