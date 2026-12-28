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

### Preview-only stacks

[`yuba.preview.yml`](../yuba.preview.yml) declares one `nixos` stack for each other NixOS host that accepts SSH, and the `router` stack (`vyos`). All have `apply_enabled: false`, so `task configure:<host>` and the existing playbooks still deploy those targets. The `monitoring-stack`, `clickhouse`, and `notifications-stack` stacks are in [`yuba.yml`](../yuba.yml) with `apply_enabled: true` and deploy through `yuba-apply`. `.manual-deploy-yuba-changes` + `.manual-deploy-non-yuba-changes` (`.gitlab/ci/deploy.yml`) and `[repo].manual_deploy_paths` (`.cicada/workflow.toml`) are derived from local/preview Yuba watches plus [`config/deploy-obligations.yml`](../config/deploy-obligations.yml); `deploy-obligations-report` prints the actual unsatisfied manual targets for each MR/push that touches them. `owner-approval` gates `router/**/*`, `ansible/playbooks/home_router/**/*`, and `secrets/**/*`: existing `ansible/playbooks/home_router/**` playbooks (such as `task configure:vyos-exporter`) remain deployable after `owner-approval`, whereas the `router/**` Yuba cutover is blocked until the owner approves the cutover and repeats the exporter rollback drill. `morpheus` has no stack: it accepts no SSH and upgrades itself.

They live in `yuba.preview.yml` rather than `yuba.yml` because pinned Yuba `8256654` selects stacks without ledger entries and skips `apply_enabled: false` only during `apply`, not during `plan`. Declaring them in `yuba.yml` breaks `yuba plan --changed` for unrelated OpenTofu stacks (it attempts to build all 16 NixOS closures and fails immediately on `clickhouse` and `router`, which have no pinned SSH `host_key`).

- **Order:** `monitoring-stack` before `clickhouse`, and `adguard` before `adguard-secondary`. A change to a migration selects both `monitoring-stack` and `clickhouse`. `management-stack` runs Yuba itself, so it has `run: local` like `core`.
- **Inventory limitation:** Yuba `8256654` (`internal/config/config.go`) supports only literal addresses and `${ENV_VAR}` expansion, and `vyos.Validate()` rejects unset placeholders. Addresses in `yuba.preview.yml` therefore repeat `config/vm.yml`, and [`scripts/check-yuba-ci.bb`](../scripts/check-yuba-ci.bb) fails when they differ.
- **Yuba version:** Yuba refuses a config with fields it does not know. Merge the `flake.lock` update and deploy it to `management-stack` before you merge a `yuba.yml` that needs it. The `yuba-config-loads` job checks the pin against both `yuba.yml` and `yuba.preview.yml`, not the runner.
- **Before you enable one:** record its `host_key` over a trusted path, declare an external `probe`, and pass a real apply with its probes. In the same change, move the stack into `yuba.yml`, update `verified` in [`scripts/check-yuba-ci.bb`](../scripts/check-yuba-ci.bb) and update the manual gate.
- **Router:** repeat the exporter rollback drill before the cutover. The rehearsal has no record of how the one armed for 2026-12-24 17:23:06 UTC ended.

`yuba select <files>` shows which active stacks a change selects, without credentials. For preview-only stacks, run `YUBA_CONFIG=yuba.preview.yml yuba select <files>`.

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
yuba runs history
yuba runs history <invocation-id>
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

## Recovering an interrupted run

Use `yuba status` and `yuba runs history` to identify each affected stack. The invocation ID is also the trace ID. Check an unknown SSH result with `yuba --profile remote runs show <run-id>` and `yuba runs list <stack>`. A pending audit receipt is retried by the next guarded run. An unresolved apply intent blocks mutation and requires inspection of the runner, lease and state before explicitly authorized ledger repair. Never clear a state lock automatically.

Review `yuba plan --changed` from the intended checkout. Approved retries always create fresh plans. The CI wrapper still skips local-only stacks. Yuba checks downstream output changes again after upstream execution. A full, refreshed, clean mainline no-op with verifiable inputs can retire a targeted marker. Explicit reconcile still uses its existing gates. Workload health remains with the owning service.

## Investigating Yuba runs

Run these from the Aether checkout. The first command summarizes the last week. Replace the example ID in the second command with a nonempty `latest_trace` from the summary.

```bash
nix develop --command bb scripts/yuba-history.bb 168
nix develop --command bb scripts/yuba-history.bb 0123456789abcdef0123456789abcdef
```

The summary reads ClickHouse through the read-only Grafana helper. It defaults to 24 hours, accepts 1–720 hours and returns at most 500 groups. A trace lookup returns up to 500 log records over 119 days. Compare like events across the same stack and runner. Use `yuba.stack` for no-op rates, failures and deferrals, `yuba.selection` for repeated selection reasons, and individual phase events for latency. Invocation times include stacks and stack times include phases. Adding those rows double-counts time. A remote phase measures client wait time, including transport.

Each invocation of plan, apply or reconcile that reaches the orchestrator gets a trace. Stack and phase records carry the Yuba run ID once assigned. Join with `yuba runs list <stack>` for ledger evidence and `ci.job` for GitLab logs. WIP drop/renew, ledger repair and remote approval/cancellation emit separate audit events after configuration loads. The CI wrapper records the final phase and original exit code even when bootstrap fails before Yuba starts. Only exit 2 from the apply step is treated as a deferral. A deferred job can include successfully applied stacks.

The Nix shell, GitLab runner and SSH runner use the same Yuba revision pinned in `flake.lock`. The Babashka CI wrapper (`scripts/ci-yuba-apply.bb`) sources the existing Bash credential helper in a child process and can emit job summaries independently. Remote mutations require the updated management-stack package. Older runners can still serve plans. Each mutating invocation gets a summary under `_invocations/runs/` when the client finishes.

* OTLP/HTTP JSON goes to `https://otel.home.shdr.ch` with service name `yuba`. Logs and spans share IDs. The `yuba.version` attribute identifies the CLI build. Sum `yuba.events` deltas for counts and use quantiles of `yuba.duration` gauge samples for latency in seconds. IDs, actors and commits stay out of metric labels. Raw diagnostics, plan values, credential material and command lines are excluded.
* Completed events append to monthly JSONL files under `~/.aether-toolbox/yuba/` locally and `~/.local/state/yuba/` for the CI runner. The file name uses the month when the shell or CI job started. The files contain operational metadata including user and host names. Keep them private. They have no automatic expiry and are editable by the owner.
* Set `YUBA_OTLP_ENDPOINT` or `YUBA_AUDIT_FILE` to an empty string to disable that sink for the CLI. The three exports run concurrently at invocation completion with a three-second timeout and no replay. A crash can leave partial history. The S3 ledger remains authoritative for mutations. Recheck GitLab jobs and runner logs for missing telemetry.
