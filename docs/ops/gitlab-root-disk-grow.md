# Grow the GitLab root disk to 768 GiB: owner handover

This note hands over one owner task. It changes no infrastructure by itself.

## A. Before you start

- A merge does not grow the disk. Only the owner applies the `core` stack.
- Run every command from a clean, current checkout of `main` on the machine that can run the local `core` stack.
- Do not apply `core` without a target. Other `talos-neo` (GPU node) changes wait on `main` (`docs/ops/talos-neo-eviction-floor.md`).
- Run commands inside `nix develop` as described in `AGENTS.md`.

## B. Clear the old `core` lease

A successful `yuba plan` does not prove that `yuba` permits the apply. A plan skips the lease guard and the unmerged-commit guard. An apply runs both guards.

Run `yuba status --why`. Read the lease holder, the last applied commit, and the last mainline commit of `core`.

Known state on 31 December 2026:

- The lease belongs to worktree `chore/bump-gateway-ram`.
- Its run is `r_0d0595431ea1ea7cbd521856`.
- Its snapshot is `c34b9c74014d0efbcd4b699604062d42fa6fd226`.
- It expired on 30 December 2026.
- It changed only the memory of the home gateway VM, from 4096 to 8192 MiB.
- That work is already on `main` as commit `850ca0a1990f1ba2361b68d7866247038cdb4d6d`.

The lease does not clear itself. `yuba` clears it only when all `core` input files on `main` equal the snapshot. Later merges changed other files under `tofu/` (including `tofu/home/talos_cluster.tf`), so they no longer match. Another merge of the RAM work does not help.

Follow the case that matches your `yuba status --why` output:

### Case 1: no lease

Continue to section C.

### Case 2: the lease has snapshot `c34b9c74014d0efbcd4b699604062d42fa6fd226`

1. Run `yuba resume core` to fetch the snapshot.
2. Run `git diff c34b9c74014d0efbcd4b699604062d42fa6fd226 origin/main -- config/vm.yml`.
3. Confirm there is no change to `home_gateway_stack`. The only expected difference is the GitLab disk size (`disk_gb` from `512` to `768`).
4. Run `yuba wip drop core`.

This step is safe. The RAM work is already on `main`. The command changes no infrastructure. It clears the lease record and deletes the hidden snapshot reference.

### Case 3: another lease

Do not drop it yet. Run `yuba resume core` and compare the snapshot with `origin/main`. If a run is active, wait for it.

- If the work is still wanted, merge it to `main` first and update the checkout. Run `yuba status --why` again. If the lease is still there, confirm that the work is on `main`, then run `yuba wip drop core`.
- If the work is not wanted, the owner can run `yuba wip drop core`. The live resource keeps the unmerged value. A later full apply from `main` can revert it.

### Second guard: unmerged commit

`yuba` also refuses when the last applied commit differs from the last mainline commit, is not in the checkout, and was applied from another worktree. Its message contains `live state is at unmerged commit`. A lease drop does not clear this guard.

On 31 December 2026, this guard does not block. Both commits are `b03b7b0a82d0d2036427194be3644ace765f1792`, and that commit is in `main`.

- If this guard refuses and the work is wanted, merge that commit to `main` with its commit ID kept. Update the checkout and try again.
- If the work is not wanted, the owner must make an explicit decision. The option is `--take` on this one targeted apply. `--take` skips the lease guard, this guard, and the check for unfinished upstream work. The target still limits the change to the GitLab VM. A targeted apply does not update the last applied commit, so this guard can refuse the next apply too.

`--take` is an owner decision for this case only. The known state does not need it.

### Any other refusal

Do not add a flag. Record the exact message. If the message says that the checkout does not contain the last mainline commit, update the checkout from `main` and try again.

## C. Plan and apply

1. Run the targeted plan:

```bash
yuba plan core --target module.home.proxmox_virtual_environment_vm.gitlab
```

2. Continue only if the plan shows exactly one in-place update: the GitLab VM disk size from `512` to `768`. Stop on a replacement, a deletion, any other resource change, or any other attribute change.

3. Run the targeted apply:

```bash
yuba apply core --target module.home.proxmox_virtual_environment_vm.gitlab
```

4. Read the plan that the apply shows against the same rule before you confirm. Do not use `--yes` or `--fast`.

Notes:

- A VM reboot is possible. This is not confirmed for provider version `0.125.2`.
- A disk cannot shrink after it grows.
- A targeted apply leaves `core` marked as targeted.

## D. Check the result

1. After the apply, check the size of `/` in the guest:

```bash
df -h /
```

2. If `/` did not grow, run `lsblk` to identify the disk and the root partition number. Then run:

```bash
sudo growpart <disk> <partition-number>
sudo btrfs filesystem resize max /
```

Expected result: `/` is about 768 GiB, and the low-disk alert for host `gitlab` clears.

A separate change holds the registry cleanup passes that can delete images in use, and it also needs an owner step (see section `Container registry cleanup` in `ansible/playbooks/gitlab/README.md`). The disk apply does not wait for it.
