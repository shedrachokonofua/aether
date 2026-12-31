# talos-neo eviction floor and API server limit: owner handover

This note hands over one owner task. It does not apply anything. Only the owner
applies `core`. No agent runs `yuba apply`. A merge to `main` does not apply
`core`.

The goal is that Talos (the node operating system) does not kill important pods
when node memory stalls. The API server memory limit takes `kube-apiserver` off
the list of pods that Talos can select. The eviction floor lets kubelet (the
node agent) evict a pod on `talos-neo` (the GPU node) before memory runs out.

This sequence applies three waiting changes to `core`: an 8 GiB API server
limit, a 384 GB `talos-neo` system disk and a 14 GiB eviction floor. They are
not the only changes that wait (see
[Waiting configuration changes](#waiting-configuration-changes)). Do not apply
`main` as written, and do not run an untargeted `core` apply. Use this order:

1. [Disk apply](#1-disk-apply): 256 to 384 GB.
2. [Controlled restart](#2-controlled-restart).
3. [API server limit apply](#3-api-server-limit-apply), one node at a time.
4. [Floor apply](#4-floor-apply).

None of the four steps is done (see [Ledger](#ledger)).

**Decision: this sequence goes first. The containerd statistics change
(so/aether!873) and the `talos-neo` CPU weight change (so/aether!957) roll out
after it.** Talos still kills the API server, and this sequence stops that.
so/aether!873 only saves CPU. Its rollout also restarts the container runtime
(CRI) on each node. so/aether!957 gives `talos-neo` CPU time before the build VM.
Both stay separate owner work (see [After the sequence](#after-the-sequence)).

| Step | `disk_gb: 384` | API server limit | `env.GOMEMLIMIT` | Floor line | Containerd `stats_collect_period` | `talos-neo` CPU keys (so/aether!957) | Only target |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1. Disk | yes | **removed** | **restored, 7GiB** | **removed** | **left out** | **left out** | `talos-neo` VM |
| 3. Limit | yes | 8Gi | none | **removed** | **left out** | **left out** | one control-plane machine configuration |
| 4. Floor | yes | 8Gi | none | yes | **left out** | **left out** | `talos-neo` machine configuration |
| Undo | yes | 8Gi | none | **removed** | **left out** | **left out** | `talos-neo` machine configuration |

A node that already has the two containerd settings keeps them (see
[Containerd settings](#containerd-settings-leave-them-out)). If so/aether!957 is
already applied, keep its two keys (see
[CPU weight keys](#cpu-weight-keys-leave-them-out)).

## State

### Floor

Merge commit `5053e8ce5234fd285a72778778c8bf92435f4416` (so/aether!523) sets
`talos_neo.kubelet_eviction_memory_available` in `config/vm.yml` to `"14Gi"`.
Its three-line comment says:

- Kubelet evicts pods below 14 GiB free, to act before Talos kills pods.
- The floor does not fix a stall that starts with much memory free.
- The floor takes effect only after an owner apply of `core`.

`tofu/home/talos_cluster.tf` writes the value to
`extraConfig.evictionHard["memory.available"]`. It also restates the other
signals:

| Signal | Value |
| --- | --- |
| `nodefs.available` | 10% |
| `nodefs.inodesFree` | 5% |
| `imagefs.available` | 15% |
| `imagefs.inodesFree` | 5% |

### Disk

so/aether!292 merged at `2daf98b245123d17093bcda98b4c6fdb0f2d588c` on 27
December. It changes `talos_neo.disk_gb` from 256 to 384.

`tofu/home/talos_cluster.tf` sets the disk size from `disk_gb` and ignores only
`disk[0].file_id`. Proxmox cannot shrink the disk. A checkout with
`disk_gb: 256` asks for a shrink of a grown disk.

### API server limit

`tofu/home/talos_cluster.tf` sets
`cluster.apiServer.resources.limits.memory: 8Gi` for every control-plane node:
`talos-trinity`, `talos-neo` and `talos-oracle`. The requests stay 3Gi and
200m CPU. There is no CPU limit. If one API server exceeds 8 GiB, the Linux
kernel kills it.

The repo sets no `GOMEMLIMIT` (the Go memory target). Talos supplies the only
one. Talos v1.14.2 has `const GoGCMemLimitPercentage = 95` in
`k8stemplates/resources.go`. For 8Gi the value is `8160437862` bytes, about
7.6 GiB.

This replaces the 10Gi limit of so/aether!720. That change also kept
`GOMEMLIMIT` at 7GiB. Talos appends its own entry after the repo entry, so the
pod got two entries. The Talos value for 10Gi is about 9.5 GiB. That permits
the 7 to 10 GB of use that the Go memory target must prevent.

Sizing evidence: ClickStack `otel.otel_metrics_gauge`, container
`kube-apiserver`, metrics `container_memory_working_set_bytes` (working set) and
`container_memory_rss` (RSS). The first read covers 28 November to 28 December
2026, 22:00Z. It uses the last sample of each 15-second bucket and no long-window
rollup.

| Node | Working-set peak | RSS peak | History |
| --- | --- | --- | --- |
| `talos-neo` | 7.05 GiB (19 Dec 03:26Z) | 6.97 GiB (20 Dec 01:29Z) | 30 days |
| `talos-trinity` | 6.79 GiB (18 Dec 21:56Z) | 6.75 GiB (19 Dec 21:48Z) | 30 days |
| `talos-oracle` | 4.50 GiB (28 Dec 19:34Z) | 4.48 GiB (28 Dec 19:34Z) | 25 Dec 05:00Z to 28 Dec, about 3.7 days |
| `talos-niobe` (now a worker, earlier control plane) | 6.69 GiB (19 Dec 11:49Z) | 6.64 GiB (19 Dec 12:08Z) | ends 25 Dec 06:00Z |

The second read covers 28 December 22:00Z to 31 December 2026, 20:30Z. The
Cicada Lead (the agent that leads this work) made it at about 20:34Z on
31 December. The author of this note did not read these values. Source:
ClickStack Metrics, `k8s.pod.memory.working_set` and `k8s.pod.memory.rss`, with
`ServiceName` = `kube-apiserver-<node>`. Each value is the maximum of 30-second
buckets.

| Node | Working-set peak | RSS peak | Buckets with data |
| --- | --- | --- | --- |
| `talos-trinity` | 5.73 GiB, 6,154,473,472 bytes (31 Dec 19:12:30Z) | 5.67 GiB, 6,082,994,176 bytes (31 Dec 19:12:30Z) | 8,441 of 8,460 |
| `talos-oracle` | 5.06 GiB, 5,432,745,984 bytes (31 Dec 16:45:30Z) | 4.99 GiB, 5,362,397,184 bytes (30 Dec 05:55Z) | 8,441 of 8,460 |
| `talos-neo` | 4.62 GiB, 4,958,691,328 bytes (31 Dec 16:16Z) | 4.57 GiB, 4,906,643,456 bytes (31 Dec 16:17Z) | 7,959 of 8,460 |

The values are samples. A short spike between two samples can be higher.

The highest peak in the two reads (7.05 GiB, first read) is 0.95 GiB below the
limit and about 0.55 GiB below the Go memory target. No peak in the two reads is
above 7.5 GiB. All these peaks occurred without the new target. **Inference:**
peak use can rise with the higher target.

**Before step 3, read the working-set and RSS peaks of all three API servers
from 28 December 2026 to now.** Use short-interval samples. **Stop** if a peak
is above 7.5 GiB.

### Ledger

Cluster state, read on 31 December 2026 at about 13:50Z:

| Item | Value |
| --- | --- |
| API server pods with a memory limit | none |
| `talos-neo` ephemeral storage capacity | 266,048,592 KiB (about 254 GiB) |
| `talos-neo` memory allocatable | 81,690,160 KiB |

`yuba status` and the recent `core` runs, read on 31 December 2026 at about
19:56Z:

| Item | Value |
| --- | --- |
| Last applied `core` commit | `b03b7b0a82d0d2036427194be3644ace765f1792` |
| Targeted debt | true |
| Active `core` lease | none |
| Out-of-band drift | none |
| Latest recorded `core` run | finished 29 December 10:42Z (gateway VM) |

A second read at about 21:19Z, after the merge of so/aether!957, showed the same
commit, the same expired lease and the same latest run.

**The 384 GB disk is not live.** Storage capacity is still about 254 GiB.

**The API server limit is not live.**

**The 14Gi floor is not live.** Allocatable memory has not changed since 28
December.

`yuba status` also lists unfinished `core` work:

| Item | Value |
| --- | --- |
| Holder | `shdrch` on `Shedrachs-MacBook-Pro.local`, worktree `chore/bump-gateway-ram` |
| Touched resource | `module.home.proxmox_virtual_environment_vm.home_gateway_stack_nix` |
| Lease | since 29 December 10:41Z, expired 30 December 10:41Z |

Before each apply, run `yuba status`. Do not overwrite the WIP lease of another
worktree (`AGENTS.md`, rule 1). `yuba apply` refuses while another holder has a
WIP lease, also an expired one. The holder of that lease must merge or drop it.
Do not pass `--take` or `--allow`.

On 31 December the expired lease above is such a lease. Its work is on `main` as
`850ca0a1990f`. Section "B. Clear the old `core` lease" of
`docs/ops/gitlab-root-disk-grow.md` on `main` gives the steps. Run `yuba status`
first, because the lease can be gone.

Yuba identifies a lease holder by host and branch name. Run all steps on one
host and one local branch, and change its content between steps.

### Waiting configuration changes

This table covers each configuration difference in `config/vm.yml` and
`tofu/home/talos_cluster.tf`. It compares two commits with `main`
(`73cc730c8dbd`, 31 December):

- `b03b7b0a82d0`, the last applied `core` commit.
- `c4006128eb1d`, the source of the targeted Talos machine configuration applies
  of 22 December.

It omits comment-only differences.

| Change | Source | Live state and evidence | Treatment in this sequence |
| --- | --- | --- | --- |
| API server limit and Go memory target | so/aether!729 (10Gi, on `main`), so/aether!937 (8Gi) | **Waits.** No API server pod had a limit (cluster, 13:50Z). | Step 3. Step 1 leaves it out. |
| `talos-neo` disk 256 to 384 GB | so/aether!292 | **Waits.** Storage capacity was about 254 GiB (cluster, 13:50Z). | Step 1. |
| `talos-neo` 14Gi floor | so/aether!523 | **Waits.** Allocatable memory did not change. | Step 4. |
| Containerd `stats_collect_period`, on each `kata_reclaim` node | so/aether!873 (`ca742d8db446`) | **No recorded apply.** The last run ended before the merge of 30 December. **Inference:** not live. | Left out of each checkout. |
| `talos-neo` CPU weight `cpu_units: 1024` and `reboot_after_update: false` | so/aether!957 (`fc4513f39f43`, merged 31 December 20:48Z) | **No recorded apply.** The latest recorded `core` run ended on 29 December. **Inference:** not applied. Nobody read the live CPU weight. | [Left out of each checkout](#cpu-weight-keys-leave-them-out). It applies after step 4. |
| GitLab VM disk 512 to 768 GB | so/aether!944 (`22922d0d0940`) | **No recorded apply.** No run record names the GitLab VM. **Inference:** not live. | Separate handover: `docs/ops/gitlab-root-disk-grow.md` on `main`. Targets keep it out. A change is a stop. |
| Gateway VM memory 4096 to 8192 MiB | `850ca0a1990f` | **Live.** Applied 29 December from worktree `chore/bump-gateway-ram` (run `r_0d0595431ea1ea7cbd521856`). | Targets keep it out. A change is a stop. |
| `build_stack` VM 1048 | so/aether!381 | **Live.** Applied 26 December (run `r_0e87f0ef`). | Keep the declaration. A delete is a stop. |
| etcd metrics address | so/aether!165 | **Live.** Applied 22 December from `c4006128eb1d`. | Stays in each checkout. A change is a stop. |
| Talos service logs and the `talos_service` port | so/aether!165 | **Live** on the Talos nodes. Applied 22 December from `c4006128eb1d`. | Stays in each checkout. A change is a stop. |
| `talos-neo` Kata handlers and flags | so/aether!98 and `6f1f6e03` | **Live.** Applied 22 December from `c4006128eb1d`. | Stays in each checkout. A change is a stop. |

The run list is not complete proof. It has 22 December records for the machine
configurations of `talos-trinity`, `talos-neo`, `talos-niobe` and `talos-smith`.
It has no record for `talos-oracle`, although that node is live. The plan for
the selected node is the final proof.

## What every checkout needs

`core` is `run: local` in `yuba.yml`. `scripts/ci-yuba-apply.bb` passes
`--skip-local`, so the `yuba-apply` job on `main` never applies `core`.

The checkout for each step and for the undo must have all of these:

- `talos_neo.disk_gb: 384`.
- The live Talos layout.
- The `build-stack` declaration from so/aether!381.
- A declaration for every resource that is live from an unmerged branch.
- The gateway VM memory of 8192 MiB (`850ca0a1990f`, on `main`).
- No containerd `stats_collect_period` settings, unless the selected node already
  has them (see below).
- No `cpu_units` or `reboot_after_update` key under `talos_neo`, unless
  so/aether!957 is already applied (see below).

**Stop** if a disk, limit, floor or undo plan shows any change to
`module.home.proxmox_virtual_environment_vm.home_gateway_stack_nix` or
`module.home.proxmox_virtual_environment_vm.gitlab`.

### CPU weight keys: leave them out

so/aether!957 adds `cpu_units: 1024` and `reboot_after_update: false` under
`talos_neo` in `config/vm.yml`. In each checkout of this sequence, delete these
two lines and their comment. Then run this at the repo root:

```sh
grep -nE '^  (reboot_after_update:|cpu_units: 1024)' config/vm.yml
```

The command must print nothing. Keep the two mappings in
`tofu/home/talos_cluster.tf`. Without the keys they give no plan change:
`cpu.units` keeps its value in the state, and `reboot_after_update` is `true`,
the provider default. **Do not commit this checkout edit to `main`.**

Do not apply the keys together with the disk. A CPU weight change needs a VM
restart. The keys set `reboot_after_update: false`. If one apply changes the
weight and the disk size, the provider (`bpg/proxmox` 0.125.2) fails with a
`resize disks` error. It does not grow the disk.

If a plan changes `reboot_after_update` to `true` on `talos-neo`, or changes its
`cpu.units`, so/aether!957 is already applied. **Stop.** Put the two keys back
and plan again. Keep them in each later checkout. The provider can resize a disk
without a restart, so step 1 still grows the disk with the applied keys.

### Containerd settings: leave them out

so/aether!873 adds two `stats_collect_period` settings to
`/etc/cri/conf.d/20-customization.part` on each node with `kata_reclaim`. On
`main` these are `talos-trinity`, `talos-neo`, `talos-niobe` and `talos-smith`.
A layout that sets `kata_reclaim` on `talos-oracle` adds that node. Any
difference in the rendered file restarts CRI.

In each checkout of this sequence, run this at the repo root:

```sh
git show ca742d8db446 -- tofu/home/talos_cluster.tf | git apply -R
grep -c stats_collect_period tofu/home/talos_cluster.tf
```

The `grep` command must print `0`. The command edits only the `content`
expression of that file:

- It removes the comment block and the first heredoc, which holds the two
  settings.
- It removes the `, ` before the next heredoc.

The expression is then the same as in the parent of `ca742d8db446`. Do not edit
the Kata handler text. If the command does not apply, make the same edit by hand
and compare with `git show 'ca742d8db446^:tofu/home/talos_cluster.tf'`. A
checkout that never had so/aether!873 needs no edit.

**Do not commit this checkout edit to `main`.**

If a plan **removes** the two settings from the selected node, they are live
there. **Stop.** Put them back in the checkout with this command, then plan
again:

```sh
git show ca742d8db446 -- tofu/home/talos_cluster.tf | git apply
```

That node keeps them. Run the first command again before you select a node that
does not have them.

`main` does not have the live Talos layout: `talos-trinity`, `talos-neo` and
`talos-oracle` as control-plane nodes, `talos-niobe` as a worker, and 80 GiB
(81920 MiB) for `talos-neo`. Add it to each checkout.

| Node | `main` | Live (`k8s-ro`, 27 December) |
| --- | --- | --- |
| `talos-neo` | control plane, `memory: 98304` (96 GiB) | control plane, 80 GiB (capacity 78.49 GiB) |
| `talos-oracle` | no `talos_oracle` key | control plane |
| `talos-niobe` | `role: controlplane` | worker |

`tofu/home/talos_cluster.tf` passes `memory` to the VM. A checkout with
`memory: 98304` tries to return `talos-neo` to 96 GiB.

so/aether!383 (`feat/ws0-talos-oracle-etcd`) is open and conflicts with `main`
(read 28 December, head `ec824c94f49389f8a4dae00b0f840cac0f10adb6`). It stages
this layout:

- `talos_neo.memory: 81920`.
- `talos_oracle`: VM 1047, 40 GiB, control plane.
- `talos_niobe.role: worker`.
- The runbook `docs/ops/talos-oracle-etcd-move.md`, on that branch only.

**Do not apply that head as it is.** It has `talos_neo.disk_gb: 256`. It has no
`talos_neo.kubelet_eviction_memory_available` and no
`tofu/home/build_stack.tf`.

The branch `prepare/talos-oracle-rebase-20261230` (head `0c413730`, read 31
December) has this layout, `disk_gb: 384`, the floor and `build_stack.tf`. It is
older than current `main`. It still has the 10Gi limit and the 7GiB
`GOMEMLIMIT`. If you use it, take `cluster.apiServer` from `main`. That head has
no `stats_collect_period` settings. Nobody planned that branch for this note.

## 1. Disk apply

This step targets only the `talos-neo` VM. It replaces the untargeted
`yuba plan core` and `yuba apply core` in the so/aether!289 description.

**Do not run an untargeted `core` apply in this sequence.** It applies each
waiting change together. It grows the GitLab VM disk, which has its own
handover. With so/aether!873 in the checkout, it also restarts CRI on several
nodes at the same time.

The checkout edits below are a second protection, if a target is wrong.

1. Start from `main` and add the live Talos layout.
2. Remove the `talos_neo` floor line from `config/vm.yml`: the key
   `kubelet_eviction_memory_available` and its three comment lines.
3. In `cluster.apiServer` in `tofu/home/talos_cluster.tf`, remove the line
   `limits = { memory = "8Gi" }`.
4. In the same block, restore the live Go memory target:

   ```hcl
   env = {
     GOMEMLIMIT = "7GiB"
   }
   ```

5. [Leave out the containerd settings](#containerd-settings-leave-them-out).
6. [Leave out the CPU weight keys](#cpu-weight-keys-leave-them-out).
7. Do not commit these checkout edits to `main`.
8. Do apply steps 1 and 2 of the so/aether!289 description.
9. Run these commands in `nix develop`, in place of its apply steps 3 and 4:

   ```sh
   yuba status
   yuba plan --target '"module.home.proxmox_virtual_environment_vm.talos[""talos_neo""]"' core
   yuba apply --target '"module.home.proxmox_virtual_environment_vm.talos[""talos_neo""]"' core
   ```

10. Do apply step 5 of that description, which proves that the node did not
    restart.

`talos_vm_nodes` supplies the `for_each` key `talos_neo`. The VM takes its boot
image from `proxmox_virtual_environment_download_file.talos_iso`, so the target
also selects the Talos ISO downloads. It selects no machine configuration.

Expected plan: only the `talos-neo` VM disk size changes, from 256 to 384 GB.

**Stop** if the plan shows any of these:

- A replacement of the VM.
- A change to any other `talos-neo` attribute.
- Any Talos machine configuration change on any node. This includes a
  containerd or CRI file change.
- A `talos-neo` kubelet configuration change.
- Any API server change on any node. This includes a new memory limit and the
  removal of `GOMEMLIMIT`. If you remove only the limit line, the plan removes
  the Go memory target from the running API servers.
- Any gateway VM or GitLab VM change.
- A change to any other resource, such as an ISO download.

A checkout of unchanged `main` breaks these stop rules. Its `talos_neo.memory`
is 98304 against 80 GiB live, so the plan changes the VM memory.

Checks (a) and (b) in step 4 are not necessary before this apply.

## 2. Controlled restart

Do the controlled restart in so/aether!289. Its commands name `talos-niobe`
(`10.0.3.18`) as a control-plane node. `talos-niobe` is now a worker, and
`talos-oracle` (`10.0.3.27`) is a control-plane node. Adjust those commands
before you run them. The filesystem grows only after this restart. Continue when
the node is Ready and shows the larger filesystem.

## 3. API server limit apply

The checkout is the step 1 checkout with one difference. Take the
`cluster.apiServer` block, and only that block, from `main`: the 8Gi limit and no
`env` block. It still has no floor line.
[It leaves out the containerd settings](#containerd-settings-leave-them-out). It
has everything in [What every checkout needs](#what-every-checkout-needs). The limit
goes before the floor, because the floor has two capacity checks that can make it
wait.

First read the API server peaks (see [API server limit](#api-server-limit)).
**Stop** if a working-set or RSS peak is above 7.5 GiB.

### One node at a time

`talos_machine_configuration_apply.this` has `for_each = local.talos_nodes`. The
keys are the Talos node keys in `config/vm.yml`: `talos_trinity`, `talos_neo`
and `talos_oracle` for the control plane. An address with one key selects the
machine configuration of that node only. Yuba reads `--target` as a
comma-separated list, so the double quotes are necessary.

`talos_machine_configuration_apply.this` depends on
`proxmox_virtual_environment_vm.talos` and `talos_machine_secrets.this`. A
one-node target therefore also selects the Talos VMs, their ISO downloads and
the cluster secrets. A wrong checkout shows VM changes. With the correct
checkout, the plan has no change to them.

Run these commands in `nix develop`, for one node:

```sh
yuba status
yuba plan --target '"module.home.talos_machine_configuration_apply.this[""talos_oracle""]"' core
yuba apply --target '"module.home.talos_machine_configuration_apply.this[""talos_oracle""]"' core
```

Expected plan, only in the Talos machine configuration of the selected
control-plane node:

- The API server memory limit `8Gi` is added.
- The API server `env` entry `GOMEMLIMIT: 7GiB` is removed.

If the selected node already has the 10Gi limit, the plan must instead change
the limit from `10Gi` to `8Gi` and remove the same entry.

**Stop** if the plan shows any of these:

- A reboot.
- Any VM or disk change, including the gateway VM.
- A role change.
- A kubelet configuration change.
- A containerd or CRI file change. If the plan adds `stats_collect_period`, the
  checkout still has so/aether!873. If the plan removes it, see
  [Containerd settings](#containerd-settings-leave-them-out).
- A change to a node that you did not select.
- A GitLab VM change.
- A `build-stack` delete.
- Any other difference in the machine configuration.

### Checks after each node

These commands only read. Set `NODE` to the node that you applied:
`talos-oracle`, `talos-trinity` or `talos-neo`.

```sh
NODE=talos-oracle
kubectl config current-context
kubectl -n kube-system get pod "kube-apiserver-$NODE"
kubectl -n kube-system get pod "kube-apiserver-$NODE" \
  -o jsonpath='{.spec.containers[0].resources.limits.memory}{"\n"}'
kubectl -n kube-system get pod "kube-apiserver-$NODE" \
  -o jsonpath='{.spec.containers[0].env[?(@.name=="GOMEMLIMIT")].value}{"\n"}'
talosctl -n 10.0.3.16 etcd members
talosctl -n 10.0.3.16,10.0.3.17,10.0.3.27 etcd status
talosctl -n 10.0.3.16,10.0.3.17,10.0.3.27 etcd alarm list
```

All of these must be true:

- The context is `admin@aether-k8s`.
- The pod is `1/1` Ready.
- The limit is `8Gi`.
- The `GOMEMLIMIT` command prints exactly one value, `8160437862`. Two values
  mean that the repo entry is still there.
- `etcd members` shows three members, `talos-trinity`, `talos-neo` and
  `talos-oracle`, each with `LEARNER` false.
- `etcd status` shows all three nodes, one shared leader and no errors.
- `etcd alarm list` shows no alarm.

**Do not start the next node before all of these pass.** Do `talos_oracle`, then
`talos_trinity`, then `talos_neo`. Run `yuba status` and the plan again for each
node.

## 4. Floor apply

Do this only after steps 1 to 3. The checkout has the floor line. Its
`cluster.apiServer` block, and only that block, is from `main` (8Gi limit, no
`GOMEMLIMIT` entry).
[It leaves out the containerd settings](#containerd-settings-leave-them-out). It
also has everything in
[What every checkout needs](#what-every-checkout-needs).

### Checks before the apply

Both checks must pass. If one fails, wait. Do not apply the floor.

- **(a) Requests fit.** Take all live unfinished pod requests on `talos-neo`.
  Add any missing part of the 15 GiB `llama-swap` request. The total must fit in
  the current room: allocatable + 100 MiB - 14 GiB.
- **(b) Memory is free.** The last `k8s.node.memory.available` sample for
  `talos-neo` is at least 18 GiB, which is 4 GiB above the floor.

### Target and plan stop rule

```sh
yuba status
yuba plan --target '"module.home.talos_machine_configuration_apply.this[""talos_neo""]"' core
yuba apply --target '"module.home.talos_machine_configuration_apply.this[""talos_neo""]"' core
```

`talos_nodes` supplies the `for_each` key `talos_neo`. As in step 3, the target
also selects the Talos VMs, their ISO downloads and the cluster secrets.

Expected plan: only the kubelet configuration of `talos-neo` changes. The 8Gi
limit is already live on all control-plane nodes, so it must not appear.

**Stop** if the plan shows any of these:

- An API server change.
- A containerd or CRI file change (see
  [Containerd settings](#containerd-settings-leave-them-out)).
- A VM memory change.
- Any `talos-neo` disk change, including 256 to 384 or 384 to 256.
- A change to another Talos node.
- Any gateway VM or GitLab VM change.
- Any `build-stack` delete.
- A change to any other resource.

With only the kubelet configuration change, Talos restarts kubelet without a
reboot. The comment in `tofu/home/talos_cluster.tf` that says "no reboot" is true
only for this case. The disk growth uses its own controlled
restart. A Talos VM memory change reboots the node. The so/aether!383 runbook
says that a `talos-neo` memory change reboots `talos-neo`, an etcd voter and the
GPU node.

### After the apply

- Confirm that running pods stay scheduled.
- At the next memory shortage, check which pod kubelet evicts.
- At that time, also check whether Talos still kills pods.

### Risks

- Kubelet can evict small databases in the lowest priority class first, such as
  `daimyo-pg-1` and `augur-cnpg-1`.
- An evicted model job can lose its run.
- Some new pods can wait or run on another node. This includes the model server
  if the room is full.

### Undo

Remove the floor line. Keep the 8Gi API server limit, with no `GOMEMLIMIT`
entry. The checkout has `talos_neo.disk_gb: 384`, the live Talos layout, the
`cluster.apiServer` block from `main`, the `build-stack` declaration and every
resource that is live from an unmerged branch.
[It leaves out the containerd settings](#containerd-settings-leave-them-out).
[It leaves out the CPU weight keys](#cpu-weight-keys-leave-them-out).

```sh
yuba status
yuba plan --target '"module.home.talos_machine_configuration_apply.this[""talos_neo""]"' core
yuba apply --target '"module.home.talos_machine_configuration_apply.this[""talos_neo""]"' core
```

Expected plan: only the kubelet configuration of `talos-neo` changes.

**Stop** if that plan shows a disk change, a VM memory change, an API server
change, a containerd or CRI file change, a change to another Talos node, a
gateway VM or GitLab VM change, a `build-stack` delete or a change to any other
resource. Do not set `disk_gb` back to 256.

## After the sequence

so/aether!957 and so/aether!873 roll out later, as separate owner work. Neither
one depends on the other.

For so/aether!957, follow the handover in its description, from a checkout with
the live Talos layout. By then that checkout also has the 384 GB disk, the 8Gi
limit and the floor. Do not run it before step 1. Its plan then also has the disk
change, which its own stop rules reject. After step 1, the plan for that VM can
change only `cpu.units` and `reboot_after_update`.

For so/aether!873, follow the steps in its
description: one node at a time, `talos-niobe` first, from a checkout with the
live Talos layout. By then that checkout also has the 384 GB disk, the 8Gi limit
and the floor.

## The failed automatic apply after so/aether!523

Pipeline 32761, job `yuba-apply` 123512, exited with code 1 at 17:25Z on 26
December. `core` was `skipped_local`. The `identity` plan was +0 ~1 -2:

- update `vault_cert_auth_backend_role.aether_machine`
- delete `vault_cert_auth_backend_role.aether_machine_host["build-stack"]`
- delete `vault_policy.aether_machine_host["build-stack"]`

Patch mode blocked both deletes. **This note does not approve the update or
either delete.** Never pass `--allow`.

The deletes target the login of the build machine. so/aether!381 declares:

- VM 1048 (`build_stack` in `config/vm.yml`).
- `nix/hosts/build-stack` and `tofu/home/build_stack.tf`.
- The `build-stack` key in `local.openbao_machine_hosts`.
- `build-stack.home.shdr.ch` in `allowed_common_names` of
  `vault_cert_auth_backend_role.aether_machine` (12 names).

A comment in `tofu/identity/openbao_machine_auth.tf` says that the per-host
policy covers `kv/data/aether/hosts/build-stack/*`. This includes `runner-mr`
and `runner-protected`, which hold GitLab runner tokens. A delete of the role
removes that access.

**Inference:** the blocked role update removes `build-stack.home.shdr.ch`. The
job log does not print the name difference. The OpenBao audit at 17:25:28Z shows
12 hashed `allowed_common_names` on `auth/cert/certs/aether-machine`. `main`
before so/aether!381 listed 11. so/aether!381 lists those 11 plus
`build-stack.home.shdr.ch`.

### Repair

`main` had none of the `build-stack` entries. The owner merged so/aether!381 on
26 December at `68e5c07c0bf78df64db9cd0d7568be19e8b1c0fa`.

After that merge, the `identity` stack planned no changes:

| Pipeline | Job | Time | `base_sha` | Outcome | Status |
| --- | --- | --- | --- | --- | --- |
| 32830 | 123830 | 2026-12-26T19:06Z | `68e5c07c` | `noop` | SUCCEEDED |
| 33324 | 126043 | 2026-12-27T08:31Z | `d1f3b420` | `noop` | SUCCEEDED |

The blocked role update and the two `build-stack` deletes no longer appear.

**Stop** if an `identity` plan ever shows a change to any of these. Do not
approve it.

- `vault_cert_auth_backend_role.aether_machine`
- `vault_cert_auth_backend_role.aether_machine_host["build-stack"]`
- `vault_policy.aether_machine_host["build-stack"]`

## Measurements

These are dated values from the planning step of this work. They are not current
values.

### Requests at 2026-12-26T16:13Z

Source: the `talos-neo` Node and its Pods. A pod request is the larger of the
container request sum and the largest init-container request, plus pod overhead.

| Item | Value |
| --- | --- |
| Node capacity | 78.49 GiB |
| Node allocatable (81,690,160 KiB) | 77.91 GiB |
| Room with the floor (allocatable + 100 MiB - 14 GiB) | 64.00 GiB |
| 84 unfinished pods | 55.50 GiB |
| of which agent sandbox pods (`sandbox-*`, `personal-tasks`) | 7.23 GiB |
| of which other long-lived pods | 48.27 GiB |
| Missing part of the 15 GiB `llama-swap` request (8 GiB then) | 7.00 GiB |
| Total to fit | 62.50 GiB |
| Spare | 1.50 GiB |

One new 3.12 GiB sandbox pod would exceed the room.

### Kubelet available memory, 25 December 12:00Z to 26 December 16:30Z

The signal is ClickStack Metrics `k8s.node.memory.available` (metric source
`6ace265d84561a167d154333`, 1-minute samples,
`ResourceAttributes['k8s.node.name'] = 'talos-neo'`). It is node capacity minus
root working set. It is not kernel MemAvailable.

- Lowest value: 21,864,681,472 bytes (20.36 GiB), between 03:00Z and 04:00Z on
  26 December.
- Minutes below 14 GiB: zero.
- Lowest hourly minima in GiB: 20.36, 20.78, 25.02, 25.34, 25.86, 26.87, 27.83,
  28.52 and 28.60.
- Peak working set: 58.13 GiB. A 14 GiB floor starts evictions at 64.49 GiB.
  The margin was 6.36 GiB.

Kernel `node_memory_MemAvailable_bytes` reached 13.41 GiB. The `capacity.yml`
alert "talos-neo has less than 16 GiB MemAvailable" can fire more often.

## Limits

- The floor does not fix a stall that starts with much memory free.
- The API server limit does not stop the stall. Talos can still select other
  pods without a limit.
- Nobody tested the floor on `talos-neo`.
- This note does not apply the disk. It does not replace so/aether!289.
