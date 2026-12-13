# yuba — Multiplayer IaC Workflow

Aether uses [yuba](https://github.com/shedrachokonofua/yuba) (pinned in [`flake.nix`](../flake.nix), configured in [`yuba.yml`](../yuba.yml)) as a thin multiplayer wrapper over OpenTofu so multiple machines, worktrees, AI agents, and CI can coordinate without clobbering each other's changes or storing standing credentials.

## Architecture

- **Ledger (Layer 0):** Reuses the existing `aether-bootstrap-tofu` S3 bucket and KMS key under `prefix: yuba/` with S3 conditional-write CAS locks (`If-None-Match` / `If-Match`) and monotonic fencing tokens. Bucket, KMS key ARN, and `management-stack` host IP are exported automatically by [`flake.nix`](../flake.nix)'s `devShell.shellHook` from `config/tofu-state.config` and `config/vm.yml` (never committed in `yuba.yml`), and `yuba` resolves S3 ledger credentials automatically via `credentials.aws` ([`scripts/yuba-cred`](../scripts/yuba-cred)).
- **Zero standing credentials:** [`scripts/yuba-cred`](../scripts/yuba-cred) reads short-lived tokens cached by `task login` in `~/.aether-toolbox/` (or CI environment variables when running in GitLab CI) and returns them via yuba's JSON credential-helper protocol.
- **Drift & ancestry safety:** Each stack records its last mainline commit SHA, per-resource provenance, active WIP lease (`refs/yuba/wip/runs/<stack>/<run-id>` for new snapshots, `refs/yuba/wip/<stack>` for older ones on GitLab, excluded from the public GitHub mirror), and S3 state object fingerprint (`state_key`) to flag out-of-band state changes.
- **Destructive-change gate:** `yuba apply` runs in Formae-inspired `patch` mode by default (blocks `delete` and un-allowlisted `replace`); `yuba reconcile` requires a clean `HEAD == origin/main` and explicit `--allow-delete` / `--allow-replace`.
- **Server-side remote runner:** [`nix/hosts/management-stack/default.nix`](../nix/hosts/management-stack/default.nix) enables `services.yuba-runner` on `management-stack` (dual-homed NixOS VM `1045` on `niobe`, local disk, outside Kubernetes/Ceph/VyOS). Clients authenticate as `yuba@<management-stack>` using their `step-ca` SSH user certificate (`admin` principal), hit `ForceCommand yuba runner ssh`, and execute each run inside an isolated `DynamicUser` `yuba-run@<id>.service` unit with `PrivateTmp` `noswap` tmpfs, `SO_PEERCRED` peer checks, and phase-split plan/apply credentials.

## Stacks

| Stack | Engine | Directory | State Key | Dependencies | Default Runner | Protected Resources |
| --- | --- | --- | --- | --- | --- | --- |
| `identity` | `tofu` | `tofu/identity` | `identity.tfstate` | — | `management-stack` | — |
| `core` | `tofu` | `tofu` | `terraform.tfstate` | `identity` | `local` (`run: local`) | `management_stack` VM & cloud-config |
| `k8s-platform` | `tofu` | `tofu/k8s-platform` | `k8s-platform.tfstate` | `identity`, `core` | `management-stack` | — |
| `k8s-apps` | `tofu` | `tofu/k8s-apps` | `k8s-apps.tfstate` | `identity`, `core`, `k8s-platform` | `management-stack` | — |
| `kestra-flows` | `tofu` | `tofu/home/kestra-flows` | `kestra-flows.tfstate` | `identity`, `k8s-platform` | `management-stack` | — |

## Day-to-Day Commands

Run directly inside `nix develop` after `task login`:

```bash
# Health check (S3 CAS, lockfiles, git remote, credential helpers)
yuba doctor

# Show stack status, WIP leases, and out-of-band drift
yuba status

# Plan (auto-detects stack from git diff, or pass stack name)
yuba plan kestra-flows
yuba plan --fast kestra-flows      # 2-phase targeted plan (falls back to full on schema mismatch)

# Apply (patch mode — safe by default; auto-WIP snapshot if tree is dirty/unpushed)
yuba apply kestra-flows

# Remote execution on management-stack (requires management-stack deployed via `task configure:management-stack`)
yuba --profile remote plan kestra-flows
yuba --profile remote apply kestra-flows

# Inspect run history and ledger
yuba runs list kestra-flows
yuba --profile remote runs show <run-id>

# Resume a WIP snapshot from another machine or worktree
yuba resume kestra-flows
```

## Deploying the Remote Runner

`management-stack` runs the server-side `services.yuba-runner` module from `yuba.nixosModules.runner`. Build and activate it via:

```bash
task configure:management-stack
```

## AI Agent Integration (Read-Only MCP)

`yuba mcp` exposes a strictly read-only MCP server over stdio (`yuba_status`, `yuba_provenance`, `yuba_check_branch`, `yuba_runs`). Setting `YUBA_ACTOR_KIND=agent` also hard-blocks mutating CLI commands (`apply`, `reconcile`).
