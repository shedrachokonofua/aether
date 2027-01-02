# Backups

Layered approach (snapshots, local backups/replicas, offsite S3) following the 3-2-1 rule.

```mermaid
flowchart LR
    subgraph Copy1["① Primary"]
        Ceph[Ceph<br/>3x replicated]
    end

    subgraph Copy2["② Local Backup"]
        PBS[Proxmox Backup]
        HDD[Smith HDD Pool]
    Seaweed[SeaweedFS S3]
    DumpMirror[DB dump mirror<br/>hdd/db-dumps, no snapshots]
    end

    subgraph Copy3["③ Offsite"]
        S3[AWS S3 → Glacier]
    end

    VMs[Proxmox VMs] --> Ceph
    VMs --> PBS
    PBS --> HDD
    Ceph --> Restic[Restic]
    HDD --> Restic
    DBs[DB dump jobs] --> Seaweed
    Seaweed --> DumpMirror
    DumpMirror --> Restic
    Etcd[Talos etcd snapshot] --> HDD
    Restic --> S3

    style Ceph fill:#e5d4f7,stroke:#9f6ad4
    style HDD fill:#d4e5f7,stroke:#6a9fd4
    style S3 fill:#f0e4d4,stroke:#c4a06a
```

### 3-2-1 Breakdown

| Rule              | Implementation                                     |
| ----------------- | -------------------------------------------------- |
| **3** copies      | Primary (Ceph) + Local backup (HDD) + Offsite (S3) |
| **2** media types | NVMe (Ceph OSDs) + HDDs (+ Glacier tape)           |
| **1** offsite     | AWS S3 with Glacier transition                     |

## Proxmox Backup Server

Handles local, deduplicated backups for VMs and LXCs on the Proxmox cluster. Runs as an LXC on Smith.

| Frequency   | Retention                       |
| ----------- | ------------------------------- |
| Daily @ 2AM | Daily: 3, Weekly: 2, Monthly: 3 |

### Talos node exclusions (2026-07-31)

The nightly job (`pbs-backup`, `--all 1`, 02:00) caused a recurring ~06:02 UTC etcd stall:
live vzdump of `talos-neo`'s system disk (Talos EPHEMERAL, where etcd lives) throttled guest
writes via copy-before-write — 108 GiB dirty on 2026-07-31 meant a 47-minute backup, etcd
timeouts, and a multi-node NotReady cascade. Two mitigations, both in IaC:

- **`virtio0` of every Talos VM has `backup=0`** (`tofu/home/talos_cluster.tf`). A node-image
  restore is never the correct recovery for a Talos node; cluster state is covered by the
  daily 02:20 `talosctl etcd snapshot` on `backup-stack` (below). Data disks (neo's GPU
  storage `virtio2`, CI `virtio3`) remain in the backup.
- **`freeze-fs-on-backup=0`** on the Talos VMs' QGA config, enforced by
  `ansible/playbooks/backup_stack/configure_proxmox_backups.yml` (the bpg tofu provider has
  no field for this agent sub-option). Talos gains nothing from filesystem quiesce and etcd
  fsyncs must never be frozen.

### Backup fleecing (2026-10-12)

The same copy-before-write throttling hit `monitoring-stack` (VM 1003, 1.2 TiB across two
local disks): its nightly backup ran 15–33 min daily, then 67 min on 2026-10-12 after the
weekly `fstrim` marked 774 GiB dirty. The guest disk sat at 100% busy, load hit 117, Grafana's
SQLite locked, and the central OTel collector refused ingest from 06:30 to 06:45 UTC. The job
now sets `fleecing enabled=1,storage=ceph-vm-disks`, so guest writes land in a temporary fleecing image
instead of waiting on PBS. `configure_proxmox_backups.yml` converges the job's options
(`backup_job_options`) on every run, not only at creation. Ceph is the fleecing target because
it is shared by every node with TBs free; niobe's `local-lvm` thin pool has ~88 GiB free and
overfilling it would pause every guest on it. Fleecing applies to QEMU VMs only.

## Offsite Backups

Restic + Backrest sync critical data to AWS S3 for offsite disaster recovery.

### Components

- **Restic** — Deduplicating backup program with encryption
- **rclone** — Uploads the nightly git bundle
- **Backrest** — Web UI and scheduler for Restic (port 9898)
- **Web UI** — `https://backrest.home.shdr.ch`
- **Repository** — `s3:s3.us-east-1.amazonaws.com/aether-home-offsite-backup/restic-v2` (restic's own S3 backend)

### Backup Sources

| Source              | Description                | Frequency   |
| ------------------- | -------------------------- | ----------- |
| /mnt/cephfs         | CephFS distributed storage | Daily @ 8AM |
| /mnt/hdd/data       | HDD pool data              | Daily @ 8AM |
| /mnt/hdd/backups-vm | PBS VM backups             | Daily @ 8AM |

The PBS datastore plan uses restic `--compression off` and `--read-concurrency 4`. PBS chunk data is already content-addressed/compressed. Restic's S3 backend refreshes temporary IAM Roles Anywhere sessions through `credential_process`, so runs are not capped by one 12-hour session.

`/mnt/hdd/data` also contains backup-stack generated control-plane snapshots under
`/mnt/hdd/data/backups/talos-etcd`, so those snapshots are swept offsite by the same Backrest plan
after the next successful `/mnt/hdd/data` run.

### Retention Policy

Every snapshot is kept (`policyKeepAll`): Backrest runs no `forget` after a backup.

Backrest's retention field is a protobuf `oneof`: a plan keeps all, last-N **or** time-bucketed
counts. Unknown retention fields are silently discarded by Backrest on config load.

### AWS Authentication

Uses **IAM Roles Anywhere** with step-ca certificates — no static AWS credentials:

- TLS certificate from step-ca (`backup-stack.home.shdr.ch`)
- The Backrest restic wrapper points restic at `/root/.aws/restic-credentials`; restic invokes the `credential_process` in it and refreshes temporary credentials as needed during an operation
- Certificate renewal uses a oneshot `backrest-cert-renew.service` on a twice-daily systemd timer. It only re-splits the renewed bundle for IAM Roles Anywhere; it must not restart Backrest because active restic backups would be interrupted.

### AWS S3 Configuration

S3 bucket for offsite backups with:

- Server-side encryption (AES256)
- Versioning enabled
- Object Lock with a default retention of 30 days (governance mode). Every upload must carry a checksum:
  restic's S3 backend sends `Content-MD5`. Debian's rclone 1.60 sends it for files it copies (the git
  bundle), but not as a restic transport (`rclone serve restic`)
- A delete by the backup role only adds a delete marker; the version stays stored. Restic's lock files and
  `forget` work normally, but nothing removes the hidden versions
- Restic data pack prefixes transition to Deep Archive after 1 day
- Restic metadata (`config`, `keys`, `index`, `snapshots`, locks) stays in the active class
- No bucket-level object expiration; retention is controlled by Restic/Backrest and explicit operator action
- IAM Roles Anywhere authentication (no static credentials)
- Public access blocked

### Checks and alerts

**Status of a plan.** One script (`aether-restic-plan-status`) decides it. A plan is `up` only when
all three are true: restic can list its snapshots, the newest one is at most 30 hours old, and the
last restore check did not fail. The hourly metrics run and the restore check both use it.

**Restore check.** `aether-restic-restore-check.service` runs on Sundays at 16:00, and after a deploy
that changes it. For each plan it:

1. writes a few small random files to a new directory below `<source>/.aether-restore-check`,
2. runs the real Backrest plan,
3. restores only that directory from the new snapshot and compares SHA-256.

It logs one `aether-restic-restore-check plan=… result=pass|fail` line per plan. The last result is
kept in `/var/lib/aether-restic-restore-check/`. Only a later pass clears a failure. Each run uploads
small objects that Object Lock keeps for 30 days.

The check covers new files only. It does not prove that archived data (Deep Archive) can be restored.

**Grafana alerts** (all `critical`, through the usual notification policies):

| Alert | Fires when | Stays active until |
| --- | --- | --- |
| Restic Snapshot Verification Failed | listing fails, there is no check result, or the restore check failed | the check and the restore check pass |
| Restic Backup Stale | the newest snapshot seen in the last 14 days is older than 30 hours, or none was seen | a newer snapshot exists |
| Restic Backup Run Failed | Backrest logged a failed run, or a restore check failed | 24 hours after the last such log line |
| Restic Metrics Stale / Exporter Down | the metrics stop | metrics return |

**Uptime Kuma** is the second path and does not depend on Grafana. There is one private push monitor
per plan (`restic-<plan_id>`), with email. `backup-stack` pushes about hourly. A monitor stays down
while its plan is down, and also goes down when no push arrives for 125 minutes.

### Operator commands

After a merge, only the Grafana rules deploy by themselves. Run these three, in order:

```bash
ansible-playbook ansible/playbooks/uptime_monitor_stack/site.yml --tags kuma-monitors
task configure:backup
ansible-playbook ansible/playbooks/backup_stack/site.yml --tags alert-test
```

The new monitors report down if the second command runs more than about two hours after the first.
Run the alert test after the first restore check has finished and the `backup-data` monitor is up.

The test sends a `TEST` down message to the `backup-data` monitor, then pushes the real status. It
logs `aether-backup-alert-test path=kuma result=sent|failed|unknown`. It also logs a
`plan=alert-test` failure, which fires Restic Backup Run Failed for 24 hours. It changes no saved
restore result. Acceptance by the mail service does not prove that anyone saw the message.

To run a restore check by hand: `systemctl start aether-restic-restore-check.service`.

### Git bundle of this repo

GitLab `so/aether` is the canonical copy of this repo (see [Secrets](secrets.md), Public
mirror). The copy that survives losing the home site is a full-history git bundle — HEAD, every
branch and tag, including the SOPS files — at
`s3://aether-home-offsite-backup/git-bundles/aether.bundle`.

- **On every push to `main`:** the `offsite-bundle` job in `.gitlab-ci.yml`
  (`scripts/ci-offsite-bundle.sh`) clones the repo from GitLab, bundles it and uploads it. A failed
  upload is a failed pipeline.
- **No stored AWS key.** The job sends its GitLab identity token to step-ca (provisioner
  `gitlab-ci`), gets a 24-hour certificate whose CN is the token's `sub`
  (`project_path:so/aether:ref_type:branch:ref:main`), and assumes the role `git-bundle-ci`
  through IAM Roles Anywhere. The role accepts only that CN and can only read and write under
  `git-bundles/`. Role and profile are the CloudFormation stack `aether-git-bundle-ci`
  (`ansible/playbooks/backup_stack/cf/git-bundle-ci.yaml`, deployed by
  `backup_stack/provision_aws_git_bundle_ci.yml`). Their ARNs and the trust anchor ARN are
  protected GitLab CI variables (`GIT_BUNDLE_*`), kept out of the repo because they carry the AWS
  account id.
- The job pins the step-ca root by fingerprint (`STEP_CA_FINGERPRINT` in `.gitlab-ci.yml`). Update
  it when the root CA is re-keyed.
- **Nightly fallback:** `aether-git-bundle-backup.timer` on backup-stack (03:10) mirrors the repo
  from GitLab into `/var/lib/aether-git-bundle` and uploads a bundle when a branch or tag moved
  since its own last upload. It covers a broken pipeline. Deployed by
  `backup_stack/configure_offsite_backups/site.yml` (`--tags git-bundle` deploys only this part).
  It reads GitLab with a read-only deploy key generated on backup-stack
  (`/var/lib/aether-git-bundle/id_ecdsa`; the public half is registered on the GitLab project by
  hand) and writes S3 with the same Roles Anywhere profile as Backrest. It has no metric or alert.
- **By hand:** `task backup:git-bundle` (`scripts/git-bundle-backup.sh`) uploads a bundle of the
  local clone to the same key, using the caller's AWS credentials.
- One fixed key; bucket versioning keeps every earlier upload. There is no lifecycle rule for old
  versions of this key yet.
- The key is outside the `restic/` and `restic-v2/` prefixes, so it stays in STANDARD storage and
  is readable immediately.
- Restore needs only AWS access and git:

  ```bash
  aws s3 cp s3://aether-home-offsite-backup/git-bundles/aether.bundle .
  git clone aether.bundle aether
  ```

  The SOPS files in the clone then decrypt with AWS KMS (see [Secrets](secrets.md)).

If GitLab is down, nothing is lost: every clone holds the full history, work continues locally and
is pushed when GitLab is back. The public mirror and the bundle uploads pause until then.

## On-Prem S3 Backup Target

SeaweedFS is deployed as the on-prem S3-compatible target for Kubernetes backup clients.

| Endpoint | Purpose |
| --- | --- |
| `https://s3.seaweed.home.shdr.ch` | S3 API |
| `https://seaweed.home.shdr.ch` | Filer UI/API |
| `https://master.seaweed.home.shdr.ch` | Master status |

Current deployment:

- LXC `seaweedfs` (`1022`) on Smith, managed by NixOS
- Data root: `hdd/seaweedfs` mounted at `/mnt/hdd/seaweedfs`
- Active Seaweed data path: `/mnt/hdd/seaweedfs/current`
- S3 admin credentials come from SOPS (`seaweedfs.s3_admin_*`)
- Per-namespace backup identities are generated by tofu into
  `tofu/home/secrets/seaweedfs-s3.json` and must be pushed with
  `task seaweedfs:s3-identities:deploy` (runs
  `ansible/playbooks/seaweedfs/deploy_s3_config.yml` and restarts only
  `seaweedfs-s3.service`).
  Applying the k8s secret/ObjectStore alone is not enough — Seaweed will not know the
  new access key until that playbook runs.
- Each `<namespace>-backup` identity reaches only
  `aether-db-dumps/{postgres,mongo,cnpg}/<namespace>/*` (since 2026-12-05):
  it cannot list the bucket root, another namespace's folder or other
  buckets (ListBuckets returns an empty list). `Read:aether-db-dump?` exists
  only so HeadBucket passes, which barman-cloud and the dump jobs call before
  every command; in SeaweedFS's matcher it matches the bucket-level target
  and no object key. A bare `List` or an exact `Read:/Write:aether-db-dumps`
  would reopen the whole bucket (weed/s3api/auth_credentials.go, CanDo).
  mnemo additionally reads `cnpg/infra/mnemo-cnpg/*` for its recovery store.
- Assay has a separate generated `assay-artifacts` identity restricted to the
  `assay-artifacts/assay/td` application-artifact surface. It does not reuse the
  Seaweed admin identity or the per-namespace database-backup identity.

The declared volume-server configuration in
`nix/hosts/smith/seaweedfs/default.nix` allows 360 volume slots and retains
the `-minFreeSpace=10` safeguard (10% of the backing filesystem). Slot
availability and physical disk space are different limits: on 2026-11-09,
the live server had used all 296 automatically sized slots while 25.6%
(2.14 TiB) of the disk remained free. Collection `aether-db-dumps` had no
writable volumes, and both WAL uploads and logical dump uploads failed
with S3 `PutObject InternalError`. At 06:05 UTC, the declared 360-slot NixOS
generation was activated through Smith's Proxmox container console because
certificate-based SSH was unavailable. Build review showed the same
SeaweedFS 4.38 binary and only `-max=0` changing to `-max=360`; dry activation
restarted only the volume service. Verification showed 57 free slots and
seven writable backup volumes. WAL archiving resumed for 14 of the 16
affected clusters; Matrix and Miniflux remained down with full database
volumes. Scheduled backup failures/staleness are not cleared merely by
restoring WAL uploads. Normal subsequent deployments use
`task configure:seaweedfs`.

Subsequent approved recovery expanded Matrix's database volume from 10 to
20 GiB and Miniflux's from 5 to 10 GiB through OpenTofu, with matching PVC
resizes when CNPG did not propagate the requested sizes. Both databases
became Ready, SQL queries succeeded, WAL uploads resumed, and the Matrix
client API and Miniflux healthcheck returned HTTP 200.

The approved `db-backup-affine-recovery-20261109` verification job completed
at 2026-11-09 06:17:40 UTC. Filer metadata confirmed a new 10,506,764-byte
dump and a 112-byte checksum object under
`aether-db-dumps/postgres/affine/affine-postgres/`, timestamped
`20261109T061700Z`. This proves the logical dump/upload path, not a restore
test or verification of the offsite copy. Other failed/stale scheduled
backup records can remain until their own subsequent successful runs.

Read-only checks are `http://<seaweedfs-ip>:9333/dir/status` for
`Topology.Free` and per-collection `writables`, and
`http://<seaweedfs-ip>:8080/status` for `DiskStatuses`. Resolve the address
from `config/vm.yml`. Increasing the slot limit provides headroom, not
retention or an independent backup.

Current DB dump flow:

- Kubernetes CronJobs write logical dumps to bucket `aether-db-dumps`
- Postgres jobs use `pg_dump --format=custom --no-owner`; the Mongo job uses `mongodump --archive --gzip`
- Miniflux, Coder, Temporal, OpenWebUI, Nextcloud, Matrix, Immich, and
  LiteLLM are CNPG-backed and their dump jobs target the matching `*-cnpg-rw` writer services
- Other Postgres jobs still target their current app Postgres services until they are migrated
- Jobs run between 01:03 and 02:07, before the offsite Backrest window
- The dump upload scripts do not delete anything. Dumps older than 7 days are
  removed by the `db-backup-prune` CronJob (see "Retention and pruning" below),
  which always keeps the newest dump of each database
- `backup-stack` runs `seaweed-db-dumps-sync.timer` daily at 02:35
- The sync mirrors `aether-db-dumps` to `/mnt/hdd/data/backups/seaweed-db-dumps/aether-db-dumps`.
  That path is the mountpoint of its own ZFS dataset `hdd/db-dumps` (see below), not part of `hdd/data`;
  the sync script and playbook refuse to run if it is not a dedicated mount
- Each object downloads to a temporary file first. The script fetches the normalized key, prefers
  the listed size of the exact key over a repeated-prefix alias, and compares the temporary file
  size with that listed size before renaming over the target. On a size mismatch or any other
  download error, it removes the temporary file, keeps the old target unchanged, and exits nonzero
- Each run that reaches its own exit prints one line to stdout (`_SYSTEMD_UNIT` is
  `seaweed-db-dumps-sync.service`, shipped to ClickHouse via `monitored_systemd_units_extra` in
  `ansible/inventory/hosts.yml`):
  - Success: `seaweed-db-dumps-sync result=success objects=<int> downloaded=<int> removed=<int>`
  - Failure: `seaweed-db-dumps-sync result=fail reason=<size-mismatch|not-mounted|error>`
  - Collector limit: the agent matches `_SYSTEMD_UNIT` only, so systemd's own failure messages do
    not arrive, and a killed run prints no line
- Two alerts cover this job (failed run and stale or missing successful run). The alerts arrive in
  the **second release**, after the operator runs `task configure:backup` and central logs show a
  successful run of the fixed job
- Backrest carries that mirror offsite through its existing `/mnt/hdd/data` plan. Restic descends into
  nested mounts unless `--one-file-system` is passed, and the plans do not pass it (only
  `backup-backups-vm` has extra flags), so the nested dataset stays in the plan

#### DB dump mirror dataset

The mirror used to be a plain directory inside `hdd/data`, whose sanoid policy keeps 14 daily, 8 weekly
and 6 monthly snapshots. The mirror churns by tens of GB per day (LiteLLM base backups), so those
snapshots pinned every deleted dump for up to six months: on 2026-11-15 `hdd` hit 0 bytes free with
5.36T of `hdd/data` held by snapshots, over 99% of it deleted files under `backups/seaweed-db-dumps`.
The mirror is a rebuildable copy of a bucket that has its own retention and an offsite copy, so it
now lives in a dedicated dataset with snapshots disabled:

| Item | Value |
| ---- | ----- |
| Dataset | `hdd/db-dumps` (top-level, sibling of `hdd/data`; does not inherit `hdd/data`'s recursive sanoid policy) |
| Mountpoint | `/mnt/hdd/data/backups/seaweed-db-dumps` (nested under the `hdd/data` mount) |
| Properties | `compression=lz4`, `recordsize=1M`, `atime=off` |
| Snapshots | none; `[hdd/db-dumps]` in `ansible/playbooks/backup_stack/sanoid.conf.j2` sets `autosnap = no`, `autoprune = no` |
| Declared in | `ansible/playbooks/network_file_server/configure_zfs.yml` (dataset, tag `sanoid` for the policy file) |

Created on smith with (equivalent to the playbook):

```bash
zfs create -o compression=lz4 -o recordsize=1M -o atime=off \
  -o mountpoint=/mnt/hdd/data/backups/seaweed-db-dumps hdd/db-dumps
```

The dataset is mounted at the same path inside `backup-stack` as before. The LXC bind-mounts
`/mnt/hdd/data` with shared propagation, so a nested ZFS mount on smith appears in the guest without a
container restart or a Tofu change. Keeping the path identical means the restic source path
(`/mnt/hdd/data`) and the file paths inside the snapshots are unchanged, so the offsite repository
keeps its snapshot history and parent-snapshot lineage and deduplicates against what it already holds;
only changed content is uploaded. (A different path would have made restic treat the mirror as new
paths under new snapshots and lose the parent-tree shortcut, forcing a full re-read.)

Current native CNPG flow:

- Tofu declares CNPG-I Barman Cloud ObjectStore + ScheduledBackup for CNPG clusters (including
  Kestra as of 2026-07-09), destination `s3://aether-db-dumps/cnpg/<ns>/<cluster>`, 7-day retention
- After adding a namespace to `db_backup_namespaces`, regenerate + deploy Seaweed S3 identities
  before expecting WAL archive / base backups to succeed (`task
  seaweedfs:s3-identities:deploy` activates the generated config)
- Kestra PITR restored 2026-07-09 after deploying the missing `kestra-backup` identity
  (ContinuousArchivingSuccess + completed base backup)
- The Kestra 2.0.3 cutover backup is local to the operator workstation at
  `~/.aether-toolbox/backups/kestra/pre-2.0.3-20260925/`: `kestra.pgdump`
  preserves the pre-cancellation database, `kestra-drained.pgdump` was taken
  after the approved execution discard, and `storage.tar` plus flow exports
  preserve the local file store and definitions. The pre-cancellation dump
  and storage were restored into an isolated instance to verify the schema
  migration. These manual copies are additional recovery points, not a
  replacement for the scheduled CNPG/offsite backups. Rollback to 1.x
  requires restoring the database; the 2.0 password rehash is irreversible.

Backup helper (`plugin-barman-cloud`) memory limits and restarts:

- Set `instance_sidecar_resources` on the target entry in `cnpg_backup_targets`
  (`tofu/k8s-apps/cnpg_backups.tf` or `tofu/k8s-platform/cnpg_backups.tf`).
  `kubectl_manifest.cnpg_barman_object_store` merges it as
  `spec.instanceSidecarConfiguration.resources`. Targets without the field omit
  `instanceSidecarConfiguration`. `daimyo-pg` is not in this map. Its store is
  `kubectl_manifest.daimyo_backup_store` in `cnpg_backups.tf`.
- Size each limit from at least 7 days of that helper's own container memory
  that include daily backups, checking both `container.memory.working_set` and
  `container.memory.rss` with 20 s samples. Set `limits.memory` to at least
  `1.5` times the working-set peak, rounded up to a multiple of `256Mi`, and at
  least `512Mi`. Set requests explicitly (for example `100m` CPU and `256Mi`
  memory) and add no CPU limit.
  - **Do not size from a long-window `max` table query.** It downsamples data
    and under-reports peaks (for example, it showed only 38 MB for `mnemo` when
    20 s samples recorded a 538.2 MiB peak). Even 20 s samples can miss spikes
    shorter than 20 s.
- **Restart rule (CloudNativePG v1.30.1):** an `ObjectStore` change does not
  restart pods because `SetupWithManager` in
  `internal/controller/cluster_controller.go` has no `ObjectStore` watch. Add a
  fixed literal ISO-8601 UTC `metadata.annotations["kubectl.kubernetes.io/restartedAt"]`
  timestamp with a reason comment on the `Cluster` (never `timestamp()` or a
  value computed at plan time) so `checkClusterHasDifferentRestartAnnotation`
  (`internal/controller/cluster_upgrade.go`) starts a rollout and
  `internal/controller/cluster_create.go` copies the annotation to new pods. Add
  `kubectl_manifest.cnpg_barman_object_store["<key>"]` to the `Cluster`
  `depends_on` list so the limit exists before pods restart. A single-instance
  cluster has read and write downtime during the pod recreate. A cluster with
  `primaryUpdateStrategy: supervised` recreates standbys and reports
  `PhaseWaitingForUser` for the primary.
- **One cluster per merge.** Put the limit and the annotation of one cluster in
  the same merge. A limit alone is not a safe preparation step: the operator
  compares the running pod with a specification that includes the helper
  resources, so a later reconcile can restart the cluster at any time. Start the
  next cluster only when this one is Ready, has all its limits and reports
  `ContinuousArchiving` True.

**LiteLLM recovery drill** (`tofu/k8s-apps/litellm_restore_drill.tf`)

Keep the daily dump during this drill. A Ready database alone does not prove recovery.

1. Review the published diff against main. Expect only three additions in `k8s-apps`:
   the isolation policy, recovery cluster and verification Job. Require
   `k8s-apps-tofu-validate` on the reviewed head and `k8s-platform-tofu-validate`
   for the platform admission exception. These checks do not produce a stateful plan.
   Confirm that Kyverno exempts only `litellm/litellm-restore-drill` before cluster creation.
2. Merge only from 06:00 to 20:00 UTC. Avoid the 01:30–06:00 UTC backup window.
   Stop for an active LiteLLM backup or active or pending heavy storage work, including Backrest.
   Recheck source PVC usage, base backup size, WAL replay requirements and Ceph pool capacity.
   On 1 January at 12:00–12:10 UTC the source used 26,690,301,952 bytes (24.9 GiB).
   An 80 GiB volume leaves 55.1 GiB above that sample for replay and growth.
   Allow 240 GiB raw at three replicas, plus Ceph overhead and operational reserve.
   Stop if the current data, replay and growth cannot fit or capacity is uncertain.
3. Match the main `yuba-apply` job to the `k8s-apps` run in `yuba-ro_yuba_runs`
   by pipeline and revision. Require success and only the three creates in changes,
   actions and `applied_addrs`. Reject skipped, deferred or partial runs.
   The policy precedes recovery from `litellm-cnpg-object-store`, server `litellm-cnpg`.
   The drill has no backup schedule or WAL archiver. Check that it writes no source objects.
4. Check the effective Cilium rules and Service endpoints. The cluster baseline permits
   DNS and the Kubernetes API. The drill adds only HTTPS to `s3.seaweed.home.shdr.ch`
   with a TLS name check. Only the CNPG operator may reach TCP 8000.
   Only the verification Job may reach TCP 5432. Verify both positive flows and
   denial from LiteLLM and Moira. No application Service selects the drill.
   Record the bound volume name and verify `Retain` before any removal.
   Kyverno changes the Ceph class default of `Delete` at volume creation.
5. Record the CNPG recovery Job's UTC start and completion and subtract them for duration.
   Check the cluster Ready condition and the exit status of `litellm-restore-drill-verify`.
   Its read-only queries compare both databases with `litellm-cnpg`, not the live `moira-cnpg`.
   Require the newest restored `LiteLLM_SpendLogs.startTime` within 26 hours of restore start.
   The Job uses the later check time as a stricter bound. The closed window starts 25 hours
   before that record and ends one hour before it. Both counts must exceed zero and agree within 1%.
   `LiteLLM_VerificationToken`, `LiteLLM_TeamTable` and `LiteLLM_UserTable` must exist
   and agree within 5 rows or 5% of source, whichever is larger.
   The older Moira database must match exactly by schema, table and row count.
6. Record only check results, counts, timestamps and duration. Require exit zero and final line
   `{"check":"summary","result":"pass"}`. Check source readiness, backup metrics and WAL health.
   Do not retire anything until recovery passes, the newest completed base backup is less than
   26 hours old and WAL archiving shows no current failure. Preserve the retained volume,
   existing dumps and `db-backup-s3`. On failure, record only the stage and safe error code.
   Keep the dump and original Job. Repair the recovery path and repeat with a new Job name.

Verification results: two local PostgreSQL 18.7 instances passed with matching synthetic data.
The verifier rejected a missing table, a six-row difference, an empty spend window,
a stale record, an extra Moira table and a Moira count difference.
These checks do not establish a live recovery result or duration.

**Live restore result (2027-01-01)**

The live restore and verification passed on 2027-01-01 from `main` at
`aa84106cbf56f9130c7d83b4dec98a8e5b01e3b7` (`so/aether!1010`), applied by Yuba run
`r_325cd31bee9fd33119837efa`. That run also updated the unrelated CronJob
`turmeric-reader-sync`, which failed `drill-apply-additive`. The five other live
checks passed.

- Base backup: `backup-20270101023001` (began `2027-01-01T02:30:01Z`, ended
  `2027-01-01T03:18:58Z`).
- Cluster created: `2027-01-01T15:14:16Z`. Recovery pod scheduled:
  `2027-01-01T15:14:17Z`. Target backup found: `2027-01-01T15:14:33Z`.
- WAL replay started: `2027-01-01T15:24:42Z`. WAL replay finished:
  `2027-01-01T15:37:12Z`.
- Recovery container stopped: `2027-01-01T15:37:56Z`. Cluster Ready:
  `2027-01-01T15:38:50Z`.
- Recovery duration: 23 minutes 39 seconds (from recovery pod scheduling to
  recovery container stop).
- Time to Ready: 24 minutes 34 seconds (from cluster creation to Ready).
- Verification Job `litellm-restore-drill-verify`: `pass` (`succeeded: 1`,
  summary at `2027-01-01T15:39:08Z`, completed at `2027-01-01T15:39:11Z`).
- Newest restored `LiteLLM_SpendLogs` record: `2027-01-01T15:36:08.830Z`
  (`pass`, age when cluster Ready: 2 minutes 41 seconds).
- Source cluster after drill: `litellm-cnpg` was Ready and
  `ContinuousArchiving` was `True` at `2027-01-01T15:43:08Z`.

| Database | Table | Source rows | Restored rows | Scope | Result |
| --- | --- | ---: | ---: | --- | --- |
| `litellm` | `LiteLLM_SpendLogs` | 36074 | 36074 | Closed 24-hour window, not full table | `pass` |
| `litellm` | `LiteLLM_VerificationToken` | 241 | 243 | Full table, within 5-row tolerance | `pass` |
| `litellm` | `LiteLLM_TeamTable` | 1 | 1 | Full table | `pass` |
| `litellm` | `LiteLLM_UserTable` | 2734 | 2734 | Full table | `pass` |
| `moira` | All tables and counts | — | — | `moira_tables_and_counts` | `pass` |

- Logs contain no row content. To inspect them, query ClickStack
  (`clickstack_search`, sourceId `6ace265d84561a167d15432f`) starting at
  `2027-01-01T15:10:00Z`. Filter `ResourceAttributes['k8s.pod.name']` by
  prefixes `litellm-restore-drill-verify` and
  `litellm-restore-drill-1-full-recovery`. The recovery Job object no longer
  exists, so use its logs.
- Source note: `clickstack_search` and `k8s-ro_resources_get` were unavailable
  when this record was written. These values match the recorded drill evidence
  without a live re-query.

After the drill, `tofu/k8s-apps/litellm_restore_drill.tf` sets
`cnpg.io/hibernation: "on"` on `litellm/litellm-restore-drill` to stop its
instance before the 01:30 UTC nightly backup window and keep its volume.

- PersistentVolumeClaim: `litellm-restore-drill-1`
- PersistentVolume: `pvc-be1bc3c4-d729-40e0-a6e0-597d385ed02c` (`80Gi`, reclaim policy `Retain`)
- This volume contains sensitive data. Only the owner can approve its deletion.
- Do not start retirement of the daily dump or the temporary cluster until this
  hibernation release succeeds.

Retention and pruning (since 2026-11-15):

- Bucket `aether-db-dumps` has S3 versioning enabled, so a delete only adds a
  delete marker and the data stays as a noncurrent version. Until 2026-11-15
  nothing removed those versions: every CNPG base backup since 2026-07-04 and
  every logical dump since 2026-07-05 was still stored, and the `hdd` pool on
  Smith reached 0 bytes free
- CNPG retention is 7 days for every cluster in `cnpg_backup_targets`. The
  Barman Cloud plugin applies the policy every five minutes, not only after a
  backup
- CronJob `litellm/db-backup-prune` (`db_backups.tf`) runs daily at 05:30
  under its own `db-backup-pruner` identity (Secret `db-backup-pruner-s3`:
  list and delete under `cnpg/`, `postgres/`, `mongo/`, no object reads).
  Under `cnpg/`, `postgres/` and `mongo/` it deletes every noncurrent version
  and delete marker, and deletes timestamped dumps older than 7 days while
  keeping the newest dump in each directory. It never deletes a current
  object under `cnpg/` and does not touch `capacity-prometheus/`
- The `db-backup-*` alert rules cover it. Each run logs one line per prefix
  with `current`, `noncurrent`, `markers` and `old_dumps` counts
  (`kubectl -n litellm logs job/<job-name>`)
- Deleted versions return space to the pool only after SeaweedFS vacuums the
  volumes (`volume.vacuum` in `weed shell`)

Mingus was decommissioned on 2026-11-15 (namespace, Helm release and CNPG
cluster removed). Retained: its 11 CNPG base backups (2026-08-12 to
2026-08-22, 51.6 GB with WAL) under `cnpg/mingus/`, its database volume
`pvc-b8e5211b-8d68-44a3-a066-e09c535d004c` as a Released Ceph PV, and
`/mnt/hdd/data/ml/mingus` (916 albums in `audio/`, the raw datasets in
`raw/`). The download staging directory `/mnt/hdd/data/downloads/mingus` was
deleted after the best attempt of each of the 106 albums that looked complete
but had not reached the library (74.8 GB) was moved to
`/mnt/hdd/data/ml/mingus/audio-unverified/`. Its 125 unfinished torrents and
the `mingus` category were removed from qBittorrent; the `mingus` category
is still present in SABnzbd's own configuration. This paragraph describes the
earlier deployment. Mingus was declared again from 2026-12-29 in
`tofu/k8s-apps/mingus.tf`, and the retained items in this paragraph were not
checked again.

Backrest does **not** mount or snapshot `/mnt/hdd/seaweedfs/current`; that directory is Seaweed's
live internal storage and is not a stable backup interface.

This is an interim target for DB/PVC backup work. It is useful now, but it is still on Smith and
therefore does not replace the planned off-smith copy on Neo or a dedicated backup box.

Grafana's Kubernetes UI state is also CNPG-backed (`grafana-cnpg`, declared in
`tofu/home/kubernetes/grafana.tf`). Its native object-store backup configuration
in `tofu/home/kubernetes/cnpg_backups.tf` retains 7 days and schedules backups
at 22:45 UTC daily; telemetry itself lives in ClickHouse, not Grafana's database.

## Kubernetes Control-Plane Backups

`backup-stack` runs `aether-talos-etcd-snapshot.timer` daily at 02:20. The service uses the
Tofu-generated Talos client config and runs:

```bash
talosctl --nodes 10.0.3.16 --endpoints 10.0.3.16,10.0.3.17 etcd snapshot
```

Snapshots are written to `/mnt/hdd/data/backups/talos-etcd` with 30-day local retention. A manual
proof run on 2026-06-27 created a 412MB snapshot; the scheduled 2026-06-28 run created a 424MB
snapshot, and the scheduled Backrest `/mnt/hdd/data` offsite snapshot includes both files.
Snapshot generation emits `aether_talos_etcd_snapshot_*` metrics through the
collector's `aether-restic` scrape into ClickHouse (`otel_config.yml.j2`). Grafana
SQL alerts cover failed and stale Talos etcd snapshots.

## PKI — step-ca CA Key Backup

The step-ca root/intermediate CA private keys and the SSH host/user CA keys are backed up to
`secrets/step-ca-backup.yml`, SOPS-encrypted the same way as `secrets/secrets.yml`.

- `task backup:step-ca` runs `ansible/playbooks/step_ca/backup_keys.yml`, which slurps the key
  PEMs from `/etc/step-ca/secrets/` and the matching public certs from `/etc/step-ca/certs/` on
  the `step-ca` LXC, then encrypts the bundle in place with `sops -e -i`.
- Excludes `password.txt`/`provisioner-password.txt` (already stored in `secrets/secrets.yml` as
  `secrets.step_ca.password` / `secrets.step_ca.provisioner_password`) and the badger provisioner
  DB (provisioners are re-created declaratively by `deploy_step_ca.yml`).
- This gives the CA key material the same protection as other SOPS secrets (git history, and
  offsite once pushed to the remote). An offline copy (USB/paper, next to the age key) is still
  recommended and not yet done.
