# GitLab

This playbook is for configuring the GitLab virtual machine. GitLab is a fedora vm that hosts the following applications deployed as podman quadlets:

- GitLab Community Edition(CE)

## Usage

```bash
task configure:gitlab
```

## Sub-Playbooks

### Deploy GitLab

Deploys the main GitLab CE instance with all required configurations.

```bash
task ansible:playbook -- gitlab/gitlab.yml
```

### Deploy GitLab Runners

Legacy only. The primary runner path is now the Kubernetes runner managed from
OpenTofu in `tofu/home/kubernetes`.

Configures and registers GitLab runners for CI/CD pipeline execution.

```bash
task ansible:playbook -- gitlab/runners.yml
```

## Container registry cleanup

GitLab has no instance-wide default cleanup policy. `gitlab.yml` installs the
user timer `gitlab-registry-cleanup-policy.timer` (daily 03:00). The timer pipes
`registry-cleanup-policy.rb` into `gitlab-rails runner`.

The script keeps each project's cleanup policy disabled (`enabled: false`).
The disabled policy template uses `keep_n: 10` and `older_than: '14d'`, and
protects `^(latest|main|v?[0-9]+\.[0-9]+.*)$`. (Older docs said 25 tags and 30
days, which did not match the script.)

The script deletes tags only in build-cache repositories (`cache` or
`*/cache`). It keeps the 5 newest tags and deletes tags older than 1 day. CI
pushes one cache tag per build (~21 GB/week), and project policies cannot go
below 7 days. Source searches across `so/aether` and indexed GitLab repos found
no deployment or pin that runs an image from a `cache` or `*/cache` repository.

The `ci` (`<project>/ci`) and `unbaked-*` passes are held. They delete nothing.
After the policy loop and cache pass run, the script prints this line to
standard output and exits with status 1:

```text
registry cleanup protection: incomplete; held passes=ci,unbaked; missing=pinned and running image inventory
```

The user service `gitlab-registry-cleanup-policy.service` shows a failed state
after each run, on purpose.

### Cost of holding `ci` and `unbaked-*`

Old `ci` and `unbaked-*` tags stay in the registry and use disk space. The
amount of space is not measured.

### Rollout (owner action required)

A merge into `main` does not put this script on the GitLab host. No CI job runs
this playbook. `ansible/playbooks/gitlab/gitlab.yml` copies the script to the
host, and `gitlab-registry-cleanup-policy.timer` runs it each day.

Until you run the rollout, the old `ci` pass on the host continues to delete
tags. It deleted 75 tags on 30 December 2026 and 60 tags on 31 December 2026.

From a current `main` checkout, run a dry run first:

```bash
task ansible:playbook -- gitlab/gitlab.yml --tags registry-cleanup --check --diff
```

Then apply the change:

```bash
task ansible:playbook -- gitlab/gitlab.yml --tags registry-cleanup
```

`Taskfile.yml` maps `task ansible:playbook` directly to
`ansible-playbook ansible/playbooks/{{.CLI_ARGS}}`. In `gitlab.yml`, only the
tasks for the systemd user directory, script copy, service and timer copy, user
`daemon_reload`, and timer enable/start carry the `registry-cleanup` tag.
`gitlab.yml` has no handlers. This command does not restart GitLab and does not
rewrite `gitlab.rb`.

### Missing inventory and required read access

The script runs inside the `gitlab` container via `gitlab-rails runner`.
`gitlab.yml` mounts only `/home/aether/gitlab/data`, `/home/aether/gitlab/logs`,
and `/home/aether/gitlab/config`, and sets only `GITLAB_ROOT_EMAIL`. The script
cannot read a complete list of running or pinned images.

Running-image sources the script cannot read:

- Pods on the main Talos cluster (`aether-k8s`). Needs read-only Kubernetes API
  access (kubeconfig) or read-only ClickHouse/OTel access.
- Pods in the `vc-seven30` vCluster. Needs read-only vCluster API access
  (kubeconfig).
- Containers on other hosts, including Podman on the GitLab host
  (`gitlab-stream`), BuildKit and runner daemons on `build-stack`, and other VMs
  or LXCs. Needs read-only Fleet/osquery API access or scoped host container
  inventory access.

Pin sources the script cannot read or treat as complete:

- Repositories outside `so/aether` (for example `seven30/infra`, `so/cicada`,
  `so/daimyo`, `so/ci-templates`, and app repos, plus any repos outside GitLab).
  Needs read-only access to every pinning repository.
- References built from variables, locals, lookups, or chart versions in
  `so/aether` OpenTofu (for example `local.pop_api_image_tag`,
  `local.daimyo_*_digest`, `0.1.0-g${local.daimyo_chart_release}`, and
  `local.aether_postgres_images`). Needs read-only access to rendered OpenTofu
  or Helm state and manifests.
- Untagged `sandbox_image` references in `.cicada/workflow.toml` files that
  resolve `:latest` at runtime, and deploy-ID tags managed by `pop-api` for
  `so/pop-functions`. Needs read-only access to `pop-api` deploy-ID records and
  runtime resolution configs.

Agents did not grant this access.

### Blob garbage collection

Deleting tags only removes references. Blob storage is reclaimed by the
registry's online garbage collector, which runs on the imported registry
metadata database (`registry['database']` sets `enabled: "prefer"`).
`gitlab.rb.j2` tunes it via `registry['gc']` (1s task interval, 6h review delay).
Apply registry config changes without recreating the pod:

```bash
task ansible:playbook -- gitlab/gitlab.yml --tags gitlab-config
# then, on the VM as aether:
podman exec gitlab gitlab-ctl reconfigure && podman exec gitlab gitlab-ctl restart registry
```
