# Augur in Aether

Augur publishes findings to NATS and shows them in a private web UI. Grafana keeps evaluating and delivering all existing alarms. This integration adds no paging or remediation consumer. A JetStream acknowledgement means the broker accepted the event. It says nothing about who saw it or whether the prediction was correct.

## Data flow

1. The Rust service reads ClickHouse metrics, logs, traces, Kubernetes events, CPU profiles, flows and address declarations. The application user can write only in the `augur` database. Startup migrations create the analytical tables and views. The raw gauge, sum, histogram, log and trace tables require explicit `augur_rows` policies in addition to SELECT. Before trusting coverage, compare counts over the same completed interval under the Augur identity and the Grafana reader. A successful empty query can indicate missing row access.
2. A single scorer keeps its state and outbox in SQLite on a 48 GiB Ceph RBD volume. It calls the private PyTorch worker. The worker can learn online and discover relationships from live traffic before an offline bundle exists. Its checkpoints use a separate RBD volume.
3. The publisher sends live episode transitions to `augur.episodes.v1` on the `AUGUR` JetStream stream in the `EVENTS` account. It uses a step-ca client certificate and records delivery after acknowledgement. Replay and synthetic events stay local.
4. The home gateway authenticates admins at [Augur](https://augur.home.shdr.ch). The Kubernetes gateway sends `/v1` and `/readyz` to Rust and the rest to Pop. The UI reads the API directly, so an episode in the UI alone does not prove NATS delivery.

## How to interpret findings

Anomalies, relationship breaks and calibrated incident probabilities have different evidence requirements. On a cold start, inspect the observed series, units and coverage behind a finding. Hold off on trusting a probability until the active bundle reports calibration for that endpoint and horizon.

Augur checks outcomes separately from unusual behavior. It can observe Kubernetes OOM kills, failed work and storage saturation. Trace error and latency measurements are proxies for service impact. Check that the source covered the entity and time interval before treating an empty outcome list as a negative. For recurring work, look for distinct schedule and completion timestamps. A scrape of the same job twice is one observation of progress.

The scorer can reconstruct earlier windows from retained ClickHouse telemetry while processing live data. Check source watermarks and gaps before comparing periods. Use a recorded window to replay a finding and compare the result with and without a suspected dependency. Treat reconstructed arrival times as estimates. Simulations and historical replays stay out of the live publisher.

## Placement and training

The always-on worker requests one shared NVIDIA slot and prefers `talos-smith` (GTX 1660 SUPER). Kubernetes can place it on another GPU node. A slot does not reserve a fixed amount of VRAM. Check the assigned node and the worker's CUDA startup check.

The trainer is a persistent Deployment pinned to `talos-neo` (RTX PRO 6000). It holds one Kubernetes GPU slot even while idle. The API requests training on demand over a private service. All three pods share the `augur-models` CephFS claim for frozen datasets and versioned bundles. The optional one-shot training Job stays disabled.

The scorer starts without a pretrained bundle. Once enough history is available the trainer can fit a candidate and compare it with the incumbent on withheld data. An inconclusive or worse result leaves the serving model in place. After promotion or rollback, check the active bundle in `/v1/models` and confirm the worker has loaded it. Verify the same digest after a restart. Model changes do not modify Grafana or alert delivery.

## JetStream capacity

The shared EVENTS account allows 13 GiB. When sizing it, count the GITLAB stream's 4 GiB across three replicas and the single AUGUR replica's 256 MiB. AUGUR retains at most seven days. If creation fails with JetStream error 10047, inspect the configured stream limits and replica counts as well as actual disk usage. The SQLite outbox retries automatically.

## Release and verification

- [Augur CI](https://gitlab.home.shdr.ch/so/augur/-/pipelines) builds the two images and OCI chart and publishes the UI to Pop. Pin the full release commit and both image digests together in `tofu/k8s-apps/augur.tf`.
- Review the `k8s-platform` plan for the namespace and NATS permissions, then `k8s-apps` for the scoped database user, certificates, storage and chart. Apply in that order through the approved Aether workflow. Deploy the home gateway with `task configure:home-gateway-stack` for route changes.
- Verify all three pods and their placement with `kubectl -n augur get pods -o wide` in context `admin@aether-k8s`. Check the certificate and HTTPRoute conditions. An unauthenticated browser should reach sign-in.
- From an authenticated session check `/readyz` twice. Verify that `last_cutoff` advances, `worker_degraded` is false, `nats.connected` is true and neither outbox builds up retries. Check `/v1/coverage` for source and learning gaps. HTTP 200 alone is insufficient.
- After a real episode transition, compare `/v1/episode-events` with `nats.published_total` and the outbox. An idle fleet can legitimately have zero deliveries. Keep live alarms independent when investigating missing predictions or a delivery backlog.
