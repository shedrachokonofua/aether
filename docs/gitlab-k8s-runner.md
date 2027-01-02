# GitLab Kubernetes Runner

The shared runner for builds and tests is declared in `tofu/k8s-platform/gitlab_runner.tf`.

## Target State

- Runner scope: instance runner
- Runner tag: `buildah` (optional selector only)
- `runUntagged`: `true`
- Executor: Kubernetes
- Job pod mode: unprivileged
- Manager replicas: `8`
- Max concurrent jobs: `1` per manager, `8` total
- Manager pod requests/limits: `100m`/`500m` CPU, `128Mi`/`512Mi` memory
- Build container requests/limits: `1`/`2` CPU, `2Gi`/`4Gi` memory,
  `8Gi`/`28Gi` ephemeral storage
- Helper container requests/limits: `100m`/`2` CPU, `128Mi`/`512Mi` memory,
  `512Mi`/`1Gi` ephemeral storage
- Service container requests/limits: `100m`/`2` CPU, `128Mi`/`2Gi` memory,
  `512Mi`/`1Gi` ephemeral storage
- The runner gives job pods a 5-second termination grace period. When the
  namespace quota temporarily blocks admission, it retries the matching API
  error up to 90 times with a backoff ceiling of 4 seconds. It does not rerun
  a build script or retry an evicted job.
- OpenTofu owns `gitlab-runner/namespace-quota` through
  `kubernetes_resource_quota_v1.gitlab_runner_namespace_quota` in
  `tofu/k8s-platform/kyverno.tf`. The quota allows 40 pods, CPU requests/limits
  of 40/128 cores, memory of 64/128 GiB and ephemeral storage of 160/512 GiB.
  The storage limit allows eight default jobs and eight terminating jobs to
  overlap with a helper and two services each (496 GiB). Memory and CPU
  quotas still apply. A job that needs more disk can explicitly set
  `KUBERNETES_EPHEMERAL_STORAGE_LIMIT` up to `64Gi`.
- The managers can run on trinity, neo, niobe and smith. Jobs can run on
  niobe, smith, neo and trinity: niobe left the etcd quorum when talos-oracle
  replaced it, and neo/trinity remain eligible as overflow while niobe + smith
  cannot absorb 8 concurrent jobs or 6-CPU `rust-test` overwrites. Job pods
  strongly prefer non-control-plane workers
  (`node-role.kubernetes.io/control-plane` `DoesNotExist`, weight `100`) and
  prefer hosts with fewer pods labelled `aether.sh/ci-job=true`. Both are
  preferences.
  The scheduler still checks resource requests, device availability and taints.
- Image jobs use the existing `buildkitd.gitlab-runner.svc:1234` service over
  mutual TLS. One rootless BuildKit replica serves it, on `talos-smith` only.
  This placement applies to BuildKit, not to runner job pods. Jobs can still run
  on `talos-niobe`. BuildKit has a 55% cache ceiling and targets 40% free on the
  shared CI disk. See `tofu/k8s-platform/buildkit_rootless.tf`.

## Disk pressure

The executor mounts the repository as a per-job `emptyDir` at `/ci/builds`.
It shares node storage with images, container writes and logs. On nodes with
`ci_disk_gb`, `tofu/home/talos_cluster.tf` configures kubelet to collect unused
images at 70% usage and aim for 60%. The 15% free image eviction floor stays
in place. Active images and live workspaces can prevent full reclamation.

The parent `/ci` mount is a separate node-local disk at `/var/mnt/ci`. It
holds `/ci/cache` and `/ci/tmp`. Trinity, neo and niobe have 128 GiB each and
smith has 64 GiB. Clearing this cache cannot fix a full node root disk.
The runner uses `tarzstd` with `fastest` compression.

Before checkout, the runner helper creates `/ci/tmp` and `/ci/cache`. It
prunes temporary entries older than 24 hours and archives matching
`-atime +2`. At 60% disk usage it removes the oldest `cache.zip` files by
modification time until usage falls to 50% or it runs out of archives.
The shared Rust component needs at least 24 GiB free to admit the first
cache slot on smith and 40 GiB on larger nodes. Earlier archive cleanup
leaves room for compiled outputs to stay off the node root disk.
Active builds can keep the disk above target. Cleanup is best-effort.
Failure to create the required directories still stops the job.
Run `bash scripts/check-runner-cache.sh` in the Nix shell to exercise the hook.

## Manual GitLab Step

The GitLab runner must be created in GitLab first, because the Helm chart only
consumes the runner authentication token. Create a new instance runner in GitLab
UI with:

- Description: `k8s-runner`
- Tags: `buildah`
- Run untagged jobs: enabled
- Protected runner: disabled unless you explicitly want protected refs only

Copy the resulting runner authentication token (`glrt-...`) into
`secrets/secrets.yml` as `gitlab.runner_k8s_token`.

Example flow:

```bash
task se
# add:
# gitlab:
#   runner_k8s_token: glrt-...
```

## Plan and verify

Use the repository Nix shell, check `yuba status` first and follow the approval
rules in `AGENTS.md`. The runner and the node policy have different owners.

```bash
export YUBA_ACTOR_KIND=agent
yuba plan --target helm_release.gitlab_runner k8s-platform
yuba plan --fast core
```

After an approved rollout, verify the context is `admin@aether-k8s` before
continuing. Inspect a newly started job, since running jobs keep their old spec.

```bash
kubectl config current-context
kubectl -n gitlab-runner get deploy gitlab-runner-k8s
kubectl -n gitlab-runner get quota namespace-quota
kubectl -n gitlab-runner get pods -l aether.sh/ci-job=true -o json |
  jq '.items[] | [.metadata.name,.spec.nodeName,.spec.affinity.podAntiAffinity,
      [.spec.volumes[] | select(.name=="repo")]]'
for node in talos-smith talos-neo talos-niobe talos-trinity; do
  kubectl get --raw "/api/v1/nodes/$node/proxy/configz" |
    jq --arg node "$node" '.kubeletconfig | {node:$node,imageGCHighThresholdPercent,
      imageGCLowThresholdPercent,evictionHard}'
done
```

Compare queue time separately from job duration. Track unique job IDs with
quota rejection, storage eviction and script failure in runner logs across
comparable busy periods. Investigate persistent terminating pods in kubelet
and containerd logs. Raising a quota cannot reclaim node disk space.

To roll back, revert the corresponding config change and review a new yuba
plan. A runner rollout changes new jobs. Restoring the old image collection
thresholds does not restore evicted images, which nodes pull again on demand.

### Count runner outcomes

Run this read-only query in Grafana Explore with the ClickHouse datasource.
The counts use terminal job messages. A disk warning followed by a generic
exit code may only appear in the system failure total. Compare complete
UTC days with similar job volume and check log coverage before interpreting
a drop. Quota and disk failures are subsets of system failures.

```sql
WITH
  replaceRegexpAll(Body, concat(char(27), '[^m]*m'), '') AS line,
  extract(line, ' job=([0-9]+)') AS job_id
SELECT
  toDate(Timestamp, 'UTC') AS day,
  uniqExactIf(job_id, line LIKE '%Job succeeded%') AS successful,
  uniqExactIf(job_id, line LIKE '%Job failed (system failure)%') AS system_failures,
  uniqExactIf(job_id, line LIKE '%Job failed (system failure)%exceeded quota: namespace-quota%') AS quota_failures,
  uniqExactIf(job_id, line LIKE '%Job failed (system failure)%low on resource: ephemeral-storage%') AS disk_failures,
  uniqExactIf(job_id, line LIKE '%Job failed: %') AS script_failures
FROM otel.otel_logs
WHERE Timestamp > now() - INTERVAL 7 DAY
  AND ServiceName = 'gitlab-runner-k8s'
  AND job_id != ''
GROUP BY day ORDER BY day LIMIT 8
```

## Runner maintenance

The managers have a one-hour termination grace period. Check running jobs
before a release. Token changes alone do not roll out the manager pods.
Plan a matching declarative rollout and verify that the replacement runner
is online before retiring the old one. Credential rotation and any live
patch require explicit approval under `AGENTS.md`.

The build container can override requests up to 8 CPU, 16 GiB memory and
16 GiB ephemeral storage. Its limits can reach 8 CPU, 16 GiB memory and
64 GiB ephemeral storage. Match requests to measured working sets and
check the namespace quota before increasing them.
