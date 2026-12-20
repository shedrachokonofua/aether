# Shared Aether NATS Event Fabric & `so/gitlab-jetstream` Rollout Plan

> **Status:** Phase 1 complete (2026-12-11) — `aether-nats`, Daimyo mTLS cutover, Technitium DNS (`nats.home.shdr.ch → 10.0.3.30`), and `so/gitlab-stream` sidecar on GitLab VM (`10.0.3.7`) all live; Phase 2 downstream consumers next
> **Companion OSS repo:** `so/gitlab-jetstream` (`DESIGN.md` owns the generic Go PG CDC + Registry → NATS JetStream CloudEvents 1.0 bridge)
> **Scope here:** Aether-specific infrastructure (`events` shared NATS JetStream cluster, GitLab VM `10.0.3.7` sidecar, Daimyo external-NATS cutover, and downstream Aether consumers)

---

## 1. Why a Shared Aether Event Bus

Today Aether runs three isolated app-private NATS subcharts (`daimyo-nats`, `turmeric-nats`, `wasmcloud-system`), while GitLab integrations rely on per-repo webhooks (`cicada.tf`), polling (`keel.tf` accounts for ~70% of GitLab's Rails requests), or have zero visibility into GitLab changes (`inquest`, ClickHouse, `metatron`).

Deploying one shared **`aether-nats`** JetStream cluster fed by **`so/gitlab-jetstream`** gives Aether a single durable nervous system (`gitlab.>`, and later `storage.>`, `deploy.>`, `cicada.>`, `inquest.>`, `metatron.>`) with zero point-to-point webhook glue.

```mermaid
flowchart LR
    subgraph GitLabVM["GitLab VM (10.0.3.7 — gitlab.pod)"]
        PG["GitLab CE 19.6.2\nPostgreSQL 17.12\nwal_level=logical\nmax_slot_wal_keep_size=2GB"]
        REG["Container Registry\nregistry['notifications']"]
        GS["gitlab-stream sidecar\n127.0.0.1:5432 + :9095"]
        PG --> GS
        REG --> GS
    end

    subgraph EventsNS["K8s namespace: events (aether-nats)"]
        NATS["3-node NATS JetStream (chart 2.15.0)\nnats.home.shdr.ch (Cilium LB 10.0.3.30:4222)\nstep-ca TLS + per-service NATS accounts/ACLs\nStream: GITLAB (gitlab.>, 30d / 4GiB)"]
    end

    subgraph Consumers["Aether Consumers"]
        CH["ClickHouse\naether.change_events\n+ Grafana annotations"]
        DM["Daimyo (Phase 3 cutover)\nnats.enabled=false\nStream Source: gitlab.so.>\n-> daimyo.personal.ext.gitlab.so.>"]
        INQ["Inquest\nMerge verify · issue.closed\nref.broken · @inquest"]
        CIC["Cicada\nMR review · mr.approved\nPin bumps · Auto-rebase"]
        SG["Sourcegull\ngit.push re-index"]
        MET["Metatron\nPAT new IP · job_token\nBranch/CI/auth audit"]
        TOP["Topaz & Flake Hunter\njob.failed · test.failed"]
        ORI["Orion Home\nStateful single-card timelines"]
    end

    GS -- "TLS + CloudEvents 1.0" --> NATS
    NATS --> CH & DM & CIC & SG & MET & TOP & ORI
    DM --> INQ
```

---

## 2. Shared NATS JetStream Cluster (`namespace: events`)

### 2.1 Infrastructure Components (`so/aether`) — **Deployed**
- **Namespace contract** (`tofu/home/kubernetes/namespace_contracts.tf`):
  - `"events"` (`tier = "platform"`, `owner = "aether"`, `backup = "standard"`, `exposure = "internal"`, PSS `restricted`, `source_file = "tofu/home/kubernetes/events_nats.tf"`, `registry_access = "dockerhub"`), with `nats.home.shdr.ch` excluded from HTTP blackbox probes.
- **Cilium LoadBalancer VIP & DNS:**
  - `events_nats_vip = "10.0.3.30"` in `cilium_ip_pool` (`tofu/home/kubernetes/cilium.tf`, directly after `metatron_oast_vip = 10.0.3.29`), `externalTrafficPolicy: Local` preserving client source IPs.
  - `{ "domain": "nats.home.shdr.ch", "type": "A", "ttl": 60, "ipAddress": "10.0.3.30" }` in `config/technitium-settings.json`.
- **Zero-static-secret mTLS via `step-ca`:**
  - Namespace-scoped `StepIssuer` (`step-ca`) + auto-rotated 24h ECDSA P-256 `Certificate`s (`aether-nats-server-tls` for `:4222`, `aether-nats-cluster-tls` for `:6222` route mTLS, `aether-nats-events-admin-tls` for cluster admin).
  - NATS `tls { verify_and_map: true }` maps client SPIFFE URIs (`spiffe://aether.shdr.ch/nats/...`) and Keycloak OIDC human cert email (`shdrch@shdr.ch`) directly into per-tenant accounts (`SYS`, `EVENTS`, `DAIMYO`, `personal`, `seven30`, `qa`) with zero static passwords or NKeys.
- **Helm release `aether-nats`** (`tofu/home/kubernetes/events_nats.tf`):
  - Chart: `nats` `2.15.0` from `https://nats-io.github.io/k8s/helm/charts/`.
  - `cluster.enabled = true`, `replicas = 3` spread across distinct x86 Proxmox hosts (`topologySpreadConstraints` on `kubernetes.io/hostname`, `aether-platform` priority, PDB `maxUnavailable: 1`), `jetstream.enabled = true`, `fileStore.maxSize = "18Gi"`, `fileStore.pvc.size = "20Gi"`, `storageClassName = "ceph-rbd"`.
  - `promExporter` sidecar (`:7777`) scraped per pod by `otel-cluster` (`otel_collector.tf`) into ClickHouse `otel`.
- **CiliumNetworkPolicy (`aether-nats`):**
  - Default-deny ingress & egress; `:4222` ingress strictly from `events` peers, `daimyo-server` pods in `daimyo-system`, GitLab VM (`10.0.3.7/32`), monitoring-stack (`10.0.2.3/32`), VLAN 2/4/management LAN, and Tailscale Admin GW; `:6222` peer-only; `:7777` `otel-cluster` only.

---

## 3. GitLab VM Sidecar (`10.0.3.7`) — **Deployed (2026-12-11)**

Live on `10.0.3.7` via Ansible ([site.yml](../../ansible/playbooks/gitlab/site.yml), [gitlab.rb.j2](../../ansible/playbooks/gitlab/gitlab.rb.j2), [gitlab-stream.yml](../../ansible/playbooks/gitlab/gitlab-stream.yml)):
- **PostgreSQL 17.12 logical replication:** `wal_level = 'logical'`, `max_replication_slots = 4`, `max_wal_senders = 4`, `max_slot_wal_keep_size = '2GB'`, `listen_address = '127.0.0.1'` (strictly pod-local; port `5432` is not published on `gitlab.pod`), `custom_pg_hba_entries` granting `scram-sha-256` on `127.0.0.1/32` solely to `gitlab_stream` for `gitlabhq_production` and `replication`, while keeping `gitlab_rails['db_host']` and `registry['database']['host']` pinned to `/var/opt/gitlab/postgresql` Unix socket peer auth.
- **Container Registry notifications:** `registry['notifications']` pushes to `http://127.0.0.1:9095/registry` with SOPS-backed Bearer auth (`secrets.gitlab.stream_registry_bearer_token`), dropping `pull` events at the registry.
- **`gitlab-stream` sidecar inside `gitlab.pod`:**
  - Pinned image: `registry.gitlab.home.shdr.ch/so/gitlab-stream:d3d6e498@sha256:2ac7f107ba218177cac2916571ed9fdc87b31fe696d9401ea3e1a6b683395fc0` (`DropCapability=ALL`, `no-new-privileges`, `ReadOnly=true`, `512M` memory cap).
  - Auto-renewed 24h `step-ca` mTLS client cert (`spiffe://aether.shdr.ch/nats/events/gitlab-stream`, renewed by user systemd unit `gitlab-stream-cert-renew.service`, hot-reloaded via `GetClientCertificate`).
  - Publishes CloudEvents 1.0 to `tls://nats.home.shdr.ch:4222` (`GITLAB` JetStream stream, `R=3`, `S2` compression, `AllowDirect: true`, `30d` / `4GiB`).
  - Loopback-only host exposure `127.0.0.1:9095:9095` scraped by `aether-otel-collector` (`ansible/inventory/hosts.yml`).

---

## 4. Daimyo Native Integration (Zero Webhook Bridge)

Verified in `so/daimyo`:
- `deploy/helm/daimyo/Chart.yaml` explicitly supports `nats.enabled = false` + external NATS via `config.nats.default` and per-org `config.nats.orgs`.
- `crates/daimyo-workflow/src/triggers.rs` consumes **CloudEvents 1.0 JSON** directly from `TRIGGERS-<org>` (`daimyo.<org>.ext.>`).
- Because `so/gitlab-jetstream` emits **CloudEvents 1.0** natively, NATS JetStream **Account Exports/Imports + Stream Sourcing with `SubjectTransform`** can mirror:
  - `gitlab.so.>` → `daimyo.personal.ext.gitlab.so.>`
  - `gitlab.seven30.>` → `daimyo.seven30.ext.gitlab.seven30.>`
  directly inside NATS with **zero HTTP webhook bridge or translator daemon**.
- **Daimyo cutover complete (2026-12-11):** `NatsTls` (`caFile`, `clientCertFile`, `clientKeyFile`) and configurable `[nats.streams]` (`replicas`, per-stream `maxAge`) landed in `so/daimyo`, Daimyo now connects to `tls://aether-nats.events.svc.cluster.local:4222` with 4 auto-rotated 24h `step-ca` client certs (`DAIMYO`, `personal`, `seven30`, `qa`), and the embedded `daimyo-nats` StatefulSet and its 3 `10Gi` PVCs have been deleted.

---

## 5. Phased Rollout Roadmap

### Phase 1 — Core Event Bus + `gitlab-stream` Live
- [x] Deploy shared `aether-nats` JetStream cluster in namespace `events` (`tofu/home/kubernetes/events_nats.tf`, `namespace_contracts.tf`, `cilium.tf` VIP `10.0.3.30`, `config/technitium-settings.json`, `otel_collector.tf`).
- [x] Add mTLS (`caFile`/`clientCertFile`/`clientKeyFile`) + configurable `[nats.streams]` (`replicas`, per-stream `maxAge`) to `so/daimyo`, migrate Daimyo onto `aether-nats` (`nats.enabled = false`, 4 auto-rotated 24h `step-ca` client certs, `R=3` streams with `24h` `TASKS`/`AUDIT`, `30d` `WORKFLOWS`, `7d` `TRIGGERS`), and retire embedded `daimyo-nats` StatefulSet.
- [x] Delete retired `daimyo-nats-js-daimyo-nats-{0,1,2}` PVCs (`3 × 10Gi ceph-rbd` reclaimed in `daimyo-system`).
- [x] Apply Technitium DNS config (`nats.home.shdr.ch -> 10.0.3.30` via `task configure:adguard-secondary` and `task configure:adguard`).
- [x] Implement, test, & publish `so/gitlab-jetstream` (`861037f9`, Go, PG 17 column-filtered publication with zero schema mismatches across 57 tables, CloudEvents 1.0, `/registry` receiver, Prometheus `/metrics`, `S2` compression + `AllowDirect`, mTLS cert hot-reload).
- [x] Enable `wal_level = 'logical'` + `registry['notifications']` + `gitlab-stream` sidecar inside `gitlab.pod` (`10.0.3.7`) with 24h auto-renewed `step-ca` mTLS cert and `aether-otel-collector` scrape.
- [x] Verify live Registry + PG CDC CloudEvents landing in `aether-nats` `GITLAB` stream (`R=3`, `S2`, TLS 1.3 mTLS).

### Phase 2 — Change Ledger, Instant Indexing & Keel Relief
- [ ] **ClickHouse `aether.change_events` sink:** tiny K8s Deployment consuming `aether-nats` (`gitlab.>` and future `deploy.>`, `cicada.>`, `inquest.>`) into ClickHouse → automatic Grafana deploy/merge annotations + 1-query causality for Inquest and Turmeric.
- [ ] **Sourcegull:** subscribe to `gitlab.>.git.push` for instant incremental re-indexing instead of polling/per-repo hooks.
- [x] **Keel retirement (2026-12-12):** deployed event-driven `so/aether-k8s-roller` (`tofu/home/kubernetes/k8s_roller.tf`, 333 KB Rust `wasm32-wasip2` component on `wasmcloud-system` `hostgroup-ops`) consuming `EVENTS`/`GITLAB` `registry.push` events via `wasmcloud-nats` and retiring polling `helm_release.keel` + `keel` namespace (~70% reduction in GitLab Rails requests).

### Phase 3 — Daimyo Stream Sourcing, Inquest Closed-Loop & Metatron Security Stream
- [ ] Wire NATS JetStream account exports/imports + stream sourcing `gitlab.so.>` → `daimyo.personal.ext.gitlab.so.>` (and `gitlab.seven30.>` → `daimyo.seven30.ext.gitlab.seven30.>`).
- [ ] **Inquest triggers:**
  - `mr.merged` (carrying `closes_issues`) → wake keyed swarm / schedule soak check → verify live recovery in ClickStack → annotate/close incident in `so/incidents` + update `inquest-kb`.
  - `so/incidents` `issue.closed` / human `note.created` (`!is_bot`) → close keyed swarm + write human verdict to `inquest-kb`.
  - `ref.broken` (`refs/heads/main`) and `mirror.failed` → instant triage without Grafana alert latency.
  - `@inquest` mentions (`actor.username == "shdrch" && !actor.is_bot` enforced in CEL) → on-demand swarm investigation from any issue/MR.
- [ ] **Metatron:** consume `gitlab.security.>` + `gitlab.admin.>` (`pat.new_ip`, `job_token.cross_project`, `auth.*`, `protection.*`, `ci_variable.*`, `ci_settings.updated`, `runner.*`).

### Phase 4 — Event-Driven Cicada, Flake Hunter, Pre-Merge Guard & Orion
- [ ] **Cicada:** replace per-repo GitLab webhook provisioning (`cicada.tf`) with durable JetStream consumer (`mr.*`, human `note.created` review loop, `mr.approved` instant merge check, human push backoff, `project.created` auto-onboarding, `registry.push` cross-repo SHA/digest pin bumps, `git.push` on `main` proactive MR rebases).
- [ ] **Topaz / Flake Hunter:** track same-SHA `job.failed → job.succeeded` + `test.failed` (`ci_unit_test_failures`) in ClickHouse; auto-dispatch remediation goals for chronic flakes.
- [ ] **Pre-merge blast-radius reviewer:** react to `mr.opened` / `mr.synchronized` (`changed_paths` directly from PG) on sensitive IaC paths (`nix/`, `tofu/`, `clickhouse*.sql`, Cedar policies).
- [ ] **Orion Home:** fold `gitlab.>`, `inquest.>`, and `cicada.>` into stateful single-card timelines per incident/goal.
