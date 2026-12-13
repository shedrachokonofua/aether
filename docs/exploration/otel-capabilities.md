# Eight OpenTelemetry capabilities for Aether

**Decision record · 12 December 2026** · [Fleet plan](aether-otel-plan.md) · [Reproducible processor lab](otel-processor-lab.py)

Include entity history and bounded rolling latency labels in the full fleet design. Prioritize a Rust thread-context compatibility test. Preserve individual spans, keep all traces received by the gateway for now, and keep ownership of configuration in IaC.

## What the current telemetry says

The read-only ClickHouse review used 22:43:56–23:43:56 UTC, 12 December 2026. Late arrivals changed the row count slightly from the initial plan snapshot. Queries count stored spans by start time. Missing roots can also reflect the window boundary, ongoing work, sampling or partial propagation.

- Of 42,559 trace IDs, **four** produced 164,177 spans out of roughly 427,560, or **38.4%**. Their service was `core`, instrumentation scope `coupe/core`, and reported host `lute`. Each had roughly 40,000–42,500 spans. The 99th percentile across all traces was 30 spans.
- Across the six hours ending at the same time, this service and scope produced **1,009,287 internal spans on just four IDs**, with no root or error span visible. A subsequent check matched the trace IP to the running Lute core pod and verified the hardcoded scope in [Lute's telemetry module](https://gitlab.home.shdr.ch/so/lute/-/blob/bcea028985b239268fa47c1804bcc468a8e316e0/core/src/telemetry.rs#L123-125). In the one-hour window, 164,043 of its 164,177 spans measured SQLite read-pool acquisition. Verify the intended unit of work. A long-lived parent may finish later. If independent jobs share a lifetime parent, start a trace per job and preserve causal links.
- 33 distinct combinations of service, namespace, environment and operation accounted for 34,160 server and consumer spans. Twenty-four combinations had at least 30 observations, covering 34,126 spans. This is a good population for rolling detection. It says little about low-frequency jobs.
- No entity-prefixed event name or entity.id attribute appeared in 1,586,766 log rows. The [cluster Collector](../../tofu/k8s-platform/otel_collector.tf) uses k8s_cluster for metrics and k8sobjects for logs. Their outputs serve different purposes.
- At inspection, system.tables reported about **1.07%** of bytes in otel_traces across the five principal trace, log, gauge, sum and histogram tables. This is a retained-size comparison with different TTLs. It excludes trace indexes stored in other tables, profiles and network data. It does not measure processing cost or forecast the expanded fleet.

## What ran locally

Three cold starts of the cached arm64 Contrib 0.167.0 image, digest `sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0`. The lab feeds each branch the same local OTLP JSON file with networking disabled. No export of Aether data. To reproduce with the image already cached, run from the repo root.

```sh
nix develop --command python3 docs/exploration/otel-processor-lab.py
```

The fixture has 1,200 normal requests of 10–13 ms, one 1-second request, ten errors, and a request with eight identical children. Every run used the same trace IDs. The heavy processing happens in one burst, so this tests decision behavior at startup. It cannot establish sustained adaptive convergence, accuracy on real incidents or capacity.

| Branch | Output from 1,220 input spans | Decision |
| --- | --- | --- |
| Rolling latency | All 1,220. Only the 1-second stall was tagged very_slow. | Add as enrichment before downstream decision making. |
| Adaptive percentage targeting 20% with error protection | 259. All ten errors retained. Stall absent. | Error protection alone is inadequate. This was one deterministic ID set. |
| Rolling latency then adaptive with errors and very_slow protected | 260. All ten errors and the stall retained in every trial. | Use this ordering if pressure eventually justifies sampling. |
| Leaf pruning | 1,213. Eight siblings became one summary. Zero original child IDs remained. | Keep out of the canonical trace path. |
| Isolation Forest in enrich mode | All 1,220. Flagged 82, 83 and 91 spans across runs. Missed the stall each time. | Research only. This is one untrained workload shape with a specific configuration. |

The same script validates a combined Kubernetes entity and reporting-only OpAMP configuration with the Contrib binary. It does not start those integrations. Validate the rendered K8s image independently during release preparation. The released binary required `span.status.code == 2` for the sampler OTTL error condition. The unqualified example in its README failed validation.

### Scored replay

The lab now reports the fraction of regular spans flagged, plus the share
of known stalls and error spans flagged. Run
`python3 docs/exploration/test_otel_processor_lab.py` to check the scoring
logic without Docker.

In three additional cold starts on December 13 UTC, Isolation Forest
flagged 67, 76 and 82 of 1,209 regular spans (5.5–6.8%). It caught the
stall twice. Rolling latency flagged the stall in all three runs and
no regular spans. Neither reliably selected normal-duration errors.
Keep explicit error handling independent of anomaly scores. The three
replays measure this fixture alone. They do not validate production paging
or show that a detector can explain an incident.

## Where the eight fit

### 1. Entity history · include

Connect the existing singleton [Kubernetes Cluster receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/receiver/k8sclusterreceiver) to a separate logs/entity_events pipeline. Keep Kubernetes operational events too. The receiver supports changes and periodic metadata snapshots. Start with five-minute refresh and measure volume. Its log support is development. No additional node agent is needed.

The [upstream fixture](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/receiver/k8sclusterreceiver/testdata/e2e/entities-test/expected-ns-entity-events-spec.yaml) puts identity and description in nested attributes. Our [DDL](../../ansible/playbooks/monitoring_stack/clickhouse/20-otel-schema.sql) stores EventName and string-valued maps. Verify serialization of nested fields, allowlist metadata and preserve source time, ingestion time, cluster, type and immutable ID. Test a pod replaced under the same name, stale updates, conflicting reporters, missed deletes and refreshes. Preserve the difference between last seen and confirmed deletion. Correlate with workload owner references and releases. Keep observed service traffic as a separate relationship. [Historical reconstruction model](https://opentelemetry.io/blog/2026/consuming-opentelemetry-entity-events/).

The first dashboard question is which pods and releases were on the affected node when the kernel CPU alert fired, including workloads gone by the time someone opened Grafana.

### 2. Rolling span latency · include

Run [rolling_span_latency](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/rollingspanlatencyprocessor/README.md centrally after stable route and service normalization. Start with server and consumer spans, 30 observations per baseline, a 1 ms minimum deviation and a finite baseline cap. Use service, namespace and environment plus normalized span name. The lab cap of 128 belongs to the fixture. Size the fleet cap from the expanded workload inventory. Track cardinality, evictions and warmup after restarts. Use the label in Grafana and Inquest as supporting evidence. Keep independent latency SLOs for paging. A rolling baseline may learn a sustained regression.

### 3. Thread context · prioritize a compatibility test

The [profiler distribution](https://github.com/open-telemetry/opentelemetry-collector-releases/blob/v0.167.0/distributions/otelcol-ebpf-profiler/manifest.yaml) pins v0.0.202649. That version contains the [thread-context reader](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/blob/v0.0.202649/interpreter/threadcontext/threadcontext.go) for [OTEP 4947](https://github.com/open-telemetry/opentelemetry-specification/blob/main/oteps/profiles/4947-thread-ctx.md). The [unwind implementation](https://github.com/open-telemetry/opentelemetry-ebpf-profiler/pull/1869) has merged.

Test an optional Linux integration in rust-otel-kit. Evaluate Rust's experimental [context observer](https://docs.rs/opentelemetry/latest/opentelemetry/context/index.html) and the existing [thread-context publisher](https://docs.rs/libdd-otel-thread-ctx/latest/libdd_otel_thread_ctx/). Verify license, binary symbol visibility, feature compatibility and overhead. Make the integration opt-in. Confirm that entering a tracing span actually activates the SDK context the observer sees. Run overlapping CPU tasks with distinct IDs, Tokio thread migration, nested spans, cancellation and idle time on both architectures. Compare sampled IDs with actual OTLP IDs through ClickHouse. Reject stale or cross-request matches. Report unsampled time separately. OBI shared context is an independent path.

### 4. Adaptive tail sampling · hold until cost warrants it

The [processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/adaptivetailsamplingprocessor/README.md targets span volume, decides per trace and can decide on a root, timeout or size threshold. Each of the four large traces exceeds the default 10,000-span threshold in the stored hour. A timeout may occur much earlier. Decisions cannot use errors that have yet to arrive. Confirm the producer's lifetime model before tuning. If needed, replay realistic arrival times, delayed errors, restarts, cache evictions and skewed traffic. Keep a trace together at one decision point. Derive service graphs and request counts before drops. Evaluate orphaned exemplar, log and profile links. Record observed decision annotations and sampling probabilities. Keep failures, slow operations, diagnostic fixtures and critical workflows under explicit rules.

### 5. Span pruning · query-time summaries

A structural screen found 104,956 potentially redundant sibling rows for core alone. It grouped observed leaves with at least five occurrences by service, trace, parent, operation, kind, status and trace state. It ignores batch boundaries, exact attributes, missing descendants and outlier policy. It cannot predict processor savings. The [processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/spanpruningprocessor/README.md creates new summary IDs and can discard individual events or links. Collapse repetitive groups in SQL or the UI with drill-down to raw IDs. Preserve concurrent elapsed time separately from summed work.

### 6. Arrow Dataflow · benchmark logs first

The [0.69.0 Rust exporter](https://github.com/open-telemetry/otel-arrow/blob/rust/otap-dataflow/v0.69.0/rust/otap-dataflow/crates/contrib-nodes/src/exporters/clickhouse_exporter/README.md) already writes logs and traces to ClickHouse using ArrowStream. It is experimental and metrics support stops at table stubs. Distinguish it from [Collector Arrow transport](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/otelarrowexporter/README.md. Benchmark equivalent sanitized logs first against ordinary Contrib on the same hardware with separate disposable tables. Compare event names, nested metadata, redaction, delivery after downstream failure, CPU per million records, peak RSS, bytes on wire, insertion latency and part counts. Leave production metrics and profiles on the existing path.

### 7. OpAMP · inventory only if needed

The [extension](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/extension/opampextension) can report health and available components. Compare with deployment inventory and self-metrics first. A reporting server needs ownership and authentication. If adopted, use stable unique identities and explicitly disable raw and effective config reporting, restart commands and remote configuration. Check outbound data before connecting. Effective config reporting defaults on. Keep yuba, Nix and Ansible authoritative. No remote supervisor is needed for the proposed comparison.

### 8. Isolation Forest · offline only

Use the [tagged configuration](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/isolationforestprocessor/config.go) and [implementation](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/isolationforestprocessor/processor.go) when preparing examples. The README and shipped option names diverge. Keep mode enrich. Compare trained scores against rolling latency and simple thresholds over labelled historical incidents and ordinary deployments. Measure missed incidents and false positives per service-day, plus runtime and memory. Keep scores away from paging, sampling and automated decisions unless they add measurable value.

## Scope

No infrastructure changes, external publication or fleet rollout. The runtime experiments covered four processors on one architecture. The other conclusions use pinned sources, configuration validation and the observed Aether baseline. The end-to-end profiler join, live Kubernetes entity lifecycle, OpAMP server and Arrow throughput remain unverified.
