# talos-neo eviction floor and API server limit: owner handover

This note hands over one owner task. It does not apply anything. Only the owner
applies `core`. No agent runs `yuba apply`. A merge to `main` does not apply
`core`.

The goal is that Talos (the node operating system) does not kill important pods
when node memory stalls. The API server memory limit takes `kube-apiserver` off
the list of pods that Talos can select. The eviction floor lets kubelet (the
node agent) evict a pod on `talos-neo` (the GPU node) before memory runs out.

Three changes are on `main` and wait for `core`: a 384 GB system disk, a 10 GiB
API server limit and a 14 GiB eviction floor. Do not apply `main` as written.
Use this order:

1. [Disk apply](#1-disk-apply): 256 to 384 GB.
2. [Controlled restart](#2-controlled-restart).
3. [API server limit apply](#3-api-server-limit-apply), one node at a time.
4. [Floor apply](#4-floor-apply).

None of the four steps is done (see [Ledger](#ledger)).

| Step | `disk_gb: 384` | API server limit | Floor line |
| --- | --- | --- | --- |
| 1. Disk | yes | **removed** | **removed** |
| 3. Limit | yes | yes | **removed** |
| 4. Floor | yes | yes | yes |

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
`cluster.apiServer.resources.limits.memory: 10Gi` for every control-plane node:
`talos-trinity`, `talos-neo` and `talos-oracle`. The requests stay 3Gi and
200m CPU. `GOMEMLIMIT` stays 7 GiB. There is no CPU limit. If one API server
exceeds 10 GiB, the Linux kernel kills it.

Sizing evidence: ClickStack `otel.otel_metrics_gauge`, container
`kube-apiserver`, metrics `container_memory_working_set_bytes` (working set) and
`container_memory_rss` (RSS). The read covers 28 November to 28 December 2026,
22:00Z. It uses the last sample of each 15-second bucket and no long-window
rollup.

| Node | Working-set peak | RSS peak | History |
| --- | --- | --- | --- |
| `talos-neo` | 7.05 GiB (19 Dec 03:26Z) | 6.97 GiB (20 Dec 01:29Z) | 30 days |
| `talos-trinity` | 6.79 GiB (18 Dec 21:56Z) | 6.75 GiB (19 Dec 21:48Z) | 30 days |
| `talos-oracle` | 4.50 GiB (28 Dec 19:34Z) | 4.48 GiB (28 Dec 19:34Z) | 25 Dec 05:00Z to 28 Dec, about 3.7 days |
| `talos-niobe` (now a worker, earlier control plane) | 6.69 GiB (19 Dec 11:49Z) | 6.64 GiB (19 Dec 12:08Z) | ends 25 Dec 06:00Z |

The highest peak is 2.95 GiB below the limit.

`talos-oracle` has less than 7 days of history. **Before step 3, read its
working-set and RSS peaks again.** **Stop** if a peak is 9 GiB or more.

### Ledger

Live state, read on 28 December 2026 at 21:39Z:

| Item | Value |
| --- | --- |
| `talos-neo` ephemeral storage capacity | 266,048,592 KiB (about 254 GiB) |
| `talos-neo` memory capacity | 82,316,848 KiB |
| `talos-neo` memory allocatable | 81,690,160 KiB |
| Last applied `core` commit (`yuba status`) | `b03b7b0a82d0d2036427194be3644ace765f1792` |
| Targeted debt | true |
| Active `core` lease | none |
| Out-of-band drift | none |

**The 384 GB disk is not live.** Storage capacity is still about 254 GiB.

**The 14Gi floor is not live.** Capacity minus allocatable is 612 MiB.

`yuba status` also lists unfinished work from worktree `feat/wsa-build-vm`. It
touches `module.home.proxmox_virtual_environment_vm.build_stack`. Its lease
expired on 27 December at 10:24Z.

Before each apply, run `yuba status`. Do not overwrite the WIP lease of another
worktree (`AGENTS.md`, rule 1). `yuba apply` refuses while another holder has a
WIP lease, also an expired one. The holder of that lease must merge or drop it.
Do not pass `--take` or `--allow`.

Yuba identifies a lease holder by host and branch name. Run all steps on one
host and one local branch, and change its content between steps.

## What every checkout needs

`core` is `run: local` in `yuba.yml`. `scripts/ci-yuba-apply.bb` passes
`--skip-local`, so the `yuba-apply` job on `main` never applies `core`.

The checkout for each step must have all of these:

- `talos_neo.disk_gb: 384`.
- The live Talos layout.
- The `build-stack` declaration from so/aether!381.
- A declaration for every resource that is live from an unmerged branch.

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

## 1. Disk apply

1. Start from `main` and add the live Talos layout.
2. Remove the `talos_neo` floor line from `config/vm.yml`: the key
   `kubelet_eviction_memory_available` and its three comment lines.
3. Remove the API server limit from `tofu/home/talos_cluster.tf`: the line
   `limits = { memory = "10Gi" }`.
4. Do not commit these removals to `main`.
5. Follow the apply steps in the so/aether!289 description. Its commands name
   `talos-niobe` as a control-plane node. `talos-niobe` is now a worker, and
   `talos-oracle` is a control-plane node. Adjust those commands before you run
   them.

Continue only if the only `talos-neo` VM change is disk size from 256 to 384.

**Stop** if the plan shows any of these:

- A replacement of the VM.
- A change to any other `talos-neo` attribute.
- A `talos-neo` kubelet configuration change.
- An API server memory limit on any node.

The so/aether!289 stop rule covers only `talos-neo` VM changes. It does not
cover the kubelet configuration.

`yuba apply core` applies every pending change in the plan. Review the whole
plan.

Checks (a) and (b) in step 4 are not necessary before this apply.

A plan from unchanged `main` breaks these stop rules. It has the floor and the
limit, and its `talos_neo.memory` is 98304 against 80 GiB live.

## 2. Controlled restart

Do the controlled restart in so/aether!289. The filesystem grows only after this
restart. Continue when the node is Ready and shows the larger filesystem.

## 3. API server limit apply

The checkout is the step 1 checkout plus the limit line. It still has no floor
line. It has everything in [What every checkout needs](#what-every-checkout-needs).
The limit goes before the floor, because the floor has two capacity checks that
can make it wait.

`talos_machine_configuration_apply.this` depends on
`proxmox_virtual_environment_vm.talos`. A one-node target therefore also selects
the Talos VMs. A wrong checkout shows VM changes. With the correct checkout, the
plan has no VM change.

Run these commands in `nix develop`, for one node. The double quotes are
necessary, because Yuba reads `--target` as a comma-separated list.

```sh
yuba status
yuba plan --target '"module.home.talos_machine_configuration_apply.this[""talos_oracle""]"' core
yuba apply --target '"module.home.talos_machine_configuration_apply.this[""talos_oracle""]"' core
```

Expected plan: only the API server memory limit in the Talos machine
configuration of the selected control-plane node.

**Stop** if the plan shows any of these:

- A reboot.
- Any VM or disk change.
- A role change.
- A kubelet configuration change.
- A change to a node that you did not select.
- A `build-stack` delete.
- Any other difference in the machine configuration.

After the apply, wait until the API server of that node is Ready. Its pod must
show the limit `10Gi`:

```sh
kubectl -n kube-system get pod kube-apiserver-talos-oracle
kubectl -n kube-system get pod kube-apiserver-talos-oracle \
  -o jsonpath='{.spec.containers[0].resources.limits.memory}'
```

Then do the same for `talos_trinity`, and then for `talos_neo`. Do not start the
next node before the previous API server is Ready.

## 4. Floor apply

Do this only after steps 1 to 3. The checkout has the floor line and the API
server limit. It also has everything in
[What every checkout needs](#what-every-checkout-needs).

### Checks before the apply

Both checks must pass. If one fails, wait. Do not apply the floor.

- **(a) Requests fit.** Take all live unfinished pod requests on `talos-neo`.
  Add any missing part of the 15 GiB `llama-swap` request. The total must fit in
  the current room: allocatable + 100 MiB - 14 GiB.
- **(b) Memory is free.** The last `k8s.node.memory.available` sample for
  `talos-neo` is at least 18 GiB, which is 4 GiB above the floor.

### Plan stop rule

The `core` plan must show only the kubelet configuration change for
`talos-neo`. The limit is already live on all control-plane nodes, so it must
not appear.

**Stop** if the plan shows any of these:

- An API server change.
- A VM memory change.
- Any `talos-neo` disk change, including 256 to 384 or 384 to 256.
- A change to another Talos node.
- Any `build-stack` delete.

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

Remove the floor line. Keep the API server limit. Apply `core` again from a
checkout with `talos_neo.disk_gb: 384`, the live Talos layout, the API server
limit, the `build-stack` declaration and every resource that is live from an
unmerged branch.

**Stop** if that plan shows a disk change, a VM memory change, an API server
change, a change to another Talos node or a `build-stack` delete. Do not set
`disk_gb` back to 256.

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
