# GitLab Kubernetes Runner

This repo now defines a dedicated GitLab Runner Helm release for Kubernetes-based
image builds in `tofu/k8s-platform/gitlab_runner.tf`.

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
  `8Gi`/`32Gi` ephemeral storage
- Helper container requests/limits: `100m`/`2` CPU, `128Mi`/`512Mi` memory,
  `512Mi`/`1Gi` ephemeral storage
- Service container requests/limits: `100m`/`2` CPU, `128Mi`/`2Gi` memory,
  `512Mi`/`1Gi` ephemeral storage
- Pod termination/cleanup grace: `5s` — job containers ignore SIGTERM after the
  build finishes, and the `gitlab-runner` namespace ResourceQuota counts
  Terminating pods, so the default 30s grace caused quota rejections
  (`runner_system_failure`) during pipeline fan-out bursts
- Namespace ResourceQuota (`namespace_resourcequota_gitlab_runner` in
  `tofu/k8s-platform/kyverno.tf`, applied directly by tofu as
  `kubernetes_resource_quota_v1.gitlab_runner_namespace_quota`; the Kyverno
  generating policy no longer matches this namespace): `requests.cpu=32`,
  `limits.cpu=96`, `requests.memory=48Gi`, `limits.memory=96Gi`,
  `requests.ephemeral-storage=128Gi`, `limits.ephemeral-storage=400Gi`, and
  `pods=28`
- Default build storage driver: `STORAGE_DRIVER=overlay`
- Runner cache defaults: `CACHE_COMPRESSION_FORMAT=tarzstd` and
  `CACHE_COMPRESSION_LEVEL=fastest`
- Runner manager and job pods are pinned to `talos-trinity`, `talos-neo`,
  `talos-niobe`, and `talos-smith`
- Runner builds, cache, and temporary files are rooted under `/ci`,
  backed by a dedicated node-local disk mounted at `/var/mnt/ci`
  (`ci_disk_gb` in `config/vm.yml`: 128 GiB on trinity/neo/niobe, 64 GiB on
  smith's host-local thin LVM)
- Before checkout, the runner helper creates `/ci/tmp` and `/ci/cache`. It
  prunes temporary entries older than 24 hours and archives matching
  `-atime +2`. At 75% disk usage it removes the oldest `cache.zip` files by
  modification time until usage falls to 60% or it runs out of archives.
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

## Replacing the runner token

Done on 2026-12-04 without losing a job. The runner image declares
`STOPSIGNAL SIGQUIT`, which containerd honours, so a manager pod that is being
replaced finishes its running job first (up to the 3600 s grace period).

1. Create a new instance runner with the same settings through the API
   (`POST /api/v4/user/runners` with `runner_type=instance_type`,
   `description=k8s-runner`, `tag_list=["buildah"]`, `run_untagged=true`,
   `access_level=not_protected`) and put the returned token in
   `secrets/secrets.yml` as `gitlab.runner_k8s_token`.
2. `task tofu:apply -- -target=module.home.module.kubernetes.kubernetes_secret_v1.gitlab_runner_auth`.
   The chart does not restart the managers when that Secret changes, so follow
   with `kubectl -n gitlab-runner rollout restart deploy/gitlab-runner-k8s`.
3. When the new runner shows eight managers and the old one has no running
   job and no pod left, delete the old runner (`DELETE /api/v4/runners/<id>`).
   Deleting it is what ends the old token.

## Deploy

Apply the Kubernetes workloads module after the secret is in place:

```bash
task tofu:apply
```

This creates:

- namespace `gitlab-runner` with privileged Pod Security admission
- secret `gitlab-runner-k8s-auth`
- Helm release `gitlab-runner-k8s`

For targeted rollout after changing only runner settings:

```bash
task tofu:apply:gitlab-runner
```

## First Repo Patch

Move only Buildah jobs first. Leave test and tofu jobs on the existing runner
until the image-build path is stable.

Minimal `.gitlab-ci.yml` example without a tag requirement:

```yaml
image-build:
  image: quay.io/buildah/stable
  stage: build
  script:
    - buildah login -u "$CI_REGISTRY_USER" -p "$CI_REGISTRY_PASSWORD" "$CI_REGISTRY"
    - buildah bud -t "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHA" .
    - buildah push "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHA"
```

If you still want to pin a job to this runner explicitly, you can keep:

```yaml
tags:
  - buildah
```

## Verification

For the first rollout, verify all of the following in one low-risk repo:

1. The runner shows `online` in the target GitLab group.
2. Untagged Buildah jobs are picked up by the new runner.
3. `buildah bud` succeeds with `STORAGE_DRIVER=overlay`.
4. Pushes to `registry.gitlab.home.shdr.ch` succeed.
5. Build time and cache behavior are acceptable.

## Notes

- This intentionally does not introduce Docker-in-Docker.
- This intentionally does not move test or OpenTofu jobs yet.
- Existing jobs that explicitly set `STORAGE_DRIVER=vfs` must remove that
  override or change it to `overlay`; job-level variables can override the
  runner default.
- The runner was capped at four concurrent jobs while 6-7 hurt the cluster.
  Raised to eight on 2026-11-22 after `talos-neo`'s clocksource fault was
  fixed (it had doubled the CPU cost of every job there for 16 days) and
  measurement showed queueing, not running, was the larger part of CI time.
  If eight hurts again, look at node CPU pressure before lowering it.
- Build jobs can request more resources with Kubernetes executor variables, but
  the runner caps overrides at `8` CPU, `16Gi` memory, and `64Gi` ephemeral
  storage (`16Gi` ephemeral request).
- Runner scratch space is intended to use the dedicated `/ci` hostPath
  mount. If jobs need Buildah-specific container storage tuning, configure the
  job to use a per-job path below `/ci` rather than the Talos root disk.
- If the runner manager cannot trust `gitlab.home.shdr.ch`, add a custom CA
  secret and set `certsSecretName` in the Helm values template.
