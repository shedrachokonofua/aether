# Aether Fleet Observability Inventory & Ownership Matrix

> **Generated deterministically** by `scripts/generate-observability-inventory.py` from live Kubernetes controllers/pods, `config/vm.yml`, `ansible/inventory/hosts.yml`, `tofu/k8s-platform/`, `tofu/k8s-apps/`, and `nix/hosts/`.
> Machine-readable catalog: [`config/observability-inventory.yaml`](../config/observability-inventory.yaml). Reproducible four-signal coverage census: `scripts/otel-fleet-census.py`.

## Fleet Summary

| Domain | Count | Breakdown |
| --- | ---: | --- |
| Kubernetes live workloads | 308 | 172 Deployments, 13 StatefulSets, 18 DaemonSets, 31 CronJobs, 22 CNPG Clusters, 3 StaticPod groups, 45 vCluster synced workloads |
| Kubernetes running pods | 398 | Across 89 namespaces (5 Kata microVM pods, 48 `vc-seven30` pods) |
| Native OTel SDK workloads (OBI/Operator excluded) | 36 | Total OBI/Operator excluded workloads: 223 |
| Non-K8s & node hosts | 39 | 5 Proxmox hypervisors, 10 shared-kernel LXCs, 7 NixOS KVM VMs, 1 Fedora KVM VM (`gitlab`), 1 VyOS router (`router`), 4 Cloud VMs (incl. `morpheus` airgap), 8 Talos K8s nodes, 3 ephemeral/harness entries |
| Newly discovered / guest / dynamic / unowned items | 10 | Tracked explicitly in dedicated section below |

## Identity & Correlation Contract

Every instrumented logical service in Aether must emit bounded, standard OpenTelemetry resource attributes:

- **Logical identity:** `deployment.environment.name` (`homelab` / `cloud`), `service.namespace` (logical domain, distinct from `k8s.namespace.name`), `service.name` (stable logical service), `service.version` (git SHA / release tag), `service.instance.id` (immutable instance/pod UID).
- **Execution identity (collector-enriched):** `k8s.cluster.name`, `k8s.node.name`, `k8s.namespace.name`, owner kind/name (`k8s.deployment.name` / `statefulset` / `daemonset` / `cronjob`), `k8s.pod.uid`, `k8s.container.name`, `container.id` (runtime prefix stripped), `container.image.digest`, or `host.name` + `cloud.region` outside Kubernetes.
- **Privacy & cardinality rules:** Never emit customer identifiers, raw URLs with query strings, auth headers, credentials, prompt text, request bodies, or SQL literals in span/log/metric attributes. Keep one log ingestion route per stream.

## Signal Expectations & Reasons for Unavailable Signals by Category

| Category | Count | Metrics | Logs | Traces | Profiles (CPU) | Unavailable / Partial Signal Rationale |
| --- | ---: | --- | --- | --- | --- | --- |
| First-party apps (`first_party_app`) | 41 | Expected | Expected | Native SDK (or Track E gap) | Expected (19 Hz eBPF) | Apps without native OTLP today are tracked for Track E native SDK adoption rather than blind sidecar injection. |
| Third-party apps (`third_party_app`) | 67 | Expected | Expected | Gateway + Track D OBI/Operator (or native SDK) | Expected (19 Hz eBPF) | Uninstrumented third-party apps lack native spans until Track C edge spans and Track D OBI/Operator rollout. |
| Databases & appliances (`database_or_appliance`) | 38 | Expected | Expected | **Unavailable** (caller client spans only) | Expected (19 Hz eBPF) | Postgres, Redis, MongoDB, Meilisearch, NATS, BuildKit, ClamAV do not emit server traces; trace latency from callers. |
| Platform controllers (`platform_controller`) | 62 | Expected | Expected | **Unavailable** (unless native SDK) | Expected (19 Hz eBPF) | Core K8s control plane & operators excluded from auto-injection to preserve cluster stability. |
| DaemonSet agents (`daemonset_agent`) | 18 | Expected | Expected | **Unavailable** | Expected (19 Hz eBPF) | Node CNI/CSI/GPU/telemetry daemons have no user RPC boundary and must never self-trace into a feedback loop. |
| CronJobs (`cronjob_batch`) | 29 | Expected | Expected | **Unavailable** (optional OTLP batch root) | **Partial** | Scheduled batch jobs have no inbound HTTP server spans and short runs may complete between 19 Hz sampling ticks. |
| Kata microVM guests (`kata_microvm_guest`) | 4 | Expected | Expected | **Partial** (guest-local SDK only) | **Unavailable** (host hypervisor only) | Kata isolates guest kernel/stacks; host eBPF sees `cloud-hypervisor` / `containerd-shim-kata-v2` only (classified as `kata_hypervisor`), never guest-internal stacks. |
| vCluster tenant (`vcluster_tenant`) | 47 | Expected (host) | Expected (host) | **Partial** (tenant `otel-gateway`) | Expected (host eBPF) | Host cluster observes infra signals only and never mutates tenant pods inside `vc-seven30`. |
| Dynamic / ephemeral (`dynamic_or_ephemeral`) | 2 | Expected | Expected | **Unavailable** | Expected while running | CI jobs and interactive sessions are lifecycle-traced by their parent controller and archived in census history on exit. |

## Native SDK Exclusion List (Do NOT Inject OBI or OTel Operator)

Choose **one** primary trace producer per application boundary. The following workloads already run native OpenTelemetry SDKs (verified from live OTLP exports, pod `OTEL_EXPORTER_OTLP_*` configuration, and IaC) and MUST be excluded from OBI and OTel Operator auto-instrumentation to prevent duplicate spans and broken parentage:

| Namespace | Workload | Kind | Language | SDK / Evidence |
| --- | --- | --- | --- | --- |
| `acta` | `acta` | `Deployment` | `rust` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/acta.tf |
| `assay` | `assay-api` | `Deployment` | `nodejs` | opentelemetry-js — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `assay` | `assay-worker` | `Deployment` | `nodejs` | opentelemetry-js — OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/assay.tf |
| `cicada` | `cicada` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces (scope: cicada) |
| `cloud-audit` | `vigil` | `Deployment` | `go/rust` | opentelemetry — OTEL_RESOURCE_ATTRIBUTES + tofu/k8s-platform/cloud_audit.tf |
| `colony-dev` | `colonyd` | `Deployment` | `detected-via-env` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_METRICS_ENDPOINT |
| `daimyo-memory-eval` | `memory-eval` | `CronJob` | `python/rust` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/daimyo_memory_eval.tf |
| `daimyo-memory-eval` | `memory-eval-longmemeval` | `CronJob` | `python/rust` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/daimyo_memory_eval.tf |
| `daimyo-system` | `daimyo-molecule` | `StatefulSet` | `rust` | opentelemetry-rust — Live spans in otel_traces (scope: daimyo-molecule, Kata guest) |
| `daimyo-system` | `daimyo-server` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces (scope: daimyo-server) |
| `delphi` | `delphi` | `Deployment` | `go` | opentelemetry-go (otelhttp) — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/delphi.tf |
| `deskplane` | `deskplane-mcp` | `Deployment` | `python` | opentelemetry-python + fastmcp — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `hyperdx` | `hyperdx` | `Deployment` | `nodejs` | opentelemetry-js (hdx-oss-api) — Live spans in otel_traces + tofu/k8s-platform/hyperdx/values.yaml |
| `kestra` | `kestra-standalone` | `Deployment` | `java` | opentelemetry-java (Micronaut) — Live spans in otel_traces (scope: io.micronaut.http.server) |
| `litellm` | `litellm` | `Deployment` | `python` | opentelemetry-python (litellm) — Live spans in otel_traces (scope: litellm) + tofu/k8s-apps/litellm.tf |
| `litellm` | `moira` | `Deployment` | `rust` | opentelemetry-rust (moira) — Live spans in otel_traces (scope: moira) + tofu/k8s-apps/litellm.tf |
| `litellm` | `moira-poller` | `Deployment` | `rust` | opentelemetry-rust (moira) — OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/litellm.tf |
| `meridian` | `meridian` | `Deployment` | `rust/ts` | opentelemetry-otlp — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `mnemo` | `mnemo` | `Deployment` | `elixir/erlang` | opentelemetry_{phoenix,ecto,oban} — Live spans in otel_traces + tofu/k8s-apps/mnemo.tf |
| `nix-cache` | `ncps` | `Deployment` | `go` | opentelemetry-go (otelchi/otelsql/otelhttp) — Live spans in otel_traces (scope: github.com/kalbasit/ncps/*) |
| `openwebui` | `openwebui` | `Deployment` | `python` | opentelemetry-python (fastapi/sqlalchemy) — Live spans in otel_traces + tofu/k8s-apps/openwebui.tf |
| `orion` | `orion` | `Deployment` | `nodejs` | opentelemetry-js (SvelteKit) — Live spans in otel_traces (scope: sveltekit + @opentelemetry/instrumentation-*) |
| `osprey` | `osprey` | `Deployment` | `go` | opentelemetry-go (otelhttp) — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/osprey.tf |
| `personal-tasks` | `daimyo-task-sandbox` | `KataSandbox` | `rust` | opentelemetry-rust (daimyo-sidecar) — Live spans in otel_traces (scope: daimyo-sidecar, Kata guest) |
| `pop` | `hostgroup-pop` | `Deployment` | `rust` | opentelemetry-rust (wash-runtime) — Live spans in otel_traces (scope: runtime) + OTEL_EXPORTER_OTLP_ENDPOINT |
| `pop` | `pop-api` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces (scope: pop) + OTEL_EXPORTER_OTLP_ENDPOINT |
| `pop` | `pop-origin` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces (scope: pop) + OTEL_EXPORTER_OTLP_ENDPOINT |
| `siren` | `lute` | `Deployment` | `rust` | opentelemetry-rust (lute-core / coupe/core) — Live spans in otel_traces (scope: coupe/core -> lute-core) |
| `topaz` | `topaz-collector` | `CronJob` | `rust/go` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/topaz.tf |
| `turmeric` | `turmeric-turmeric-api` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `turmeric` | `turmeric-turmeric-ingest` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `turmeric` | `turmeric-turmeric-worker` | `Deployment` | `rust` | opentelemetry-rust — Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT |
| `wasmcloud-system` | `hostgroup-daimyo` | `Deployment` | `rust` | opentelemetry-rust (wash-runtime) — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf |
| `wasmcloud-system` | `hostgroup-default` | `Deployment` | `rust` | opentelemetry-rust (wash-runtime) — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf |
| `wasmcloud-system` | `hostgroup-ops` | `Deployment` | `rust` | opentelemetry-rust (wash-runtime) — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf |
| `x-bridge` | `x-bridge` | `Deployment` | `rust/ts` | opentelemetry-otlp — OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/x_bridge.tf |

## Non-Kubernetes Hosts & Execution Environments

### Critical Profiling & Security Boundary Rules

1. **Shared-Kernel Proxmox LXCs — NO DOUBLE SAMPLING:** All 10 Proxmox LXCs (`adguard`, `adguard-secondary`, `backup-stack`, `bastion`, `estate-scanner`, `keycloak`, `network-file-server`, `openbao`, `seaweedfs`, `step-ca`) share the Linux kernel of their parent Proxmox hypervisor (`oracle`, `trinity`, `smith`, or `neo`). CPU profiling MUST run exclusively at the hypervisor kernel level (Track F) — **never** deploy a second eBPF profiler inside an LXC.
2. **Kata MicroVM Guests — Hypervisor vs Guest Accounting:** Kata pods (`runtimeClassName: kata-reclaim`) execute inside isolated `cloud-hypervisor` VMs. Host `otel-profiler` samples are classified as `kata_hypervisor` (host VMM overhead), not guest-internal CPU stacks. Guest-internal traces/logs require guest-local OTLP instrumentation (e.g. `daimyo-molecule`, `daimyo-sidecar`).
3. **`morpheus` Cloud Vantage — Strict Airgap Exclusion:** `morpheus` (`tofu/oci/morpheus.tf`, `nix/hosts/morpheus/default.nix`) is a stateless 0-inbound OCI security vantage with zero SSH, zero WireGuard, zero Tailscale, and zero home credentials. It MUST NEVER be connected to central OTel or ClickHouse; its sole telemetry output is signed JSON bundles written to `metatron-morpheus-out`.

| Host | Category | OS / Runtime | Placement | Shared Kernel | Telemetry Agent | Metrics | Logs | Traces | Profiles |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `link` | `cloud_vm` | Amazon Linux / Linux (AWS EC2) | `aws/us-east-1` | No | site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + journal gateway + public Caddy | `expected` | `expected` | `planned` | `unavailable` |
| `rama` | `cloud_vm` | Ubuntu ARM64 (OCI VM.Standard.A1.Flex) | `oci/ca-toronto-1` | No | site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + Technitium DNS | `expected` | `expected` | `unavailable` | `unavailable` |
| `vigilant` | `cloud_vm` | Debian 12 (GCP e2-micro) | `gcp/us-central1-a` | No | site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + journal gateway (:19531) | `expected` | `expected` | `unavailable` | `unavailable` |
| `morpheus` | `cloud_vm_airgapped` | NixOS ARM64 (OCI VM.Standard.A1.Flex) | `oci/ca-toronto-1 (isolated VCN, 0-inbound)` | No | EXPLICIT AIRGAP EXCLUSION — zero SSH, zero WireGuard, zero Tailscale, zero home credentials, 0 inbound ports. | `excluded_airgap` | `excluded_airgap` | `excluded_airgap` | `excluded_airgap` |
| `bazzite-builder` | `ephemeral_builder_vm` | Temporary image builder VM | `proxmox/smith` | No | None (ephemeral; destroyed immediately after image build) | `unavailable` | `unavailable` | `unavailable` | `unavailable` |
| `metatron-vantage` | `ephemeral_builder_vm` | NixOS LXC test harness (not a production host) | `test-harness` | Yes | None (offline nuclei/HTTP fixture harness) | `unavailable` | `unavailable` | `unavailable` | `unavailable` |
| `vyos-packer` | `ephemeral_builder_vm` | Temporary image builder VM | `proxmox/oracle` | No | None (ephemeral; destroyed immediately after image build) | `unavailable` | `unavailable` | `unavailable` | `unavailable` |
| `gitlab` | `fedora_kvm_vm` | Fedora Linux (KVM VM) | `proxmox/trinity` | No | Ansible vm_monitoring_agent + gitlab-stream exporter (:9095) | `expected` | `expected` | `partial` | `planned_guest_kernel` |
| `home-gateway-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/trinity` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `partial` | `planned_guest_kernel` |
| `intrusion-detection-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/oracle` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `iot-management-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/niobe` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `management-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/niobe` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `monitoring-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/niobe` | No | aether.otel-agent + central otel_collector pod + ClickHouse + Fleet | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `nix-builder` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/neo` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `notifications-stack` | `nixos_kvm_vm` | NixOS (KVM VM) | `proxmox/niobe` | No | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `planned_guest_kernel` |
| `neo` | `proxmox_hypervisor` | Proxmox VE (Debian) | `homelab-baremetal` | No | host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack | `expected` | `expected` | `unavailable` | `planned_host_only` |
| `niobe` | `proxmox_hypervisor` | Proxmox VE (Debian) | `homelab-baremetal` | No | host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack | `expected` | `expected` | `unavailable` | `planned_host_only` |
| `oracle` | `proxmox_hypervisor` | Proxmox VE (Debian) | `homelab-baremetal` | No | host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack | `expected` | `expected` | `unavailable` | `planned_host_only` |
| `smith` | `proxmox_hypervisor` | Proxmox VE (Debian) | `homelab-baremetal` | No | host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack | `expected` | `expected` | `unavailable` | `planned_host_only` |
| `trinity` | `proxmox_hypervisor` | Proxmox VE (Debian) | `homelab-baremetal` | No | host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack | `expected` | `expected` | `unavailable` | `planned_host_only` |
| `adguard` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/oracle` | Yes (`oracle`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `adguard-secondary` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/trinity` | Yes (`trinity`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `backup-stack` | `proxmox_lxc_shared_kernel` | Fedora / PBS (Proxmox LXC, shared kernel) | `proxmox/smith` | Yes (`smith`) | Ansible vm_monitoring_agent + aether-restic (:19100) + PBS exporter | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `bastion` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/oracle` | Yes (`oracle`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `estate-scanner` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/neo` | Yes (`neo`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `keycloak` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/oracle` | Yes (`oracle`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `partial` | `excluded_shared_kernel` |
| `network-file-server` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/smith` | Yes (`smith`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `openbao` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/oracle` | Yes (`oracle`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `partial` | `excluded_shared_kernel` |
| `seaweedfs` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/smith` | Yes (`smith`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `partial` | `excluded_shared_kernel` |
| `step-ca` | `proxmox_lxc_shared_kernel` | NixOS (Proxmox LXC, shared kernel) | `proxmox/oracle` | Yes (`oracle`) | aether.otel-agent (nix/modules/otel-agent.nix) | `expected` | `expected` | `unavailable` | `excluded_shared_kernel` |
| `talos-dozer` | `talos_k8s_node` | Talos Linux (arm64) | `baremetal/raspberry-pi-5` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-mouse` | `talos_k8s_node` | Talos Linux (arm64) | `baremetal/raspberry-pi-4` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-neo` | `talos_k8s_node` | Talos Linux (amd64) | `proxmox/neo` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-niobe` | `talos_k8s_node` | Talos Linux (amd64) | `proxmox/niobe` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-smith` | `talos_k8s_node` | Talos Linux (amd64) | `proxmox/smith` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-sparks` | `talos_k8s_node` | Talos Linux (arm64) | `baremetal/raspberry-pi-4` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-tank` | `talos_k8s_node` | Talos Linux (arm64) | `baremetal/raspberry-pi-5` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `talos-trinity` | `talos_k8s_node` | Talos Linux (amd64) | `proxmox/trinity` | No | otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140) | `expected` | `expected` | `unavailable` | `expected` |
| `router` | `vyos_router_vm` | VyOS | `proxmox/oracle` | No | configure_otel.yml + vyos_exporter | `expected` | `expected` | `unavailable` | `unavailable` |

## Kubernetes Workload Ownership Matrix

### First-Party Applications (39)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `acta` | `Deployment` | `acta` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/acta.tf` |
| `antigravity` | `Deployment` | `antigravity-bridge` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/antigravity.tf` |
| `assay` | `Deployment` | `assay-api` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/assay.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `assay` | `Deployment` | `assay-cockpit` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/assay.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `assay` | `Deployment` | `assay-worker` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/assay.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `cicada` | `Deployment` | `cicada` | `cicada` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cicada.tf` |
| `claude` | `Deployment` | `claude-bridge` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/claude.tf` |
| `colony-dev` | `Deployment` | `colonyd` | `colony` (`unowned`) | 0 | Yes | Yes | `E/E/E/E` | `unowned` |
| `daimyo-memory-eval` | `Deployment` | `memory-eval-issuer` | `daimyo` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/daimyo_memory_eval.tf` |
| `delphi` | `Deployment` | `delphi` | `aether` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/delphi.tf`, `tofu/k8s-platform/otel_obi.tf` |
| `deskplane` | `Deployment` | `deskplane-controller` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/deskplane.tf` |
| `deskplane` | `Deployment` | `deskplane-mcp` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/deskplane.tf` |
| `deskplane` | `Deployment` | `deskplane-serve` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/deskplane.tf` |
| `grok` | `Deployment` | `grok-bridge` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/grok.tf` |
| `helios` | `Deployment` | `helios` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/helios.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `instacart-mcp` | `Deployment` | `instacart-mcp` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/instacart_mcp.tf` |
| `litellm` | `Deployment` | `litellm` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/litellm.tf`, `tofu/k8s-apps/db_backups.tf` |
| `litellm` | `Deployment` | `moira` | `aether` (`k8s-apps`) | 2 | No | No | `E/E/G/E` | `tofu/k8s-apps/moira.tf`, `tofu/k8s-apps/db_backups.tf` |
| `litellm` | `Deployment` | `moira-poller` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/litellm.tf` |
| `mcp` | `Deployment` | `espn` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `meridian` | `Deployment` | `meridian` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/meridian.tf`, `tofu/k8s-apps/acta.tf` |
| `metatron` | `Deployment` | `metatron` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/metatron.tf` |
| `metatron-probes` | `Deployment` | `interactsh-server` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `metatron-probes` | `Deployment` | `metatron-recording-proxy` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `minos` | `Deployment` | `minos` | `minos` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/minos.tf` |
| `mnemo` | `Deployment` | `mnemo` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/mnemo.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `muse` | `Deployment` | `muse-bridge` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/muse.tf` |
| `open-design` | `Deployment` | `open-design` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/open_design.tf` |
| `orion` | `Deployment` | `orion` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/orion.tf` |
| `osprey` | `Deployment` | `osprey` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/osprey.tf`, `tofu/k8s-platform/otel_obi.tf` |
| `pharos` | `Deployment` | `pharos` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/pharos.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `pop` | `Deployment` | `pop-api` | `aether` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `pop` | `Deployment` | `pop-origin` | `aether` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `seshi` | `Deployment` | `seshi` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/seshi.tf`, `tofu/k8s-apps/meridian.tf` |
| `siren` | `Deployment` | `lute` | `siren` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/siren.tf` |
| `siren` | `Deployment` | `lute-browser` | `siren` (`k8s-apps`) | 2 | No | No | `E/E/G/E` | `tofu/k8s-apps/siren.tf` |
| `siren` | `Deployment` | `siren-mcp` | `siren` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/siren.tf` |
| `turmeric` | `Deployment` | `turmeric-turmeric-api` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/meridian.tf` |
| `turmeric` | `Deployment` | `turmeric-turmeric-ingest` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/meridian.tf` |
| `turmeric` | `Deployment` | `turmeric-turmeric-worker` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/meridian.tf` |
| `x-bridge` | `Deployment` | `x-bridge` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/x_bridge.tf` |

### Third-Party Applications (67)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `ai-serving` | `Deployment` | `comfyui` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/comfyui.tf` |
| `ai-serving` | `Deployment` | `llama-swap` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/llama_swap.tf` |
| `bentopdf` | `Deployment` | `bentopdf` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/bentopdf.tf` |
| `coder` | `Deployment` | `coder` | `aether` (`k8s-platform`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/coder.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `coder` | `Deployment` | `orion-qa-browser` | `aether` (`k8s-platform`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/orion_qa_browser.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `dawarich` | `Deployment` | `dawarich` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/dawarich.tf`, `tofu/k8s-apps/db_backups.tf` |
| `dawarich` | `Deployment` | `dawarich-sidekiq` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/dawarich.tf`, `tofu/k8s-apps/db_backups.tf` |
| `fli` | `Deployment` | `fli` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/trip_planner.tf` |
| `games` | `Deployment` | `game-server` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/game_server.tf` |
| `immich` | `Deployment` | `immich-ml` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `immich` | `Deployment` | `immich-server` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `immich` | `Deployment` | `immichframe` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/immichframe.tf`, `tofu/k8s-apps/cnpg_adopted.tf` |
| `jellyfin` | `Deployment` | `jellyfin` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf` |
| `jupyter` | `Deployment` | `jupyter` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jupyter.tf` |
| `karakeep` | `Deployment` | `karakeep` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/karakeep.tf` |
| `karakeep` | `Deployment` | `karakeep-chrome` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/karakeep.tf` |
| `matrix` | `Deployment` | `matrix` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/matrix.tf`, `tofu/k8s-apps/db_backups.tf` |
| `mcp` | `Deployment` | `annas` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `comfyui` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/comfyui.tf`, `tofu/k8s-apps/jellyfin.tf` |
| `mcp` | `Deployment` | `finviz` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `google-maps` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `homeassistant` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `jellyfin` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `k8s-ro` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `karakeep` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/karakeep.tf`, `tofu/k8s-apps/jellyfin.tf` |
| `mcp` | `Deployment` | `nextcloud` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/nextcloud.tf`, `tofu/k8s-apps/jellyfin.tf` |
| `mcp` | `Deployment` | `openalex` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `openfda` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `pubmed` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `qbittorrent` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/qbittorrent.tf`, `tofu/k8s-apps/jellyfin.tf` |
| `mcp` | `Deployment` | `ticketmaster` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `time` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `tmdb` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/jellyfin.tf`, `tofu/k8s-apps/mcp.tf` |
| `mcp` | `Deployment` | `yourspotify` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/yourspotify.tf`, `tofu/k8s-apps/jellyfin.tf` |
| `media` | `Deployment` | `aiometadata` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/aiometadata.tf` |
| `media` | `Deployment` | `aiostreams` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/aiostreams.tf` |
| `media` | `Deployment` | `lidarr` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/lidarr.tf` |
| `media` | `Deployment` | `nextexplorer` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/nextexplorer.tf` |
| `media` | `Deployment` | `prowlarr` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/prowlarr.tf` |
| `media` | `Deployment` | `radarr` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/radarr.tf` |
| `media` | `Deployment` | `sabnzbd` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/sabnzbd.tf` |
| `media` | `Deployment` | `sonarr` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/sonarr.tf` |
| `media` | `Deployment` | `stremthru` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/stremthru.tf` |
| `media` | `Deployment` | `tuliprox` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/tuliprox.tf` |
| `memos` | `Deployment` | `memos` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/memos.tf` |
| `miniflux` | `Deployment` | `miniflux` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/miniflux.tf`, `tofu/k8s-apps/db_backups.tf` |
| `nextcloud` | `Deployment` | `nextcloud-context-chat-backend` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nextcloud` | `Deployment` | `nextcloud-cron` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nextcloud` | `Deployment` | `nextcloud-server` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nextcloud` | `Deployment` | `nextcloud-task-worker` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nextcloud` | `Deployment` | `onlyoffice` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/onlyoffice.tf`, `tofu/k8s-apps/cnpg_adopted.tf` |
| `openwebui` | `Deployment` | `openwebui` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/openwebui.tf`, `tofu/k8s-apps/cnpg_adopted.tf` |
| `osemu-ehis-farms` | `Deployment` | `cloudflared` | `osemu-ehis-farms` (`unowned`) | 2 | No | No | `E/E/G/E` | `unowned` |
| `osemu-ehis-farms` | `Deployment` | `wordpress` | `osemu-ehis-farms` (`unowned`) | 1 | No | No | `E/E/G/E` | `unowned` |
| `pop` | `Deployment` | `hostgroup-pop` | `aether` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `qbittorrent` | `Deployment` | `qbittorrent` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/qbittorrent.tf` |
| `remux` | `Deployment` | `remux` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/remux.tf` |
| `searxng` | `Deployment` | `searxng` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/searxng.tf` |
| `seshi` | `Deployment` | `seshi-mcp` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/meridian.tf`, `tofu/k8s-apps/seshi.tf` |
| `snapotter` | `Deployment` | `snapotter` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/snapotter.tf` |
| `sourcegull` | `Deployment` | `sourcegull-web` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/sourcegull.tf` |
| `sourcegull` | `Deployment` | `sourcegull-worker` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/sourcegull.tf` |
| `sourcegull` | `StatefulSet` | `sourcegull-blob` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/sourcegull.tf` |
| `sourcegull` | `StatefulSet` | `sourcegull-repo` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/sourcegull.tf` |
| `vaultwarden` | `Deployment` | `vaultwarden` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/vaultwarden.tf` |
| `yourspotify` | `Deployment` | `yourspotify-api` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/yourspotify.tf` |
| `yourspotify` | `Deployment` | `yourspotify-client` | `aether` (`k8s-apps`) | 1 | No | No | `E/E/G/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/yourspotify.tf` |

### Databases & Stateful Appliances (38)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `acta` | `Cluster` | `acta-pg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/acta.tf` |
| `assay` | `Cluster` | `assay-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/assay.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `coder` | `Cluster` | `coder-cnpg` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/coder.tf` |
| `daimyo-dev` | `StatefulSet` | `daimyo-dev-pg` | `daimyo` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo_dev.tf` |
| `daimyo-dev` | `StatefulSet` | `daimyo-dev-s3` | `daimyo` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo_dev.tf` |
| `daimyo-system` | `Cluster` | `daimyo-pg` | `daimyo` (`k8s-apps`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf` |
| `dawarich` | `Deployment` | `dawarich-redis` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/dawarich.tf`, `tofu/k8s-apps/db_backups.tf` |
| `dawarich` | `StatefulSet` | `dawarich-postgres` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/dawarich.tf`, `tofu/k8s-apps/db_backups.tf` |
| `events` | `StatefulSet` | `aether-nats` | `aether` (`k8s-platform`) | 3 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/events_nats.tf` |
| `gitlab-runner` | `StatefulSet` | `buildkitd` | `aether` (`k8s-platform`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/buildkit_rootless.tf`, `tofu/k8s-platform/gitlab_runner.tf` |
| `grafana` | `Cluster` | `grafana-cnpg` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cnpg_backups.tf`, `tofu/k8s-platform/grafana.tf` |
| `helios` | `Cluster` | `helios-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/helios.tf` |
| `hyperdx` | `StatefulSet` | `hyperdx-mongodb` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/hyperdx.tf` |
| `hyperdx` | `StatefulSet` | `hyperdx-mongodb-arb` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/hyperdx.tf` |
| `immich` | `Cluster` | `immich-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `immich` | `Deployment` | `immich-redis` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `karakeep` | `Deployment` | `karakeep-meilisearch` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/karakeep.tf` |
| `kestra` | `Cluster` | `kestra-cnpg` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kestra.tf` |
| `litellm` | `Cluster` | `litellm-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/litellm.tf` |
| `matrix` | `Cluster` | `matrix-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/matrix.tf` |
| `miniflux` | `Cluster` | `miniflux-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/miniflux.tf` |
| `mnemo` | `Cluster` | `mnemo-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/daimyo.tf` |
| `nextcloud` | `Cluster` | `nextcloud-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nextcloud` | `Deployment` | `nextcloud-redis` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `nix-cache` | `Cluster` | `nix-cache-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `openwebui` | `Cluster` | `openwebui-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `orion` | `Cluster` | `orion-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/orion.tf` |
| `osemu-ehis-farms` | `Deployment` | `wp-db` | `osemu-ehis-farms` (`unowned`) | 1 | No | Yes | `E/E/U/E` | `unowned` |
| `pharos` | `Cluster` | `pharos-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/daimyo.tf` |
| `pop` | `Cluster` | `pop` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/pop.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `pop` | `Deployment` | `pop-clamd` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `pop` | `Deployment` | `pop-postgrest` | `aether` (`k8s-apps`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `sourcegull` | `Cluster` | `sourcegull-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/sourcegull.tf` |
| `temporal` | `Cluster` | `temporal-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `turmeric` | `Cluster` | `turmeric-cnpg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/meridian.tf` |
| `ups-management` | `Deployment` | `ups-management` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ups.tf` |
| `x-bridge` | `Cluster` | `x-bridge-pg` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/x_bridge.tf` |
| `yourspotify` | `StatefulSet` | `yourspotify-mongo` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/yourspotify.tf` |

### Kata MicroVM Guests (`kata-reclaim`) (4)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `daimyo-system` | `StatefulSet` | `daimyo-molecule` | `daimyo` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/U` | `tofu/k8s-apps/daimyo.tf` |
| `metatron-probes` | `CronJob` | `metatron-tailscale-guest-probe` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/P/U` | `tofu/k8s-apps/metatron_probes.tf` |
| `personal-tasks` | `KataSandbox` | `daimyo-task-sandbox` | `daimyo` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/U` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/litellm.tf` |
| `personal-tasks` | `KataSandbox` | `dev-sandbox` | `daimyo` (`k8s-apps`) | 2 | No | Yes | `E/E/P/U` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/litellm.tf` |

### vCluster Tenant Workloads (`vc-seven30`) (47)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `vc-seven30` | `CronJob` | `metatron-assumed-breach-probe` | `seven30` (`k8s-platform`) | 0 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `StatefulSet` | `seven30` | `seven30` (`k8s-platform`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `cnpg-system/cnpg-cloudnative-pg` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `crossplane-system/crossplane` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `crossplane-system/crossplane-rbac-manager` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `crossplane-system/provider-keycloak-31847a0a0f10` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/caddy-ingress` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/demo-api` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/demo-web` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/external-secrets` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/external-secrets-cert-controller` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/external-secrets-webhook` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/hermes` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/kodak-playground` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/metabase` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/metabase-mcp` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/opendesign` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/otel-gateway` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/outline` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/outline-redis` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/reloader-reloader` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/sairo` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `default/vaultwarden` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `gitlab-agent/gitlab-agent-v2` | `seven30` (`vcluster-tenant`) | 2 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `keda-system/keda-admission-webhooks` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `keda-system/keda-operator` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `keda-system/keda-operator-metrics-apiserver` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `kube-system/coredns` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `kube-system/metrics-server` | `seven30` (`vcluster-tenant`) | 2 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/apprise` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/buyerfact-sandbox` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/callbook-sandbox` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/corridor-sandbox` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/crucible-admin` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/foundry-web` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/kestra-event-intake-demo-link-check` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/kestra-standalone` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/meridian` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/nack` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/nats` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/nats-box` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/nats-exporter` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/otel-scraper` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/phoenix` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/postgres-seven30` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/relay` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |
| `vc-seven30` | `VClusterSyncedWorkload` | `seven30/routefit-sandbox` | `seven30` (`vcluster-tenant`) | 1 | No | Yes | `E/E/P/E` | `tofu/k8s-platform/vcluster.tf` |

### CronJobs & Scheduled Batch Workloads (29)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `coder` | `CronJob` | `db-backup-coder` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/coder.tf` |
| `daimyo-memory-eval` | `CronJob` | `memory-eval` | `daimyo` (`k8s-apps`) | 0 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/daimyo_memory_eval.tf` |
| `daimyo-memory-eval` | `CronJob` | `memory-eval-longmemeval` | `daimyo` (`k8s-apps`) | 0 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/daimyo_memory_eval.tf` |
| `dawarich` | `CronJob` | `db-backup-dawarich` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/dawarich.tf`, `tofu/k8s-apps/db_backups.tf` |
| `descheduler` | `CronJob` | `descheduler` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-platform/descheduler.tf` |
| `frame-gallery` | `CronJob` | `frame-gallery` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/frame_gallery.tf` |
| `immich` | `CronJob` | `db-backup-immich` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `kube-system` | `CronJob` | `volume-snapshot-critical` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `CronJob` | `volume-snapshot-standard` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kubescape` | `CronJob` | `kubevuln-scheduler` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/metatron_probes.tf` |
| `litellm` | `CronJob` | `db-backup-litellm` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/litellm.tf` |
| `litellm` | `CronJob` | `db-backup-prune` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/litellm.tf` |
| `matrix` | `CronJob` | `db-backup-matrix` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/matrix.tf` |
| `metatron` | `CronJob` | `metatron-refresh-dicts` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/metatron.tf` |
| `metatron` | `CronJob` | `metatron-sync-tailscale` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/metatron.tf` |
| `metatron-probes` | `CronJob` | `metatron-assumed-breach-probe` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/metatron_probes.tf` |
| `metatron-probes` | `CronJob` | `metatron-kyverno-badpods-regression` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/metatron_probes.tf` |
| `miniflux` | `CronJob` | `db-backup-miniflux` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/miniflux.tf` |
| `nextcloud` | `CronJob` | `db-backup-nextcloud` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `openwebui` | `CronJob` | `db-backup-openwebui` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/cnpg_adopted.tf`, `tofu/k8s-apps/cnpg_backups.tf` |
| `osemu-ehis-farms` | `CronJob` | `nextcloud-sync` | `osemu-ehis-farms` (`unowned`) | 0 | No | Yes | `E/E/U/P` | `unowned` |
| `pop` | `CronJob` | `metatron-assumed-breach-probe` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/cnpg_backups.tf`, `tofu/k8s-apps/metatron.tf` |
| `renovate` | `CronJob` | `renovate` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/renovate.tf` |
| `shdrch` | `CronJob` | `shdrch-image-generator` | `shdrch` (`unowned`) | 0 | No | Yes | `E/E/U/P` | `unowned` |
| `siren` | `CronJob` | `lute-backup` | `siren` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/siren.tf` |
| `temporal` | `CronJob` | `db-backup-temporal` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `topaz` | `CronJob` | `topaz-collector` | `aether` (`k8s-apps`) | 0 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/topaz.tf` |
| `wasmcloud-system` | `CronJob` | `aether-comfyui-reaper-tick` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/aether_wasm_hello.tf`, `tofu/k8s-apps/comfyui_reaper.tf` |
| `yourspotify` | `CronJob` | `db-backup-yourspotify` | `aether` (`k8s-apps`) | 0 | No | Yes | `E/E/U/P` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-apps/yourspotify.tf` |

### DaemonSets & Node Agents (18)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `ceph-csi-cephfs` | `DaemonSet` | `ceph-csi-cephfs-nodeplugin` | `aether` (`k8s-platform`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi_fs.tf` |
| `daimyo-system` | `DaemonSet` | `daimyo-prepull` | `daimyo` (`k8s-apps`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf` |
| `deskplane` | `DaemonSet` | `deskplane-android-prepull` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/deskplane.tf` |
| `gpu-system` | `DaemonSet` | `dcgm-exporter` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/nvidia.tf` |
| `gpu-system` | `DaemonSet` | `nvidia-device-plugin` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/nvidia.tf` |
| `gpu-system` | `DaemonSet` | `nvidia-device-plugin-mps-control-daemon` | `aether` (`k8s-platform`) | 0 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/nvidia.tf` |
| `istio-system` | `DaemonSet` | `istio-cni-node` | `aether` (`k8s-platform`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf`, `tofu/k8s-platform/istio.tf` |
| `istio-system` | `DaemonSet` | `ztunnel` | `aether` (`k8s-platform`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf`, `tofu/k8s-platform/istio.tf` |
| `kube-system` | `DaemonSet` | `cilium` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `DaemonSet` | `cilium-envoy` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `DaemonSet` | `generic-device-plugin` | `aether` (`k8s-platform`) | 4 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kubescape` | `DaemonSet` | `node-agent` | `aether` (`k8s-apps`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `observability` | `DaemonSet` | `node-exporter` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/node_exporter.tf`, `tofu/k8s-platform/otel_collector.tf` |
| `observability` | `DaemonSet` | `otel-daemonset-opentelemetry-collector-agent` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/otel_collector.tf` |
| `observability` | `DaemonSet` | `otel-profiler` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/otel_collector.tf` |
| `system` | `DaemonSet` | `ceph-csi-rbd-nodeplugin` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi.tf` |
| `system` | `DaemonSet` | `csi-nfs-node` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi.tf` |
| `tetragon` | `DaemonSet` | `tetragon` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/otel_collector.tf`, `tofu/k8s-platform/security_observability.tf` |

### Platform Controllers & Control Plane (62)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `aether-k8s-arch-labeler` | `Deployment` | `aether-k8s-arch-labeler` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/aether_k8s_arch_labeler.tf`, `tofu/k8s-platform/kyverno.tf` |
| `aether-k8s-node-remediator` | `Deployment` | `aether-k8s-node-remediator` | `node-remediator` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/node_remediation.tf` |
| `agent-sandbox-system` | `Deployment` | `agent-sandbox-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/agent_sandbox.tf` |
| `ceph-csi-cephfs` | `Deployment` | `ceph-csi-cephfs-provisioner` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi_fs.tf` |
| `cert-manager` | `Deployment` | `cert-manager` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf` |
| `cert-manager` | `Deployment` | `cert-manager-cainjector` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf` |
| `cert-manager` | `Deployment` | `cert-manager-istio-csr` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf` |
| `cert-manager` | `Deployment` | `cert-manager-webhook` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf` |
| `cert-manager` | `Deployment` | `step-issuer` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf` |
| `cloud-audit` | `Deployment` | `vigil` | `platform` (`k8s-platform`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-platform/cloud_audit.tf` |
| `cnpg-system` | `Deployment` | `cnpg-cloudnative-pg` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cnpg.tf` |
| `cnpg-system` | `Deployment` | `plugin-barman-cloud` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cnpg.tf` |
| `daimyo-system` | `Deployment` | `daimyo-server` | `daimyo` (`k8s-apps`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/daimyo.tf` |
| `external-secrets` | `Deployment` | `external-secrets` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/external_secrets.tf` |
| `external-secrets` | `Deployment` | `external-secrets-cert-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/external_secrets.tf` |
| `external-secrets` | `Deployment` | `external-secrets-webhook` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/external_secrets.tf` |
| `gitlab-agent` | `Deployment` | `gitlab-agent-v2` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/gitlab_agent.tf`, `tofu/k8s-platform/vcluster.tf` |
| `gitlab-runner` | `Deployment` | `gitlab-runner-k8s` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/buildkit_rootless.tf`, `tofu/k8s-platform/gitlab_runner.tf` |
| `globalping` | `Deployment` | `globalping-probe` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/globalping.tf` |
| `goldilocks` | `Deployment` | `goldilocks-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/goldilocks.tf` |
| `goldilocks` | `Deployment` | `goldilocks-dashboard` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/goldilocks.tf` |
| `goldilocks` | `Deployment` | `vpa-recommender` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/goldilocks.tf` |
| `grafana` | `Deployment` | `grafana` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/grafana.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `headlamp` | `Deployment` | `headlamp` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/headlamp.tf` |
| `hyperdx` | `Deployment` | `hyperdx` | `aether` (`k8s-platform`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-platform/hyperdx.tf` |
| `hyperdx` | `Deployment` | `mongodb-kubernetes-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/hyperdx.tf` |
| `istio-system` | `Deployment` | `istiod` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cert_manager.tf`, `tofu/k8s-platform/istio.tf` |
| `kestra` | `Deployment` | `kestra-standalone` | `aether` (`k8s-platform`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-platform/kestra.tf` |
| `kube-system` | `Deployment` | `cilium-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `Deployment` | `coredns` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `Deployment` | `hubble-relay` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `Deployment` | `hubble-ui` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/hubble_ui.tf`, `tofu/k8s-platform/cilium.tf` |
| `kube-system` | `Deployment` | `metrics-server` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/metrics_server.tf`, `tofu/k8s-platform/cilium.tf` |
| `kube-system` | `Deployment` | `snapshot-controller` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `StaticPod` | `kube-apiserver` | `aether` (`k8s-platform`) | 3 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `StaticPod` | `kube-controller-manager` | `aether` (`k8s-platform`) | 3 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kube-system` | `StaticPod` | `kube-scheduler` | `aether` (`k8s-platform`) | 3 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/cilium.tf`, `tofu/k8s-platform/hubble_ui.tf` |
| `kubescape` | `Deployment` | `kubevuln` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `kubescape` | `Deployment` | `operator` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `kubescape` | `Deployment` | `storage` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/metatron_probes.tf` |
| `kyverno` | `Deployment` | `kyverno-admission-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kyverno.tf` |
| `kyverno` | `Deployment` | `kyverno-background-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kyverno.tf` |
| `kyverno` | `Deployment` | `kyverno-cleanup-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kyverno.tf` |
| `kyverno` | `Deployment` | `kyverno-reports-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kyverno.tf` |
| `nix-cache` | `Deployment` | `attic` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `nix-cache` | `Deployment` | `ncps` | `aether` (`k8s-apps`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `node-healthcheck-operator-system` | `Deployment` | `node-healthcheck-controller-manager` | `aether` (`k8s-platform`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/node_remediation.tf` |
| `observability` | `Deployment` | `grafana-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/grafana_operator.tf`, `tofu/k8s-platform/otel_collector.tf` |
| `observability` | `Deployment` | `kube-state-metrics` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/kube_state_metrics.tf`, `tofu/k8s-platform/otel_collector.tf` |
| `observability` | `Deployment` | `otel-cluster-opentelemetry-collector` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/otel_collector.tf` |
| `system` | `Deployment` | `ceph-csi-rbd-provisioner` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi.tf` |
| `system` | `Deployment` | `csi-nfs-controller` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi.tf` |
| `system` | `Deployment` | `reloader-reloader` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/ceph_csi.tf` |
| `temporal` | `Deployment` | `temporal-server` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `temporal` | `Deployment` | `temporal-ui` | `aether` (`k8s-apps`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/db_backups.tf`, `tofu/k8s-platform/cnpg_backups.tf` |
| `tetragon` | `Deployment` | `tetragon-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/otel_collector.tf`, `tofu/k8s-platform/security_observability.tf` |
| `trivy-system` | `Deployment` | `trivy-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/security_observability.tf` |
| `trivy-system` | `StatefulSet` | `trivy-server` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/security_observability.tf` |
| `wasmcloud-system` | `Deployment` | `hostgroup-daimyo` | `aether` (`k8s-platform`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/aether_wasm_hello.tf`, `tofu/k8s-apps/comfyui_reaper.tf` |
| `wasmcloud-system` | `Deployment` | `hostgroup-default` | `aether` (`k8s-platform`) | 2 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/aether_wasm_hello.tf`, `tofu/k8s-apps/comfyui_reaper.tf` |
| `wasmcloud-system` | `Deployment` | `hostgroup-ops` | `aether` (`k8s-platform`) | 1 | Yes | Yes | `E/E/E/E` | `tofu/k8s-apps/aether_wasm_hello.tf`, `tofu/k8s-apps/comfyui_reaper.tf` |
| `wasmcloud-system` | `Deployment` | `runtime-operator` | `aether` (`k8s-platform`) | 1 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/aether_wasm_hello.tf`, `tofu/k8s-apps/comfyui_reaper.tf` |

### Dynamic & Ephemeral Runtime Workloads (2)

| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- |
| `deskplane` | `DeskplaneSession` | `deskplane-session` | `aether` (`k8s-apps`) | 2 | No | Yes | `E/E/U/E` | `tofu/k8s-apps/daimyo.tf`, `tofu/k8s-apps/deskplane.tf` |
| `gitlab-runner` | `GitLabRunnerJob` | `gitlab-runner-job` | `aether` (`k8s-platform`) | 8 | No | Yes | `E/E/U/E` | `tofu/k8s-platform/buildkit_rootless.tf`, `tofu/k8s-platform/gitlab_runner.tf` |

_Signal shorthand (`M/L/T/P` = Metrics/Logs/Traces/Profiles): `E` = Expected, `P` = Partial, `G` = Gap (planned), `U` = Unavailable by design (see category rationale and `config/observability-inventory.yaml`)._

## Newly Discovered, Legacy, Guest, & Unowned Workloads

Workloads running in the cluster without a dedicated Aether `tofu/k8s-platform/` or `tofu/k8s-apps/` workload manifest (including legacy namespaces pending teardown, guest client sites, and ephemeral/dynamic pods):

| Namespace | Kind | Workload | Owner | Tier | Running Pods | Classification Reason |
| --- | --- | --- | --- | --- | ---: | --- |
| `colony-dev` | `Deployment` | `colonyd` | `colony` | `guest` | 0 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |
| `deskplane` | `DeskplaneSession` | `deskplane-session` | `aether` | `agent` | 2 | Dynamic/ephemeral runtime workload (DeskplaneSession) outside static controller IaC |
| `gitlab-runner` | `GitLabRunnerJob` | `gitlab-runner-job` | `aether` | `platform` | 8 | Dynamic/ephemeral runtime workload (GitLabRunnerJob) outside static controller IaC |
| `globalping` | `Deployment` | `globalping-probe` | `aether` | `guest` | 1 | Guest-tier workload; verify ownership and telemetry trust boundary |
| `minos` | `Deployment` | `minos` | `minos` | `guest` | 1 | Guest-tier workload; verify ownership and telemetry trust boundary |
| `osemu-ehis-farms` | `CronJob` | `nextcloud-sync` | `osemu-ehis-farms` | `guest` | 0 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |
| `osemu-ehis-farms` | `Deployment` | `cloudflared` | `osemu-ehis-farms` | `guest` | 2 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |
| `osemu-ehis-farms` | `Deployment` | `wordpress` | `osemu-ehis-farms` | `guest` | 1 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |
| `osemu-ehis-farms` | `Deployment` | `wp-db` | `osemu-ehis-farms` | `guest` | 1 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |
| `shdrch` | `CronJob` | `shdrch-image-generator` | `shdrch` | `guest` | 0 | Namespace/workload has no Aether OpenTofu manifest (legacy or external workload) |

## Repeatable Verification Tests per Category

### Kubernetes Categories

| Category | Repeatable Verification Test |
| --- | --- |
| `cronjob_batch` | Trigger or observe a scheduled run; verify Job pod appears in census history_pods, emits completion metrics and logs (and OTLP batch root span when instrumented), and does not fail checks for missing inbound HTTP server spans. |
| `daemonset_agent` | Confirm DaemonSet pod scheduled on every eligible node (amd64 + arm64 where applicable), kubeletstats + self-telemetry metrics, node-local logs, and host/container eBPF CPU accounting without self-tracing feedback loops. |
| `database_or_appliance` | Run a client query from a traced caller; verify exporter/CNPG metrics in otel_metrics_*, service logs in otel_logs, eBPF CPU samples on the database pod UID, and client DB span from the calling service (appliances do not emit server traces). |
| `dynamic_or_ephemeral` | Observe an active session or CI job pod; verify pod UID appears in kubeletstats/logs during its lifetime and rolls cleanly into census prior/history accounting on termination without IP-reuse misattribution. |
| `first_party_app` | Send a read-only request with W3C traceparent (plus an unparented request) to the service endpoint; verify 1 server span with correct service.namespace/service.name/k8s.pod.uid, matching TraceId+SpanId in otel_logs, kubeletstats+app metrics, and eBPF CPU samples under active load. |
| `kata_microvm_guest` | Run a task inside the Kata microVM; verify guest metrics/logs and guest-local OTLP traces (e.g. daimyo-sidecar / daimyo-molecule) arrive with k8s.pod.uid, while confirming host eBPF classifies VM overhead under kata_hypervisor (never misattributed as guest-internal stacks). |
| `platform_controller` | Verify controller metrics (Prometheus scrape / kubeletstats), structured controller logs in otel_logs, and eBPF CPU attribution in otel.profile_cpu_by_workload; confirm control-plane/operator health without injecting sidecars into core loops. |
| `third_party_app` | Exercise a normal HTTP/RPC request through home/public gateway or service port; verify kubeletstats metrics, stdout/stderr file logs in otel_logs, eBPF CPU profile attribution by k8s.pod.uid, and either gateway/auto/OBI boundary spans (or documented native SDK spans when present). |
| `vcluster_tenant` | Verify host-cluster kubeletstats, node file logs, and eBPF profiles attribute synced vc-* pods on the host cluster; verify tenant-internal traces route through the vCluster otel-gateway without cross-tenant identity collisions. |

### Non-Kubernetes Host Categories

| Host Category | Repeatable Verification Test |
| --- | --- |
| `cloud_vm` | Verify site_metrics_exporters (node_exporter + wireguard_exporter) scrape over WireGuard and journal logs ship to monitoring-stack; on link verify public Caddy edge propagation and header stripping. |
| `cloud_vm_airgapped` | Verify zero inbound ports and zero OTel/ClickHouse connectivity; validate signed outside-in sweep bundles in OCI metatron-morpheus-out bucket via metatron_morpheus_sync. |
| `fedora_kvm_vm` | Verify Ansible vm_monitoring_agent ships hostmetrics, gitlab-stream metrics (:9095), and journal logs to ClickHouse. |
| `nixos_kvm_vm` | Verify guest aether.otel-agent ships hostmetrics, Prometheus scrapes, and journal/file logs to monitoring-stack; on gateways verify Caddy tracing module and header sanitization separately before enabling trace export. |
| `proxmox_hypervisor` | Verify host_monitoring_agent metrics + journal logs + PVE exporter metrics in ClickHouse; confirm hypervisor-level kernel profiling accounts for both host processes and child LXC cgroups with zero LXC-side double sampling. |
| `proxmox_lxc_shared_kernel` | Verify aether.otel-agent (or vm_monitoring_agent on backup-stack) ships metrics and service/journal logs; assert NO eBPF CPU profiler runs inside the LXC (CPU profiling owned exclusively by parent Proxmox hypervisor). |
| `talos_k8s_node` | Verify Ready node status, otel-daemonset agent + otel-profiler + node-exporter + Talos KmsgLogConfig (:5140) all emit fresh rows in ClickHouse and pass `task ctl -- cpu --json`. |
| `vyos_router_vm` | Verify configure_otel.yml + vyos_exporter metrics and router syslog/journal logs arrive in ClickHouse; no app traces expected. |

### Regenerating This Inventory & Running the Census

```sh
nix develop --command python3 scripts/generate-observability-inventory.py
nix develop --command python3 scripts/otel-fleet-census.py --window-minutes 60
```
