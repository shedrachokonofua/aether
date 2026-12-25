# ClickHouse migration rehearsal

The initial live release requires approval and a verified Cicada rollout of
`monitoring-stack` before the dependent Goose step. Keep both applies gated.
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
  events. 051 handles rotated Zeek SSH logs from !248. Retain the producer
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

## Local check

From the repository root, the following command adds Goose and flock from the
locked packages to the normal Nix shell.

```sh
nix develop --command nix shell --impure --expr '
  let p = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  in [ p.goose (if p.stdenv.hostPlatform.isDarwin then p.flock else p.util-linux) ]
' --command bash clickhouse/tests/rehearse.sh
```

The script starts a disposable loopback server, checks its data directory
before writing, and reconstructs all 232 objects from the original SQL. It
omits retired objects, drops, TTL rewrites, backfills and access changes.
Dictionary reads target the disposable instance. It uses local equivalents
of the two container commands. The guest's Podman wiring, credentials, disk
contents, actual live row samples and Cicada receipts still need proof.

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

Migration 52 exists solely in a temporary test copy. A separate local
integration check passed the Yuba adapter through a stand-in SSH transport
to the same helper. With no qualifying sample it recorded
`goose_apply=succeeded goose_status=succeeded goose_sample=failed`. After the
sample arrived, the retry recorded only
`goose_status=succeeded goose_sample=succeeded`.
