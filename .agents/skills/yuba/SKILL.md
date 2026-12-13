---
name: yuba
description: Run multiplayer OpenTofu plans, status/drift/WIP/ancestry checks, remote management-stack runs, and read-only provenance lookups in Aether using yuba. Use whenever editing, planning, applying, or checking any OpenTofu stack in Aether (identity, core, k8s-platform, k8s-apps, kestra-flows), coordinating across multiple machines or worktrees, or investigating who last changed a resource.
---

# yuba — Multiplayer IaC in Aether

Use `yuba` instead of raw `tofu` / `task tofu:plan` / `task tofu:apply` for every stack configured in [`yuba.yml`](../../../yuba.yml). `flake.nix` exports `YUBA_LEDGER_BUCKET`, `YUBA_LEDGER_KMS_KEY`, and `YUBA_RUNNER_MANAGEMENT_STACK_HOST` inside `nix develop`, and `yuba` resolves AWS/OpenBao/GCP/OCI credentials automatically through `scripts/yuba-cred`.

## Rules

1. **Run inside `nix develop`:** `nix develop --command yuba <args>` (non-login shell).
2. **Check state before editing or planning:** run `yuba status` (or call MCP tools `yuba_status` / `yuba_check_branch`). Never silently trample another worktree's WIP lease or ignore out-of-band drift.
3. **Plan-only by default for agents:** export `YUBA_ACTOR_KIND=agent` during autonomous work (hard-blocks `apply`/`reconcile` inside the binary). Only run `yuba apply` when the user explicitly asks you to apply.
4. **Never bypass gates without explicit user confirmation:**
   - Never pass `--take` (steals another worktree's WIP lease).
   - Never pass `--ack-revert` (acknowledges reverting mainline commits).
   - Never pass `--allow <addr>` (bypasses patch-mode delete/replace protection).
   - Never run `yuba reconcile` (allows structural deletes/replaces) or `yuba ledger repair`.
5. **Respect bootstrap boundaries:** `core` is pinned `run: local` (protects `management-stack` from modifying itself). The other 4 stacks (`identity`, `k8s-platform`, `k8s-apps`, `kestra-flows`) default to `runner: management-stack` (`192.168.2.241`) over `step-ca` SSH CA with zero standing credentials (`--local` is break-glass only).

## Core Commands

```bash
# Health check: config, S3 CAS (zero DeleteObject), lockfiles
nix develop --command yuba doctor

# Stack overview: mainline SHA, applied SHA, active lease, WIP/drift status
nix develop --command yuba status

# Plan (auto-detects stack from git diff, or pass stack name explicitly)
nix develop --command env YUBA_ACTOR_KIND=agent yuba plan kestra-flows
nix develop --command env YUBA_ACTOR_KIND=agent yuba plan --fast kestra-flows

# Local break-glass override (when management-stack is unreachable)
nix develop --command yuba plan --local kestra-flows

# Apply in safe patch mode (only when explicitly requested by the user)
nix develop --command yuba apply kestra-flows

# Inspect run history & remote run details
nix develop --command yuba runs list kestra-flows
nix develop --command yuba --profile remote runs show <run-id>
```

## Handling Collisions, Drift, and Failures

- **Active WIP lease held by another machine/worktree:** report the holder (`host/worktree`), age, and snapshot ref (`refs/yuba/wip/runs/<stack>/<run-id>` for new snapshots, `refs/yuba/wip/<stack>` for older ones) to the user. Suggest `yuba resume <stack>` to pull their WIP snapshot, or wait for them to land it. Do **not** pass `--take`.
- **Blocked by ancestry (`HEAD does not contain last mainline commit`):** run `git fetch origin && git pull --rebase` (never `--ack-revert` unless the user intentionally wants a rollback).
- **Out-of-band drift (`state moved outside yuba`):** run `yuba plan <stack>` to inspect the exact diff and report it to the user before running `yuba ledger repair <stack>`.
- **S3/DynamoDB lock contention:** wait and retry every 30s; never run `tofu force-unlock` on your own.
- **Expired credentials:** check `nix develop --command task login:status`. Do not guess around auth failures; tell the user to run `task login` (or `task login:aws-renew` / `task login:oci-renew` if only AWS/OCI expired).

## Read-Only MCP Server

[`.mcp.json`](../../../.mcp.json) registers the read-only `yuba` MCP server (`nix develop --command yuba mcp`), exposing:
- `yuba_status` — all stacks, mainline/applied SHAs, active leases, WIP leases, drift.
- `yuba_check_branch` — check whether applying `head_sha` on a stack would revert mainline work or collide with a WIP lease.
- `yuba_provenance` — look up who last mutated a specific resource address.
- `yuba_runs` — list recent immutable redacted run records for a stack.
