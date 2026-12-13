# Aether observability handoff for agy

**Operator brief · 13 December 2026 UTC · Start here**

Own the remaining implementation across Aether and its applications. Manage the dependency graph, assign independent work in parallel, review each change, run the tests, use the owning deployment workflow and verify the result in the live data. Track each item as proposed, implemented, tested, deployed or verified. Leave evidence and the next action for anything still open.

## What the operator should get

Start from an alert or one command. Show the affected service, user impact, node, release, time of onset, change from baseline and evidence quality. Give a ranked explanation with a direct link to the slow or failed request, its logs, the relevant dependency and a CPU stack comparison. Show the next check and how to verify recovery. Make uncertainty visible. The operator should never have to hunt through a dashboard library.

**Account for every application and execution environment.** Every live workload needs an owner, a telemetry path, a meaningful test and an explicit explanation for each unavailable signal. Include first-party and third-party apps, internal calls, workers, cron jobs, init containers, sidecars, system services, vClusters and workloads outside Kubernetes. Use one coordinated fleet rollout with prerequisites in dependency order. No pilot node subset. Preserve normal rolling availability and rollback mechanisms.

The four signals are metrics, traces, logs and profiles. Aim for full request correlation where execution supports it. A sleeping process may have no CPU samples. A database appliance may expose metrics and logs plus a client span. A job may have no incoming HTTP request. Keep these cases in the inventory and state exactly what is observable.

## First actions

1. **Check Lute immediately.** [Pipeline 22256](https://gitlab.home.shdr.ch/so/lute/-/pipelines/22256) for `846e681` was pending at 05:26 UTC, with `99ceee3b` still running. Check jobs 81250 and 81252, the actual image and both rollouts in namespace `siren`. Avoid a duplicate push. If superseded, follow the actual deployed SHA. See the live test below.
2. Check all worktrees and remote heads before editing. Read each repo's agent guide. In Aether use the navigate-aether, investigate-aether and yuba skills. Run `yuba status` before touching any stack. CI and other humans share the ledger and move main frequently. Recheck [the CPU alert deployment](https://gitlab.home.shdr.ch/so/aether/-/pipelines/22259) separately from unrelated queued jobs.
3. Refresh the coverage snapshot below and write a persistent, reproducible inventory report. Establish who owns each service boundary before injecting agents. Start the independent tracks immediately. Only the integrator operates shared deployment state.

## State already established

| Area | Evidence and limits |
| --- | --- |
| Aether | `37e5d393` contains the fleet platform changes. `f13ee9d0` added CPU triage and detector comparisons. `ba0b2fc6` added the warning. Yuba showed that revision applied to k8s-platform. Grafana reported a successful inactive evaluation at 05:19:10 UTC. Check the latest rule health again. |
| Collection | At the snapshot all eight Talos nodes had ready node Collectors and profilers, plus one ready cluster Collector. The Kubernetes collector distribution is pinned to 0.167.0 by digest, independently of Helm chart 0.114.0. The eBPF profiler also uses 0.167.0. Central Contrib config enables rolling latency, span metrics and service graph branches. Verify fresh rows and cardinality for each. |
| Profiles | 19 Hz with 15-second reporting. Dedicated profiler pods request 50m CPU and 128 MiB, with 500m and 1 GiB limits. These are scheduler settings. Measure actual cost, RAM peaks, dropped samples, symbols and bytes per day, especially on the Pis. Raw profiles are private. Grafana consumes aggregate views. |
| Entry points | In the Aether Nix shell run `task ctl -- cpu` or `task ctl -- cpu --json`. The [node dashboard](https://grafana.home.shdr.ch/d/talos-kubelet-cpu/talos-kubelet-cpu-profiles) and [correlation dashboard](https://grafana.home.shdr.ch/d/otel-correlation-health) are starting points. Validate them through Grafana APIs. |
| Edge | Separate public Caddy on link and home Caddy. Tracing defaults off in both. Home had the tracing module, an active host Collector and loopback gRPC listener on 4317. Public receiver, module and policy still need verification. Template regression tests alone cannot establish propagation. |
| Apps | Lute has its own telemetry implementation. The reusable Rust workspace lives alongside Aether at `../rust-otel-kit`, local main `73e651f`, no remote or published packages. It has six crates and an optional Linux publisher. The Meridian skill is in `so/skills` at `skills/observability-instrumentation/SKILL.md`, pushed as `c6211b9`. |
| Tests | Aether `7dfebba8` adds stricter link checks and Caddy render tests. 41 correlation tests and eight Caddy tests passed. Three offline CPU SQL tests passed, including no-data and low-pressure scenarios. Re-run from the integrated head. |

### Measured gap

At **05:21 UTC on 13 December**, a snapshot of running pods was intersected with the preceding hour in ClickHouse. This is a lower bound on observed signals. Pod UID association can be incomplete, traffic varies, and newly started pods have shorter observation windows.

| Observation | Count |
| --- | ---: |
| Running pods | 397 |
| Running containers including running init and ephemeral statuses | 515 |
| Current pods with eBPF samples in 15 minutes / one hour | 344 / 365 |
| Current container IDs with eBPF samples in one hour | 446 |
| Current pods with logs / spans / server spans | 238 / 19 / 10 |
| Current pods with profiles, spans and logs by UID | 14 |
| Current pods with at least one log carrying a trace ID | 5 |
| All eBPF samples in the hour, including host work | 1,344,123 |
| Profile rows with both nonzero trace and span IDs | **0** |

The 14-pod overlap says only that three signals existed. Metrics coverage was not measured in this census. No direct four-signal join was demonstrated. Do not extrapolate from DaemonSet readiness. Reconcile missing attribution, actual idle time, sandbox boundaries and failed collection separately.

**Reproduce and improve the census.** Snapshot pod UID, namespace, workload owner, node, runtime class, image digest, start time, pod mirror annotation and current container IDs from Kubernetes. Strip the runtime prefix on IDs. Keep completed jobs and prior incarnations in a separate history. Group logs and traces by `ResourceAttributes['k8s.pod.uid']` and span kind over the same UTC interval. Identify which spans are produced by apps, proxies and auto-instrumentation. Count valid IDs and actual joins separately. Use a restricted, authorized aggregate query for the private table. Never expose it through the dashboard viewer.

```sql
SELECT ResourceAttributes['k8s.pod.uid'] AS pod_uid,
       ResourceAttributes['container.id'] AS container_id,
       sum(length(TimestampsUnixNano)) AS samples,
       countIf(TraceId NOT IN ('', '00000000000000000000000000000000')
           AND SpanId NOT IN ('', '0000000000000000')) AS linked_rows
FROM otel_private.otel_profiles
WHERE Timestamp >= now() - INTERVAL 1 HOUR AND Timestamp < now()
  AND SampleType = 'samples' AND SampleUnit = 'count'
  AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
  AND Period > 0 AND empty(Values) AND notEmpty(TimestampsUnixNano)
GROUP BY pod_uid, container_id
```

Use a common fixed end time for repeatable comparisons. Include explicit denominators for eligible, exercised, observed, attributed, directly linked and missing. Add an IaC-managed, least-privilege aggregate view for recurring checks. Keep high-cardinality IDs out of metric labels and notifications.

### Lute release check

The old image `bcea0289` emitted 41,356 spans on just four IDs in one 15-minute check, with no roots or server spans. Preserve searches for historical service `core` and scope `coupe/core`. The previous code change `53b1fef` addressed lifetime and SQLite behavior. BuildKit ran out of disk in tests. Commits `594726c` and `99ceee3b` bounded the test build and put transient artifacts on a 3 GiB tmpfs. [Pipeline 22169](https://gitlab.home.shdr.ch/so/lute/-/pipelines/22169) passed all 41 tests and deployed `99ceee3b`. That image responded to health checks but emitted no observed core spans. A blank deployed `RUST_LOG` suppressed info spans. The new regression failed before the fix and all 42 local tests passed after `846e681`.

- Follow normal Lute CI. Pushing main can reapply the browser proxy secret and restart `lute-browser`. The user approved normal deployment. The manual external browser smoke job is separate. Never print environment or proxy credentials.
- Verify `deployment/lute` and `deployment/lute-browser` are ready and confirm the running core image. Use a temporary localhost port-forward to `svc/lute` port 8080. Send read-only gRPC or gRPC-Web `/lute.Lute/HealthCheck` calls, one with no parent and two with distinct valid sampled W3C parents. Record the time and generated IDs. Close the port-forward.
- After ingestion, assert a fresh root and matching server spans for both supplied parents, matching request log IDs, correct `lute-core` identity, logical namespace `lute`, Kubernetes namespace `siren`, pod UID and deployed version. Check for duplicates. Compare equal active windows for span count, unique trace count, largest trace, roots, kinds and errors. Exercise normal worker and retry traffic. Verify that independent jobs cannot inherit each other's context.
- If data is still missing, inspect the effective filter, exporter outcomes, local receiver and central inserts independently. A ready pod is insufficient. Finish the reusable kit migration only after the compatibility tests below.

## Parallel work and dependency order

| Track | Can start | Required output before integration |
| --- | --- | --- |
| A. Inventory and contracts | Immediately | Fleet inventory, ownership matrix, minimum attributes, approved routes and verification fixtures |
| B. Collector and storage | Immediately, finalize against A | Validated manifests, receiver capacity, trust boundaries, private schema, entity history and aggregate views |
| C. Gateways and propagation | Render and replay now, deploy after A and B | Safe public, home, mesh and direct paths with proven parentage |
| D. Runtime instrumentation | Discover now, configure after A | Coverage for compatible runtimes and opaque services, exclusions for existing SDKs, measured cost |
| E. Rust and owned apps | Lute verification and kit tests now, app changes after A | Tested SDK integrations, business spans, log correlation and exemplars |
| F. Profiles and hosts | Parallel with B, D and E | Host and guest accounting, Linux writer qualification, exact linkage evidence or documented limits |
| G. Operator experience | Design on fixtures now, verify after B–F | Ranked incident evidence, relevant alerts, useful drilldowns and coverage report |
| H. Research | Independent, isolated | Decisions with measurements and rollback criteria for optional components |

A single integrator owns main, IaC plans and deployments. Use isolated worktrees, narrow file assignments and sanitized fixtures. Avoid overlapping changes to the same Collector, chart, schema or dashboard. Keep agent reports short with paths, test output and open issues. Join A and B before production ingestion changes. Join C through F before claiming end-to-end correlation. Research is independent of basic coverage.

### A. One identity contract per logical service

- Derive a versioned inventory from deployed controllers, charts, container images, jobs and host service definitions. Record runtime, owner, criticality, endpoints, protocol, traffic type, current instrumentation, gaps and a repeatable test. Report unowned software and newly discovered services.
- Correlate by deployment environment, `service.namespace` and stable `service.name`. Include `service.version`, instance ID, cluster, node, namespace, owner kind and name, pod UID, container ID, image digest, host identity and cloud region where appropriate. Keep the Kubernetes namespace distinct from the service namespace. Use immutable instance identities for historical lookups.
- Maintain a time-bounded mapping of service → revision → pod → container → node, including terminated pods and migrations. Preserve Kubernetes events, rollout markers and ownership intervals. Prevent a new pod inheriting an old IP from being blamed for the old pod's work.
- Use standard semantic conventions first. Keep routes templated, units explicit and labels bounded. Validate schemas and fixtures with Weaver in CI. Disallow customer identifiers, raw URLs, headers, credentials, prompt text, request bodies, SQL literals and unbounded labels. Prove redaction before export with synthetic markers. Use one log ingestion route per stream.

### B. Reliable data plane

Keep ClickHouse as the single store, Grafana as primary UI and HyperDX as the secondary investigation UI. Retain the separate node, cluster, central and profiler roles. The node agent owns file logs, kubelet and host signals, local OTLP and workload enrichment. The singleton owns cluster events and shared discovery. Central Contrib owns transformations, derived signals and ClickHouse export. Keep special profiling permissions and experimental signal handling isolated.

Check the [component explorer](https://explorer.opentelemetry.io/collector/components) and actual versioned distribution manifests together. Confirm binaries accept the rendered configuration on amd64 and arm64. Pin release digests and verify OTLP profile compatibility across producer, transport and exporter. Upgrade components as a tested set, preserving existing alert inputs, metric temporality, units and label semantics.

Monitor ingestion lag, accepted, refused, dropped and retried data, queue fullness, CPU, RSS, restarts, cardinality, ClickHouse parts, inserts, retention, compression and query latency. Give new branches finite resource budgets. Test outages, backpressure, certificate rotation and recovery. Keep the original traces available if a derived branch fails. Use durable buffering where supported. The monitoring VM remains a shared failure domain. Measure daily storage and the effect on Pi scheduling before calling overhead small.

### C. Trace continuity at every real boundary

- The public and home gateways have separate configs. Map the actual route for each service, including direct origins, Istio, vClusters and internal service-to-service traffic. Ensure exactly one span per intended hop. Exclude health, metrics and telemetry ingest paths. Avoid tracing the exporter back into itself.
- At the public edge discard untrusted trace and baggage headers before tracing and forwarding. Exercise forged headers with synthetic requests. Establish controlled sampling and a new trusted root. Preserve valid internal W3C context through authenticated paths. Permit only explicitly safe baggage.
- Inspect emitted span attributes as well as access logs. Test query strings and path segments using harmless unique markers, including callbacks and webhooks. Configure source or collector sanitization before enabling exports. Confirm module availability, receiver endpoints, access controls and certificates on both gateways. Run actual Caddy adaptation, validation and request replay against the built images.
- Propagate context across HTTP, gRPC, messaging and queued work. Test NATS producer and consumer spans, retry attempts, fan-in links, Temporal replay, cancellation and expired work. Retain originating links for long-lived asynchronous processes. Create bounded execution traces.

### D. Automate broad coverage with explicit exclusions

Choose one primary producer per application boundary. Retain existing correct native integrations. Avoid unconditionally injecting a second SDK or capturing duplicate logs.

| Workload | Preferred path | Proof |
| --- | --- | --- |
| Java, .NET, Node.js, Python | Supported runtime agents or operator injection managed through charts and IaC | Version compatibility, one request span, outbound parentage, safe startup and resource overhead |
| Owned Go | Verify compile-time instrumentation for the actual toolchain and frameworks. Use native HTTP, gRPC, SQL and messaging integrations for gaps | Async cancellation, context propagation, stable routes, business outcomes and exemplars |
| Owned Rust | Use the reusable kit in E with native operations | Tokio task isolation, logs, gRPC, HTTP, shutdown and optional profile publication |
| Opaque or third-party Linux workloads | Evaluate OpenTelemetry eBPF Instrumentation (OBI) for uncovered protocols with explicit discovery and SDK exclusion rules | Controlled traffic on both architectures, accuracy by protocol, duplicate count, overhead and permissions |
| Unsupported appliances, sandboxes and idle workloads | Supported exporters, service logs, client or boundary spans, guest-local instrumentation where possible | Name the missing signal and reason. Provide a fallback and retest criterion |

Standalone OBI remains open. Check the actual supported Config v2 schema, kernel and runtime compatibility, privilege requirements and shared-context support against the pinned profiler. Use a dedicated security boundary and review the Talos policy. Avoid blanket privileged pods. Keep the CPU profiler separate. Protocol visibility cannot supply business intent. Scope automatic instrumentation to the full compatible fleet after offline checks.

### E. Make excellent instrumentation cheap for developers

Keep the Rust library neutral and usable by public projects. `otel-kit` owns initialization and bounded shutdown, environment configuration, propagation, redaction and single-route logs. The other crates cover Tower, Axum, reqwest, tonic and in-memory assertions. A binary opts in once. Libraries use normal tracing APIs. Deployment supplies identity, endpoints and credentials.

- Local verification passed 28 workspace tests on macOS and 18 tests for the core crate on Linux ARM64. The optional `linux-thread-context` feature uses the [publisher API](https://docs.rs/libdd-otel-thread-ctx/2.0.1/libdd_otel_thread_ctx/) and needs Rust 1.91.1 or higher for the Linux writer. The ARM64 test executable exported `otel_thread_ctx_v1` as GLOBAL TLS. Check the final stripped binaries and both architectures. No production integration was proven by this test.
- Establish a resolvable distribution path with the owner before publication. No private lab dependency in public applications. Test against an unavailable Collector, process exit, cancellation, nested and interleaved futures, repeated startup, request isolation, log duplication and redaction. Preserve product-specific behavior in Lute, Pop, Daimyo, Turmeric, Cicada and every additional discovered consumer. Check actual locked versions before migrating each.
- Maintain **one** shared instrumentation skill with Go and Rust recipes. Add native spans where a business decision, job, retry, external dependency, costly wait, reconciliation or failure mode changes the operator's next action. Use bounded result categories, service-specific counters, histograms and exemplars. Avoid tracing every helper, poll or successful lock acquisition. For AI operations keep provider, model, tool, latency, usage and outcome, with content collection off.

### F. Attribute profiles honestly

Keep the dedicated all-node CPU profiler, restricted mTLS receiver and private raw storage. Preserve on-demand kubelet pprof for focused investigation. Current Talos capabilities and kernel configuration are documented in the IaC. Avoid expanding them for unrelated agents. Check attribution on real workloads, missing symbols, interpreted runtimes, process churn and host processes.

Inventory non-Kubernetes Linux VMs, bare-metal services, hypervisors, shared-kernel containers, cloud hosts and guest kernels. Use the appropriate NixOS, Ansible or workload owner for each. Avoid double sampling on shared kernels. Kata guest CPU is visible as host VM activity unless separately attributed inside the guest. Keep that distinction in the UI and inventory.

Classify evidence as **exact span**, **trace only**, **same instance and time**, **host only**, or **unattributed**. An exact match needs valid trace and span IDs belonging together, compatible workload identity and sample time inside that span within documented skew. Reject zero IDs, mismatched dictionary links, stale context and cross-request matches. A time overlap is useful evidence with lower confidence. Show unsampled time separately.

For a controlled CPU-bound workload, compare exported OTLP IDs with raw sampled IDs. Exercise overlapping tasks, thread migration, idle periods, cancellation, out-of-order exits and nested spans on amd64 and arm64. Require zero false associations. Test both the SDK writer and OBI's distinct shared-context path where applicable. Report any unsupported producer and actual success rates with denominators.

### G. Turn evidence into useful action

Retain **Talos Node Kernel CPU Above User CPU** and its absolute CPU breakdown. Show the top changing workloads on the selected node, kernel and user CPU, IRQ and softirq, iowait, pressure, throttling, OOMs, restarts and deployments in the same time window. Distinguish high ratios at negligible usage. Check clocksource evidence only on applicable hardware. Start with the fleet, then narrow to kubelet when supported by evidence.

The deployed CPU command waits two minutes for ingest, compares two five-minute windows with the prior 15 minutes, and ranks sustained increases. It separates new and sparse workloads. The warning requires a known baseline, at least 100 additional millicores and 1.5 times baseline in both windows, at least 10% node CPU wait and two minutes of persistence. Pressure is node-wide. This warning identifies a candidate. Verify impact before escalation. A separate telemetry-health check should catch missing coverage so data loss cannot silently look healthy.

Extend the same operator experience across services. Combine request rate, errors, duration, saturation, restarts, queue age, dependency changes and release history. Use signal-specific thresholds and explicit symptoms. Rank likely causes separately from impact. Group repeats, suppress flapping and route by ownership and severity. Pass scoped evidence to the existing incident workflow and require independent verification of any suggested cause. Avoid automatic remediation from a score.

Provision an incident landing view with service graph, latency distributions and exemplars, a trace waterfall linked to matching logs, differential flame graphs or an equivalent supported stack comparison, a deployment timeline and coverage gaps. Preserve time, node, namespace, workload and trace context on every jump. Generate links directly from alerts and CLI output. Provide a plain-text summary when visualization is unavailable.

Use the Viewer token and Grafana query API to validate the deployed variables, interpolated SQL, returned frames, units, links, freshness and alert evaluations. Test the original empty `var-node=` URL, current `var-target` selection, known data, no traffic, missing samples, unknown pressure and a retired pod. A browser is useful for layout. Query evidence and expected values establish correctness. Avoid sending the operator to an unverified dashboard.

### H. Advanced feature decisions

| Capability | Next action and decision test |
| --- | --- |
| OTel Entities | Implement historical topology with immutable IDs and validity intervals. Compare upstream entity support with the required as-of queries. Require accurate lookups after deletion, scaling and IP reuse. |
| Thread Context | Complete track F. Link the shipping executable, receiver and stored sample to the same controlled span before advertising support. |
| Rolling span latency | Verify server and consumer enrichment in production. Require bounded route keys, warmup counts, restart behavior and known slow-path detection. Preserve explicit error checks. |
| Adaptive tail sampling | Keep available for a demonstrated storage or throughput problem. Replay late errors, long jobs, memory pressure and routing skew. Keep trace affinity and verify exemplar, log and profile lookup loss. |
| Span pruning | Prefer query-time folding. Measure loss of original span IDs, error detail and linked evidence in isolated replays before any destructive processing. |
| OTel Arrow Dataflow | Benchmark against the current Contrib-to-ClickHouse path using identical traffic, schemas, compression and durability. Compare CPU, memory, ingest delay, correctness, loss and recovery. |
| OpAMP | Evaluate authenticated read-only inventory of versions, health and config hashes. Keep IaC authoritative and remote writes disabled. |
| Isolation Forest | Offline scoring experiment. In three cold starts on the same synthetic fixture it found the stall twice and flagged 67, 76 and 82 of 1,209 regular spans. Rolling latency found the stall three times with zero regular flags. Neither replaces direct error detection. Evaluate real labelled incidents, missed events and false alerts before any production use. |

Isolation Forest can flag unusual observations. Selecting a cause requires evidence across symptoms, topology, changes and requests. Keep a deterministic baseline and explain why each item appears.

## Release, verification and rollback

Follow [AGENTS.md](../../AGENTS.md). Use the Aether Nix dev shell for every command. Use a non-login inner shell, `task` for login, NixOS and Ansible workflows, and `yuba` for stack operations. Verify `admin@aether-k8s` before Kubernetes, Helm or Talos operations. Read live state before considering changes.

```sh
nix develop --command bash -c 'export YUBA_ACTOR_KIND=agent; git status -sb; git worktree list; git fetch origin main; yuba status'
nix develop --command task login:status
nix develop --command kubectl config current-context
nix develop --command task ctl -- cpu --json
nix develop --command python3 scripts/test-workload-regressions.py
nix develop --command python3 scripts/test-otel-correlation-unit.py
nix develop --command python3 scripts/test-caddy-tracing.py
```

- Respect other worktrees, CI, WIP leases and state locks. Keep agent mode for autonomous work. Follow the repo's explicit human approval path for applies. No automatic takeover, force unlock, reconcile, gate bypass, forced git push or imperative live changes. Never echo credentials. Keep raw stacks out of the Grafana viewer role. No external publication of the Rust workspace without a separate decision.
- Review the complete diff and all plans. The user prefers direct main after local testing and approved deployment, no MRs. Run `gitleaks protect --staged --redact` before every commit. Re-fetch before each ordinary fast-forward push. Monitor normal pipelines through the actual deployed revision. The Lute pipeline performs its own release on push.
- Prepare storage, trust, redaction and receivers before producers. Order stack dependencies as identity → core → k8s-platform → k8s-apps and kestra-flows. Use the appropriate host and app workflows. Validate configurations and replay representative traffic offline first. Apply all eligible targets as one coordinated release.
- Run successful, failed, slow, waiting and concurrent requests through public, internal, direct RPC and async paths. Include both architectures, multiple containers, a host process, a moved pod, a short job and an unsupported guest. Require expected parentage, a single log route, correct service identity and working exemplar lookups. Test ingestion failure, recovery and missing-data behavior.
- Compare equivalent before and after windows, then report the first full day of workload coverage, duplicate counts, drops, CPU, memory, storage growth, latency and false positives. A complete handback includes commits, deployed revisions, test evidence, dashboard and alert links, exceptions with owners and dates, and clear rollback instructions.
- Roll back the failing change through its owning repo and normal workflow. Preserve known-good signal paths and retained data. Disable dependent producers before removing receivers. If profiling must be withdrawn, remove profiler workloads through k8s-platform before reverting the profiling-specific Talos setting through core. Recheck node health and telemetry after rollback.

## Source map

| Question | Start here |
| --- | --- |
| How was the design chosen? | [Original design](aether-otel-plan.md), [capability experiments](otel-capabilities.md), [field guide](otel-landscape.html), [profiling experiments](otel-profiles.md). Older proposals include historical snapshots. Recheck code and live state. |
| Who owns telemetry? | [Node and cluster Collectors](../../tofu/k8s-platform/otel_collector.tf), [profiler](../../tofu/k8s-platform/otel_profiling.tf), [host agent](../../nix/modules/otel-agent.nix), [central pipelines](../../nix/hosts/monitoring-stack/collector.nix), [storage and views](../../ansible/playbooks/monitoring_stack/clickhouse/43-otel-profiles.sql) |
| Where are the edge configs? | [Home gateway NixOS](../../nix/hosts/home-gateway-stack/default.nix), [home routes](../../ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2), [public deployment](../../ansible/playbooks/public_gateway_stack/caddy/site.yml), [public routes](../../ansible/playbooks/public_gateway_stack/caddy/Caddyfile.j2) |
| Where are the operational checks? | [Monitoring guide](../monitoring.md), [Grafana IaC](../../tofu/k8s-platform/grafana.tf), [CPU warning](../../tofu/k8s-platform/grafana_assets/alerting/rules/workload-cpu.yml), [shared CPU query](../../tofu/k8s-platform/grafana_assets/sql/workload-regressions.sql), [correlation harness](../../scripts/test-otel-correlation.py), [processor lab](otel-processor-lab.py) |
