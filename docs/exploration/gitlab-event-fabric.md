# Shared Aether NATS Event Fabric & `so/gitlab-stream` Rollout Plan

> **Status:** In progress — `aether-nats` live (`events` namespace) and Daimyo migrated (2026-12-11); `so/gitlab-stream` + downstream consumers next
> **Companion OSS repo:** `so/gitlab-stream` (`DESIGN.md` owns the generic Go PG CDC + Registry → NATS JetStream CloudEvents 1.0 bridge)
> **Scope here:** Aether-specific infrastructure (`events` shared NATS JetStream cluster, GitLab VM `10.0.3.7` sidecar, Daimyo external-NATS cutover, and downstream Aether consumers)

---

## 1. Why a Shared Aether Event Bus

Today Aether runs three isolated app-private NATS subcharts (`daimyo-nats`, `turmeric-nats`, `wasmcloud-system`), while GitLab integrations rely on per-repo webhooks (`cicada.tf`), polling (`keel.tf` accounts for ~70% of GitLab's Rails requests), or have zero visibility into GitLab changes (`inquest`, ClickHouse, `metatron`).

Deploying one shared **`aether-nats`** JetStream cluster fed by **`so/gitlab-stream`** gives Aether a single durable nervous system (`gitlab.>`, and later `deploy.>`, `cicada.>`, `inquest.>`, `metatron.>`) with zero point-to-point webhook glue.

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

### 2.1 Infrastructure Components (`so/aether/aether`) — **Deployed**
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

## 3. GitLab VM Sidecar (`10.0.3.7`)

Verified live on `10.0.3.7` (2026-12-11): GitLab CE `19.6.2`, PostgreSQL `17.12`, `197 GB` free on `/`, currently `wal_level=minimal`, `listen_addresses=''` (Unix socket only).

- **Timing note:** GitLab VM `1006` already has a planned single restart window (`docs/todos.md` P3: Puma `worker_processes=3`, `prometheus['enable']=false`, `19.6.3`, and upcoming NixOS `quadlet-nix` migration). Enabling `wal_level = 'logical'` + `registry['notifications']` can ride either the existing `ansible/playbooks/gitlab/` playbook now or the NixOS `quadlet-nix` cutover cleanly.
- **`gitlab.rb` additions:**
  - `postgresql['wal_level'] = 'logical'`
  - `postgresql['max_replication_slots'] = 4`
  - `postgresql['max_wal_senders'] = 4`
  - `postgresql['max_slot_wal_keep_size'] = '2GB'`
  - `postgresql['listen_address'] = '127.0.0.1'` + `postgresql['md5_auth_cidr_addresses'] = ['127.0.0.1/32']` (stays strictly pod-local; `gitlab.pod` does not publish port `5432`)
  - `registry['notifications']` pointing at `http://127.0.0.1:9095/registry` with bearer secret
- **Sidecar container inside `gitlab.pod`:**
  - Image: `registry.gitlab.home.shdr.ch/so/gitlab-stream:<pinned-sha>`
  - Runs `gitlab-stream bootstrap-sql` idempotently during deploy to provision role `gitlab_stream` + PG 17 column/row-filtered publication `gitlab_stream_events`
  - Mounts `step-ca` root CA + mode-`0600` config/secrets; exposes `/metrics` for monitoring-stack scrape.

---

## 4. Daimyo Native Integration (Zero Webhook Bridge)

Verified in `so/daimyo`:
- `deploy/helm/daimyo/Chart.yaml` explicitly supports `nats.enabled = false` + external NATS via `config.nats.default` and per-org `config.nats.orgs`.
- `crates/daimyo-workflow/src/triggers.rs` consumes **CloudEvents 1.0 JSON** directly from `TRIGGERS-<org>` (`daimyo.<org>.ext.>`).
- Because `so/gitlab-stream` emits **CloudEvents 1.0** natively, NATS JetStream **Account Exports/Imports + Stream Sourcing with `SubjectTransform`** can mirror:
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
- [ ] Apply Technitium DNS config (`nats.home.shdr.ch -> 10.0.3.30` via `task configure:adguard-secondary` and `task configure:adguard`; currently resolves to wildcard `10.0.2.2`).
- [ ] Implement & test `so/gitlab-stream` (Go, PG 15+/17 column+row filtered publication, CloudEvents 1.0, `/registry` receiver, Prometheus metrics, real PG 17 + `nats-server -js` integration tests, multi-arch BuildKit image).
- [ ] Enable `wal_level = 'logical'` + `registry['notifications']` + `gitlab-stream` sidecar inside `gitlab.pod` (`10.0.3.7`).
- [ ] Verify live events (`git.push`, `mr.opened`/`approved`/`merged`, `issue.closed`, `pipeline.failed`/`success`, `terraform.state_applied`, `registry.push`, `pat.new_ip`) via `gitlab-stream tail "gitlab.>"`.

### Phase 2 — Change Ledger, Instant Indexing & Keel Relief
- [ ] **ClickHouse `aether.change_events` sink:** tiny K8s Deployment consuming `aether-nats` (`gitlab.>` and future `deploy.>`, `cicada.>`, `inquest.>`) into ClickHouse → automatic Grafana deploy/merge annotations + 1-query causality for Inquest and Turmeric.
- [ ] **Sourcegull:** subscribe to `gitlab.>.git.push` for instant incremental re-indexing instead of polling/per-repo hooks.
- [ ] **Keel relief:** use `registry.push` events (or direct Registry push notifications) to retire Keel's 5s registry polling (~70% of GitLab's current Rails request volume).

### Phase 3 — Daimyo Stream Sourcing, Inquest Closed-Loop & Metatron Security Stream
- [ ] Wire NATS JetStream account exports/imports + stream sourcing `gitlab.so.>` → `daimyo.personal.ext.gitlab.so.>` (and `gitlab.seven30.>` → `daimyo.seven30.ext.gitlab.seven30.>`).
- [ ] **Inquest triggers:**
  - `mr.merged` (carrying `closes_issues`) → wake keyed swarm / schedule soak check → verify live recovery in ClickStack → annotate/close incident in `so/aether/incidents` + update `inquest-kb`.
  - `so/aether/incidents` `issue.closed` / human `note.created` (`!is_bot`) → close keyed swarm + write human verdict to `inquest-kb`.
  - `ref.broken` (`refs/heads/main`) and `mirror.failed` → instant triage without Grafana alert latency.
  - `@inquest` mentions (`actor.username == "shdrch" && !actor.is_bot` enforced in CEL) → on-demand swarm investigation from any issue/MR.
- [ ] **Metatron:** consume `gitlab.security.>` + `gitlab.admin.>` (`pat.new_ip`, `job_token.cross_project`, `auth.*`, `protection.*`, `ci_variable.*`, `ci_settings.updated`, `runner.*`).

### Phase 4 — Event-Driven Cicada, Flake Hunter, Pre-Merge Guard & Orion
- [ ] **Cicada:** replace per-repo GitLab webhook provisioning (`cicada.tf`) with durable JetStream consumer (`mr.*`, human `note.created` review loop, `mr.approved` instant merge check, human push backoff, `project.created` auto-onboarding, `registry.push` cross-repo SHA/digest pin bumps, `git.push` on `main` proactive MR rebases).
- [ ] **Topaz / Flake Hunter:** track same-SHA `job.failed → job.succeeded` + `test.failed` (`ci_unit_test_failures`) in ClickHouse; auto-dispatch remediation goals for chronic flakes.
- [ ] **Pre-merge blast-radius reviewer:** react to `mr.opened` / `mr.synchronized` (`changed_paths` directly from PG) on sensitive IaC paths (`nix/`, `tofu/`, `clickhouse*.sql`, Cedar policies).
- [ ] **Orion Home:** fold `gitlab.>`, `inquest.>`, and `cicada.>` into stateful single-card timelines per incident/goal.
