# ClickHouse migration rehearsal

The initial live release requires approval and a verified Cicada rollout of
`monitoring-stack` before the dependent Goose step.
No production release or live probe has been run as part of this rehearsal.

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
  the five 054 statements by exact formatted equality only. Retain the producer
  changes from the IDS MRs. Their older SQL and playbook diffs would conflict
  with these migrations.
- A change to the SQL or sample checks needs a matching NixOS activation.
  Observation uses read-only queries. A successful migration requires
  separate `goose_apply`, `goose_status` and `goose_sample` receipts. After a
  failed verification, a matching version still requires both readbacks.
  Require a sample newer than the corresponding projection migration.
  Goose timestamps have one-second resolution. Skip the migration second
  and exclude future timestamps. Only a missing row receives up to 30
  seconds of backoff. Other failures stop immediately. If events have yet
  to arrive, keep the DDL receipt and let Cicada recheck after fresh data arrives.
  An empty sample, a version gap, changed historical SQL or lost history
  requires investigation. Never re-stamp a missing ledger to pass the gate.
- Preserve `/var/lib/telemetry/yuba-goose.sha256` with the data disk. It seals
  migration bytes before the first statement. The server tracks applied
  versions in `default.yuba_goose_version`. NixOS rollback cannot undo
  ClickHouse DDL, data writes, or the separate ntfy WAL risk in !203.

## Production steps for 053

On `main` (`ca6edd55` / `!521`), `yuba.yml` defines `monitoring-stack` and
`clickhouse` with `apply_enabled: true`. This change does not edit `yuba.yml`
or `yuba.preview.yml`. `task configure:monitoring-stack-schema` is disabled.
For a manual owner-approved run, the owner or an authorized person runs
`task configure:monitoring-stack` and then `yuba-clickhouse-goose` (`observe`,
`up`, `status`, `sample`). The run applies every pending migration through 053.
[Audit arrival times](../../docs/monitoring.md#audit-arrival-times-goose-migration-053)
gives the commands, pending migrations, stop conditions, impact and
forward-only rollback.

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
`051` through `052` and `053` to `final` (`051 -> 052 -> 053 -> 054`). It checks
`aether.tailnet_attributed_conn` on both IPv4 and IPv6 `zeek.conn` schemas
(inside and outside the 60-second window, plus native IPv6 preservation) and
drops the disposable `zeek.conn_hourly` view only when swapping the test
`zeek.conn` table to IPv6. It uses local equivalents of the two container
commands. The guest's Podman wiring, credentials, disk contents, actual live
row samples and Cicada receipts still need proof.

Release instructions for `052` (`aether.tailnet_attributed_conn`) and the exact
`yuba-clickhouse-goose` operator sequence live in `docs/tailscale.md`. Do not
enable preview stacks, and do not use `task configure:monitoring-stack-schema`
(disabled) or `clickhouse-reconcile.service` (access grants only) to deploy
schema migrations.

Note: `flake.nix` does not pin `clickhouse`, so supply ClickHouse `26.8.55.16`
on `PATH` alongside the Nix-provided `goose` (`3.30.0`) and `util-linux`
(`flock`). The GitHub `goose` `v3.30.0` release prints `goose version: v3.30.0`
instead of Nixpkgs' `goose version: 3.30.0`, so standalone runs using the
GitHub binary need a `-version` shim stripping the leading `v`.

## What the script covers

- Baseline to 054, and 051 to 052 to 053 to 054 on a second empty server.
- A repeated run, and Goose killed after committed DDL in a test-only 055.
- Preflight refusals for `tailnet_attributed_conn` variants, other table or
  view names, altered 054 statements, and `DROP`.
- IPv4 and IPv6 `zeek.conn` attribution via `aether.tailnet_attributed_conn`.
- Two copies of late AWS, GCP and OCI records, with exact event time and body.
- Rejected and malformed records, which must still reach `otel.otel_logs`.
- The 7 day TTL on `ArrivedAt`, and a sample check that refuses another TTL.
- A sample that an arrival from before the migration cannot satisfy.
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
