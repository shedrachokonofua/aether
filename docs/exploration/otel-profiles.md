# Continuous CPU profiling on Talos

**Proposal, 2026-12-12.** Use one dedicated OTel eBPF DaemonSet on all
eight Talos nodes, including the control planes and Raspberry Pis. Keep
on-demand kubelet pprof for focused investigation of `Talos Node Kernel CPU
Above User CPU`. The kernel tests below ran offline. The cluster still
uses the Talos default for kernel pointer visibility.

## Which question can each approach answer?

| Question | Collection method | Boundary |
| --- | --- | --- |
| Is kubelet spending CPU reading cgroup statistics? | Use the [on-demand kubelet task](../monitoring.md#talos-kubelet-cpu-profiles). | Covers the capture window. Includes system calls made by kubelet. |
| Which processes and kernel stacks are busy during a spike? | One OTel eBPF profiler per node, sampling on-CPU stacks. | Shared-kernel containers and host processes. Quiet or short-lived tasks can have no samples. |
| Where are allocations, lock waits or guest CPU costs coming from? | Add runtime-specific profiling to selected applications or collect inside the relevant guest. | CPU sampling alone cannot answer these questions. |

On `talos-mouse`, kubelet accounted for about 45% of node system time in
two short windows. Two 60-second profiles attributed 66.8% and 66.1% of
sampled **kubelet CPU** to cAdvisor housekeeping. These percentages use
different denominators. They do not establish the cause of the entire node
ratio or implicate the Prometheus scrape interval.

## Talos kernel compatibility

All eight nodes reported Talos 1.14.2, Linux 6.18.54-talos,
`kernel.kptr_restrict=2`, `kernel.perf_event_paranoid=3` and
`kernel.unprivileged_bpf_disabled=1`. The [profiler](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/tracer/tracer.go)
requires [kernel symbols](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/kallsyms/kallsyms.go)
during startup.

We booted both checksum-verified [Talos release kernels](https://github.com/siderolabs/talos/releases/tag/v1.14.2)
under QEMU with a minimal initramfs, no network or persistent disks, and the
matching architecture's stock OTel eBPF profiler 0.167.0 binary. The receiver
sampled at 19 Hz and reported every three seconds to a local debug exporter. A Go process running as UID 1001 read `/proc/stat`.
These tests exercised the actual BPF programs. The guests did not run
Talos userspace, Kubernetes, a container runtime or the other node agents.

| Guest configuration | Result on both amd64 and arm64 |
| --- | --- |
| `kptr_restrict=2`, all capabilities | Startup failed with `unable to read kallsyms addresses`. Zero visible addresses out of 175,587 on amd64 and 99,089 on arm64. |
| `kptr_restrict=1`, no `SYSLOG` | Same failure. |
| `1` with symbol access, no tracefs or debugfs | Attachment to `sched_process_free` failed. |
| `1`, read-only tracefs, 8 MiB memlock limit, no `SYS_RESOURCE` | Startup failed while raising the memlock limit. |
| `1`, read-only tracefs, `BPF`, `PERFMON`, `SYSLOG`, `SYS_RESOURCE` | Kernel frames included `vfs_read`. No named Go test functions. |
| Add `SYS_PTRACE` | The process path was visible. No named Go test functions. |
| Add only `DAC_READ_SEARCH` to those five | Still no named Go test functions. |
| Add only `CHECKPOINT_RESTORE` to those five | Both `main.readStats` and `vfs_read` appeared. No `SYS_ADMIN` required. |

## Proposed security configuration

**Core stack.** Add one entry to the common `machine.sysctls` map in
[`talos_machine_configuration_apply.this`](../../tofu/home/talos_cluster.tf)
when enabling the DaemonSet. The repo uses the v1.12 machine config
contract. Synthetic control-plane and worker configs with this patch
passed `talosctl validate --mode metal`.

At commit `409a0efe`, comparing `yuba plan --fast core` with and without
this line showed eight additional in-place Talos configuration updates
and no additional creates, replacements or deletes. Both previews also
included five unrelated actions, including stopping `nix_builder`.
Review a fresh core plan before deployment. Neither preview was applied.

```hcl
"kernel.kptr_restrict" = "1"
```

[Talos applies explicit settings ahead of its defaults](https://github.com/siderolabs/talos/blob/v1.14.2/internal/app/machined/pkg/controllers/runtime/kernel_param_spec.go)
and warns about overriding this hardening setting. At `1`,
[Linux checks for SYSLOG in the initial user namespace](https://github.com/torvalds/linux/blob/v6.18/kernel/ksyms_common.c)
when opening kallsyms. This change affects **every qualifying reader on
the node**, including existing fully privileged workloads. Leave perf,
unprivileged BPF, Yama and SELinux settings unchanged.

**Platform stack.** Set `hostPID: true` on the profiler DaemonSet. Mount
`/sys/kernel/tracing` read-only at the same path. All eight hosts already
expose `events/sched/sched_process_free/id` there. Use a read-only root
filesystem, no privilege escalation and `privileged: false`. Drop all
capabilities and add only the tested set below. These capabilities still
give substantial access to other processes. Keep the ordinary collectors
separate. Test `RuntimeDefault` under the actual container runtime before
claiming full pod compatibility.

### Proposed container security context

```yaml
runAsUser: 0
privileged: false
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
seccompProfile:
  type: RuntimeDefault
capabilities:
  drop: [ALL]
  add: [BPF, PERFMON, SYSLOG, SYS_RESOURCE, SYS_PTRACE, CHECKPOINT_RESTORE]
```

The profiler [opens process mappings through map_files](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/process/process.go).
Check symbol resolution on a non-root workload as well as host kernel
frames. One short arm64 run with the six capabilities missed the Go
functions. A 20-second run captured them. Collector readiness alone
cannot verify application coverage.

**Coverage.** Shared-kernel pods and Talos host processes are in scope.
The inventory included four containers in `kata-reclaim` pods.
[Kata uses a VM](https://github.com/kata-containers/kata-containers/blob/main/docs/design/architecture/README.md).
The host sees the VM process. Guest functions need an in-guest profiler.
GPU kernels need separate tooling.

## Proposed deployment boundaries

1. **Ordinary telemetry.** Test a single pinned Contrib release for the
   existing Kubernetes DaemonSet, cluster Deployment and central Collector.
   [Contrib](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-contrib/manifest.yaml)
   includes pprof and ClickHouse. Regression-test existing metrics,
   labels, logs, traces and [exporter batching](https://github.com/open-telemetry/opentelemetry-collector-contrib/releases/tag/v0.167.0).
2. **Node-wide sampling.** Use the same release number with the separate
   [eBPF distribution](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-ebpf-profiler/manifest.yaml).
   Isolate the [host process visibility and elevated access](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/cmd/otelcol-ebpf-profiler/local.example.yaml)
   in a dedicated DaemonSet in `tofu/k8s-platform/`. Give it a dedicated
   service account, constrained egress and no general OTLP listener.
   A custom Collector build could combine roles, but every node telemetry
   agent would then share those privileges and the profiler's failure modes.
3. **Attribution.** Use [container IDs obtained from cgroups](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/process/process.go)
   for [Kubernetes association](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/k8sattributesprocessor/README.md).
   Extract container ID/name, pod UID, namespace, node and stable workload
   identity. Verify multi-container pods, rollouts, vCluster mappings and
   host tasks. Keep unmatched samples separate. Associating by sender IP
   can mislabel the entire node as the profiler pod.
4. **Ingestion.** Reuse the central Collector in
   `nix/hosts/monitoring-stack/collector.nix` with a separately authenticated
   profiles pipeline, bounded queue and controlled batching. The current
   local pilot listens on loopback and uses SSH for publishing. It cannot
   receive DaemonSet pushes as configured. Verify authenticated routing,
   backpressure and recovery before enabling cluster senders. Avoid
   accepting profiles on the general unauthenticated OTLP endpoint.
5. **Storage and access.** Keep ClickHouse. Use a short-lived
   profiles table, an insert-only writer and explicit admin-only reads. Broad
   `otel.*` grants exist in `nix/hosts/monitoring-stack/clickhouse.nix`.
   Test denied reads with a tenant and an unrelated reader. Never collect
   environment variables. Review paths, addresses and symbol names before
   allowing Grafana or incident agents to query raw profiles. Prefer an
   aggregate view for investigations.

## Collector and storage tests

These additional checks ran locally with isolated containers.

- The 0.167.0 ARM64 profiler image passed configuration validation for
  `profiling`, 19 Hz, 15-second reporting and node-filtered Kubernetes
  attributes associated by container ID. Live Kubernetes attachment and
  metadata association remain untested.
- Contrib 0.167.0 accepted a synthetic eBPF-shaped OTLP payload and a
  synthetic pprof capture converted by 0.167.0. Both reached ClickHouse
  26.8.55.16 using the pilot's `43-otel-profiles.sql` table definition.
  Replaying the saved 0.166.0 kubelet JSON returned HTTP 400 because the
  initial mapping table entry was absent. Coordinate producer and receiver
  upgrades and retain the original pprof input during migration tests.
- The pilot Grafana dashboard filters for kubelet CPU nanoseconds.
  [Node sampling](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/tracer/systemconfig.go)
  uses sample counts with a CPU period. The [reporter](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/reporter/internal/pdata/generate.go)
  can leave values empty. Three timestamps at a period of 52,631,578 ns
  yielded 157,894,734 estimated CPU ns in the fixture. Build separate queries
  in `tofu/k8s-platform/grafana_assets/` and validate stack order and self
  time. For that specific eBPF format use the following expression.

```sql
SELECT ResourceAttributes['k8s.node.name'] AS node,
       sum(length(TimestampsUnixNano) * Period) / 1e9 AS estimated_cpu_seconds
FROM otel.otel_profiles
WHERE Timestamp > now() - INTERVAL 15 MINUTE
  AND SampleType = 'samples' AND SampleUnit = 'count'
  AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
  AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0
GROUP BY node
ORDER BY estimated_cpu_seconds DESC
LIMIT 20
```

## Capacity and rollout decision

The hour ending around 21:21 UTC on December 12 showed about 18.1 busy
cores across 88 logical CPUs, summing node-exporter user, nice, system,
IRQ and softirq deltas. At 19 Hz that suggests roughly 30 million non-idle
sampling opportunities per day. At full utilization the corresponding
figure is 144 million. Aggregation and losses affect actual output.

For seven days at that observed load, **100 bytes per event would take
19 GiB and 500 bytes would take 97 GiB**. Both are sensitivity examples.
Measure merged bytes per timestamp, insert rate, part counts, collector
queues and query latency on real data. The kubelet pprof storage estimate
does not transfer to eBPF.

Use the existing `aether-node-agent` priority class. The Pi workers had
94–99% of allocatable memory requested, roughly 1.2–1.4 GiB available
each and no MemoryPressure. Preemption can make room for the DaemonSet.
Check that displaced pods reschedule. Requests alone do not warrant
excluding the Pis.

Deploy the authenticated receiver first, then the core sysctl and one
cluster-wide DaemonSet through yuba. Check all eight nodes for profile
delivery, named kernel and application frames, correct pod association,
access restrictions and coexistence with Cilium, Tetragon and Kubescape.
Compare node CPU, BPF memory, agent RSS and telemetry loss over comparable
24-hour windows. For rollback, remove the DaemonSet through the platform
stack, remove the override through core and verify all eight nodes
return to `kernel.kptr_restrict=2`.
