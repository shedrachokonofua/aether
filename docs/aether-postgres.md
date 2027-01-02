# Custom application databases on Aether Postgres 19

## Shared PG19 defaults

The [release manifest](../tofu/k8s-apps/modules/postgres_defaults/defaults.json) is vendored from `so/aether-postgres/build/defaults.json`. Update it from the same release as the image. The one exception now is `otel.trace_min_duration`, added ahead of the image because older images ignore it. Keep `pg_jetstream` at 0.2.3 until every cluster runs an image that ships 0.2.4. The [shared module](../tofu/k8s-apps/modules/postgres_defaults/main.tf) supplies versioned SQL objects, ordered preloads and database-specific worker settings. The image build checks the manifest against the installed control files. Run `tofu -chdir=tofu/k8s-apps/modules/postgres_defaults test` for the isolated rendering tests.

The scope is one application database per PG19 cluster. Cicada targets `cicada_v3`. Pop tenant and function databases, historical databases and recovery clones are outside the profile. Cluster hooks and shared memory still affect the whole instance. Existing search removals stay in effect. Delphi retains BM25. The Daimyo chart accepts extension names only, so it installs image defaults and needs explicit verification of existing extension versions.

A database without a broker binding has JetStream disabled. Adding a binding requires a mounted identity, subject grants and a provisioned stream. Only Orion has this wiring. Local diagnostic collection and audit hooks do not authorize exporting query data. Application-specific policies, jobs, subscriptions, search mappings and grants remain explicit.

TTL policies need a persistent runner. The native dynamic worker stops at restart. After a database administrator registers the first policy, schedule `SELECT cron.schedule('aether-ttl', '* * * * *', 'SELECT public.ttl_runner()');` under the authorized maintenance identity in that database. Unschedule it when removing the last policy. Keep the policy table restricted and avoid a second dynamic worker.

The managed profile sends PostgreSQL traces to the internal OTLP collector and enables pgSentinel statement history. PostgreSQL exports a span only for a sampled application trace, or when it lasts 20 ms. Images built before 2026-12-23 ignore that limit and export everything, so roll the image before enabling traces. Spans use the service name `<app>-postgres`.

Two temporary lists hold existing clusters back. `pg19_traces_deferred` needs a reload to change and `pg19_history_deferred` restarts Postgres. Remove one entry per rollout. Verify trace delivery, or check `pg_stat_statements_history` after representative traffic. Spans carry the operation name, query ID and plan ID, never SQL text or parameters.

For existing databases, roll one cluster at a time. A single-instance cluster has downtime during a restart.

1. Keep its entry in `pg19_rollout` at `legacy` while changing its immutable image digest. Verify readiness, backups, archiving, current primary, expected replicas and available extension versions.
2. Set the entry to `preload` in a separate change. Confirm all pods have restarted where needed, no settings require restart, and workers target the intended database. Inspect PostgreSQL logs for failed worker connections or preload errors.
3. Remove the entry to enable the default profile. Check the CNPG Database observed generation, installed versions, application connectivity, ordinary transactions, any existing delivery slots and replica catch-up before the next cluster.

Keep the last working digest and configuration for recovery. Before SQL installation, revert a failed preload change independently of the image. After installation, preserve the extension libraries and fix forward or restore a verified backup. Removing the SQL catalog objects can destroy dependent application data.

## Scope and starting point

The new image is opt-in per cluster. The committed digest map records migrated clusters. Keep those entries when adding another cluster. Changing a selected cluster's PostgreSQL major version starts an **offline operation**. Schedule downtime, including for a cluster with a standby. Check the [CNPG 1.30 upgrade procedure](https://cloudnative-pg.io/docs/1.30/postgres_upgrades/) against the installed operator before each change.

The initial December 18 inventory showed CNPG 1.30.1, completed base backups and healthy continuous archiving. Check these again at cutover. A backup record alone does not establish recoverability.

| Key in aether_postgres_digests | Source | Required checks |
| --- | --- | --- |
| x-bridge, helios, turmeric | PG18.7 | App read/write, workers and migrations |
| cicada | PG18.7 | Both cicada and cicada_v3 |
| acta, assay, pharos, mnemo | PG18.7 | vector versions 0.8.2 through 0.8.6, ANN queries, index validity, Mnemo's recovery source |
| pop | PG18.7 | Standard image, pop and pop_apps, gnomon_c preload, branch operations, PostgREST policies and notifications |
| orion | PG18.6 | BM25 image, pg_textsearch 1.5.1 update to 1.6.1, vault table ranking |
| delphi | PG18.6 | BM25 image, pg_textsearch 1.6.1 and vector 0.8.7, ingest and retrieval |
| daimyo | PG17.11 | Move Metatron first. Verify daimyo, cicada, the retained source database, role grants, RLS, audit continuity, vector and outbox |
| metatron | PG17.11 on daimyo-pg | Dedicated import below. Verify both clients and the audit history |
| moira | PG18.4 on litellm-cnpg | Dedicated import below. LiteLLM stays on its own version |

Moira and Metatron move to dedicated clusters. The other clusters change images in place. Enabling Cedar or changing the app schema is a separate decision. Keep existing preload settings. The shared operator, GitLab, third-party apps and platform databases are outside this rollout.

## Upgrade one existing cluster

1. Publish the two PG19 images from so/aether-postgres. Check both index digests, architecture manifests, registry pull access and image UID. Delphi uses the bm25 repository. The other apps use the standard repository.
2. Restore a recent physical backup to an isolated cluster running the source version. Verify the WAL chain. Inventory databases, roles, slots, preload settings, collations, extension versions, tablespaces, free space and active transactions. Rehearse the complete major upgrade and recovery on the copy. Stop if a required library, extension upgrade path or compatible base OS is missing.
3. Quiesce all writers, including jobs and other apps using the cluster. Record counts and query results, confirm final backup and WAL archival, and retain the previous archive name. Verify storage health and capacity for the upgrade and replica rebuild.
4. Add the cluster key and its real OCI index digest to the committed default map in `tofu/k8s-apps/aether_postgres.tf`. Keep previous entries. Do not use a transient environment override. A later omission would request a downgrade. Verify `yuba status` and review `yuba plan k8s-apps`. Resolve any other worktree's WIP first. Expect only the intended image, pull secret and new archive location. CNPG plugin clusters use a separate server name ending in -pg19. Daimyo uses the same bucket with separate server names for PG17 and PG19. Retain the original archive for recovery.
5. The human operator applies the reviewed plan. Watch the upgrade job, system identifier, primary, replica re-cloning and archive status. Verify all databases and extension versions. Apply only rehearsed extension updates and index rebuilds, refresh planner statistics and compare the application checks to the pre-upgrade results before resuming traffic.
6. Take a fresh full PG19 backup immediately and prove restore from its new WAL archive before the next cluster. PITR cannot span the major upgrade. If recovery is needed, stop writes, preserve both clusters and restore the original major into separate storage from its original archive. Reconcile any post-cutover writes before redirecting clients. Never downgrade the image on upgraded storage.

## Moira

Use separate plans for each phase in `moira_postgres_phase`. Keep LiteLLM's read endpoint and the original database. The source was 268 MB with eight application tables owned by moira and en_US.utf8 locale. The target requests one 5 GiB Ceph volume. Recheck capacity, CNPG bootstrap network access and credentials on a rehearsal copy.

1. **legacy** is the current shared database.
2. **paused** scales the Moira API and poller to zero. Schedule the impact on LiteLLM quota decisions. Wait for both deployments to stop and confirm no other writers. Record table counts, sequences and recent quota totals.
3. **import** adds the moira digest and creates moira-cnpg using a one-time logical import of only the moira database. Verify counts, sequences, privileges, archiving, backup and restore, and connectivity from the workload namespace. The source must stay quiescent until cutover.
4. **active** keeps the digest, switches MOIRA_DATABASE_URL and restores the API and poller. LITELLM_DATABASE_URL remains on litellm-cnpg. Verify quota decisions and spend reads. Do not reuse the original copy after new writes without reconciling them.

## Metatron

Move Metatron before upgrading Daimyo. Rehearse the [CNPG microservice import](https://cloudnative-pg.io/docs/devel/database_import/) against a restored copy. The source measured 303 MB, with 27 application tables owned by metatron, only plpgsql installed and C collation and character classification. Recheck those assumptions, the source user's dump privileges, backup credentials and room for two 5 GiB volumes. Verify the bootstrap pod can reach the source over TLS.

Use a separate reviewed plan and apply for each value of `metatron_postgres_phase`. The import runs once at bootstrap. Changing a phase cannot refresh a stale copy.

1. **legacy** keeps both clients on daimyo-pg. Verify the source backup and WAL archive.
2. **paused** sets API and recording proxy replicas to zero. Wait for termination, check that no other writers remain and record row counts, sequence values and audit checkpoints.
3. **import** adds the metatron digest for the standard image. Keep both clients stopped. Verify metatron-cnpg in the metatron namespace contains only the intended application database. Compare owners, counts, sequences and audit checkpoints. Confirm replica health and TLS connectivity from both client namespaces. Take a full backup and test recovery from the metatron-cnpg-pg19 archive before activation.
4. **active** retains the digest and switches both clients to the new owner password and TLS endpoint. Verify the API and proxy reconnect, audit records continue and the source receives no new writes.

Keep the source database, role and credentials through the rollback window. If verification fails, stop both clients and reconcile any new writes before redirecting them. Removing the digest would attempt to destroy the target. Retire the source, its bootstrap credential copy, the external cluster reference and the chart's old Daimyo database access together in a separate reviewed change after recovery is proven.

## Rehearsal candidates for 2026-12-18

[Image revision c2d2319](https://gitlab.home.shdr.ch/so/aether-postgres/-/commit/c2d23195e782fb75645d9eb28ec42630f6c61be3) was built on native ARM64 locally and native AMD64 in [pipeline 25755](https://gitlab.home.shdr.ch/so/aether-postgres/-/pipelines/25755). Both registry indexes contain linux/amd64 and linux/arm64 with user 26. Use these immutable references on isolated copies.

| Profile | Candidate |
| --- | --- |
| Standard including Gnomon | `registry.gitlab.home.shdr.ch/so/aether-postgres@sha256:76047a7eea42196dc6a872ed14b83a29ca5ace1ffd2c9753ee09ca42c12d4bce` |
| BM25 for Delphi and Orion | `registry.gitlab.home.shdr.ch/so/aether-postgres/bm25@sha256:a0e1cb25e8a8c2cc60acb7eed18036b78192a9c9a95a5bf9e789a58b57413777` |

The synthetic PG17 import checked a 5,000-row checksum, foreign key join, ownership, locale and identity sequence. A restored production copy still needs a CNPG import, application checks and a recovery drill. Recheck the released indexes against the rehearsed platform manifests before approving any cluster digest.

Remote Yuba plans archive the Git commit. Use an isolated local commit for phase previews. Confirm the expected resources appear before trusting a plan. Never apply a preview that combines a writer pause with the initial import.

## Cutover record for December 18

Metatron and Moira passed owner-only logical restore checks and consistency checks on temporary volumes. After pausing both writers in each app, all table counts, row checksums and sequence values matched the dedicated PG19 copies. Preserve the original databases for recovery. Their data becomes stale after activation.

The X-Bridge rehearsal restored the PG18 backup and WAL through CNPG on a separate volume. The six tables matched before and after the isolated upgrade and after the production upgrade. This change removes the recovery cluster and keeps its disk data on the retained volume `pvc-7adff2ce-ca61-4f87-907f-b1b30d1fd801`. X-Bridge, Pop and Helios now use the standard image. Pop retains its native Gnomon preload. These five PG19 archives completed base backups. Check live health and current backup freshness separately.

For in-place upgrades managed by the shared backup map, add the key to `pg19_verified_primaries` in `cnpg_backups.tf` only after the new primary reports PG19 and successfully archives WAL. Check the resulting `-pg19-baseline` Backup for completion.

### BM25

A local upgrade of both PG18.6 source images reproduced a missing text-search configuration OID on a previously indexed BM25 table. Updating pg_textsearch alone left the index unusable. REINDEX fixed the query. Recheck the index inventory immediately before upgrading. Orion had no BM25 indexes and Delphi had 16 totaling about 5 GiB.

Use separate commits for the following Delphi operations. In `pg19_bm25.tf` set `delphi_pg19_paused` true. Verify that both replicas have stopped and no other writers remain. Add the BM25 digest, wait for PG19, confirm the extension version and check disk and replication headroom. Then set `delphi_pg19_reindex` true. Verify that the Job completed, every expected index was rebuilt, search queries pass and the standby caught up. Restore the replica count by clearing only the pause flag. Keep the completed Job declaration.

### Daimyo

The original PostgreSQL 17.11 deployment runs Bullseye. The target runs Trixie. Do not combine that distribution change with the major upgrade. On December 18 all four non-template databases used C collation with no dependencies on versioned collations. Recheck that fact. An isolated 5,000-row trial passed a same-major restart on `ghcr.io/cloudnative-pg/postgresql:17.11-standard-trixie@sha256:b310491521ece4ec0f5a44008ac607352e96bff20883833d0acd833d80d26c5b` followed by a separate Trixie PG19 upgrade, vector update and pg_amcheck. Verify roles, libraries, replica health and backup recovery on the production data before the major switch.

Daimyo moved through PG17.11 on Trixie. The Trixie image lacked the native Barman executable. Before upgrading the major, the Helm release switched WAL and scheduled backups to the Barman Cloud plugin. The timeline history, partial segment and queued WAL reached the existing archive. The queue drained to zero. PG19 now writes to `daimyo-pg-pg19` in the same bucket. Keep `daimyo-pg` for PG17 recovery. The chart change is in so/daimyo commit `235b6308`. The chart published by pipeline 25934 replaces the interim post-renderer. Rendered Cluster, Database and ScheduledBackup specs matched before and after the change.

### Final verification and extension inventory

All 14 active app clusters reported PG19, healthy instances and continuous WAL archiving. The standby rebuilds completed. SQL checks covered both Cicada databases and all four non-template databases on Daimyo. The rollout did not include individual PG19 restore drills for every cluster. Track those separately from backup completion.

Orion upgraded pg_textsearch from 1.5.1 to 1.6.1. The first Delphi Job stopped at the SQL guard because Kubernetes expanded the dollar signs. The retry `delphi-pg19-reindex-v2` used a named delimiter. All 16 BM25 indexes had new physical files and valid catalog entries. All 16 search probes ran and the standby caught up before both app replicas resumed. Rebuild size was 1,989 MiB versus 4,984 MiB before the rebuild.

The December 18 catalog audit covered all 32 non-template databases, including the retained source databases and the postgres maintenance databases. The table lists installed extensions beyond plpgsql. The shared image still provides the extension libraries. Pop retains its gnomon_c preload.

| Application | Kept | Removed | Reason |
| --- | --- | --- | --- |
| Acta | None | vector, pg_trgm | Delphi owns search. Migration 004 removed the local search schema. |
| Assay | vector | pgcrypto | Two schema dependencies on vector. Migration 0002 used digest for a one-time backfill. |
| Mnemo | pg_trgm | vector, unaccent, pg_prewarm | Sender aliases still use similarity. Local search and RAG were retired. |
| Pharos | None | vector | Delphi replaced local embeddings. |
| Orion | pg_textsearch | None | Vault Tables creates BM25 indexes on demand. |
| Delphi | pg_textsearch, pg_trgm, vector | None | Search indexes and embedding columns depend on them. |
| Daimyo | pg_trgm, vector | None | Indexes, columns and defaults depend on them. |
| Cicada, Helios, Metatron, Moira, Pop, Turmeric, X-Bridge | None | None | No additional installed extensions. |

`tofu/k8s-apps/app_extensions.tf` declares retired extensions absent through CNPG after the application rollout. Keep the initial migration dependencies for Acta and Mnemo. Both applications replay historical migrations that require superuser-created extensions. To reintroduce an extension, change its desired state before deploying a migration that depends on it.

## Staged rollout for pg_durable retry fix

All 16 PG19 clusters move to the patched `so/aether-postgres` release from commit `9e7995dd344526c1cf08863fd975ff4e04f0d645` in five stages. Delphi uses the `bm25` OCI index digest. All other clusters use the standard OCI index digest from the same release. Both published indexes contain `linux/amd64` only. ARM64 is untested.

The owner approves each stage merge request. Main CI `yuba-apply` applies each merged change at once. Do not run `yuba apply`, patch live resources, or use a transient digest override. Stop on a failed or deferred apply, an unhealthy cluster, lost backup protection, or missing delivery evidence. Do not start the next stage until live checks pass.

| Stage | Clusters in `aether_postgres_digests` | Profile | Notes |
| --- | --- | --- | --- |
| 1 | `pharos` | Standard | Canary single-instance cluster. Short outage during restart. |
| 2 | `assay`, `mnemo`, `helios`, `acta`, `x-bridge` | Standard | Five single-instance clusters. Leave the `x-bridge` recovery clone unchanged. |
| 3 | `turmeric`, `metatron`, `daimyo`, `cicada`, `moira` | Standard | Replicated and control clusters (eight pods). |
| 4 | `pop`, `orion`, `delphi` | Standard (`pop`, `orion`), BM25 (`delphi`) | Delivery clusters (five pods). Keep `pg_jetstream` SQL at `0.2.3`. |
| 5 | `augur`, `osprey` | Standard | Unprotected single-instance clusters. Owner approval accepts the recovery risk. |

The patched release builds `pg_durable` `0.2.9`, `pg_trickle` `0.108.3`, and `pg_lock_tree` `1.5.2` from pinned source. Extension versions do not change for those three extensions. Managed `pg_jetstream` SQL stays at `0.2.3` while the image ships `0.2.4` (`pg_jetstream--0.2.3--0.2.4.sql` is a comment-only library update).

### Stage 1 record (Pharos)

- Standard index digest: `sha256:15235b2c7e8c919ec484eb5df6af67a7bedbbcafd6983cc1068b48ad2425abd7`
- AMD64 manifest digest: `sha256:a7c3dc3732927c5b3644a597856f284e1fc504307af82fe05f786b61a916d6aa`
- Previous digest (rollback target): `sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2`
- Rollback step: restore `pharos` to the previous digest in `tofu/k8s-apps/aether_postgres.tf` and merge after owner approval. No SQL rollback is needed. The old image brings back the `pg_durable` retry overflow defect.
