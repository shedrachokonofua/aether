# Monitoring

OpenTelemetry-native observability: ClickHouse on `monitoring-stack` (`10.0.2.3`, Niobe) stores metrics, logs, and traces; Grafana and HyperDX run in Kubernetes. The central OTel Collector receives OTLP and scrapes exporters itself.

## Architecture

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="diagrams/observability-dark.png">
    <img src="diagrams/observability.png" alt="ClickStack telemetry pipeline from hosts, Kubernetes, IDS, and cloud sites through OTel Collector into ClickHouse, Grafana, HyperDX, and Kestra plus HolmesGPT triage" width="900">
  </picture>
</p>

## Central Stack

The declared release enables continuous profiling across all Talos nodes.
Gateway tracing remains opt-in. Profiling requires the core writer credential
and a verified receiver. See [deployment dependencies](#talos-kubelet-cpu-profiles).


| Component | Purpose |
| --- | --- |
| OTel Collector | Contrib 0.167.0 for OTLP ingestion, Prometheus scraping and dedicated profile receivers |
| ClickHouse | 26.8 LTS; unified `otel` telemetry database plus existing network/IDS SQL analytics |
| Grafana | Kubernetes-hosted dashboards and SQL alert evaluation, using only datasource UID `clickhouse` |
| HyperDX | Admin-only ClickStack exploration UI over ClickHouse, with local accounts |

The NixOS host is declared in `nix/hosts/monitoring-stack/`. Collector routing
and scrape jobs live in `collector.nix`. All central collectors and the local profile
converter use the image pinned in `config/otel-collector-image.txt`.
`clickhouse.nix` reconciles the SQL in the repo-root `clickhouse/` directory.

### Data Retention

Capacity-plan history (2026-09-24 06:00 through 2026-10-24 10:00 UTC, end
exclusive) is preserved at five-minute resolution in
`s3://aether-db-dumps/capacity-prometheus/2026-10-24/` on SeaweedFS
(`https://s3.seaweed.home.shdr.ch`), in the existing backup-stack dump-mirror
path. `manifest.json` records queries, per-file ranges/counts and SHA256 checksums;
`manifest.sha256` verifies it. `LOADER.txt` and
`scripts/archive-prometheus-capacity.py rows` describe loading a separate
ClickHouse table without a TTL: the normal 30-day metrics TTL would delete this
history. This focused archive complements, rather than runs or replaces, the
user's `scripts/telemetry-migration` backfill.
Returned samples span 2026-09-24 06:05 through 2026-10-24 09:55 UTC;
the archive contains 40,386,780 samples in 854 gzip objects (117,373,223 bytes).

| Backend | Retention | Notes |
| --- | --- | --- |
| `otel.otel_logs` | 120 days | General logs |
| `otel.otel_traces` | 30 days | Distributed traces |
| `otel_private.otel_profiles` | 7 days | Restricted eBPF and on-demand kubelet CPU profiles |
| `otel.otel_metrics_*` | 30 days | Gauge, sum, histogram, exponential histogram, and summary tables |
| `otel.hyperdx_sessions` | 30 days | Session replay |
| Network/IDS tables | Per table | Existing raw and aggregate TTLs remain separate from `otel` |

The `otel` tables use storage policy `telemetry`, rooted at
`/var/lib/telemetry/clickhouse`; `config/vm.yml` declares a 2 TiB telemetry disk.
DDL and storage configuration live in
`clickhouse/20-otel-schema.sql` and
`ansible/playbooks/monitoring_stack/clickhouse-config.d/aether-telemetry-storage.xml`.

### ClickHouse catalog and migrations

For table and view descriptions, query the live catalog with a telemetry reader.
[Migration 056](../clickhouse/migrations/056_table_comments.sql) added comments
to 55 objects, including the six profiling views. This query reads metadata only.

```sql
SELECT database, name, engine, sorting_key, comment
FROM system.tables
WHERE database IN ('otel', 'aether', 'zeek', 'suricata', 'estate_updates')
  AND notEmpty(comment)
ORDER BY database, name
LIMIT 100
```

**Get approval for the host and database rollout before merging a migration.**
Both stacks are active in [yuba.yml](../yuba.yml). The
[main pipeline](../.gitlab/ci/yuba.yml) runs `yuba-apply` on changed stacks.
It deploys the `monitoring-stack` closure with its bundled helper first.
The dependent `clickhouse` stack then applies every pending Goose migration
through the last version in that bundle. The separate
[Zeek IPv6 storage operation](#zeek-ipv6-storage-owner-operation) remains manual.

Check the job and Yuba receipts for the merged SHA. A new migration needs
successful `goose_apply`, `goose_status` and `goose_sample` results.
[Job 151728](https://gitlab.home.shdr.ch/so/aether/-/jobs/151728) applied 056.
To check the installed version and manifest without writing, run these commands
in the Nix dev shell from the repository root at the deployed commit.

```sh
host="root@$(yq -r '.monitoring_stack.ip' config/vm.yml)"
ssh "$host" yuba-clickhouse-goose observe
(cd clickhouse && sha256sum migrations/*.sql checks/sample.sql | sha256sum)
```

`observe` returns `v1 <goose-version> <manifest> <current>`. Compare the
manifest with the local digest and the current version with the last migration
in that checkout. If either differs, inspect the rollout and history before
retrying. Never edit a sealed migration. A host rollback cannot reverse DDL.

### ClickHouse server memory cap

`max_server_memory_usage` is 7516192768 bytes (7 GiB) on the 16 GiB guest. It is
set in the storage XML above, which `nix/hosts/monitoring-stack/clickhouse.nix`
mounts into the container. It gives telemetry writes more headroom. It is not a
fix for heavy reader queries.

`clickhouse-memory-readback.timer` asks the running server for the value one
minute after ClickHouse starts and then every 10 minutes. In ClickStack Logs,
filter on `ResourceAttributes['host.name'] = 'monitoring-stack'` and search for
`clickhouse_effective_setting`:

```
clickhouse_effective_setting name=max_server_memory_usage value=7516192768
```

A failed query logs an error and no value line. A missing line is not proof of
the cap. To read the value at once, run
`systemctl start clickhouse-memory-readback` on the host.

**Startup wait.** A started container does not answer yet. The `yuba-apply`
job probes `/ping` once, directly after activation, and rolls the host back if
the probe fails. So `ExecStartPost` of `clickhouse.service` polls the local
`/ping` until it answers, for at most 38 seconds. A timeout logs an error and
does not stop or restart ClickHouse, so a slow start of a large database cannot
loop. The deploy probe still fails if the server does not answer.

**Deploy.** Merge to `main`. The `yuba-apply` job deploys the
`monitoring-stack` stack. Activation restarts ClickHouse, so ingestion pauses.
Confirm that new rows arrive and that the collector queues drain.

**Rollback.** Set the XML value back to 6442450944 (6 GiB) on `main` and deploy
it the same way. In an emergency, run `sudo nixos-rebuild switch --rollback` on
the host. That reverts the whole last activation, and the next `yuba-apply` of
`main` restores it, so also change the value on `main`.

Tempo, GreptimeDB, Janus, VM Grafana, Prometheus, and Loki have been removed.
GreptimeDB's archive bucket is retained, not an active telemetry archive;
`tofu/home/kubernetes/db_backups.tf` retires its credential-generation resources
with `destroy = false`. Prometheus and Loki were retired on 2026-10-30 after
`scripts/telemetry-migration` backfilled their history into ClickHouse: logs from
2026-09-29 11:09 UTC and metrics from 2026-09-30 17:09 UTC (older Prometheus data
had passed its 30-day retention; Prometheus itself has no samples for
2026-10-03 03:00–13:00 UTC). Their units and quadlets are gone; the
`prometheus_storage` volume and `/var/lib/telemetry/loki` remain on the VM until
deleted deliberately.

### Grafana, HyperDX, and tenancy

`tofu/k8s-platform/grafana.tf` declares Grafana 13.4.0, pinned plugins,
CloudNativePG Postgres state, and provisioning from `grafana_assets/dashboards` and
`grafana_assets/alerting` beneath that directory. The single datasource UID `clickhouse`
uses `https://clickhouse.home.shdr.ch` with `queryTimeout = 30`.

Grafana org 1 uses `grafana_readonly`; HyperDX uses `hyperdx_reader`; Holmes,
orion, and investigation scripts use `agent_reader`. Tenant organizations,
datasources, and service accounts are declared from `config/tenants.yml` in
`grafana.tf`; each datasource uses its `tenant_<name>` ClickHouse identity.
`nix/hosts/monitoring-stack/clickhouse.nix` defines the row policies.
Raw profiles are stored in `otel_private.otel_profiles` with a seven-day TTL. Staff dashboards read `otel.profile_cpu_by_workload`, `otel.profile_coverage_census_minute`, `otel.profile_kubelet_cpu`, and `otel.profile_kubelet_paths`. `otel.profile_cpu_by_workload` separates matched pods, Kata hypervisor processes (`kata_hypervisor`), unmatched containers, and host processes; `otel.profile_coverage_census_minute` provides bounded recurring coverage counts without exposing frames, symbols, or addresses. Raw frames stay private and tenant roles have no profile grants. `44-k8s-entity-history.sql` also materializes `k8s-cluster` entity events into `otel.k8s_entity_events` and `otel.k8s_entity_intervals` (30d TTL) for as-of lookups after pod deletion, rollouts, and IP reuse.

Operator entry points:
- `task ctl -- triage` / `task ctl -- cpu` / `task ctl -- coverage` (`scripts/aetherctl.bb`)
- Dashboards: `incident-landing`, `talos-kubelet-cpu`, and `otel-correlation-health`
- Fleet inventory & census: [`docs/observability-inventory.md`](observability-inventory.md), `config/observability-inventory.yaml`, and `scripts/otel-fleet-census.py`
For the tenant-facing tables,
`service.namespace` scopes all signals, `vc-<tenant>/` ServiceName prefixes also
scope logs/session replay, and `service_namespace` metric attributes also scope
metrics. The server is fail-closed for users without row policies.

To replace the password of `grafana_readonly`, `hyperdx_reader` or
`agent_reader` without a login gap: put the new value under the usual key in
`secrets.clickhouse` and the old value under `<key>_previous`, then run
`ansible-playbook ansible/playbooks/monitoring_stack/site.yml --tags clickhouse-access`.
ClickHouse now accepts both. Apply the consumers (`grafana.tf`, `holmesgpt.tf`,
`orion.tf`, `hyperdx.tf`), and **for `hyperdx_reader` specifically**, also run
`nix develop --command ./scripts/sync-hyperdx-connection.sh --apply` (or update
**Team Settings → Connections** in the HyperDX UI): HyperDX only imports
`connections.json` into MongoDB on an empty database, so rolling the pod after
updating `hyperdx-config` leaves the stale password in MongoDB and breaks the
ClickStack MCP (`meridian.tf`). Verify `clickstack_list_sources` succeeds, then
delete `<key>_previous` and run the `clickhouse-access` tag again so the old
password is refused. The `turmeric` user's password is a
`random_password` in `turmeric.tf`; replace it with `tofu apply -replace` and
restart Turmeric's three deployments, because the chart does not restart them
when the Secret changes. Its `turmeric_ro_*` project readers are rotated by
Turmeric itself (`turmeric bootstrap clickhouse-sync --rotate --project <id>`).

Every one of these clients sends its password in the `X-ClickHouse-Key` request
header. Both gateways' Caddy remove that header, and the other credential
headers, from their logs before the lines reach `otel.otel_logs` (see
[networking.md](networking.md#log-scrubbing)).

Grafana service-account tokens are written to OpenBao at `<tenant>/grafana`,
`assay/grafana-alerting`, and `aether/grafana-automation`; SOPS `grafana_sa_token`
holds the automation Viewer token.

`tofu/home/kubernetes/hyperdx.tf` declares the ClickStack chart in namespace
`hyperdx`, exposed at `https://hyperdx.home.shdr.ch`. HyperDX uses local accounts
only: keep its team admin-only, not a tenant access surface. Admin credentials
are in SOPS `hyperdx.admin_email` / `hyperdx.admin_password`. Its HTTPRoute sets
`X-Forwarded-Proto: https` for secure login cookies.

### Network observations

VyOS, QSS, and GigaHub exporters use the shared schema-v1 sealed-NDJSON
contract. Host agents tail only atomically sealed `.ndjson` files, retain
persistent cursors, delete files after accepted OTLP delivery, and route each
source through a dedicated `log.source` value into the replay-idempotent
`network.observations` ClickHouse table.

GigaHub host observations carry every `Device/Hosts` entry—MAC, IP, hostname,
active state, lease data, and normalized Ethernet/Wi-Fi interface—without
identity-valued Prometheus labels or exporter-side truncation. The low-cardinality
`gigahub_hosts_active_by_interface_type` metric answers aggregate activity.
The Aether role keeps `gigahub_observations_enabled` false while the deployed
package remains pinned to v0.2.0; enable it with the first compatible exporter
artifact to activate the prepared filelog and ClickHouse path.

### Zeek `conn.IngestedAt` (Argos ingestion cursor)

`zeek.conn.IngestedAt` is `DateTime64(3, 'UTC')` set by the typed-table materialized view as `now64(3)` when ClickHouse accepts the row into typed storage. It is **not** Zeek sensor event time (`Timestamp`) and **not** OTEL collection time.

| Topic | Contract |
| --- | --- |
| Greenfield DDL | `clickhouse/02-typed-tables.sql` + `clickhouse/03-materialized-views.sql` |
| Live cutover | `clickhouse-migrations/09-zeek-conn-ingested-at.sql` (shadow `conn_v2` + `EXCHANGE TABLES`, then recreate `conn_mv TO zeek.conn`; **not** in `docker-entrypoint-initdb.d`) |
| Historical rows | At cutover, `IngestedAt = toDateTime64(Timestamp, 3, 'UTC')` |
| Producer ack → typed visibility | OTEL `clickhouse/zeek` uses `async_insert: true` with `wait_for_async_insert=1`; MVs remain synchronous on INSERT. Successful exporter acknowledgement implies the typed `zeek.conn` row is query-visible. |
| Visibility SLO | Conservative **60s** (2× server `async_insert_busy_timeout_max_ms` of 30s). With wait-on-flush, post-ack visibility is immediate; the SLO bounds end-to-end batching delay for watermark planning. |
| Argos settle floor | `ARGOS_INGEST_SETTLE_SECONDS >= max(300, 2 × visibility_slo) = 300`. Default Argos `evaluation_interval` is 3600s; `2 × 60 < 3600` holds. |

**Cutover verification (after applying `09-…` on a live volume):**

1. Pre-cutover row: `IngestedAt` is non-null and equals event `Timestamp` (ms UTC).
2. Insert a fixture with an old event `Timestamp` after cutover; `IngestedAt` is near `now64(3)`, not the old event time.
3. Two fixtures on opposite half-open `IngestedAt` boundaries are each selected by exactly one `[start,end)` discovery window.
4. Live `count()` on `zeek.conn` keeps rising; OTEL Zeek exporter shows no insert errors; Grafana panels that filter on `Timestamp` are unchanged.
5. Stress: after an acknowledged insert, the typed row is visible before any configured safe cutoff derived from the visibility SLO.
6. No post-cutover row has `IngestedAt` earlier than the cutover boundary.

Do not apply `09-…` without an explicit live-change approval (pause producers per the SQL runbook header).

## Monitoring Agents

### VM Monitoring Agent

Fedora/Debian VMs use the `vm_monitoring_agent` Ansible role; NixOS guests use
`nix/modules/otel-agent.nix`. Both run a local OTel Collector and push telemetry
to the central OTLP endpoint. Exact receivers vary by host declaration.

**Collects:**

- Host metrics via hostmetrics receiver (CPU, memory, disk, network, filesystem, load)
- Container metrics via podman/docker receiver (auto-detected)
- Local exporter metrics via prometheus receiver (Caddy, app-specific)
- Journald logs (configurable units)
- File logs (configurable patterns)

**Features:**

- Everything exports via OTLP — no direct Prometheus scraping of VMs
- Immutable OS support (rpm-ostree, Bazzite)
- GPU metrics auto-detected (Nvidia SMI exporter installed automatically)
- Persistent cursor storage for reliable log delivery

**Service:** `aether-otel-collector`

### Certificate expiry and renewal health

Certificate coverage is split by the component that owns the certificate:

| Runtime | Source | Metrics path |
| --- | --- | --- |
| Ansible-managed VMs | Explicit step-ca leaf files, plus selected renewal services/timers | `certificate_monitoring` role → local OTEL Prometheus receiver |
| NixOS machine-cert users | `/etc/ssl/certs/machine.crt` and `step-ca-cert-renew.service` | `nix/modules/step-ca-cert.nix` → local OTEL Prometheus receiver |
| Kubernetes | cert-manager controller `certmanager_certificate_*` metrics | cluster OTel collector → central collector → ClickHouse |

The local file exporter watches only paths declared by the owning playbook or
Nix module; it does not scan directories or private keys. Grafana rules alert
at less than 30% of the certificate lifetime, on expired files, and when a
configured renewal service or timer is failed/down. Kubernetes uses
cert-manager's renewal timestamp because the cluster contains both long-lived
application certificates and short-lived Istio workload certificates.

Proxmox `pve-ssl.pem` is intentionally not included: Proxmox owns that
certificate and its renewal path. Proxmox hosts become part of this file-cert
coverage when the planned journal-gateway step-ca certificates are deployed.

### Host Monitoring Agent

Deployed to Proxmox hosts via `host_monitoring_agent` role. Exposes metrics scraped by the central OTEL Collector's prometheus receiver.

| Exporter       | Port | Metrics                                       |
| -------------- | ---- | --------------------------------------------- |
| Node Exporter  | 9100 | CPU, memory, disk I/O, network, filesystems   |
| SMART Exporter | 9633 | Disk health, temps, wear, reallocated sectors |

**Services:** `aether-node-exporter`, `aether-smartctl-exporter`

### Journal Forwarder

The agent-free hosts (five Proxmox hypervisors + the AWS/GCP cloud VMs) run no
local OTel agent, so their logs are collected pull-based by
`otel-journal-gatewayd-forwarder` on `monitoring-stack`. It polls each host's
`systemd-journal-gatewayd` (`:19531`) and ships OTLP logs to the local central
collector, which writes them to ClickHouse. Deploy with `task configure:journal-gateways`
(the gateways) and `task configure:journal-forwarder` (the collector side).

| Hop | Transport / authn |
| --- | --- |
| forwarder → Proxmox hosts | HTTPS mTLS. gatewayd serves plain HTTP on loopback; **ghostunnel** terminates client-cert mTLS on the mgmt IP (Debian systemd is openssl-built, so gatewayd's own `--trust` is unavailable). The trust anchor is the `pki-journal-client` intermediate — it signs exactly one leaf, so it *is* the authorization policy — plus an `--allow-cn` allowlist. |
| forwarder → cloud VMs | Plain HTTP bound to the routed WireGuard site IP (`10.1.0.10` AWS, `10.2.0.10` GCP, `10.3.0.10` OCI). WireGuard + the host nftables rule (only `10.0.2.3` may reach `:19531`) + the VyOS `CLOUD` zone are the authn boundary. Tailscale was retired on these nodes. |
| forwarder → OTLP | loopback `http://127.0.0.1:4318`, plain. |

The forwarder's client cert is minted by **vault-agent** (Ansible `openbao_agent`
role) from `pki-journal-client/issue/forwarder` via the dedicated
`journal-forwarder` cert-auth role (pinned to `monitoring-stack.home.shdr.ch`,
never the shared `aether-machine` role). Renewal restarts the forwarder; the
gatewayd server certs (step-ca `machine-bootstrap`) renew and restart ghostunnel.

Logs land in `otel.otel_logs` with **`ServiceName` = the source host** (matching
the fleet convention: VM agents set `service.name` = hostname). The forwarder
itself emits `service.name` = the systemd unit, so the central collector rewrites
it to the host (`transform/journal_forwarder_identity`, scoped by
`instance_type`); the unit is preserved as `journald_unit_name`. Host and unit
attributes can be queried through the ClickHouse resource/log attribute maps.
On a fresh deploy each source's cursor is seeded to the current journal tail,
so long-uptime hosts do not automatically backfill weeks of stale entries.

Metrics on `127.0.0.1:9091` (`ojgf_*`) are scraped by the VM agent; the
`Journal Forwarder` Grafana group alerts on poll-stale, poll-errors, and absent
(all `severity: warning`).

Host mail delivery is monitored by `tofu/k8s-platform/grafana_assets/alerting/rules/host-mail.yml`
(`Proxmox Host Mail Deferred or Expired`). It checks `otel.otel_logs` over a 2-hour
look-back for each Proxmox host (`instance_type = proxmox_host`) every 15 minutes
and matches `status=expired` or `status=deferred` with `delay=` above 1800 seconds
(including `alias database unavailable`). Labels `severity: warning` and
`domain: monitoring` route to ntfy and Matrix with no email. The alert rule is
declared, and the five Proxmox hosts have not been changed to use the mail relay yet.

### Continuous Talos CPU profiles

The dedicated profiler samples on-CPU work at 19 Hz on every node. The
profiler sends OTLP over mutual TLS directly to the monitoring VM on port
14319. A pod host alias maps `monitoring-stack.home.shdr.ch` to the address
from `config/vm.yml` so the HTTP Host and TLS server name agree. Wildcard DNS
routes traffic to the home gateway, where this listener does not exist.
VyOS rule 29 in `SERVICES-to-TRUSTED` permits only the `TALOS-NODES`
address group to reach this port. Run `task configure:router-talos-profiles`
to apply the rule independently. Check `aether.router_fw_events` for drops
on the destination port if Cilium reports delivery but the export times out.

Each pod requests 50 millicores and 128 MiB. The limits are 500 millicores
and 1 GiB. The Go runtime targets 320 MiB. Compare the pod working set with
the collector's RSS when diagnosing memory pressure. On `talos-neo`, the
original 512 MiB container limit led to OOM kills during rollout.

Check the node list against Ready nodes in Kubernetes. A Ready profiler pod
can still be queuing or dropping exports. Query the staff view for recent
samples, workload attribution and direct trace links separately.

```sql
SELECT node, max(bucket) AS latest, sum(sample_count) AS samples,
       uniqExactIf((k8s_namespace, workload), k8s_namespace != '') AS workloads,
       sumIf(sample_count, k8s_namespace != '') AS attributed_samples,
       sum(trace_linked_rows) AS trace_linked_rows_total
FROM otel.profile_cpu_by_workload
WHERE bucket >= now() - INTERVAL 10 MINUTE AND sample_source = 'ebpf'
GROUP BY node ORDER BY node
```

Host processes also consume CPU. Samples without a namespace may reflect
host work or missing container metadata. A workload match alone does not
prove that a sample belongs to a particular request.

Two warnings in `infra-k8s.yml` report lost profile samples. Both fire after
one loss step, with no pending delay, and look back 5 minutes.

- **OTel Profiler Memory Refusals** (`otel-profiler-memory-refusals`) means the
  profiler's `memory_limiter` refused samples. It reads the refusal counters and
  the limiter's incoming minus outgoing items, and takes the larger value. It
  reads no exporter counter.
- **OTel Profile Export Loss** (`otel-profile-export-loss`) means an exporter
  discarded samples, at the Talos profiler or the central profile collector
  (`otel-profiles-ingress` on `monitoring-stack`). The `reason` label is
  `enqueue_failed` (the sending queue rejected them) or `send_failed` (a
  permanent error, or the retries ran out). A retry that succeeds does not
  count. No other alert reads these two profile counters.

The `loss_time` label says how well the loss is dated. `known` means the loss
occurred between two scrapes at most 90 seconds apart. `unknown` means a longer
scrape gap, or a first scrape of an old process. The loss can then be older than
the alert window. A counter that keeps the same value raises no alert.

The rules read 21,900 seconds back. If a series has no stored row for longer
than that, its old value cannot be read. Its first new row then counts as a
loss with `loss_time` `unknown`.

The export alert cannot see losses at the VM and host profilers. Their own
metrics are off (`nix/modules/otel-profiler.nix`,
`ansible/roles/host_ebpf_profiler`).

The merge request job `profiler-loss-alerts`
(`scripts/check-profiler-loss-alerts.sh`) runs both rules on literal rows, on
forced losses in a standard collector and on recorded production rows. It does
not exercise the eBPF receiver or the profiler distribution. The standard
collector of the same version stands in for the limiter and exporter behavior.
It also does not exercise Grafana's evaluation and notification.

Two warnings in `workload-cpu.yml` report a profiler that loses detail.
**Talos Profiler Map Full** fires for each node and map when the profiler
logged `no more space in map` in the last 30 minutes. **Talos Profiler Mapping
Table Growth** does not depend on log wording. It fires when a node's
`agent.hashmap_pid_page_to_mapping_info.size` gauge stays above 50,000 for
10 minutes. Healthy nodes read below 26,000. `talos-smith` passed 50,000 at
about 2026-12-20 19:00Z, about 90 minutes before its first error. The gauge is
an early indicator of lost detail. It does not measure JavaScript frames or
`v8js` occupancy. The growth warning also fires when the query returns no data
for any node. It does not detect one node that stops reporting while others
still report. More memory, CPU or samples do not enlarge the table. A restart
of the affected node's profiler pod is an owner decision.

### Check workload CPU without opening Grafana

Run `task ctl -- cpu` in the dev shell for a ranked list, or
`task ctl -- cpu --json` for the same evidence and per-node coverage.
This reads aggregate eBPF profiles and node pressure through Grafana's
read-only ClickHouse datasource. It sends no pages and changes no workloads.

The check waits two minutes for ingestion. It compares two consecutive
five-minute windows with the 15 minutes before them. A lead needs at least
20 samples and 50 additional millicores in **each** recent window.
For established workloads, both windows must also reach 1.5 times the
baseline. Baselines with fewer than 20 samples or three observed minutes
are flagged separately. Newly observed names may be scheduled jobs or moves.
Names shared by multiple pods can combine their CPU.

Coverage requires at least 12 of 15 baseline minutes and four of each five
recent minutes on the node. The check includes nodes observed by the CPU
exporter even if their profiles are missing. It cannot discover a node
absent from both sources. Missing PSI stays unknown. The command exits
nonzero if no node is covered or the query fails.

Grafana evaluates the same query every minute. The warning
**Sustained Workload CPU Increase Under Node Pressure** requires a known
baseline, at least 250 additional millicores in both windows, and node CPU
wait over the last ten minutes that reaches at least twice the node's
24-hour median baseline and at least the 10% floor. The baseline excludes
the current ten-minute window and requires at least 72 valid ten-minute
buckets (12 hours). When no baseline exists, the gate falls back to the
10% floor. The condition must persist for five evaluations after the first
match (five minutes). The warning identifies the node, namespace, workload
and smaller increase. It uses the standard notification route. Missing data
does not trigger this warning. Check coverage separately.

Inspect a sustained change against deployments, backups and batch jobs.
Check service errors and latency before escalating. CPU wait measures
contention across the node. It does not prove which workload caused it.

### Talos kubelet CPU profiles

[Open the node dashboard](https://grafana.home.shdr.ch/d/talos-kubelet-cpu/talos-kubelet-cpu-profiles).
The Node dropdown uses `var-target`. Existing alert links supply the initial
node through `var-node`. An empty `var-node=` or a clean URL defaults to
`talos-mouse` for the last hour. The ratio at the top uses the
selected window. **Talos Node Kernel CPU Above User CPU** evaluates the last
hour and requires two hours above 1.

1. Compare the system and user changes with the preceding window and check
   idle CPU. A falling user workload can raise the ratio.
2. Compare the selected node with its peers. The table shows system CPU in
   millicores for the kubelet and pod cgroups alongside whole-node counters.
   Other host work and accounting differences can leave a gap. Missing or
   stale cAdvisor data means the breakdown is incomplete. Check the node
   collector for rejected scrapes. A scrape must fit the exporter queue before
   batching. The node scrape pipeline allows 100,000 points per queue.
3. Check where kubelet CPU goes. The eBPF chart splits each sampled stack
   into opening cgroup files during cAdvisor housekeeping, other housekeeping,
   or other and unresolved work. Both percentages use all sampled kubelet CPU
   as the denominator. File opens are included in housekeeping. These samples
   cover both user and kernel execution. Rates use minutes with samples.
4. In the flame graph, follow a wide branch and use **Focus block** to
   expand it. The view retains caller order but skips unrecognized frames.
   **Self** is time at the last retained operation. Grafana uses nanoseconds
   as sample weights. Read the durations in the table for CPU time.
5. For the whole fleet, compare the two 15-minute windows ending at the
   selected end minute. The ranking groups samples by node, namespace and
   workload name. Shared names can combine containers. It hides the delta
   when either window has fewer than 12 minutes of data on that node. An
   unsampled workload contributes zero in a covered minute. Check node CPU
   wait, scheduled jobs, restarts and service latency before treating an
   increase as a regression. A burst alone does not trigger a page.
6. Compare the workload table, restarts and events. For a focused kubelet
   profile, run the following from the dev shell with the alerted node.
   The task takes one 60-second capture through the
   existing Kubernetes node proxy on `admin@aether-k8s`.

```bash
task talos:profile-kubelet -- talos-mouse
```

The task runs an isolated local Collector with the pprof receiver, prints
inclusive CPU shares and saves private OTLP JSON in `~/.aether-toolbox/profiles/`.
Local files have no automatic expiry. Remove them when the investigation ends.
The Docker container has no network access or kubeconfig. No pod, node role
or kernel setting is changed. The profile covers kubelet, including its system
calls. It cannot identify kernel functions or attribute all node CPU to kubelet.

**Publishing is optional.** After rollout, append `--publish` to the capture
command to send that capture over SSH to the loopback-only OTLP/HTTP receiver
on monitoring-stack. Verify the host key and use the normal step-ca SSH login.
The dedicated Collector runs with the profiles feature gate, a 256 MiB memory
limit and half a CPU. It writes to the private table through a local insert-only
account. Compare the pprof rows in **Talos kubelet CPU profiles** against the
capture total. Do not add pprof and eBPF estimates together. They can overlap.

**Deployment dependencies**

Provision the writer through core first. Run `task configure:monitoring-stack`
and `task configure:monitoring-stack-access` (access grants/users only; forward
ClickHouse schema migrations live in `clickhouse/migrations/` and apply through
the enabled `clickhouse` Goose stack, so `task configure:monitoring-stack-schema`
is disabled) and verify access with each reader role. Check the certificate identity on port
14319 before enabling agents.
In k8s-platform, `otel_profiling_pki_ready` requests the client certificate.
Set core's `talos_ebpf_profiling_ready` and then k8s-platform's
`otel_profiling_ready` together in the same maintenance window. Both switches
default to true. For rollback set the platform switch to false and verify the
DaemonSet is gone before restoring the Talos setting in core.
The ordinary Kubernetes collectors do not require host PID access.

See the [node-wide eBPF proposal](exploration/otel-profiles.md) for the
Talos kernel tests and the proposed profiler permissions.

### Talos kernel logs

Every Talos node streams its kernel log (kmsg) off-node through a
`KmsgLogConfig` document (`local.talos_kmsg_log_config` in
`tofu/home/talos_cluster.tf`). It sends `json_lines` over TCP to the central
collector's `tcp_log/talos_kmsg` receiver on `monitoring-stack:5140`
(`monitoring_stack.ports.talos_kmsg`). VyOS rule `SERVICES-to-TRUSTED 27` opens
that port only to the `TALOS-NODES` address group (surgical deploy:
`task configure:router-talos-kmsg`). Talos keeps no kernel log across
reboots, so this is the only record of what led up to a node crash. Because the
logs leave the node as they're written, they survive the crash.

The payload has no hostname, so the receiver maps the TCP peer IP to the
inventory node name. Rows land in `otel.otel_logs` with `ServiceName` =
`host.name` = `k8s.node.name` = the node (e.g. `talos-neo`) and
`ResourceAttributes['log.stream'] = 'talos-kmsg'`. The receiver reads severity from
`talos-level` and keeps `talos-time`, `facility`, `priority`, `seq` and `clock`
as log attributes. Pod logs use `ServiceName` = `<namespace>/<pod>`.

Kernel `talos-time` can drift. The kernel parser leaves the record timestamp
unset so the ClickHouse exporter uses the central collector’s receive time for
`Timestamp`. Delayed or resent lines get the later receive time. Existing rows
keep their original times, including incorrect ones. The controller receiver
(`tcp_log/talos_service`) still parses `talos-time`.

Yuba deploys the live Nix configuration from
`nix/hosts/monitoring-stack/collector.nix`. Do not deploy the collector from the
legacy Ansible template (`ansible/playbooks/monitoring_stack/otel_config.yml.j2`).

Two Grafana alerts in `tofu/k8s-platform/grafana_assets/alerting/rules/infra-k8s.yml` read these logs:

- `talos-oom-sweep-detected` (critical) pages when one node logs more than one OOM controller kill line in 5 minutes. It does not count container exit code 137, so an app that exits 137 during a database outage does not page.
- `talos-kernel-logs-missing` (warning) fires when a Ready node has sent no kernel log line for more than 72 hours. A node that is not Ready is left to the node Ready alerts.

The limit is 72 hours because a healthy node can stay quiet for a long time. Gaps of up to 62.5 hours occurred after 2026-12-09. A single silent node is therefore reported late.

The sweep rule uses `for: 0s` and counts rows, not distinct kills. A sender
restart can resend buffered lines. One kill and its resend 60 seconds later
can trigger a false critical page. Compare the node (`ServiceName`), `seq` and
`clock` within one boot. Check controller logs for two distinct kills on that
node within five minutes. Even distinct old lines can arrive together.

The schema objects from `clickhouse/37-alert-log-hits.sql` are live in ClickHouse since 2026-12-26 16:04:43Z. Forward schema migrations apply through the `clickhouse` Goose stack (`apply_enabled: true` in `yuba.yml` since `5cd11f33`). `task configure:monitoring-stack-schema` is disabled. `task configure:monitoring-stack-access` reconciles grants and users only.

The two alerts go live when the `yuba-apply` job on `main` succeeds after the rules merge. A push to `main` runs that job automatically. Since commit `2c74eff6`, the job accepts both `shdrch` and Cicada.

### Talos cgroup memory pressure

The `node-cgroup-pressure` DaemonSet (`tofu/k8s-platform/node_cgroup_pressure.tf`)
runs an unprivileged, read-only Telegraf 1.41.0 reader (`inputs.cgroup` and
`outputs.prometheus_client`) in `observability` on `talos-smith` only. It mounts
`/sys/fs/cgroup` read-only as its only host path and sets an explicit memory
limit so Talos kill ranking protects the reader. The existing single-replica
`otel-cluster` deployment collector scrapes the endpoint directly
(`job_name = "node-cgroup-pressure"` in `tofu/k8s-platform/otel_collector.tf`).

The current kubelet endpoint omits `/init`, `/podruntime`, and
`/podruntime/runtime`. This reader collects all five Talos service cgroups:

- `/init`
- `/system`
- `/podruntime`
- `/podruntime/runtime`
- `/podruntime/kubelet`

| Metric | Type | Unit | ClickHouse table |
| --- | --- | --- | --- |
| `cgroup_memory_pressure_some_total` | cumulative monotonic counter | microseconds | `otel.otel_metrics_sum` |
| `cgroup_memory_pressure_full_total` | cumulative monotonic counter | microseconds | `otel.otel_metrics_sum` |
| `cgroup_memory_pressure_full_avg10` | gauge | percent (`0` to `100`) | `otel.otel_metrics_gauge` |

Each row carries `ServiceName = 'node-cgroup-pressure'`, `Attributes['node'] = 'talos-smith'`,
and `Attributes['cgroup']` set to one of the five paths above. The collector
strips the `/sys/fs/cgroup` prefix from Telegraf's `path` tag and drops `path`.
Telegraf omits the `host` tag (`omit_hostname = true`).

**Cadence and measurement timestamps**

- Telegraf gathers every `1s` (`round_interval = true`, `precision = "1ms"`, `collection_jitter = "0s"`).
- Telegraf flushes every `1s` (`flush_interval = "1s"`, `flush_jitter = "0s"`).
- `outputs.prometheus_client` exports the collection timestamp (`export_timestamp = true`) and expires samples after `5s` (`expiration_interval = "5s"`).
- The collector scrapes every `2s` with `scrape_timeout = "2s"` and `honor_timestamps = true`.
- ClickHouse `TimeUnix` keeps the Telegraf measurement timestamp, not the scrape, flush, or ingestion time. Count each timestamp once per `(node, cgroup, metric)`. Equal values at different measurement times are valid. Repeated scrapes of one measurement do not create new readings.

**Hierarchy and Talos behavior**

- `/podruntime` includes its children (`/podruntime/runtime` and `/podruntime/kubelet`). Do not add parent and child totals together.
- Talos v1.14.2 combines `/init` and `/system` pressure for its System trigger. Both `/system` and `/podruntime/kubelet` are collected at the same rate for comparison.
- Talos samples memory pressure every 500 ms. Pressure Stall Information (PSI) alone does not record the Talos kill decision.

**Missing-data alert**

`talos-cgroup-pressure-missing` (warning, `for: 10m`, `noDataState: OK`) in
`tofu/k8s-platform/grafana_assets/alerting/rules/infra-k8s.yml` checks all five
expected groups on `talos-smith` only when the node is `Ready`. It queries raw
`otel.otel_metrics_sum` and `otel.otel_metrics_gauge` (not the filtered
`aether.alert_metrics_gauge` or `aether.alert_counters_sum` tables) using raw
measurement `TimeUnix` and `bitAnd(Flags, 1) = 0`. It returns one row per
expected `(node, cgroup)` missing any of the three fresh measurements, so loss
of the whole reader still alerts. Absent data is never treated as zero pressure.
Non-Ready nodes are left to the node Ready alerts.

**Incident lookup query (controller-runtime kill reference)**

Use `otel.otel_logs` with `ResourceAttributes['log.stream'] = 'talos-service'`,
`ResourceAttributes['talos.service'] = 'controller-runtime'`, and
`LogAttributes['controller'] = 'runtime.OOMController'`. Preserve full UTC
fractional seconds from `Timestamp`. Display the trigger and SIGKILL timestamps
separately, and use the SIGKILL timestamp as the kill reference. Do not use
`talos-kmsg`, `machined` copies, or a fixed clock offset. If no
`controller-runtime` SIGKILL record exists, report that the reference is
unavailable. Do not infer a kill from a pressure sample or from a trigger
without a kill.

Historical reference example on `talos-smith`: trigger
`2026-12-25T20:58:24.434467848Z`, SIGKILL `2026-12-25T20:58:24.479572269Z`.

```sql
SELECT
  concat(replaceOne(toString(Timestamp, 'UTC'), ' ', 'T'), 'Z') AS timestamp_utc,
  multiIf(
    position(Body, 'Sending SIGKILL to cgroup') > 0, 'sigkill',
    position(Body, 'OOM controller triggered') > 0, 'trigger',
    'other'
  ) AS event_kind,
  Body
FROM otel.otel_logs
WHERE ResourceAttributes['k8s.node.name'] = {node:String}
  AND ResourceAttributes['log.stream'] = 'talos-service'
  AND ResourceAttributes['talos.service'] = 'controller-runtime'
  AND LogAttributes['controller'] = 'runtime.OOMController'
  AND Timestamp >= parseDateTime64BestEffort({window_start:String}, 9, 'UTC')
  AND Timestamp <= parseDateTime64BestEffort({window_end:String}, 9, 'UTC')
  AND (
    position(Body, 'Sending SIGKILL to cgroup') > 0
    OR position(Body, 'OOM controller triggered') > 0
  )
ORDER BY Timestamp ASC;
```

**Pre-kill 60-second pressure query**

Pass the node name and the UTC `controller-runtime` SIGKILL timestamp from the
lookup above. The query starts from the fixed list of five groups, reads raw
measurement timestamps, excludes stale markers (`bitAnd(Flags, 1) = 1`),
deduplicates repeated scrapes with the same `TimeUnix`, checks consecutive
distinct timestamp gaps and both window edges (`<= 5s`) for every required
series, handles counter resets without negative deltas or fabricated increases
across a reset, and returns `NULL` plus an explicit `status` when coverage is
incomplete or missing. Partial measurements never appear as a complete
zero-pressure result.

```sql
WITH
  parseDateTime64BestEffort({kill_time_utc:String}, 9, 'UTC') AS kill_ts,
  kill_ts - INTERVAL 60 SECOND AS start_ts,
  expected AS (
    SELECT arrayJoin(['/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet']) AS cgroup
  ),
  sum_dedup AS (
    SELECT
      Attributes['cgroup'] AS cgroup,
      MetricName AS metric_name,
      TimeUnix AS ts,
      max(Value) AS val
    FROM otel.otel_metrics_sum
    WHERE ServiceName = 'node-cgroup-pressure'
      AND MetricName IN ('cgroup_memory_pressure_some_total', 'cgroup_memory_pressure_full_total')
      AND Attributes['node'] = {node:String}
      AND Attributes['cgroup'] IN ('/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet')
      AND TimeUnix >= start_ts
      AND TimeUnix <= kill_ts
      AND bitAnd(Flags, 1) = 0
      AND isFinite(Value)
      AND Value >= 0
    GROUP BY cgroup, metric_name, ts
  ),
  sum_stats AS (
    SELECT
      cgroup,
      metric_name,
      count() AS sample_count,
      arraySort(x -> x.1, groupArray((ts, val))) AS series,
      arrayMap(x -> x.1, series) AS ts_list,
      dateDiff('nanosecond', start_ts, arrayMin(ts_list)) / 1e9 AS leading_gap_s,
      if(sample_count >= 2, arrayMax(arrayMap((t1, t2) -> dateDiff('nanosecond', t1, t2) / 1e9, arraySlice(ts_list, 1, sample_count - 1), arraySlice(ts_list, 2, sample_count - 1))), CAST(NULL AS Nullable(Float64))) AS max_internal_gap_s,
      dateDiff('nanosecond', arrayMax(ts_list), kill_ts) / 1e9 AS trailing_gap_s,
      greatest(leading_gap_s, coalesce(max_internal_gap_s, 0), trailing_gap_s) AS max_gap_s,
      toUInt8(sample_count >= 2 AND max_gap_s <= 5) AS covered,
      arrayDifference(arrayMap(x -> x.2, series)) AS diffs,
      arrayCount(d -> d < 0, diffs) AS reset_count,
      if(covered = 1, arraySum(arrayMap(d -> if(d < 0, 0, d), diffs)), CAST(NULL AS Nullable(Float64))) AS increase_us
    FROM sum_dedup
    GROUP BY cgroup, metric_name
  ),
  sum_by_group AS (
    SELECT
      cgroup,
      maxIf(sample_count, metric_name = 'cgroup_memory_pressure_some_total') AS some_samples,
      maxIf(max_gap_s, metric_name = 'cgroup_memory_pressure_some_total') AS some_max_gap_s,
      maxIf(covered, metric_name = 'cgroup_memory_pressure_some_total') AS some_covered,
      maxIf(reset_count, metric_name = 'cgroup_memory_pressure_some_total') AS some_resets,
      maxIf(increase_us, metric_name = 'cgroup_memory_pressure_some_total') AS some_total_increase_us,
      maxIf(sample_count, metric_name = 'cgroup_memory_pressure_full_total') AS full_samples,
      maxIf(max_gap_s, metric_name = 'cgroup_memory_pressure_full_total') AS full_max_gap_s,
      maxIf(covered, metric_name = 'cgroup_memory_pressure_full_total') AS full_covered,
      maxIf(reset_count, metric_name = 'cgroup_memory_pressure_full_total') AS full_resets,
      maxIf(increase_us, metric_name = 'cgroup_memory_pressure_full_total') AS full_total_increase_us
    FROM sum_stats
    GROUP BY cgroup
  ),
  gauge_dedup AS (
    SELECT
      Attributes['cgroup'] AS cgroup,
      TimeUnix AS ts,
      max(Value) AS val
    FROM otel.otel_metrics_gauge
    WHERE ServiceName = 'node-cgroup-pressure'
      AND MetricName = 'cgroup_memory_pressure_full_avg10'
      AND Attributes['node'] = {node:String}
      AND Attributes['cgroup'] IN ('/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet')
      AND TimeUnix >= start_ts
      AND TimeUnix <= kill_ts
      AND bitAnd(Flags, 1) = 0
      AND isFinite(Value)
      AND Value >= 0
      AND Value <= 100
    GROUP BY cgroup, ts
  ),
  gauge_by_group AS (
    SELECT
      cgroup,
      count() AS avg10_samples,
      arraySort(groupArray(ts)) AS ts_list,
      dateDiff('nanosecond', start_ts, arrayMin(ts_list)) / 1e9 AS avg10_leading_gap_s,
      if(avg10_samples >= 2, arrayMax(arrayMap((t1, t2) -> dateDiff('nanosecond', t1, t2) / 1e9, arraySlice(ts_list, 1, avg10_samples - 1), arraySlice(ts_list, 2, avg10_samples - 1))), CAST(NULL AS Nullable(Float64))) AS avg10_max_internal_gap_s,
      dateDiff('nanosecond', arrayMax(ts_list), kill_ts) / 1e9 AS avg10_trailing_gap_s,
      greatest(avg10_leading_gap_s, coalesce(avg10_max_internal_gap_s, 0), avg10_trailing_gap_s) AS avg10_max_gap_s,
      toUInt8(avg10_samples >= 2 AND avg10_max_gap_s <= 5) AS avg10_covered,
      if(avg10_covered = 1, max(val), CAST(NULL AS Nullable(Float64))) AS max_full_avg10
    FROM gauge_dedup
    GROUP BY cgroup
  )
SELECT
  e.cgroup AS cgroup,
  if(coalesce(s.some_covered, 0) = 1, s.some_total_increase_us, CAST(NULL AS Nullable(Float64))) AS some_total_increase_us,
  if(coalesce(s.full_covered, 0) = 1, s.full_total_increase_us, CAST(NULL AS Nullable(Float64))) AS full_total_increase_us,
  if(coalesce(g.avg10_covered, 0) = 1, g.max_full_avg10, CAST(NULL AS Nullable(Float64))) AS max_full_avg10,
  coalesce(s.some_samples, 0) AS some_samples,
  coalesce(s.full_samples, 0) AS full_samples,
  coalesce(g.avg10_samples, 0) AS avg10_samples,
  if(coalesce(s.some_samples, 0) > 0, s.some_max_gap_s, CAST(NULL AS Nullable(Float64))) AS some_max_gap_s,
  if(coalesce(s.full_samples, 0) > 0, s.full_max_gap_s, CAST(NULL AS Nullable(Float64))) AS full_max_gap_s,
  if(coalesce(g.avg10_samples, 0) > 0, g.avg10_max_gap_s, CAST(NULL AS Nullable(Float64))) AS avg10_max_gap_s,
  coalesce(s.some_resets, 0) AS some_resets,
  coalesce(s.full_resets, 0) AS full_resets,
  multiIf(
    coalesce(s.some_samples, 0) = 0 AND coalesce(s.full_samples, 0) = 0 AND coalesce(g.avg10_samples, 0) = 0, 'missing',
    coalesce(s.some_covered, 0) = 0 OR coalesce(s.full_covered, 0) = 0 OR coalesce(g.avg10_covered, 0) = 0, 'incomplete',
    coalesce(s.some_resets, 0) > 0 OR coalesce(s.full_resets, 0) > 0, 'reset_detected',
    'ok'
  ) AS status
FROM expected AS e
LEFT JOIN sum_by_group AS s ON s.cgroup = e.cgroup
LEFT JOIN gauge_by_group AS g ON g.cgroup = e.cgroup
ORDER BY e.cgroup ASC;
```

**Raw cadence check (15 series, including window edges)**

Use a 15-minute UTC window and raw `TimeUnix` values. Do not use bucketed
monitoring charts to prove cadence. Every expected series must have all
consecutive distinct timestamp gaps and both window-edge gaps at most `5s`.

```sql
WITH
  parseDateTime64BestEffort({window_start:String}, 9, 'UTC') AS start_ts,
  parseDateTime64BestEffort({window_end:String}, 9, 'UTC') AS end_ts,
  expected AS (
    SELECT
      {node:String} AS node,
      cgroup,
      metric_name
    FROM (
      SELECT arrayJoin(['/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet']) AS cgroup
    ) AS cg
    CROSS JOIN (
      SELECT arrayJoin(['cgroup_memory_pressure_some_total', 'cgroup_memory_pressure_full_total', 'cgroup_memory_pressure_full_avg10']) AS metric_name
    ) AS m
  ),
  raw_ts AS (
    SELECT Attributes['node'] AS node, Attributes['cgroup'] AS cgroup, MetricName AS metric_name, TimeUnix AS ts
    FROM otel.otel_metrics_sum
    WHERE ServiceName = 'node-cgroup-pressure'
      AND MetricName IN ('cgroup_memory_pressure_some_total', 'cgroup_memory_pressure_full_total')
      AND Attributes['node'] = {node:String}
      AND Attributes['cgroup'] IN ('/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet')
      AND TimeUnix >= start_ts
      AND TimeUnix <= end_ts
      AND bitAnd(Flags, 1) = 0
      AND isFinite(Value)
      AND Value >= 0
    UNION DISTINCT
    SELECT Attributes['node'] AS node, Attributes['cgroup'] AS cgroup, MetricName AS metric_name, TimeUnix AS ts
    FROM otel.otel_metrics_gauge
    WHERE ServiceName = 'node-cgroup-pressure'
      AND MetricName = 'cgroup_memory_pressure_full_avg10'
      AND Attributes['node'] = {node:String}
      AND Attributes['cgroup'] IN ('/init', '/system', '/podruntime', '/podruntime/runtime', '/podruntime/kubelet')
      AND TimeUnix >= start_ts
      AND TimeUnix <= end_ts
      AND bitAnd(Flags, 1) = 0
      AND isFinite(Value)
      AND Value >= 0
      AND Value <= 100
  ),
  series_gaps AS (
    SELECT
      node,
      cgroup,
      metric_name,
      arraySort(groupUniqArray(ts)) AS ts_list,
      length(ts_list) AS distinct_timestamps,
      dateDiff('nanosecond', start_ts, arrayMin(ts_list)) / 1e9 AS leading_gap_s,
      if(distinct_timestamps >= 2, arrayMax(arrayMap((t1, t2) -> dateDiff('nanosecond', t1, t2) / 1e9, arraySlice(ts_list, 1, distinct_timestamps - 1), arraySlice(ts_list, 2, distinct_timestamps - 1))), CAST(NULL AS Nullable(Float64))) AS max_internal_gap_s,
      dateDiff('nanosecond', arrayMax(ts_list), end_ts) / 1e9 AS trailing_gap_s
    FROM raw_ts
    GROUP BY node, cgroup, metric_name
  )
SELECT
  e.node,
  e.cgroup,
  e.metric_name,
  coalesce(g.distinct_timestamps, 0) AS distinct_timestamps,
  if(coalesce(g.distinct_timestamps, 0) > 0, g.leading_gap_s, CAST(NULL AS Nullable(Float64))) AS leading_gap_s,
  g.max_internal_gap_s,
  if(coalesce(g.distinct_timestamps, 0) > 0, g.trailing_gap_s, CAST(NULL AS Nullable(Float64))) AS trailing_gap_s,
  if(
    coalesce(g.distinct_timestamps, 0) > 0,
    greatest(g.leading_gap_s, coalesce(g.max_internal_gap_s, 0), g.trailing_gap_s),
    CAST(NULL AS Nullable(Float64))
  ) AS max_gap_s,
  coalesce(g.distinct_timestamps, 0) >= 2
    AND greatest(g.leading_gap_s, coalesce(g.max_internal_gap_s, 0), g.trailing_gap_s) <= 5 AS cadence_ok
FROM expected AS e
LEFT JOIN series_gaps AS g
  ON g.node = e.node
 AND g.cgroup = e.cgroup
 AND g.metric_name = e.metric_name
ORDER BY e.cgroup ASC, e.metric_name ASC;
```

### Talos-neo cgroup memory counters

The `node-cgroup-memory` DaemonSet (`tofu/k8s-platform/node_cgroup_pressure.tf`)
shows which service or pod group re-reads file pages on `talos-neo`. It is the
same read-only Telegraf reader as the one above. It runs on `talos-neo` only and
has its own scrape job, `node-cgroup-memory`. Telegraf gathers every `5s` and
the collector scrapes every `5s`. `TimeUnix` is the measurement time. A sample
stays available for `12s`, so one missed interval does not remove a series.

Each row has `ServiceName = 'node-cgroup-memory'`, `Attributes['node'] =
'talos-neo'` and `Attributes['cgroup']`, which is the path without
`/sys/fs/cgroup`. The root group is `/`.

Groups: the root, each top-level group (`/kata_overhead` too, when it exists),
each child of `/system` and `/podruntime`, and each pod group under `/kubepods`.
The reader does not collect container groups or children of `/kata_overhead`.

| Metric (`cgroup_memory_` prefix) | Unit | ClickHouse table |
| --- | --- | --- |
| `pressure_some_total`, `pressure_full_total` | microseconds, counter | `otel.otel_metrics_sum` |
| `pressure_full_avg10` | percent | `otel.otel_metrics_gauge` |
| `stat_anon`, `stat_file`, `stat_shmem` | bytes | `otel.otel_metrics_gauge` |
| `stat_workingset_refault_file` (file pages read again), `stat_pgscan`, `stat_pgsteal` | pages, counter | `otel.otel_metrics_sum` |
| `current`, `max`, `high` | bytes | `otel.otel_metrics_gauge` |
| `events_high`, `events_max`, `events_oom`, `events_oom_kill` | events, counter | `otel.otel_metrics_sum` |

**Limits of the data**

- A `max` or `high` value of about `9.22e18` means unlimited.
- A missing limit series on a non-root group means missing data. It never means unlimited.
- The root has no `memory.current`, `memory.max`, `memory.high` or `memory.events` files. Their absence on `/` is normal.
- The kernel counts `shmem` inside `file`. Workload memory is `anon` plus `shmem`. File cache is `file` minus `shmem`.
- `talos-neo` has no swap, so the kernel cannot reclaim `anon` or `shmem` there.
- Sandbox virtual machines hold guest memory as `shmem`. Other processes use `shmem` too, so `shmem` alone does not prove a sandbox.
- `/kata_overhead` holds sandbox memory that is charged outside the pod group, because `tofu/home/kata/configuration-reclaim.toml` sets `sandbox_cgroup_only=false`. Read it as its own row. These counters cannot split its total by pod.
- The `kata-swarm` configuration (`configuration-swarm.toml`) sets `sandbox_cgroup_only=true`. It charges the whole virtual machine to the pod.
- A parent group includes its children. Never add a parent to its child.
- The kernel counts scan and steal on the group that loses pages, not on the group that caused the reclaim.
- The kernel charges a file page to the group that touched it first.

**Which windows to compare**

A compaction window ends at the time of the etcd log line `finished scheduled
compaction` and starts `took` earlier. List the compactions of all members:

```sql
SELECT
  if(match(ResourceAttributes['host.name'], '^[0-9a-fA-F.:]+$'), 'member-by-address', ResourceAttributes['host.name']) AS member,
  Timestamp - toIntervalMicrosecond(toInt64(parseTimeDelta(LogAttributes['took']) * 1000000)) AS window_start,
  Timestamp AS window_end,
  parseTimeDelta(LogAttributes['took']) AS took_s
FROM otel.otel_logs
WHERE ResourceAttributes['talos.service'] = 'etcd'
  AND position(Body, 'finished scheduled compaction') > 0
  AND Timestamp >= parseDateTime64BestEffort({from:String}, 9, 'UTC')
  AND Timestamp <= parseDateTime64BestEffort({to:String}, 9, 'UTC')
ORDER BY window_end
SETTINGS max_bytes_to_read = 5000000000;
```

- A `talos-neo` compaction qualifies when all of these are true:
  - It took 10 seconds or longer.
  - The root and etcd each have at least 3 reader samples inside the window.
  - The root file re-read rate is at least 1,000 pages per second.
  - That rate is at least 3 times the quiet rate.
- The quiet window is the latest window of equal length that meets all of these:
  - It ends at least 60 seconds before the slow compaction starts.
  - It starts at most 5 minutes before the slow compaction starts.
  - It starts at least 60 seconds after the previous compaction ended on every member.
  - It overlaps no compaction on any member.
  - The root and etcd each have at least 3 samples in it.
- If no quiet window exists, the compaction does not qualify.
- Use the longest qualifying compaction in the first hour after rollout. If that hour has none, use the first one that qualifies within 24 hours. If none qualifies by then, report the check as unverified.
- Keep the whole reading within 50 queries and 50 GiB.

**Comparison query**

Each change runs from the last sample at or before the window start to the first
sample at or after the window end. The rate divides by the actual time between
those two samples. `samples_in_window` counts the re-read samples inside the
window. A `NULL` means that a boundary sample is missing. A negative change
means that the counter restarted, so do not use it. The limits show the value at
the window end.

```sql
WITH
  [
    ('quiet', parseDateTime64BestEffort({quiet_start:String}, 9, 'UTC'), parseDateTime64BestEffort({quiet_end:String}, 9, 'UTC')),
    ('slow', parseDateTime64BestEffort({slow_start:String}, 9, 'UTC'), parseDateTime64BestEffort({slow_end:String}, 9, 'UTC'))
  ] AS windows,
  [
    'cgroup_memory_stat_workingset_refault_file', 'cgroup_memory_stat_pgscan', 'cgroup_memory_stat_pgsteal',
    'cgroup_memory_stat_anon', 'cgroup_memory_stat_shmem', 'cgroup_memory_stat_file',
    'cgroup_memory_pressure_some_total', 'cgroup_memory_pressure_full_total',
    'cgroup_memory_current', 'cgroup_memory_max', 'cgroup_memory_high',
    'cgroup_memory_events_high', 'cgroup_memory_events_max', 'cgroup_memory_events_oom', 'cgroup_memory_events_oom_kill'
  ] AS names,
  pods AS (
    SELECT ResourceAttributes['k8s.pod.uid'] AS uid,
      concat(ResourceAttributes['k8s.namespace.name'], '/', ResourceAttributes['k8s.pod.name']) AS pod
    FROM otel.otel_metrics_gauge
    WHERE MetricName = 'k8s.pod.memory.working_set'
      AND TimeUnix >= windows[1].2 - INTERVAL 5 MINUTE AND TimeUnix <= windows[2].3 + INTERVAL 5 MINUTE
    LIMIT 1 BY uid
  ),
  samples AS (
    SELECT MetricName, Attributes['cgroup'] AS cgroup, TimeUnix, Value
    FROM otel.otel_metrics_sum
    WHERE ServiceName = 'node-cgroup-memory' AND bitAnd(Flags, 1) = 0
      AND TimeUnix >= windows[1].2 - INTERVAL 1 MINUTE AND TimeUnix <= windows[2].3 + INTERVAL 1 MINUTE
    UNION ALL
    SELECT MetricName, Attributes['cgroup'] AS cgroup, TimeUnix, Value
    FROM otel.otel_metrics_gauge
    WHERE ServiceName = 'node-cgroup-memory' AND bitAnd(Flags, 1) = 0
      AND TimeUnix >= windows[1].2 - INTERVAL 1 MINUTE AND TimeUnix <= windows[2].3 + INTERVAL 1 MINUTE
  ),
  grouped AS (
    SELECT
      w.1 AS window_name,
      cgroup,
      argMaxIfForEach(arrayMap(n -> Value, names), arrayMap(n -> TimeUnix, names), arrayMap(n -> MetricName = n AND TimeUnix <= w.2, names)) AS v0,
      maxIfForEach(arrayMap(n -> toNullable(TimeUnix), names), arrayMap(n -> MetricName = n AND TimeUnix <= w.2, names)) AS t0,
      argMinIfForEach(arrayMap(n -> Value, names), arrayMap(n -> TimeUnix, names), arrayMap(n -> MetricName = n AND TimeUnix >= w.3, names)) AS v1,
      minIfForEach(arrayMap(n -> toNullable(TimeUnix), names), arrayMap(n -> MetricName = n AND TimeUnix >= w.3, names)) AS t1,
      uniqExactIf(TimeUnix, MetricName = names[1] AND TimeUnix >= w.2 AND TimeUnix <= w.3) AS samples_in_window
    FROM samples
    ARRAY JOIN windows AS w
    GROUP BY window_name, cgroup
  ),
  changes AS (
    SELECT
      window_name, cgroup, samples_in_window, v1, t1,
      arrayMap((a, b, x, y) -> if(x IS NULL OR y IS NULL, NULL, b - a), v0, v1, t0, t1) AS d,
      arrayMap((x, y) -> dateDiff('millisecond', x, y) / 1000, t0, t1) AS s
    FROM grouped
  )
SELECT
  window_name,
  cgroup,
  if(position(cgroup, '/kubepods/') = 1, coalesce(nullIf(pods.pod, ''), 'unmapped'), '') AS pod,
  samples_in_window,
  d[1] / s[1] AS file_rereads_per_s,
  d[1] AS file_rereads,
  d[2] AS pgscan,
  d[3] AS pgsteal,
  d[4] AS anon_change_bytes,
  d[5] AS shmem_change_bytes,
  d[6] - d[5] AS file_minus_shmem_change_bytes,
  d[7] / s[7] AS some_stall_us_per_s,
  d[8] / s[8] AS full_stall_us_per_s,
  if(t1[9] IS NULL, if(cgroup = '/', 'not on root', 'missing'), toString(toUInt64(v1[9]))) AS current_bytes,
  multiIf(t1[10] IS NULL, if(cgroup = '/', 'not on root', 'missing'), v1[10] >= 9e18, 'unlimited', toString(toUInt64(v1[10]))) AS max_bytes,
  multiIf(t1[11] IS NULL, if(cgroup = '/', 'not on root', 'missing'), v1[11] >= 9e18, 'unlimited', toString(toUInt64(v1[11]))) AS high_bytes,
  d[12] AS events_high,
  d[13] AS events_max,
  d[14] AS events_oom,
  d[15] AS events_oom_kill
FROM changes
LEFT JOIN pods ON pods.uid = replaceAll(extract(cgroup, '/pod([^/]+)$'), '_', '-')
ORDER BY cgroup, window_name
SETTINGS max_bytes_to_read = 5000000000;
```

Pod names come from `kubeletstats` through the pod UID in the group path. A group
with no match stays in the result as `unmapped`.

**Cross-check of the root counter**

The node-level counter `node_vmstat_workingset_refault_file` is in
`otel.otel_metrics_gauge`, and `node-exporter` is scraped every `30s`. Compare
its increase with the root group only over one interval of 10 to 15 minutes that
contains both windows. Never compare them over one short compaction. Start and
end the interval at `node-exporter` sample times, and use the nearest root
samples. Make it longer only if both windows do not fit.

```sql
SELECT MetricName, TimeUnix, Value
FROM
(
  SELECT MetricName, TimeUnix, Value FROM otel.otel_metrics_gauge
  WHERE MetricName = 'node_vmstat_workingset_refault_file' AND Attributes['node'] = 'talos-neo'
    AND TimeUnix >= parseDateTime64BestEffort({from:String}, 9, 'UTC') - INTERVAL 1 MINUTE
    AND TimeUnix <= parseDateTime64BestEffort({to:String}, 9, 'UTC') + INTERVAL 1 MINUTE
  UNION ALL
  SELECT MetricName, TimeUnix, Value FROM otel.otel_metrics_sum
  WHERE ServiceName = 'node-cgroup-memory' AND MetricName = 'cgroup_memory_stat_workingset_refault_file'
    AND Attributes['cgroup'] = '/'
    AND TimeUnix >= parseDateTime64BestEffort({from:String}, 9, 'UTC') - INTERVAL 1 MINUTE
    AND TimeUnix <= parseDateTime64BestEffort({to:String}, 9, 'UTC') + INTERVAL 1 MINUTE
)
ORDER BY MetricName, TimeUnix
SETTINGS max_bytes_to_read = 5000000000;
```

### VM serial consoles (panic capture)

kmsg shipping can't capture a kernel panic, because the userspace sender dies
with the kernel. A VM with `serial_console: true` in `config/vm.yml` gets a fix
in three parts:

- a `socket` serial port (`serial_device` on `proxmox_virtual_environment_vm.talos`);
- the kernel console on `ttyS0`. UKI-booted Talos takes kernel args only from
  its image, so these nodes install `local.talos_nvidia_serial_schematic`, whose
  schematic adds `console=ttyS0,115200n8 console=tty0`;
- `aether-vm-console@<vmid>.service` on the Proxmox host (ansible role
  `vm_serial_console`, `task configure:vm-serial-consoles`). It copies
  `/var/run/qemu-server/<vmid>.serial0` into the host journal.

The journal forwarder ships those lines to ClickHouse as `ServiceName` = the
host, with `LogAttributes['syslog.identifier'] = 'vm-console-<vmid>'`. Only
`talos-neo` (VM 1031, host `neo`) uses this. The socket accepts one client, so
stop the unit before running `qm terminal <vmid>`.

### vigil (cloud control-plane audit)

The control-plane audit layer (CloudTrail, GCP Cloud Audit, OCI Audit,
Tailscale state, Cloudflare audit logs) is collected by **vigil**, a Rust
forwarder (sibling repo `~/projects/vigil`) deployed as a single-replica
`serve` Deployment in the `cloud-audit` namespace. It polls provider audit
APIs on a per-collector cadence (5 min mutation feeds, daily posture
snapshots), normalizes into the contract in vigil `docs/schema.md`, and
ships OTLP logs and OTLP gauges (`vigil_*`) to ClickHouse through the collector.
Auth is keyless: pod SA token →
Keycloak federated-jwt (`aud=cloud-audit`) → per-provider read-only
federation; the two static tokens (Tailscale/Cloudflare) are read from
OpenBao per iteration. Heartbeat is the `vigil_collector_*` gauge triple
plus a per-run summary log line; the `cloud-audit-*` Grafana group alerts
on feed-absent/run-failed plus the estate-specific event rules
(warning-first, soak-then-promote). Deployment, Kyverno pod pin, and Cilium
egress pin live in `tofu/home/kubernetes/cloud_audit.tf`.

#### Audit arrival times (Goose migration 053)

A cloud audit record can reach ClickHouse 20 minutes after its event time.
`otel.otel_logs` keeps only the event time, so a short alert window misses the
record. The materialized view `aether.vigil_audit_arrivals_mv` copies each
qualifying AWS, GCP and OCI record to `aether.vigil_audit_arrivals`. The table
adds `ArrivedAt`, the time of the insert. It has one row for each delivery and
keeps each row for 7 days after arrival. It has no backfill. The eight AWS, GCP
and OCI security rules in
`tofu/k8s-platform/grafana_assets/alerting/rules/cloud-audit.yml` read this
table and count each `(Provider, Collector, EventId)` event from the last 24
hours when its first arrival is in the last 20 minutes. Events older than 24
hours do not alert and need a manual search in `otel.otel_logs`. The separate
Vigil collector limitation (intent 199) stays. Do not merge or deploy those
rules before the arrival view is live, because a rule that reads a missing
table goes to Error. `grafana_readonly` already reads `aether.*`.

#### Production release

Follow the [ClickHouse release procedure](#clickhouse-catalog-and-migrations).
The migration history through the first catalog comments is listed below.

| Version | File | Change |
| ------- | ---- | ------ |
| 047 | `047_baseline.sql` | Checks the existing catalog and ledgers |
| 048 | `048_web_masking.sql` | Adds the web secret masking functions |
| 049 | `049_suricata_alert.sql` | Changes `suricata.alert_mv` |
| 050 | `050_suricata_http.sql` | Masks new Suricata HTTP events |
| 051 | `051_zeek_ssh.sql` | Handles rotated Zeek SSH logs |
| 052 | `052_tailnet_attributed_conn.sql` | Replaces `aether.tailnet_attributed_conn` for IPv4/IPv6 |
| 053 | `053_vigil_audit_arrivals.sql` | Adds the arrival table and view |
| 054 | `054_cloudtrail_events.sql` | Adds CloudTrail landing, deduplication and routing |
| 055 | `055_ztunnel_flow_view.sql` | Counts inbound tunnel connections |
| 056 | `056_table_comments.sql` | Describes 55 tables and views in the live catalog |

Stop and investigate if a verification fails or new log rows stop arriving.

`sample` needs new destination rows for versions 049 to 051 (`suricata.alert`,
`suricata.http`, `zeek.ssh`). A quiet stream fails those three checks. For
version 053, `sample` compares `otel.otel_logs` against
`aether.vigil_audit_arrivals` over a fixed 5-minute window with a 5-second
clock-skew margin. It fails only when a qualifying post-migration source row in
`otel.otel_logs` exists at or after the cut and `aether.vigil_audit_arrivals`
has no row past the cut minus the margin. A quiet Vigil stream passes, so a
migration apply does not wait for the next Vigil poll.
`yuba-clickhouse-goose` prints the ClickHouse error text of each failed
sample attempt to standard error before it retries (`0,1,2,4,8,15` seconds) or
exits 1.

Impact: the new view runs inside every insert into `otel.otel_logs`. It only
filters and copies. A fault in the view or its table can fail those inserts for
all services, so watch log ingestion after `up`.

Rollback is forward-only. There is no down migration, and a NixOS rollback does
not undo ClickHouse changes. Correct a fault with a new migration. If the view
stops log ingestion, the owner can approve `DROP VIEW
aether.vigil_audit_arrivals_mv` as an emergency measure. The table stays. Restore
the view from the statement in the 053 file.

#### CloudTrail deduplicated table (Goose migration 054)

Migration 054 adds a `Null` landing table and a deduplicated audit table keyed
by `event_id`. The central collector does not route `aws.cloudtrail` to
`aether.cloudtrail_ingest` until the five live AWS alert rules read
`aether.vigil_audit_arrivals` and downstream readers cover both tables.

| Object | Role |
| ------ | ---- |
| `aether.cloudtrail_ingest` | `Null` landing table with the 16 non-materialized `otel.otel_logs` columns. It stores nothing |
| `aether.cloudtrail_events` | `ReplacingMergeTree(Timestamp)` ordered by `(event_id)` with the 16 columns, `event_id`, `event_time`, `event_name`, `event_source`, and `idx_event_time_bloom` |
| `aether.cloudtrail_events_mv` | Keeps rows where `vigil_summary` is false (`= 0`) and `event_id` is a non-empty string |
| `aether.cloudtrail_otel_fallback_mv` | Exact complement: writes summaries and rows with no usable `event_id` to `otel.otel_logs` with no collector or provider filter |
| `aether.cloudtrail_arrivals_mv` | Copies qualifying landing rows directly to `aether.vigil_audit_arrivals` using the 053 columns and filters plus `JSONType(Body) = 'Object'` |

- Exact-complement routing ensures every landing row is written once. Run
  summaries stay in `otel.otel_logs`, where Metatron reads them. No
  `aether.vigil_summaries` table exists.
- Because kept rows never reach `otel.otel_logs`, the 053 view
  (`aether.vigil_audit_arrivals_mv`) does not also count them. One landing
  record produces one arrival row.
- Partitioning uses
  `toYYYYMM(coalesce(parseDateTime64BestEffortOrNull(event_time, 3, 'UTC'), Timestamp))`.
  Repeated deliveries of the same `event_id` inside one monthly partition
  collapse on merge or `FINAL`. The newest log `Timestamp` wins.
- Routing checks JSON fields (`JSONExtractBool(Body, 'vigil_summary')` and
  `JSONType`/`JSONExtractString` for `event_id`), never a text search across
  `Body`. An audit record whose user agent contains `vigil_summary` stays in
  `aether.cloudtrail_events`.
- The table has no TTL. It keeps records until someone removes them.
- `nix/hosts/monitoring-stack/clickhouse-goose.sh` allows the five 054
  statements by exact formatted equality only.
- `clickhouse/checks/sample.sql` stays read-only and unchanged from 053.
  Behavioral checks run in `clickhouse/tests/rehearse.sh` (CI job
  `vigil-arrival-goose`) by inserting through `aether.cloudtrail_ingest` and
  reading with `FINAL`.

## API-Based Exporters

Running in the monitoring stack pod, scraped by the central OTEL Collector:

| Exporter     | Target                | Metrics                        |
| ------------ | --------------------- | ------------------------------ |
| PVE Exporter | Proxmox cluster API   | VM/CT status, storage, cluster |
| PBS Exporter | Proxmox Backup Server | Backup jobs, datastore usage   |

## Application Metrics

Collected by VM agents via prometheus receiver, pushed to central stack:

| Source           | VM              | Metrics                     |
| ---------------- | --------------- | --------------------------- |
| AdGuard Exporter | AdGuard LXCs    | DNS queries, blocked count  |
| HAProxy Exporter | Gateway Stack   | Backend health, connections |
| Postfix Exporter | Notifications Stack | Mail queue, delivery stats  |
| Caddy metrics    | Multiple        | Request rates, latencies    |

## Dashboards

Dashboard JSON is provisioned from `tofu/home/kubernetes/grafana/dashboards/`.
Dashboards query ClickHouse SQL, including metrics, logs, traces, and the
existing network/IDS tables. The table below describes dashboard purposes;
the provisioning directory is authoritative for the declared inventory.

| Dashboard       | Purpose                                       |
| --------------- | --------------------------------------------- |
| Proxmox Cluster | Host/VM/LXC resource usage                    |
| Hosts           | Node exporter metrics for Proxmox hosts       |
| Disk Health     | SMART metrics, disk temps, wear levels        |
| DNS             | AdGuard query stats, blocked domains          |
| Reverse Proxy   | Caddy request rates, latencies, errors        |
| HAProxy         | Backend health, connection stats              |
| PBS             | Backup job status, datastore usage            |
| UPS             | Power status, battery, load                   |
| Access Point    | UniFi AP client stats, signal strength        |
| IoT             | Home Assistant                                |
| qBittorrent     | Torrent stats, speeds                         |
| Synapse         | Matrix server metrics                         |
| Postfix         | Mail queue, delivery stats                    |
| ntfy            | Push notification delivery                    |
| IDS Monitoring  | Suricata alerts + Zeek analytics (ClickHouse) |
| Certificates    | Public TLS runway, VM/LXC machine identities, cert-manager inventory, renewal units, and certificate alerts (uid `certificates`) |
| Security Triage | **Single actionable security surface** — firing security-alert queue (`domain=security`) + per-head signal stats & recent-event tables (Suricata, Zeek, Hubble, Tetragon, Trivy, host auth, Keycloak) + drill-down links (uid `security-triage`) |
| Home            | Cross-cutting triage: firing alerts, certificate issues, namespace-contract risk map, saturation/headroom, signal-path health (uid `home`) |
| Site Fabric   | Aether site-fabric target health, WireGuard peer age and traffic, and CrowdSec decisions (uid `site-fabric`) |
| Deskplane v2 | Deskplane web data platform: scrape ops, cache, escalations, browser pool, event-loop lag, jobs, sessions, webhooks; SQL rules in `tofu/home/kubernetes/grafana/alerting/rules/deskplane.yml` are paused |

## Agent Investigations

The supported interactive investigation workflow is the repo-local
[`$investigate-aether`](../.agents/skills/investigate-aether/SKILL.md) skill. It
uses Grafana as the read-only correlation surface, then selects ClickHouse,
Kubernetes, Fleet, Talos, SSH, or a service API based on the symptom. Use
[`$navigate-aether`](../.agents/skills/navigate-aether/SKILL.md) first when the
component's placement or ownership is unclear.

From the repository root:

```bash
G=.agents/skills/investigate-aether/scripts/grafana-read.bb
nix develop -c "$G" dashboards
nix develop -c "$G" alerts        # active instances; omits DeadMansSwitch
nix develop -c "$G" alerts --all  # includes the intentional heartbeat
nix develop -c "$G" rules         # provisioned rule definitions
nix develop -c "$G" contact-points # receiver metadata; URLs are omitted
nix develop -c "$G" sql 'SELECT count() FROM otel.otel_logs WHERE Timestamp > now() - INTERVAL 1 HOUR'
```

The helper uses datasource UID `clickhouse` and obtains the automation Viewer
token from SOPS without printing it. Grafana's datasource uses the
`grafana_readonly` identity with server-enforced grants, row policies, and
resource limits; direct agent queries use `agent_reader`. Investigation remains
read-only. IaC remediation and any
explicitly approved live patch follow `AGENTS.md`.

The automated path is implemented by sibling
[`inquest`](https://gitlab.home.shdr.ch/so/inquest): Grafana dual-delivers every actionable
alert to Kestra, Inquest creates or updates `so/incidents` issues, and
Holmes posts a read-only RCA for human verification. Aether owns Kestra, Holmes,
Grafana routing, secrets, and network policy; Inquest owns the flow IaC and
incident lifecycle. This path is separate from, and not a prerequisite for,
interactive `$investigate-aether` work. The older
[`agentic-incident-response.md`](exploration/agentic-incident-response.md)
document is a superseded AIAgent/Fleet exploration.

## Augur

[Augur](augur.md) reads ClickHouse telemetry and publishes episode transitions to NATS and a private Pop UI. Grafana continues to own alarm evaluation and delivery.

## Alerting

Alerts route through Apprise to ntfy for push notifications. Every
`apprise-*` contact point also contains the Inquest webhook receiver, so critical,
standard, digest, and security alerts are delivered to both their existing human
path and the automated incident path. `kuma-deadman` remains exclusively the
always-firing Uptime Kuma heartbeat; it is not an incident source.

### Severity Levels

| Severity | Routing          | Use Case                     |
| -------- | ---------------- | ---------------------------- |
| critical | apprise-critical | Immediate action required    |
| warning  | apprise-standard | Attention needed, not urgent |

### Alert Rules

| Alert                  | Severity | Condition                        |
| ---------------------- | -------- | -------------------------------- |
| Host Down              | critical | Proxmox node unreachable         |
| Disk Space Low         | critical | <10% free space                  |
| Disk SMART Unhealthy   | critical | SMART status failure             |
| GPU Thermal Throttling | critical | Hardware thermal slowdown active |
| VM Telemetry Agent Silent | warning | A VM sent no `system.uptime` for 15m, held for 5m |
| Rack Switch Restarted  | critical | The switch logged a cold or warm boot in the last 30m |
| Host High CPU          | warning  | >90% CPU for 10m, stays firing for 10m after recovery |
| Host High Memory       | warning  | >90% memory for 5m. While `nix-builder` (VM 1033) is on (at least three distinct `proxmox-cluster` sources report `pve_up = 1` in the 10-minute window), suppress `neo` (`192.168.2.205:9100`) only when mean available memory is at least 4,000,000,000 bytes. The 4 GB floor is a chosen policy and not a measured harm point. Missing or incomplete builder data keeps the 90% rule. |
| Proxmox Host OOM Kill  | warning  | Any positive increase in `node_vmstat_oom_kill` (`otel.otel_metrics_gauge`) over 15m (`for: 0s`) across all Proxmox hosts. Ignores `NoRecordedValue` markers (`Flags` bit 1) and counts counter resets and reboots as 0. |
| Proxmox Host Memory Stall | warning | Full memory PSI stall (`node_pressure_memory_stalled_seconds_total` in `otel.otel_metrics_sum`) above 1% of elapsed time over 2m for 5m across all Proxmox hosts. Requires at least two samples, ignores `Flags` bit 1, and counts drops as 0. The 1% threshold is a chosen starting limit. |
| VM High CPU            | warning  | >90% CPU for 5m                  |
| VM High Memory         | warning  | >90% memory for 5m               |
| Backup Stale           | warning  | Last backup >24h ago             |
| Kubernetes ReplicaSet Not Ready | warning  | Desired replicas exceed ready replicas for 15m |
| GPU High Temperature   | warning  | >85°C for 2m                     |
| GPU High Memory        | warning  | >95% VRAM for 5m                 |
| Talos Node Kernel CPU Above User CPU | warning | On any Talos node, the trailing one-hour system/user CPU ratio stays above 1 for two hours. This is a symptom, not a diagnosis: the rule does not measure the clocksource or identify the source of kernel work. On x86, a TSC watchdog demotion to `acpi_pm` is one possible cause; this mechanism does not apply to ARM. The November 2026 `talos-neo` demotion is historical precedent, not what the rule measures. Check clocksource state and kernel logs on x86, and I/O wait and cgroup OOM/restart activity on any architecture. |
| Node Measurement Source Stale | warning | A provisioned Talos node or workload mount has no valid raw sample of available memory, filesystem available bytes or filesystem size bytes in the last 5 minutes, held for 2 minutes |
| Node Measurement Copy Stale | warning | The same check on `aether.alert_metrics_gauge` while the raw table is fresh |

The two node measurement rules take their roster from the `talos_*` entries of `config/vm.yml`. A change reaches the rules at the next `k8s-platform` apply, and a change to `config/vm.yml` alone does not start one. Failures of one rule arrive as one notification every 5 minutes and repeat after 4 hours. The rules do not cover a node that is not in `config/vm.yml` (today `talos-oracle`, merge request 383).

### App-level alert rules

App-specific SQL rules are provisioned alongside infrastructure rules from
`tofu/home/kubernetes/grafana/alerting/rules/`.
They carry `domain=media` (or their app domain) and route via the default
catch-all to `apprise-standard` unless they carry `channel`/`domain=security`
overrides. Current app rules:

| Alert | Severity | Condition | Source |
| --- | --- | --- | --- |
| Jellyfin SSO Auth Provider Broken | critical | `InvalidAuthProvider` in jellyfin ns [30m] > 0 | ClickHouse logs |
| Jellyfin Gelato Stream Resolution Failures | warning | `Invalid stream, skipping` [1h] > 5 | ClickHouse logs |
| Jellyfin Click-Play-No-Streams | warning | `SyncStreams finished … streams=0` [1h] > 0 | ClickHouse logs |
| Jellyfin strm Link Resolution Rot | warning | `Unable to find linked item` [1h] > 200 | ClickHouse logs |
| Jellyfin Server Down | critical | `jellyfin_up == 0` for 5m | ClickHouse metrics (rebelcore/jellyfin_exporter) |
| Daimyo memory — dreams failing | warning | `daimyo_memory_dreams_total{state="failed"}` of an org other than `qa` rose by 3 or more in 24h | ClickHouse metrics (daimyo-server) |
| Daimyo memory eval — canary leak | warning | `daimyo_memory_eval_leaks` of the last run > 0 | ClickHouse metrics (memory-eval CronJobs) |
| Daimyo memory eval — no weekly result | warning, digest | no `private` suite result in eight days | ClickHouse metrics (memory-eval CronJobs) |
| Daimyo memory eval — memory answers worse than full context | warning, digest | accuracy of the `full-context` arm minus the `memory` arm > 0.1, per suite, last run | ClickHouse metrics (memory-eval CronJobs) |
| Daimyo memory eval — cases that never ran | warning, digest | errored share of the `memory` or `observed` arm > 15% in the private and canary suites | ClickHouse metrics (memory-eval CronJobs) |
| Daimyo events — publishing fails | critical | `daimyo_outbox_failing_rows` stays positive across at least 10 observed minutes in 15 (maximum across replicas per minute, latest reading within 5 minutes), per org except `qa` | ClickHouse metrics (daimyo-server) |
| Daimyo events — dropped for good | warning | `daimyo_outbox_dead_rows_total` increases in 15 minutes, per org except `qa`. Read `outbox.last_error` where `dead_at` is set. | ClickHouse metrics (daimyo-server) |
| NATS JetStream — account filling up | warning | An account's storage ratio stays > 0.75 for 15m. No usable data alerts. A query error shows as Error. | ClickHouse metrics (aether-nats exporter) |
| NATS JetStream — account almost full | critical | An account's storage ratio stays > 0.90 for 15m. No usable data alerts. A query error shows as Error. | ClickHouse metrics (aether-nats exporter) |

Author rules against datasource UID `clickhouse` with SQL; PromQL/LogQL are no
longer dashboard or alert query languages in this deployment. Provisioning is
owned by the Kubernetes Grafana release, not the former VM provisioning tree.

Gelato search can fail independently of stream resolution. On 2026-11-07,
Jellyfin's loaded Gelato 0.26.24.0 reported `Movie/Series has no search catalog`
although the configured AIOStreams manifest advertised both and direct search
worked. The pod still loaded the old assembly despite 0.26.29.0 being staged.
An OpenTofu-managed deployment annotation in `jellyfin.tf` triggered startup
reconciliation, removed the superseded copy, and loaded 0.26.29.0. An authenticated
`/Items` search for `perfect days` then returned three addon results. Check the
loaded assembly and `Gelato.Filters.SearchActionFilter` logs, not just the plugin
directories or an HTTP 200 response, when verifying search recovery.

The same symptom recurred on 2026-11-11 through 2026-11-14 with a different
cause. `api.jikan.moe` was unreachable, so AIOMetadata took about 25 s to build
a cold manifest. AIOStreams gave upstream manifests 3 s (`MANIFEST_TIMEOUT`
default), dropped AIOMetadata, and served a manifest without search catalogs;
Gelato re-read it during its 01:17 UTC tasks and kept that copy until Jellyfin
restarted. `aiostreams.tf` now pins `MANIFEST_TIMEOUT` and
`MANIFEST_INCREASED_TIMEOUT` to 45 s. After a Jellyfin restart, searches
logged `addon=3` and `addon=19` instead of `addon=0`. AIOStreams logging
`failed to fetch manifest, skipping` for AIOMetadata is the signal to look for.



### NATS account storage alerts

Two rules watch how full each NATS account's JetStream storage is. A full account
refuses new events. The warning rule (`nats-account-filling`) needs a ratio above
0.75. The critical rule (`nats-account-critical`) needs a ratio above 0.90. Both
wait 15 minutes, so a shorter crossing does not alert. Exactly 0.75 or 0.90 does
not alert. A sustained 0.96 fires both rules.

The ratio is `nats_account_storage_used` / `nats_account_max_storage`, both in
bytes, from `otel.otel_metrics_gauge` for service `aether-nats`:

- For each account and pod, the query takes the latest sample of each metric
  from the last five minutes.
- A pod counts only when it has both samples and a positive limit. Missing usage
  is not zero.
- The account's value is the highest ratio of its pods. Usage and limit are never
  mixed between pods.

Limits of the promise:

- If no account has usable data for 15 minutes, both rules alert. That alert names
  no account.
- A query error makes the rule state Error. It is not healthy. It can restart the
  15-minute wait.
- One account can stop reporting while other accounts still report. That need not
  alert.

## Alert routing contract

Alerts are routed by label, not by hard-coded receiver. Every rule carries
`severity` (`warning|critical`) and MAY carry `channel` (`page|digest` — an
explicit override), `domain` (`security|governance`), and — for
namespace-scoped SQL rules — contract labels `tier`, `owner`, and `criticality`
joined from the ClickHouse view `aether.namespace_contract`.

The view replaces the Prometheus recording rule and selects the latest
`kube_namespace_labels` attributes over a five-minute lookback from
`otel.otel_metrics_gauge` (DDL: `20-otel-schema.sql`). kube-state-metrics remains
the source of the namespace contract labels.

First-match routing tree (`tofu/k8s-platform/grafana_assets/alerting/notification-policies.yml`).
Where two receivers are listed, each one has its own route with the same match:

| Order | Match | Receiver | Cadence | Meaning |
|---|---|---|---|---|
| 1 | `alertname=DeadMansSwitch` | `kuma-deadman` | group 1m / repeat 30s | heartbeat to the external Uptime-Kuma push monitor |
| 2 | `channel=page` | `apprise-critical`, `cicada-critical` | default | non-negotiable pages (backup freshness, PSS-blocked, metrics-pipeline-dead) regardless of tier |
| 3 | `channel=digest` | `apprise-digest` | wait 15m / group 12h / repeat 24h | explicit review-class |
| 4 | `channel=digest` | `cicada-digest` | wait 15m / group 5m / repeat 24h | explicit review-class |
| 5 | `domain=security, severity=critical` | `apprise-critical`, `cicada-critical` | default | security pages |
| 6 | `domain=security` | `apprise-security` | wait 15m / group 12h / repeat 24h | security review feed (ntfy `/security` + Matrix) |
| 7 | `domain=security, alertname=Tetragon Escape Signal` | `cicada-security` | wait 30s / group 5m / repeat 24h | container escape warnings reach Cicada while they still fire |
| 8 | `domain=security` | `cicada-security` | wait 15m / group 5m / repeat 24h | all other security warnings |
| 9 | `criticality=low` | `apprise-digest` | wait 15m / group 12h / repeat 24h | guest/sandbox namespaces — no 3am pages for low-value workloads |
| 10 | `criticality=low` | `cicada-digest` | wait 15m / group 5m / repeat 24h | guest/sandbox namespaces — no 3am pages for low-value workloads |
| 11 | `criticality=high` | `apprise-critical`, `cicada-critical` | default | platform namespaces page even at `warning` |
| 12 | `severity=critical` | `apprise-critical`, `cicada-critical` | default | catch-all critical |
| 13 | default | `apprise-standard`, `cicada-standard` | default | everything else |

### Security triage

Each security signal is assigned exactly one bucket:

- **page** — Suricata sev-1 (post-soak), Tetragon escape-class policies
  (post-soak), SSH login from a new source, unexpected sudo, PSS
  `FailedCreate`.
- **digest** — Suricata sev-1/2 daily review, Zeek notices, Tetragon
  untrusted-tier policies, Trivy criticals in `backup=critical` /
  `exposure=public` namespaces, Keycloak login-failure bursts, Fleet
  failing-policy notifications (webhook → ntfy `/security`), Kyverno audit-fail
  summary.
- **forensics-only (deliberately no alert)** — Zeek conn/dns/http/ssl/weird,
  Suricata sev-3, Hubble flows, Fleet live/scheduled query history. Query these
  in Grafana/ClickHouse/Fleet; they are evidence, not pages.

### Host authentication detection

Host-layer detection reads journald, not a separate HIDS. Wazuh was removed in
2026-11: its manager, indexer and dashboard ran on `ids-stack` but no agent was
ever enrolled, so its alert rule could not fire.

Every host ships its `sshd`, `sshd-session`, `sudo` and `su` journal entries:

- Ansible-managed VMs: the `vm_monitoring_agent` role matches them by
  `SYSLOG_IDENTIFIER` (`monitored_syslog_identifiers`). Unit names cannot be
  used for this: SSH is `ssh.service` on Debian, `sshd.service` on Fedora and
  `sshd@<conn>.service` when socket-activated, and sudo logs under the calling
  session's scope.
- NixOS VMs: the `otel-agent` module ships the whole journal.
- Proxmox hosts and the three VPSes: the journal forwarder pulls the whole
  journal.

Two materialized views on `otel.otel_logs`
(`clickhouse/21-host-auth-events.sql`) fill
small tables at insert time, because a raw body scan over a useful baseline is
too slow for an alert rule (about 17s for 7 days through the read-only
identity):

| Table | Contents | Retention |
| --- | --- | --- |
| `aether.host_auth_events` | One row per accepted SSH login, sudo command, or denied sudo attempt: `Host`, `Kind`, `User`, `Source`, `Detail` | 400 days |
| `aether.host_log_heartbeat` | Log rows per host per hour | 120 days |

Three rules in `infra-security.yml` read them:

| Rule | Fires when | Severity |
| --- | --- | --- |
| `host-ssh-login-new-source` | An accepted login's (host, user, source) was first seen in the last 30 minutes against a 90-day baseline | critical (pages) |
| `host-sudo-unexpected` | sudo was denied, or a user ran sudo on a host for the first time in 90 days | critical (pages) |
| `host-logs-absent` | A host that logged in the last 30 days has shipped nothing for 24 hours | warning |

Private and tailnet sources are compared as a /24, so a DHCP renewal on a known
network is not a new source; public sources are compared exactly. The two
login rules arm per host one day after that host's first recorded event, so
the first logins to a host that has just started shipping do not alert. The
tables start empty: there is no backfill from `otel_logs`.

The views run on every insert into `otel.otel_logs`. A view that throws would
fail the insert, so they use only non-throwing functions; keep it that way
when editing them.

### Argos network-beacon detector

Argos is a host-level Native AOT systemd worker on `monitoring-stack`; it is not
a Kubernetes workload and exposes no HTTP listener. Its configuration and
deployment harness live in `ansible/playbooks/monitoring_stack/argos.yml`.
`task configure:argos` installs the immutable CI artifact, renders the declared
baseline, applies the idempotent `001_initial` ClickHouse schema with a checksum
ledger, creates a least-privilege `argos` ClickHouse user, and runs the read-only
`argos check` preflight. The service is disabled by default.

The initial declared source contract is a 14-day `zeek.conn` retention with a
measured-safe 300-second settle delay (the ingestion visibility SLO is 60s), an
hourly evaluation boundary, a one-day feature lookback, and a ten-day aligned
bootstrap watermark. Review the current raw-retention horizon and expected
catch-up time before enabling; do not reuse the bootstrap watermark after it is
outside retention.

`clickhouse/02-typed-tables.sql` now declares 90 days for `zeek.conn` and every
other Zeek typed table, and `site.yml` reruns that file (tag `zeek-retention`)
so its `ALTER TABLE ... MODIFY TTL` statements reach the live tables. The Argos
declared contract (`argos_zeek_retention_seconds`, and the `INTERVAL 14 DAY` in
the retention-headroom alert and Security Triage panel) deliberately stays at 14
days: it is a floor, and a longer live TTL passes the preflight below.

Before both `argos check` and service startup can report systemd readiness, Argos
reads the live `zeek.conn` TTL horizon from `system.tables.create_table_query`
and compares it with the declared `ARGOS_ZEEK_RETENTION_SECONDS`. A measured
TTL shorter than the declared value is a hard failure (exit code 9); a measured
TTL greater than or equal to it passes, and the measured value is logged.
Shortening the `zeek.conn` TTL without updating
`argos_zeek_retention_seconds` in `ansible/playbooks/monitoring_stack/site.yml`
therefore fails deployment preflight instead of silently creating blind spots.

Argos refuses to start with exit code 10 when `ARGOS_BOOTSTRAP_START` is already
outside the live retention horizon. This gate applies only while no durable
checkpoint exists. As the 14-day TTL window slides,
`argos_bootstrap_start` in `site.yml` becomes stale; refresh it to a currently
valid, interval-aligned instant in the same change that bumps `argos_version`.

If a running service falls behind the horizon, for example during a long outage,
it does not replay deleted data. It appends exactly one checkpoint with
`advancement_reason = 'source_retention_gap'`, `lost_range_start` set to the
abandoned watermark, `lost_range_end` set to the new watermark, and
`source_retention_contract_version = 'zeek-conn-ttl-v1'`, then resumes normal
cycles. This increments the `argos.detector.data_gaps` counter, allowing the
`argos-source-retention-gap` Grafana rule and the Security-Triage “Argos data
gaps (24h)” panel to fire. Any non-zero data-gap count means real evidence was
lost and requires review.

The Security-Triage “Argos candidate findings” panel resolves each finding's
source IPv4 through `network.mac_ip_history` for MAC and hostname, aggregating
with `argMax` over `last_seen`, and through `network.mac_first_seen` for the
device first-seen date. A companion stat panel reports the share of current
candidates that resolve. These tables are fed by sealed-NDJSON observations
from `vyos-exporter`, `gigahub-exporter`, and `qss-exporter` into
`network.observations`; an address never observed by any of those exporters
stays unattributed.

`qss-exporter` also ships the rack switch's own event log to `otel.otel_logs`
as `ServiceName = 'rack-switch'`. `Timestamp` is when the exporter read the
line. The switch's own time is in `LogAttributes['device_time']` and can drift.

Both identity tables are `AggregatingMergeTree` tables whose parts merge
lazily, so queries against them must aggregate rather than select aggregate
columns raw. Grafana's `grafana_readonly` identity already holds `SELECT` on
`network.*` through `clickhouse_grafana_databases` in `site.yml`; no additional
grant was needed.

Security Triage contains the Argos checkpoint lag, retention headroom, failed
cycle, explicit data-gap, and candidate-finding panels. The corresponding
`argos-*` Grafana rules are deliberately provisioned with `isPaused: true` in
A10. After dashboard-only observation and restart recovery prove healthy, a
reviewed A11 change may unpause them. Candidate findings retain
`domain=security`, `severity=warning`, and `channel=digest`: their annotations
include the finding ID, detector version, and the Security Triage evidence link;
they never page in this milestone.

### Soak-then-promote

Every NEW page-class security rule ships as `severity: warning` (so it lands in
the digest via route 5) for 14 days. After a clean soak — zero unexplained hits
in the security ntfy history / PolicyReports — a single reviewed commit flips
`severity: warning` → `critical` on the promoted rule uids. Any noisy signal
gets its suppression added in the same commit.

### Suppression workflow

Suppressions are code, never live mutes. IDS suppressions live in the rule's
ClickHouse SQL literal — e.g. `ids-suricata-severity1` carries an
`alert_signature_id NOT IN (0 /* seed */)` list; append the SID there and
commit. This keeps every mute versioned and reviewable.

### Fleet policy & query management

Fleet posture is managed as code in `ansible/playbooks/monitoring_stack/fleet.yml`
(tag `fleet-config`), never in the Fleet UI. Policies (`/api/v1/fleet/spec/policies`)
and scheduled queries (`/api/v1/fleet/spec/queries`) are declared as `specs:`
lists and upsert on every playbook run. The failing-policy webhook posts to ntfy
`/security` (digest bucket). Re-running the playbook converges; UI edits are
overwritten.

### Fleet coverage & the migration rule

osquery enrolls into Fleet from two surfaces that share one enroll secret
(`fleet.enroll_secret` in SOPS; also mirrored to OpenBao `kv/data/aether/fleet`
for nix hosts) and an identical flag set:

- **NixOS (end-state):** `nix/modules/osquery-agent.nix`, enroll secret rendered
  by the OpenBao agent. First consumer: `intrusion-detection-stack`.
- **Ansible (bridge for un-migrated VMs):** `vm_monitoring_agent`'s `osquery.yml`,
  rolled out by `setup_vm_monitoring_agents.yml`. VyOS and rpm-ostree hosts
  self-exclude.

**Migration rule (definition-of-done for every Fedora→nix VM migration): import
`nix/modules/osquery-agent.nix` in the new host's config before decommissioning
the old Fedora VM. Fleet coverage must never regress across a migration.**

### Adding an app to the contract

A namespace's `hostnames` + contract labels (`tier`, `owner`, `backup`,
`exposure`, optional `criticality`) live in
`tofu/home/kubernetes/namespace_contracts.tf`. Adding a hostname there
automatically (a) mints a blackbox HTTP synthetic probe for `internal`,
`public`, and `tunnel` apps (wildcard `*.` hostnames are excluded — they are routing policy, not
probeable endpoints) via the `synthetic_probe_targets` output consumed by
`otel_config.yml.j2`, and (b) feeds the `probe_criticality`/`probe_exposure`
labels that decide whether a probe failure pages (`probe-failed-public`) or
digests (`probe-failed-internal`). No alert or scrape edit is needed per app.

## Orion UX metrics

Turmeric exports per-project UX metrics over OTLP. The desired Orion settings
live in `config/turmeric-orion-otel.json`. Aether has no Turmeric provider
configured. The API write requires explicit live-change approval and a
Turmeric Orion admin token with `projects:read` and `projects:write`.
With that token in `TURMERIC_API_TOKEN`, run `task turmeric:orion:enable-otel`
in the Nix shell. The task checks the current settings and verifies the PUT.
To disable a previously disabled export again, PUT `{"enabled":false}` to
`/api/v1/projects/93683bdb-d3bf-4115-b2c8-e186b3f2ed27/otel-export`.
Changing settings resets export counters.

After Orion traffic has reached a completed export window, check ClickHouse
for samples. The edge injector uses an upstream `X-Release` response header
when available. Turmeric omits `service.version` for unversioned samples.

```sql
SELECT MetricName, ResourceAttributes['service.version'] AS release, count()
FROM merge('otel', '^otel_metrics_(gauge|sum|histogram)$')
WHERE TimeUnix > now() - INTERVAL 1 HOUR
  AND MetricName LIKE 'turmeric.ux.%'
  AND ServiceName = 'orion'
  AND ResourceAttributes['turmeric.project_id'] = '93683bdb-d3bf-4115-b2c8-e186b3f2ed27'
GROUP BY ALL
```

### Zeek IPv6 storage: owner operation

1. Approve the reader and host releases first. Merge publishes the host command. It does not switch Zeek writers or tables.
2. Confirm `yuba-apply` activated the merged monitoring-stack closure. Confirm Metatron runs the digest in `tofu/k8s-apps/metatron_release.tf`. Use that same checkout and the normal admin Kubernetes context.
3. On an existing volume, never replay 01–47. On an empty installation, use the existing fresh initialization and five legacy records. In both cases confirm the [Goose release](#clickhouse-catalog-and-migrations) reached the latest bundled migration and passed status and sample checks. For a new installation use commissioning events before admitting normal traffic.
4. After host-closure-live passes, run `nix develop --command bash scripts/zeek-ipv6/run.sh preflight`. It changes no data. Continue only if the `disk` line and the `preflight` line both have status `ok`. If it refuses, stop. The live data has not changed.
5. Run `nix develop --command task configure:monitoring-stack-zeek-ipv6`.
6. Wait at least 2 hours after `cutover_at`, then run the command from step 5 again. The second run changes no data. If it is too early, it reports `empty` and you can run it again later.

Step 5 must occur before 8 January 2027, because the oldest hourly history starts to expire on that date. The owner starts each command. An agent can read the results of steps 4, 5 and 6 in ClickStack: Logs source `6ace265d84561a167d15432f`, `ServiceName = monitoring-stack`, Body containing `ZEEK_IPV6_REPORT`. Body is a journal JSON record. Decode it, take `MESSAGE` and parse the JSON after the prefix.

The preflight checks the installed artifact, running reader, activation locks, history, samples, catalog and space. A deploy does not need a reboot. `Stale generation` means that the active system is not the promoted system profile, or that the command is not from the active system. Let the release finish, then run the command again. Do not bypass locks. Keep both sensors active. Do not run Goose or activate another generation concurrently.

7. Check `SELECT migration_id, checksum, applied_at FROM zeek.schema_migrations WHERE migration_id IN ('001_ipv6_addresses:cutover','001_ipv6_addresses')`. Only the completion row starts the eight data checks. Until then the owner run is pending. Merge alone proves only command availability.
8. Inspect `journalctl -t zeek-ipv6` and the task output. Repeat the same command to verify the completion timestamp stays fixed. Check both sensors, HTTP masking, hourly continuity and the media-device alert evaluation. Check Goose status and sample again.

On failure keep the same generation and all original, staging, snapshot and copy tables. Resolve the reported cause and run the identical command again. Do not remove progress records.

The command pauses row expiry (TTL) on the Zeek event and hourly tables until it has verified the copies. Then it restores the original TTL. An unfinished run leaves expiry paused and disk use grows, so resume it soon. A lost row that has not expired stops the run with `row mismatch` or `hourly copy differs`. A resume after the table swap needs no fresh sample: sealed progress in `zeek.schema_migrations` qualifies it. A preflight then reports `migration is unfinished` and changes nothing. Run the command again without `preflight` to resume it. The count lines and `first_run_id` carry the ID of the run that verified the copies. That run can stop before it prints its completion line. Each later run then prints the completion line under that ID, and also under its own ID. Completion drops the migration census, the two hourly snapshots and the scratch tables. The ledger and the retained `_ipv4` tables stay.

 Before the first `001_ipv6_addresses` ledger record, the helper rejects pending `toIPv6OrDefault` view rewrites on the 12 migrated views and accepts the IPv4 form. Goose refuses `up` while the migration is unfinished. After completion the helper rejects pending IPv4 view rewrites except ARP, DHCP and JA4D. An applied 051 remains valid.

Git and NixOS rollback cannot reverse database changes. Before progress, cancel the command and use the approved host rollback procedure. After progress, keep the compatible readers and ingestion route. Preserve the volume and the Goose seal before any repair. Restore reader service with the last IPv6-compatible release. Use a separately approved forward repair if the original command cannot resume. Never exchange a retained table back over live traffic. It lacks newer events. Never restore IPv4-only writers. Access reconciliation changes grants only.

#### Space and recovery

Run `clickhouse/zeek-ipv6/disk.sql` read-only before migration. Replace `__BACKFILLS__` in that file with `0`. The command puts the recorded backfill count in that place. The retained originals already consume disk. Reserve two additional copies of compressed bytes for the destination and working space. Allow 48 extra bytes per row for wider addresses and 1 GiB for staging. Add 20% and round up. Compare with free bytes on `/var/lib/telemetry` over ten minutes. The command checks the default disk again. A refusal reports `required_bytes` and `free_bytes`. After the command records all 14 backfills, a resume writes no new copy. The disk check then requires only the 1 GiB staging allowance. A resume with fewer records requires the full estimate.

`clickhouse/zeek-ipv6/recovery.sql` is a read-only census. Before exchange substitute `zeek.conn` and `zeek.conn_long` for the two `_ipv4` names. It bounds the scan to 90 days, 50 GiB, two threads, 2 GiB and 300 seconds. It matches only unique Community ID candidates. Unknown lost pairs become `::` at both ends. Ordinary IPv4 zero stays mapped. Strip `^::ffff:` from address text for IPv4 comparisons. New DNS totals exclude mDNS. Historical totals retain the stored contributions.

#### Reports

Each `ZEEK_IPV6_REPORT` line contains JSON with `run_id`, `migration`, `artifact_sha`, `kind` and `status`. Only `ok` supplies positive evidence. An empty sample needs new traffic. The host log receives each line complete, up to 4000 bytes. A longer line stops the command with an error.

- `preflight`: `completed`, which is `false` before the migration completes. `disk`: `required_bytes`, `free_bytes`, printed by preflight. `refusal`: `reason`, `required_bytes`, `free_bytes`, printed when the host has too little space.
- `rows` and `originals`: `counts` by table (`copied`, `late`, `total`). `originals` includes `retained_tables` and `snapshot` counts in copied, late-original and staging order.
- `history`, `hourly_counts` and `dns_hourly`: `table`, `oldest_hour`, `window_end`, `hours_present`, `copied_sum`, `late_sum`, `total`, `whole_history`. Connection sums name `connections`, `bytes_sent` and `bytes_received`. DNS sums name `queries`. Each copied row carries the whole stored distinct count (`unique_destinations` or `unique_clients`), including late blocks. It is not a pre-cutover distinct count. Late original rows carry zero distinct count.
- `recovery` and `old_addresses`: `candidates`, `recovered`, `unmatched`. No event payloads.
- `schema` and `types`: `tables`, `address_type`. `schema` includes `http_masking` and `ipv4_writers`.
- `readers`: `rule_uid`, `sql_sha256`, `rows_returned`, `query_error` and `reader_revision`. The command runs the fixed copy of the rule query in `clickhouse/zeek-ipv6/media_device_cross_zone.sql` on live ClickHouse. The live rule `media-device-cross-zone` has one more skip. Zero rows is valid. A query error sets `status` to `error`.
- `external`: `local_as_external`, `global_returned`, `live_local_returned`, `digest`, `type_errors` and `interval_minutes`. The conditions are those of Metatron's external destination filter. `live_local_returned` covers the last 15 minutes of `zeek.conn`.
- `tailnet`: `native_rows`, `zero_rows` and `attributed_rows_in_interval` over 15 minutes.
- `pairs` and `kept`: `hour_start`, `hour_end`, `native_rows`, `zero_rows`, `ipv6_text`. They count rows that the new writers stored (`migration_source = 2`). `ingest`: `counts` by table and `inserts_accepted` since cutover. All three use the newest full clock hour that starts after `cutover_at`. If there is no such hour, `status` is `empty` and both hour fields are null.
- `completion`: `cutover_at`. `repeat`: `first_run_id`, `second_run_id`. A repeat run changes no data.

The first run prints `recovery`, `old_addresses`, `history`, `hourly_counts`, `dns_hourly`, `rows`, `originals` and `completion`. A repeat run prints `readers`, `external`, `tailnet`, `pairs`, `kept`, `ingest`, `types`, `schema`, `repeat` and `completion`. It prints `completion` twice when the verified run ID differs from its own ID: once under each ID.
