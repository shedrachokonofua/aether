# Aether observability plan

For current implementation status, remaining work and acceptance tests, start with the [fleet handoff](agy-otel-handoff.md). This original proposal preserves the initial measurements.

**Proposed 12 December 2026 · One fleet release · No deployment implied**

The operator should be able to open an alert, see what changed, find a representative request, read its logs and identify where CPU went. Every link should explain its evidence. A sampled stack attributed to the active span is stronger evidence than a stack observed on the same pod in the same minute.

Keep ClickHouse as the store, Grafana as the front door and HyperDX as the secondary investigation UI. Retain the current monitoring VM as a single point of ingestion and storage. Document that failure domain and buffer bounded outages at the sources. High availability for the database is a separate capacity decision.

## What we measured

Read-only Kubernetes and Grafana ClickHouse queries on 12 December 2026. These are snapshots of running pods and received data. They exclude any telemetry that never arrived.

| Observation | Design consequence |
| --- | --- |
| Four amd64 and four arm64 Talos nodes. 388 running pods with 485 declared regular containers, four in Kata pods. | Target all eight nodes including control planes and Pis. At this snapshot 481 containers shared host kernels. This is an eligibility count. Inventory init containers, jobs, idle workloads and guests separately. |
| Eight ready node Collectors and one ready cluster Collector, all K8s distribution 0.118.0. | Preserve both jobs. The Helm chart version 0.114.0 in [otel_collector.tf](../../tofu/k8s-platform/otel_collector.tf) is independent of the image. |
| 22:43:56–23:43:56 UTC, 427,555 spans, 42,559 distinct traces, 18 service names. 1,552 traces included more than one service name. 206,876 spans carried service version. Zero carried pod UID in resource attributes. | Repair identity and test representative service boundaries. Single-service requests can be legitimate and many spans can come from outside Kubernetes. |
| Last 15 minutes of that window, 481 of 467,971 logs had a trace ID. All 261 distinct nonempty IDs matched stored traces. | Preserve existing links. Measure application request logs separately from journal, audit and network logs. |
| 255,600 histogram rows in those 15 minutes. Of 51 distinct nonempty ncps exemplar trace IDs, 45 matched stored traces. Hubble emitted an all-zero ID. | Reject invalid links. Report aged-out, missing and unmatched exemplars. Use the actual exemplar timestamp for lookup. |
| No visible otel.otel_profiles table through the Grafana viewer. The current checkout includes a loopback receiver and a kubelet pprof workflow. | Verify schema with the owner before migration. Treat the [profiling work](otel-profiles.md) as a tested proposal pending deployment. |

Trace lookup windows extended from 30 minutes before the endpoint for logs and two hours before it for exemplars through one minute after it. The longer window matters because scrapes can repeat old exemplars. The counts do not isolate whether an unmatched ID is due to age, sampling or loss.

## Target architecture

```text
Public Caddy → home Caddy → Istio ingress → application → RPC, database or job
Internal clients → home Caddy or directly to services

Talos × 8    node Collector ──────────┐
             OBI for uncovered apps ──┤
Cluster × 1  discovery and scrapes ───┼→ authenticated OTLP → central Contrib
Linux guests and hosts → local agents ┘                           │
                                                 traces, metrics, logs
Talos × 8 and eligible Linux kernels                               │
             dedicated CPU profiler → private profiles receiver   │
                                                ↓                 ↓
                                            ClickHouse → Grafana / HyperDX
                                                     → scoped incident evidence
```

Arrows show common paths. Internal calls can bypass both gateways. The public and home Caddy templates are distinct. Validate actual hops per route, including direct VM origins and vCluster routing. Do not count mesh transport visibility as an application span.

### 1. One release train, distinct jobs

Use [Collector 0.167.0](https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.167.0) as the integration baseline. Record the upstream version, component manifests, multi-architecture image digests, Helm chart version and host package hashes centrally. Recheck the latest release at implementation time. Keep SDKs, OBI, chart and Collector independently pinned. Promote their tested combination together.

- **Kubernetes node agent** keeps file logs, Hubble, host metrics, kubeletstats, cAdvisor and OTLP. Prefer the [K8s distribution](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-k8s/manifest.yaml) where the rendered component set fits. Preserve both existing OTLP service names. Test pod association through the service across nodes. Pair node-filtered caches with local routing or retain a cluster-wide cache.
- **Cluster singleton** owns events, cluster state and discovery scrapes. Compare cAdvisor, kube-state-metrics, node-exporter and OTel metrics before dropping any series. Preserve alert and autoscaling inputs. No duplicate singleton scrapes.
- **Central Contrib** owns ClickHouse export, policy, bounded queues and derived metrics. Its [Nix definition](../../nix/hosts/monitoring-stack/collector.nix) and pilot pin use 0.166.0. Replay all ordinary and special pipelines, including VyOS, Hubble and tailnet flows. Inspect [exporter batching changes](https://opentelemetry.io/blog/2026/collector-batching-migration/) and avoid double buffering. Do not enable tail sampling during initial coverage measurement. Keep complete synthetic traces and independent unsampled request counters.
- **Dedicated node profiler** uses the [eBPF distribution](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-ebpf-profiler/manifest.yaml). Isolate its host privileges. **OBI** runs separately for eligible traffic on all nodes, with an exclusion list derived from known SDK instrumentation. Validate its own access requirements and compatibility with the profiler. The [Contrib manifest](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-contrib/manifest.yaml) embeds an OBI module at v0.15.3. Do not assume parity with standalone OBI 1.0.1.
- **Outside Kubernetes** inventory each kernel, guest, OS and deployment owner from config and inventory. Reconcile the [NixOS agent](../../nix/modules/otel-agent.nix), [Ansible VM default 0.139.0](../../ansible/roles/vm_monitoring_agent/defaults/main.yml) and [VyOS default 0.142.0](../../ansible/playbooks/home_router/configure_otel.yml). Cover supported Linux hosts and VMs with host agents and a profiler per eligible kernel. Account for Podman and systemd workloads. Profile shared-kernel LXC from its host where supported. Use in-guest tooling for Kata and VMs. Retain native metrics, structured logs and probes on appliances, managed services and unsupported systems. Document exclusions and their owner.

### 2. Identity and trust

Maintain a versioned service catalog from workload manifests, releases and inventory. The join key for a logical service is environment, service namespace and stable service name. Emit service version, instance ID, cluster, workload, pod UID, container ID, node and host identity where applicable. Store build revision and deployment time. Keep logical tenant and physical vCluster identities separately. Preserve the seven30 mapping. Do not put trace IDs, pod UIDs, user IDs or raw paths into general metric dimensions.

The current node configuration accepts pod UID as an association input but omits it from extracted metadata. Its label transform covers metrics and logs. Add trace handling, preserve valid SDK identities, and use the downward API, verified pod association and owner metadata. Replace the namespace/pod fallback with a stable workload name. Use container ID for profiler association. A host process stays a host process. Track unknown, ambiguous and missing identity explicitly.

Use authenticated, encrypted transport between trust domains. Issue distinct client identities through existing PKI automation. Bind access to verified producers, restrict network paths, and test denial and certificate renewal. Enforce tenant ownership independently of client-supplied labels. Apply source-side minimization and central redaction before persistence. Keep credentials, payloads, query parameters, raw SQL values, prompts, completions, tool arguments and process environments out by default.

### 3. Trace ownership by boundary

- Enable [Caddy tracing](https://caddyserver.com/docs/caddyfile/directives/tracing) on application routes in the [public](../../ansible/playbooks/public_gateway_stack/caddy/Caddyfile.j2) and [home](../../ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2) gateways. Confirm the module in each build. Send OTLP/gRPC to an authorized receiver and parse traceID and spanID into native log fields. Preserve existing access-log scrubbing. Exclude ingest and health endpoints. At the public edge, establish trusted context before propagation, discard untrusted baggage and prevent clients from forcing arbitrary sampling. Verify actual ordering in Caddy.
- Preserve W3C trace context through Istio and internal proxies. Generate separate proxy spans only where the hop aids diagnosis. Test direct pod calls, remote-node traffic and a public request end to end. Use one owner per application boundary to avoid SDK, eBPF and proxy double counting.
- Use supported agents for Java, .NET, Node and Python. For owned Go builds use [compile-time instrumentation](https://opentelemetry.io/docs/zero-code/go/) where verified, plus native spans for meaningful work. For Rust use tracing with an OTel bridge, async-aware spans, extraction, injection and explicit flush. Keep public libraries vendor-neutral. Executables own SDK setup and deployment supplies OTLP configuration. Preserve release symbols and build IDs for representative Go and Rust binaries.
- Give background work a job lifetime. Test NATS propagation, retries, fan-in links, Temporal workflow replay and cancellation. Track AI models, tool names, usage, latency and outcome under a pinned [GenAI registry](https://github.com/open-telemetry/semantic-conventions-genai/releases/tag/v0.1.0). Add browser timing and fetch spans for owned frontends through a rate-limited, origin-restricted intake with no embedded private credential. Treat browser data as untrusted.
- Update the single Meridian skill in so/skills, observability-instrumentation, as part of implementation. Include language recipes, business-span criteria, bounded attribute examples and runnable success, error and async fixtures. Validate captured OTLP with [Weaver](https://github.com/open-telemetry/weaver/releases/tag/v0.29.0) plus behavioral assertions on parentage, duplicate spans, privacy and flushing. A valid schema cannot establish that a business operation was measured correctly.

#### Shared Rust telemetry workspace · rust-otel-kit

**Planned for implementation.** Use `rust-otel-kit` as the working repository name for an independently versioned, vendor-neutral Cargo workspace. The core package is `otel-kit`, imported as `otel_kit`. Keep framework dependencies optional so a CLI or worker can use the core alone.

| Proposed package | Responsibility |
| --- | --- |
| `otel-kit` | SDK lifecycle, configuration, tracing integration, log correlation and propagation |
| `otel-kit-tower` and `otel-kit-axum` | Shared HTTP middleware plus Axum route metadata, with one server span per request |
| `otel-kit-reqwest` | Outbound HTTP spans and context injection |
| `otel-kit-tonic` | gRPC client and server instrumentation |
| `otel-kit-testing` | In-memory capture and assertions for correlation, redaction and shutdown |

Include executable examples and public documentation. Recheck package and repository names under the intended owner before publishing. No names are reserved.

Four checked-out projects already repeat this work. Turmeric explicitly credits Daimyo's pattern. The manifests request OTel 0.32 in Turmeric and 0.33 in Daimyo, Cicada and Pop. Align compatible SDK and bridge versions during extraction and test each consumer's dependency graph.

| Existing code | Reuse or preserve |
| --- | --- |
| Pop, pop-sender/src/otel/pipeline.rs and pop-api/src/telemetry.rs | Start with the three-provider lifecycle and HTTP propagation tests. Keep application routes and MCP behavior in Pop. |
| Daimyo, daimyo-telemetry | Reuse context and JSON logging fixtures. Keep task-derived IDs and A2A policy local. |
| Turmeric, turmeric-telemetry | Reuse shutdown and in-memory testing patterns. Keep business metrics, role selection and product events local. |
| Cicada, bins/cicada/src/telemetry.rs | Preserve log-only operation when export is unavailable. Keep reconciler decisions in the application. |

The executable opts in once and owns a guard with explicit, bounded shutdown. Support standard OTEL environment configuration, composable tracing layers, W3C propagation, local structured logs, optional OTLP traces, metrics and logs, and optional HTTP middleware. Choose a single ingestion route for each log stream. Make installation explicit so a host can supply its own subscriber. Libraries continue to emit ordinary tracing events and spans. Keep application code independent of exporter types.

Require a clean public build without a private registry, lab endpoints, credentials or Aether-specific defaults. Before public consumers adopt it, ensure the dependency is publicly resolvable and cleared for redistribution. Deployment owns identity overrides, destinations and policy. Profiling remains external. The shared skill explains where to add meaningful operations and domain attributes.

Acceptance tests cover offline startup, unavailable Collector, graceful exit, concurrent async requests, propagated parentage, log correlation, duplicate prevention and redaction. Compare each existing app's emitted data with its fixtures before migration. Keep application-specific adapters where an extraction would change behavior. Publishing the crate is a separate decision.

Test optional Linux thread-context publication in rust-otel-kit against the pinned eBPF profiler. Qualify actual Tokio span transitions, context clearing and stored sample IDs before enabling it. Keep native correlation independent of OBI.

#### Lute telemetry rewrite

Include `so/lute` as a consumer of `rust-otel-kit`. The deployed [telemetry module](https://gitlab.home.shdr.ch/so/lute/-/blob/bcea028985b239268fa47c1804bcc468a8e316e0/core/src/telemetry.rs#L123-125) constructs `coupe/core` as the tracer scope. [Settings](https://gitlab.home.shdr.ch/so/lute/-/blob/bcea028985b239268fa47c1804bcc468a8e316e0/core/src/settings.rs#L142-143) default the service namespace to `lute` but the resource builder omits it. The live trace IP matched the Lute core pod in the siren namespace.

- Replace the hardcoded tracer prefix with a stable module scope. Propose `service.name=lute-core` and `service.namespace=lute`, retaining `k8s.namespace.name=siren` independently. Attach build version and pod UID. Preserve historical dashboard lookups for the old service and scope.
- Give each RPC, scheduled execution and consumed event its own appropriate trace boundary. Test parent propagation, links, retries and concurrent tasks. Verify the origin of the four long-lived trace IDs before attributing a cause.
- [SQLite read and write acquisition](https://gitlab.home.shdr.ch/so/lute/-/blob/bcea028985b239268fa47c1804bcc468a8e316e0/core/src/sqlite.rs#L206-229) holds span guards across await. Use [async-aware instrumentation](https://docs.rs/tracing/latest/tracing/struct.Span.html#in-asynchronous-code). Replace routine acquisition spans with wait histograms and error counters by pool. Preserve trace-linked evidence for slow waits and failures.
- Verify that one job never inherits another job's active span. Test shutdown and flush for logs, metrics and traces, verify one copy of each request log, and compare trace volume per operation before and after. Keep the application changes in the Lute repository.

### 4. Component decisions

See the [eight capability decisions and local processor tests](otel-capabilities.md). Inspect the long-lived coupe/core trace IDs before considering lossy processing. Use query-time aggregation for repeated siblings. Keep Isolation Forest offline until evaluated against labelled incidents.

Reviewed the [Explorer component index](https://explorer.opentelemetry.io/collector/components) against the three pinned release manifests. A catalog entry alone does not establish distribution inclusion or per-signal stability. These are proposed placements. Use the released binaries' component lists, rendered config validation and fixture replay as the final compatibility check.

| Decision | Where and why | Test or constraint |
| --- | --- | --- |
| Extend [k8sattributes](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/k8sattributesprocessor), resource detection and OTTL | Node and host identity. Profile association by container ID. | Profile support is development. Test rescheduled pods, two containers in one pod, unmatched and host samples. |
| Use [redaction](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/redactionprocessor) and explicit field allowlists | Supported traces, metrics and logs at source and before central export. | Send synthetic markers through attributes, bodies, URLs and exception text. Check persisted data and queue handling. The profiler distribution lacks this processor. Minimize its output at source. |
| Use [file_storage](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/extension/storage/filestorage) | Persist file offsets and selected exporter queues on ordinary agents on durable local paths. Give each writer a separate directory, disk cap and alert. | Test restart, full queue, replay and duplicate rates. Use an in-memory bounded queue on the profiler. Its distribution lacks file_storage. |
| Add [span_metrics](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/connector/spanmetricsconnector) | Central branch for server and consumer operations with bounded dimensions and exemplars. | Alpha. Use canonical routes, method, status, service and environment. Compare against native counters. Do not sum proxy, SDK and OBI counts. |
| Add [service_graph](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/connector/servicegraphconnector) | Central branch pairs client and server spans for an observed dependency map. | Alpha. Alert on unpaired and dropped spans. Keep one decision point per trace if scaling out. Compare with Hubble for blind spots. |
| Add [cardinality guardian](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/cardinalityguardianprocessor) in observation mode | Central Contrib flags sudden dimension growth. | Alpha. Test with a runaway dimension. Never strip identity or merge counters automatically. |
| Evaluate [signal to metrics](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/connector/signaltometricsconnector) | Central Contrib can count profile deliveries and selected structured error events by bounded category. | Alpha. Compare to SQL first. Profile record count cannot estimate CPU. Avoid a second metric for the same event. |
| Evaluate [GitLab receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/gitlabreceiver) | Convert authenticated pipeline webhooks to job and pipeline traces, then join releases by artifact revision. | Alpha. Verify retry deduplication, payload minimization and correct build-to-deploy mapping. Keep GitLab changes in its owning automation. |
| Evaluate [GenAI normalizer](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/genainormalizerprocessor) | Adapt legacy provider spans for AI workflows behind a versioned translator. | Alpha. The release documents conventions 1.40.0. Test against the newer standalone registry and skip already compliant spans. |
| Add [rolling span latency](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/rollingspanlatencyprocessor/README.md) | Central enrichment on normalized server and consumer spans before any sampling. | Alpha. Cap baseline count and check warmup and false positives. Keep SLO alerts independent. |
| Defer [span pruning](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/spanpruningprocessor) and adaptive sampling | Measure duplicate spans, cardinality and retention costs first. | Preserve evidence for direct joins. Verify outliers, exemplar survival and SLO bias before any lossy processing. |

Keep new derived branches independently switchable. Preserve raw trace export during branch failure and verify the behavior under backpressure. Start with a separate analysis pipeline or process where synchronous fan-out would jeopardize primary ingest. Do not add a second scrape mechanism for an existing target. Keep Arrow Dataflow as a replay benchmark against real mixes. Keep yuba, Nix and Ansible authoritative for configuration. Revisit OpAMP for inventory if it closes a measurable gap.

### 5. Continuous CPU profiling

Follow the [kernel test matrix and security proposal](otel-profiles.md). Use 19 Hz, 15-second reporting and seven-day raw retention as starting values. Retain on-demand kubelet pprof for focused runtime analysis. Keep the profiler on every node, including the Pi workers, with the existing node-agent priority. Verify displaced workloads reschedule. CPU sampling misses blocked time, some short jobs, guest kernels and GPU execution. Add runtime-specific allocation and contention profiling only for an identified question.

- **Talos** has a proposed node-wide change from kernel.kptr_restrict 2 to 1. Review other privileged readers before approval. Keep the other kernel hardening settings intact. Use a dedicated account, restricted egress, no public listener, host PID, read-only tracefs and root filesystem, no privilege escalation, and the six tested capabilities in the linked proposal. Verify RuntimeDefault, admission policy and symbol resolution under real Talos. The offline tests used release kernels without Kubernetes. Do not grant broad privilege automatically.
- **Ingest** via a private authenticated OTLP endpoint with a separate failure budget. Keep the local pilot receiver loopback-only. Use a restricted ClickHouse database for raw samples outside existing otel.* reader grants. Adapt the pilot DDL, exporter target, pprof script and queries together. Grant only required writer permissions. Supply sanitized aggregate views to Grafana and restrict raw stack investigation to authorized operators. Test deny cases for tenant, shared Grafana, staff and automation accounts.
- **Compatibility** requires a matching producer, converter and receiver. A saved 0.166 profile failed replay to 0.167 during the pilot. Keep original pprof captures for conversion tests. Test both CPU nanoseconds from pprof and timestamp count times period for the sampled eBPF format described in the pilot. Verify stack orientation, self and inclusive time with a known CPU burner.
- **Attribution** uses [OBI shared context](https://github.com/open-telemetry/opentelemetry-ebpf-instrumentation/blob/v1.0.1/devdocs/trace-profile-correlation.md) only for compatible producers. Validate concurrent requests against stored trace and span IDs. OBI context does not automatically match an SDK's active span. Label every panel as exact span, same trace or workload/time correlation. Show “no sample” where appropriate.
- **Cost** from the earlier measured load of 18.1 busy cores gives approximately 30 million non-idle sampling opportunities per day. At an illustrative 100–500 compressed bytes per event, seven days would consume roughly 19–97 GiB. This excludes indexes, replication, merge headroom and all other signals. Measure merged bytes per timestamp, CPU overhead, RSS, BPF memory, queue loss and ClickHouse query latency across matched 24-hour windows. Set a hard disk budget from available capacity before enabling writers.

### 6. Operator experience and proof

Start with **Talos Node Kernel CPU Above User CPU**. Preserve the original ratio and node/time variables. Show absolute system, user, IRQ, softirq, idle and iowait alongside the ratio. Link to per-process and kernel stacks, kubelet housekeeping, pod churn and deployment events on that node. Provide the focused pprof action when ongoing samples are inconclusive. Kubelet's own CPU fraction and its share of total node system time have different denominators. Do not infer root cause from a ratio alone.

Add a Grafana service overview, trace waterfall with related logs, CPU flame graph and comparison, dependency graph, release overlay and a coverage dashboard. Provision SQL views and data links in IaC. Give Inquest only scoped evidence links and summarized observations with timestamps, confidence and missing-data warnings. Keep raw profiles and automation changes separately authorized. Include entity events from the existing cluster singleton alongside Kubernetes operational events and deployment records. Verify identity, time ordering and attribute round-trips before presenting historical topology.

**Proposed release tests**

1. All eight nodes report ordinary telemetry and CPU samples during known load. Exactly one cluster scrape owner. All eligible hosts accounted for. Every inventoried workload has an owner, expected signals, collection method and measured state or a specific gap.
2. Run successful, failed, slow CPU-bound, waiting and concurrent requests through public and internal paths, a direct service call and an async job. Each controlled trace has expected edges, no duplicate application spans, correct version and workload identity, and trace-linked request logs. For eligible examples verify exemplar → trace → log → sampled stack. Never label approximate matches as exact.
3. Exercise an amd64 and arm64 non-root binary, a host process, a multi-container pod and a rescheduled pod. Check correct symbols and association. Require zero false cross-request or cross-tenant links in the fixtures. Verify a guest workload does not inherit the hypervisor process's stack.
4. Replay representative old and new telemetry through rendered configs. Check unchanged existing alert inputs, unit conversions, temporality, labels, table mappings and retention. Test Collector restart, downstream outage and recovery, malformed data and access denial. Alert on refused or dropped signals, queue saturation, stale agents, unexpected volume and missing profile data.
5. Compare before and after over similar 24-hour loads. Publish per-service identity completeness, valid exemplar lookup, request-log linkage and exact profile-match rates with denominators. Check CPU throttling, Pi scheduling, memory pressure, ClickHouse part growth and query times. Keep out-of-scope signals visible as gaps.

## One coordinated rollout

These are dependency steps within one fleet release. There is no per-node pilot group.

| Order | Owner and output |
| --- | --- |
| 1. Prepare | Resolve AWS CLI renewal and obtain fresh yuba status. Check leases, drift and unrelated actions. Validate locked release artifacts on both architectures with offline fixtures. Capture pre-change dashboards, schemas, queue settings and resource usage. Prepare service releases and the skill changes in their own repositories. |
| 2. Establish receiving paths | Use identity IaC where new policy is needed. Reconcile monitoring-stack Nix and ClickHouse schema through `task configure:monitoring-stack` and `task configure:monitoring-stack-schema` with compatible old and new inputs. Verify denied access before sending real samples. |
| 3. Enable producers | Review yuba plans for core → k8s-platform → k8s-apps. Apply only with human approval. Order the common Talos setting immediately before all-node agents. Use `task configure:public-gateway` and `task configure:home-gateway-stack` and the normal NixOS and Ansible owners for other hosts. Preserve the old ingest path during the transition. |
| 4. Verify | Provision [Grafana assets](../../tofu/k8s-platform/grafana_assets/) through k8s-platform. Execute controlled tests, verify coverage and watch the first full day. Update monitoring docs, runbooks and the ownership catalog from evidence. |

**Rollback**

If unrelated infrastructure actions appear, stop before applying them. If runtime tests fail, disable the affected new pipeline or source through its owning IaC. Revert application and gateway instrumentation and pinned agents as needed. Remove the privileged agents before restoring the Talos setting to 2 on all eight nodes. Keep receivers compatible until queues drain. Preserve historical tables and reader restrictions. Verify the original alert inputs, tenant isolation and telemetry delivery after rollback.

## Sources and scope

[Global field guide](otel-landscape.html) · [Kernel experiments and deployment constraints](otel-profiles.md) · [Monitoring overview](../monitoring.md) · [ClickHouse exporter signal status](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/exporter/clickhouseexporter). In this release profiles export is development, metrics alpha and logs and traces beta. Treat each path as a separate compatibility test.

This document is a proposed design. The local AWS CLI failed during silent renewal, so applied stack state and drift were not confirmed. Earlier core previews in the profiling notes contained unrelated actions. No release approval, deployment or production capacity guarantee is implied.
