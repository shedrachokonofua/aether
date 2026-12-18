# Custom application databases on Aether Postgres 19

## Scope and starting point

The new image is opt-in per cluster. The default selection is empty. Changing a selected cluster's PostgreSQL major version starts an **offline operation**. Schedule downtime, including for a cluster with a standby. Check the [CNPG 1.30 upgrade procedure](https://cloudnative-pg.io/docs/1.30/postgres_upgrades/) against the installed operator before each change.

The December 18 inventory showed CNPG 1.30.1, completed base backups and healthy continuous archiving. Check these again at cutover. A backup record alone does not establish recoverability.

| Key in aether_postgres_digests | Source | Required checks |
| --- | --- | --- |
| x-bridge, helios, turmeric | PG18.7 | App read/write, workers and migrations |
| cicada | PG18.7 | Both cicada and cicada_v3 |
| acta, assay, pharos, mnemo | PG18.7 | vector versions 0.8.2 through 0.8.6, ANN queries, index validity, Mnemo's recovery source |
| pop | PG18.7 | Standard image, pop and pop_apps, gnomon_c preload, branch operations, PostgREST policies and notifications |
| orion | PG18.6 | BM25 image, pg_textsearch 1.5.1 update to 1.6.1, vault table ranking |
| delphi | PG18.7 | BM25 image, pg_textsearch 1.6.1 and vector 0.8.7, ingest and retrieval |
| daimyo | PG17.11 | Move Metatron first. Verify daimyo, cicada, the retained source database, role grants, RLS, audit continuity, vector and outbox |
| metatron | PG17.11 on daimyo-pg | Dedicated import below. Verify both clients and the audit history |
| moira | PG18.4 on litellm-cnpg | Dedicated import below. LiteLLM stays on its own version |

Moira and Metatron move to dedicated clusters. The other clusters change images in place. Enabling Cedar or changing the app schema is a separate decision. Keep existing preload settings. The shared operator, GitLab, third-party apps and platform databases are outside this rollout.

## Upgrade one existing cluster

1. Publish the two PG19 images from so/aether-postgres. Check both index digests, architecture manifests, registry pull access and image UID. Orion and Delphi use the bm25 repository. The other apps use the standard repository.
2. Restore a recent physical backup to an isolated cluster running the source version. Verify the WAL chain. Inventory databases, roles, slots, preload settings, collations, extension versions, tablespaces, free space and active transactions. Rehearse the complete major upgrade and recovery on the copy. Stop if a required library, extension upgrade path or compatible base OS is missing.
3. Quiesce all writers, including jobs and other apps using the cluster. Record counts and query results, confirm final backup and WAL archival, and retain the previous archive name. Verify storage health and capacity for the upgrade and replica rebuild.
4. Add the cluster key and its real OCI index digest to the committed default map in `tofu/k8s-apps/aether_postgres.tf`. Keep previous entries. Do not use a transient environment override. A later omission would request a downgrade. Verify `yuba status` and review `yuba plan k8s-apps`. Resolve any other worktree's WIP first. Expect only the intended image, pull secret and new archive location. CNPG plugin clusters use a separate server name ending in -pg19. Daimyo uses a separate S3 prefix. Retain the original archive for recovery.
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
