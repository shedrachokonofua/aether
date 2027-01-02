# ClickHouse migration rehearsal

This rehearsal uses disposable servers. For a live release, obtain owner
approval before merging. The [main pipeline](../../docs/monitoring.md#clickhouse-catalog-and-migrations)
can deploy the monitoring host and apply pending Goose migrations automatically.

## Release boundary

- Keep the original 01–47 files byte-identical. Only a fresh rehearsal mounts
  that snapshot. The on-demand `clickhouse-reconcile` service now processes
  `clickhouse-access.sql` alone. This access path includes privileged policy
  changes and is never invoked by the migration runner.
- Goose 047 verifies the existing catalog, legacy retirement and five ledger
  checksums without replaying the old DDL or backfills. Forward migrations
  use independent, retry-safe statements because ClickHouse DDL cannot commit
  atomically with Goose's version insert.
- 048 installs and checks the masking functions from !275. 049 combines
  !220 and !224 into one `suricata.alert_mv` update. 050 masks future HTTP
  events. 051 handles rotated Zeek SSH logs from !248. 052 replaces
  `aether.tailnet_attributed_conn` with IPv4/IPv6-compatible `::ffff:`
  normalization while keeping the 60-second attribution window. 053 adds the
  Vigil audit arrival table and view. 054 adds the CloudTrail landing table
  (`aether.cloudtrail_ingest`), the deduplicated table
  (`aether.cloudtrail_events`), two exact-complement routing views
  (`aether.cloudtrail_events_mv` and `aether.cloudtrail_otel_fallback_mv`), and
  one arrival view (`aether.cloudtrail_arrivals_mv`). The preflight accepts
  `CREATE TABLE` and `CREATE MATERIALIZED VIEW` for 053 by name prefix and for
  the five 054 statements by exact formatted equality only. 055 changes only the query of
  `aether.k8s_flows_ztunnel_mv`. ztunnel rows then count tunnelled
  connections only, one for each inbound log line.
  Retain the producer
  changes from the IDS MRs. Their older SQL and playbook diffs would conflict
  with these migrations.
- 056 adds comments to 55 tables and views. The helper permits a single
  `MODIFY COMMENT` action in `otel`, `aether`, `zeek`, `suricata` or
  `estate_updates`. The rehearsal verifies the whole target set in
  `system.tables` and repeats the migration to check idempotence.
- 057 (`clickhouse/migrations/057_alert_node_cordon.sql`) adds only
  `kube_node_spec_unschedulable` to `aether.alert_metrics_gauge_mv` on top of
  predecessor `056_table_comments.sql` (no migration in `047-056` modifies
  this view, so its source query comes from
  `clickhouse/36-alert-metric-slices.sql`). It keeps all 6 columns, both
  `mapFilter` expressions (retaining `Attributes['node']` with no `resource`
  label required), source `otel.otel_metrics_gauge`, destination
  `aether.alert_metrics_gauge`, all 33 prior allowlisted metrics, and all 3
  `OR` predicates. Pre-ALTER and post-ALTER `SELECT throwIf` checks compare
  exact ClickHouse catalog `create_table_query` definitions. **Preservation
  requirement:** later replacements of `aether.alert_metrics_gauge_mv` must
  retain `kube_node_spec_unschedulable` alongside all prior columns,
  expressions, predicates, source, and destination.
- A change to the SQL or sample checks needs a matching NixOS activation.
  Observation uses read-only queries. A successful migration requires
  separate `goose_apply`, `goose_status` and `goose_sample` receipts. After a
  failed verification, a matching version still requires both readbacks.
  Versions 049 to 051 require a row in the destination table newer than the
  corresponding projection migration. A quiet stream fails those three checks.
  Version 053 compares `otel.otel_logs` against `aether.vigil_audit_arrivals`
  using the fixed 5-minute window and 5-second clock-skew margin. It fails only
  when a qualifying post-migration source row exists with no arrival row past
  the cut minus the margin, so a quiet Vigil stream passes and a migration apply
  does not wait for the next Vigil poll.
  Goose timestamps have one-second resolution. Skip the migration second
  and exclude future timestamps. Only a missing row receives up to 30
  seconds of backoff (delays `0,1,2,4,8,15`). `clickhouse-goose.sh` prints the
  captured ClickHouse error text of each failed sample attempt to stderr before
  it retries or exits 1, and writes nothing to stdout on failure. Other failures
  stop immediately. If events have yet to arrive for 049 to 051, keep the DDL
  receipt and let Cicada recheck after fresh data arrives.
  An empty sample, a version gap, changed historical SQL or lost history
  requires investigation. Never re-stamp a missing ledger to pass the gate.
- Preserve `/var/lib/telemetry/yuba-goose.sha256` with the data disk. It seals
  migration bytes before the first statement. The server tracks applied
  versions in `default.yuba_goose_version`. NixOS rollback cannot undo
  ClickHouse DDL, data writes, or the separate ntfy WAL risk in !203.

## Verify a release

Check the [installed bundle and Yuba receipts](../../docs/monitoring.md#clickhouse-catalog-and-migrations).
The MR jobs use disposable ClickHouse servers. Check the main pipeline for
host activation, migration, status and sample results. The helper accepts
only the final target in its installed bundle.
`task configure:monitoring-stack-schema` is disabled and
`clickhouse-reconcile.service` manages access grants only.

### Verify the flow view

Migration 055 only counts new inbound tunnel connections. The Goose sample
does not read `aether.k8s_flows`. At least 15 minutes after 055 takes effect, run
these read-only queries. `flows` must be above zero and match `log_lines`.
`latest_log` must be recent.

```sql
WITH toStartOfMinute(now()) - INTERVAL 2 MINUTE AS until,
     until - INTERVAL 10 MINUTE AS since
SELECT
    (SELECT count() FROM otel.otel_logs
     WHERE Timestamp >= since AND Timestamp < until
       AND ResourceAttributes['k8s.namespace.name'] = 'istio-system'
       AND ResourceAttributes['k8s.daemonset.name'] = 'ztunnel'
       AND position(Body, 'connection complete') > 0
       AND position(Body, 'direction="inbound"') > 0
       AND position(Body, 'dst.hbone_addr=') > 0
       AND extract(Body, 'src\\.namespace="([^"]*)"') != ''
       AND extract(Body, 'dst\\.namespace="([^"]*)"') != '') AS log_lines,
    (SELECT sum(Flows) FROM aether.k8s_flows
     WHERE Source = 'ztunnel' AND Minute >= since AND Minute < until) AS flows;
SELECT max(Timestamp) AS latest_log FROM otel.otel_logs
WHERE Timestamp >= now() - INTERVAL 10 MINUTE;
```

### Rollback

- If the run stops before Goose records 055, inspect the failed job and the
  installed bundle. Fix the cause before retrying with identical migration bytes.
- If source log inserts fail because of the new view, run the emergency
  statement below. It needs separate owner approval.
- After Goose records 055, a permanent reversal is a new forward migration.
- NixOS rollback does not undo ClickHouse DDL. Migrations 048–054 have no
  automatic rollback.

### Emergency rollback statement

This restores the view query from `29-k8s-flows.sql`. That query matches
`ServiceName`, so it misses connections again. The recorded Goose version
stays unchanged. Run it on the server with `clickhouse-client` as an administrator.

```sql
ALTER TABLE aether.k8s_flows_ztunnel_mv MODIFY QUERY
WITH
    extract(Body, 'src\\.namespace="([^"]*)"') AS src_ns,
    extract(Body, 'dst\\.namespace="([^"]*)"') AS dst_ns
SELECT
    toStartOfMinute(toDateTime(Timestamp)) AS Minute,
    'ztunnel' AS Source,
    'pod' AS SrcKind,
    src_ns AS SrcNamespace,
    replaceRegexpOne(extract(Body, 'src\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS SrcWorkload,
    '' AS SrcIP,
    'pod' AS DstKind,
    dst_ns AS DstNamespace,
    replaceRegexpOne(extract(Body, 'dst\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS DstWorkload,
    '' AS DstIP,
    '' AS DstName,
    'tcp' AS Proto,
    toUInt16OrZero(coalesce(
        nullIf(extract(Body, 'dst\\.hbone_addr=\\S+:(\\d+)'), ''),
        extract(Body, 'dst\\.addr=\\S+:(\\d+)'))) AS DPort,
    'FORWARDED' AS Verdict,
    '' AS DropReason,
    count() AS Flows,
    sum(toUInt64OrZero(extract(Body, 'bytes_sent=(\\d+)'))) AS BytesSent,
    sum(toUInt64OrZero(extract(Body, 'bytes_recv=(\\d+)'))) AS BytesRecv
FROM otel.otel_logs
WHERE position(ServiceName, 'istio-system/ztunnel-') = 1
  AND position(Body, 'connection complete') > 0
  AND position(Body, 'direction="inbound"') > 0
  AND src_ns != ''
  AND dst_ns != ''
GROUP BY Minute, Source, SrcKind, SrcNamespace, SrcWorkload, SrcIP, DstKind, DstNamespace, DstWorkload,
         DstIP, DstName, Proto, DPort, Verdict, DropReason;
```


## Deploy migration 057

`yuba.yml` sets `apply_enabled: true` on both `monitoring-stack` (engine
`nixos`) and `clickhouse` (engine `goose`, `depends_on: [monitoring-stack]`).
Both stacks watch `clickhouse/**`. Merging to `main` triggers the automatic
`yuba-apply` pipeline, which activates `monitoring-stack` first and then runs
`yuba-clickhouse-goose` through `056_table_comments.sql` and
`057_alert_node_cordon.sql`.

- **Do not apply infrastructure directly** or use
  `task configure:monitoring-stack-schema` (disabled) or
  `clickhouse-reconcile.service` (access grants only).
- **Required release receipts:** before deploying the updated
  `capacity-amd64-large-slot` rule in
  `tofu/k8s-platform/grafana_assets/alerting/rules/capacity.yml`, confirm
  successful `yuba-apply`, `goose_apply`, `goose_status`, and `goose_sample`
  receipts, applied version `57`, and fresh `kube_node_spec_unschedulable`
  samples (`TimeUnix > now() - INTERVAL 5 MINUTE`) for all four nodes:
  `talos-neo`, `talos-smith`, `talos-trinity`, and `talos-niobe`.
- A deferred `yuba-apply` run (exit `2`) or no-op alone does not permit the
  Grafana rule release.
- The existing Grafana rule can continue reading the expanded view until the
  new rule deploys.
- No backfill runs for historical cordon rows.
- **Later replacements:** `056_table_comments.sql` already holds version `056`
  on `main`, so this unpublished migration runs as `057`. Any later
  replacement of `aether.alert_metrics_gauge_mv` must keep
  `kube_node_spec_unschedulable` and the `Attributes['node']` key. If a
  sibling migration takes a higher number, rebase, preserve both views'
  changes, and rerun the rehearsal.
- **Rollback:** after Goose records `057`, reversal is a new forward
  migration. NixOS rollback does not undo ClickHouse DDL.

## Audit arrival checks

[Audit arrival times](../../docs/monitoring.md#audit-arrival-times-goose-migration-053)
describes the 053 sample conditions, ingestion impact and forward-only recovery.

## Local check

From the repository root, the following command adds Goose and flock from the
locked packages to the normal Nix shell. The server must be exactly the version
that `clickhouse.nix` pins (26.8.55.16). Put that official release first in
`PATH`. The CI job `vigil-arrival-goose` downloads it and runs this script.

```sh
nix develop --command nix shell --impure --expr '
  let p = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  in [ p.goose (if p.stdenv.hostPlatform.isDarwin then p.flock else p.util-linux) ]
' --command bash clickhouse/tests/rehearse.sh
```

The script starts isolated loopback ClickHouse servers, checks their data
directories before writing, and reconstructs all 232 objects from the
original SQL. It omits retired objects, drops, TTL rewrites, backfills and
access changes. Dictionary reads target the disposable instance. It derives
the final migration version, expected history count, and temporary
interruption successor (`final + 1`) from `clickhouse/migrations/*.sql`. It
rehearses both fresh baseline adoption (`0 -> final`) and an upgrade from
`051` through each intermediate version (`052`, `053`, `054`, `055`, `056`) to
`final`, plus a third isolated disposable server for cordon drift and
`sample.sql` negative controls. It checks
`aether.tailnet_attributed_conn` on both IPv4 and IPv6 `zeek.conn` schemas
(inside and outside the 60-second window, plus native IPv6 preservation) and
drops the disposable `zeek.conn_hourly` view only when swapping the test
`zeek.conn` table to IPv6. It uses local equivalents of the two container
commands. To verify host activation and live data, check the Yuba receipts
and read the live catalog after deployment.

See [the Zeek reader compatibility notes](../../docs/tailscale.md#release-sequence-for-zeek-reader-compatibility-052)
for the tailnet view and its release dependencies.

Note: `flake.nix` does not pin `clickhouse`, so supply ClickHouse `26.8.55.16`
on `PATH` alongside the Nix-provided `goose` (`3.30.0`) and `util-linux`
(`flock`). The GitHub `goose` `v3.30.0` release prints `goose version: v3.30.0`
instead of Nixpkgs' `goose version: 3.30.0`, so standalone runs using the
GitHub binary need a `-version` shim stripping the leading `v`.

## What the script covers

- Fresh adoption and upgrades from 051 through the latest bundled version.
- A repeated run and an interruption after committed DDL in a temporary
  successor migration.
- The exact 056 catalog changes, comment discovery and rejection of compound
  actions, semicolons in comments and out-of-scope databases.
- The cordon view at 057: only `aether.alert_metrics_gauge_mv` changes with
  exactly one semantic delta (`kube_node_spec_unschedulable` added once to the
  `MetricName IN` allowlist). Pre-057 cordon rows are absent while allocatable
  rows arrive. Fresh `Value = 0` and `Value = 1` cordon rows retain
  `Attributes['node']` without a `resource` label, strip unallowlisted labels,
  and keep allocatable rows arriving. Repeated ALTER execution converges with
  one version row.
- Isolated drift controls for 057: missing prior metric, altered `Attributes`
  expression (missing `'node'` key), and unexpected extra predecessor metric
  are rejected before replacement. Pre-applied target DDL converges cleanly on
  retry. Production `checks/sample.sql` passes on valid 057, fails fast on an
  incomplete 057 view, passes on a simulated 058 preserving the cordon metric,
  and fails fast on a simulated 058 that drops it.
- In the Zeek job, a full-disk refusal after 14 backfills must quote the
  scratch allowance. After the fixture restores space the migration resumes
  through cleanup and completion.
- The ztunnel view at 055: an inbound tunnel line counts 1 flow at port 5432
  with 10/20 bytes, rejected cases add none, and malformed numbers keep the
  log insert. The view at 054 misses the inbound tunnel line.
- Preflight refusals for `tailnet_attributed_conn` variants, other table or
  view names, altered 054 statements, and `DROP`.
- IPv4 and IPv6 `zeek.conn` attribution via `aether.tailnet_attributed_conn`.
- Two copies of late AWS, GCP and OCI records, with exact event time and body.
- Rejected and malformed records, which must still reach `otel.otel_logs`.
- The 7 day TTL on `ArrivedAt`, and a sample check that refuses another TTL.
- Quiet Vigil stream passing when 049 to 051 rows are fresh and no qualifying
  post-migration `otel.otel_logs` row exists, including pre-migration-only arrivals.
- Qualifying post-migration `otel.otel_logs` row passing when it crosses the view
  and failing with `no post-migration Vigil audit arrival sample`, delays `1,2,4,8,15`,
  printed ClickHouse stderr and empty stdout when its arrival row is absent.
- Truncated `zeek.ssh` failing with `no post-migration Zeek SSH sample`.
- `aether.cloudtrail_ingest` routing with `FINAL`: one kept audit row
  (including `vigil_summary` text inside a user agent string), one run summary
  only in `otel.otel_logs`, empty/non-string/missing `event_id` rows only in
  `otel.otel_logs`, a repeated `event_id` collapsing to one `FINAL` row with the
  newest `Timestamp`, an October `event_time` landing in partition `202610`, an
  unparseable `event_time` falling back to the `Timestamp` month, one arrival
  row per kept landing record (no double count with 053), and no
  `aether.vigil_summaries` table.

## Evidence from 2026-12-24

Tested on the host's ClickHouse version 26.8.55.16 using the [official
Darwin ARM64 release](https://github.com/ClickHouse/ClickHouse/releases/tag/v26.8.55.16-lts)
and Nixpkgs Goose 3.30.0. The downloaded binary matched the release asset
SHA-256 `290aba12d4d5f44a3c11c315d6279d19ef7bce338b35c0c88f70efa710371357`.
Selected output from the local checks follows.

```text
Disposable ClickHouse 26.8.55.16, goose version: 3.30.0
Baseline guard rejects missing history. Observe made no version table.
Applied versions 0,47,48,49,50,51
NixOS activation lock retained through database helper.
Historical rows alone failed the sample proof.
232 before and after, only suricata.alert,suricata.alert_mv,suricata.http_mv,zeek.ssh_mv changed. Old alert preserved.
Delayed fresh events verified without another migration attempt.
Sample passed. Combined alert tx_id + HTTP + nested xff, HTTP masking, Zeek SSH and negative controls passed.
No replays. Stale plan, already-current up and mismatched probe targets rejected.
Concurrent host lock blocked.
Schema verification failure stopped immediately.
Killed Goose after committed test DDL. Version stayed at 51. Retry converged to 52 once.
Altered applied migration refused.
```

In the 2026-12-24 run above, migration 52 existed solely in a temporary test
copy. A separate 2026-12-24 local integration check passed the Yuba adapter
through a stand-in SSH transport to the same helper. With no qualifying sample
it recorded `goose_apply=succeeded goose_status=succeeded goose_sample=failed`.
After the sample arrived, the retry recorded only
`goose_status=succeeded goose_sample=succeeded`.

## Evidence from 2026-12-25 (`052_tailnet_attributed_conn.sql`)

Tested on official Linux AMD64 ClickHouse `26.8.55.16` (SHA-512 verified) and
official Goose `v3.30.0` (SHA-256 verified, with a local `-version` shim
stripping the leading `v` to match Nixpkgs `3.30.0`). Bundle manifest SHA-256:
`ff2ae9a69427ef0fe04291d5d88284dcccb8fc7f2ef83fcbbb476a77a2403409`.

```text
Disposable ClickHouse 26.8.55.16, goose version: 3.30.0
Integrated sequence: 0,47,48,49,50,51,52 (final=52, temp_successor=53)
Baseline guard rejects missing history. Observe made no version table.
Applied versions 0,47,48,49,50,51,52
NixOS activation lock retained through database helper.
Historical rows alone failed the sample proof.
232 before and after, only aether.tailnet_attributed_conn,suricata.alert,suricata.alert_mv,suricata.http_mv,zeek.ssh_mv changed. Old alert preserved.
Delayed fresh events verified without another migration attempt.
No replays. Stale plan, already-current up and mismatched probe targets rejected.
Concurrent host lock blocked.
Tailnet attribution verified on IPv4 schema (inside/outside 60s window, closest skew, non-gateway source).
Schema verification failure stopped immediately.
All negative preflight forms rejected before Goose could record 53.
Killed Goose after committed view replacement. Version stayed at 52. Retry converged to 53 once.
Altered applied migration refused.
Altered baseline migration refused.
Tailnet attribution verified on IPv6 schema (mapped IPv4, native IPv6, inside/outside 60s window).
Upgrade from 051 converged to identical history (0,47,48,49,50,51,52) and passed IPv4/IPv6 attribution.
```

## Evidence for 055 (`055_ztunnel_flow_view.sql`, rebased)

The original branch rehearsal ran migration 052 on ClickHouse 26.8.55.16
before 052-054 landed on `main`, so the same ALTER now runs as 055. The
rehearsal above proves at 055: the view at 054 misses the inbound tunnel
line, upgrade 054 to 055 changes only `aether.k8s_flows_ztunnel_mv`, and
one inbound tunnel line counts 1 flow at port 5432 with 10/20 bytes while
plaintext, outbound, wrong-namespace and empty-namespace cases add none.
Malformed numbers keep the log insert. A repeat ALTER converges to the
same catalog.

```text
232 before and after 051, only Suricata and Zeek objects changed. Old alert preserved.
The view at 054 misses the inbound tunnel line.
Upgrade 051 -> 52 -> 53 -> 54 -> 55 converged. History 0,47,48,49,50,51,52,53,54,55. Only aether.k8s_flows_ztunnel_mv changed at 55.
Inbound tunnel line: 1 flow, port 5432, 10/20 bytes. Rejected cases added none. Malformed numbers kept the log insert.
Interrupted ztunnel ALTER repeat converged to the same catalog.
```

[Job 151648](https://gitlab.home.shdr.ch/so/aether/-/jobs/151648) verified
the 054 → 055 upgrade followed by 056. [Job 151649](https://gitlab.home.shdr.ch/so/aether/-/jobs/151649)
also verified Zeek recovery. The resume required 1,073,741,824 bytes after all
14 backfills.

