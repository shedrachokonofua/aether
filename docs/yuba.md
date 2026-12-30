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

## NixOS Activation Decisions

### Mechanism: Yuba NixOS engine on `management-stack`

Aether uses the existing Yuba NixOS engine (`internal/engine/nixos.go`, `internal/engine/nixos_apply.go`) run by the `yuba-apply` CI job on `management-stack` (`scripts/ci-yuba-apply.bb`). That engine already dry-activates, test-activates with a rollback watchdog timer, runs the external health probe, promotes the boot profile, and writes run receipts to the S3 ledger.

- **`comin` was rejected** because it introduces a second deploy controller with no shared S3 ledger, lock, or fencing with `yuba-apply`.
- **A second CI activation job was rejected** because it creates a second deploy path for the same hosts instead of extending `yuba-apply`.
- **`notifications-stack` is already live on `yuba-apply`** (`yuba.yml`, `apply_enabled: true`). Do not run `task configure:notifications-stack` after a merge.

### Sanoid snapshot policy (`sanoid.conf`)

Keep `sanoid.conf` managed by Ansible on `smith`. Do not move it into NixOS on `network-file-server`.

- `nix/hosts/network-file-server/default.nix` defines a privileged LXC container on `smith` that only bind-mounts `hdd/data` (lines 3–4). The ZFS pools belong to `smith`.
- `ansible/playbooks/network_file_server/configure_zfs.yml` runs on `hosts: smith` (lines 2–3) and templates `ansible/playbooks/backup_stack/sanoid.conf.j2` to `/etc/sanoid/sanoid.conf` under `tags: [sanoid]` (lines 137–144).
- To deploy `sanoid.conf.j2`, run `ansible-playbook ansible/playbooks/network_file_server/configure_zfs.yml --tags sanoid`.
- `config/deploy-obligations.yml` records that action under `backup-stack-ansible`.

## Promoting `ids-stack` and `home-gateway-stack`

Both stacks currently stay in [`yuba.preview.yml`](../yuba.preview.yml) with `apply_enabled: false`. All commands and flags below match pinned Yuba `8256654fa844a6b9539751862e3ebd67672dcdc7` (see `flake.lock`).

### Preconditions and SSH trust state

| Host | Probe target & firewall rule | CI principal `gitlab-ci/so/aether/main` | Extra step before enablement |
| --- | --- | --- | --- |
| `ids-stack` | `http://10.0.2.7:9917/metrics` over VLAN 2 L2. `nix/hosts/ids-stack/suricata.nix` allows TCP `9917` from `10.0.2.15` (`management-stack` `eth1`). | Present in `aether.base.additionalPrincipals` (`nix/hosts/ids-stack/default.nix:56`). | None. Activation waits until Suricata is ready (see below). |
| `home-gateway-stack` | `https://otel.home.shdr.ch/loki/api/v1/labels` (`--resolve` to `10.0.2.2:443`) over VLAN 2 L2. `nix/hosts/home-gateway-stack/default.nix:502` opens TCP `443`. | **Missing** from `nix/hosts/home-gateway-stack/default.nix`. | Add the principal in a separate change, get owner approval, and run one last manual `task configure:home-gateway-stack`. |

**Probe time limit (45 seconds) and Suricata startup gate:**

- Yuba runs each external probe once after activation and cancels it after 45 seconds (`context.WithTimeout(ctx, 45*time.Second)` in `internal/engine/nixos_apply.go:193`, `WaitDelay = 5*time.Second`).
- Both preview probes bound their own wait and last 3-second request to 40 seconds or less (`deadline=$((SECONDS + 36))`, `--connect-timeout 2 --max-time 3`).
- A failed probe rolls the host back automatically (`internal/engine/nixos_apply.go:176-178`). If Suricata takes longer than the probe wait to answer its command socket, Yuba rolls back a healthy system.
- Metrics show that this can happen: after the telemetry gap at `2026-12-27 19:43 UTC`, `suricata_up` was still `0` about 65 seconds after engine start. After the gap at `2026-12-25 01:21 UTC`, it reached `1` at 38 seconds.
- `ids-stack` needs no separate start-time measurement. `suricata.service` finishes its start job only after Suricata is ready, so the probe runs against a ready engine.
- The first owner-approved Yuba apply after enablement activates this unit change. It needs no separate `task configure:ids-stack`. The merge alone does not change the live host.

**Suricata start gate (`nix/hosts/ids-stack/suricata.nix`):**

- `ExecStartPost` polls the command socket with `ruleset-stats` for up to 120 seconds. A socket file or an open connection is not enough. Only a reply counts.
- `suricata.service` runs the rule test through its engine start and this readiness step. There is no separate `suricata -T`, so the rules load once.
- The start job fails when the engine exits, no reply arrives in time, the reply is unusable, `rules_failed` is above 0, `rules_loaded` is 0, or the engine logged a `threshold-config` error. The journal line starts with `suricata readiness:`.
- A rule or threshold failure also removes the filter stamp, so the next `suricata-rules-sync` run fetches the rules again.
- `TimeoutStartSec` is 150 seconds. systemd applies it to each start step, so the script reports its own 120-second limit first.
- A filter change (`disableConf`, `dropConf`, `modifyConf`, `localRules`) restarts both `suricata-rules-sync` and `suricata` in the switch. The script restarts nothing itself.
- The daily `suricata-update` still neither tests the rules nor restarts Suricata. The next Suricata start checks them.
- `Restart=on-failure` stays. After a failed start, systemd keeps retrying until the rules or the configuration are fixed or rolled back.

**Recorded readiness runs:**

Each run executed the generated readiness script in a development sandbox. Store paths, socket and stamp pointed to local copies, and a stub replaced `journalctl`. The engine was Suricata 8.0.7 with the generated settings and small rule sets. The host package is 8.0.8, which the sandbox could not download.

| Case | Target | Exit code | Duration (seconds) |
| --- | --- | --- | --- |
| Late answer | Real engine, suspended for the first 20 seconds | 0 | 25 |
| No answer | A listener that accepts no request | 1 | 121 |
| Stale socket file | A socket file without a listener | 1 | 120 |
| Good rules | Real engine with the generated `threshold.conf` | 0 | 6 |
| Bad rule line | Real engine replies `rules_failed: 1` | 1 | 4 |
| Missing rule file | Real engine replies `rules_loaded: 0` | 1 | 4 |
| Bad threshold line | Real engine starts and logs `E: threshold-config:` | 1 | 5 |
| Engine exit | Invalid configuration file | 1 | 3 |

Without this gate, the real engine started and answered with the bad rule line, the missing rule file and the bad threshold line. `suricata -T` rejected all three.

**Activation budgets:**

Yuba stops `switch-to-configuration` after 180 seconds, both for the new system (`internal/engine/nixos_watchdog.sh:217`) and for a rollback (line 113). This limit is tighter than the 240-second SSH call limit. The steps come from the generated units. All times are estimates, not measurements on the host.

| Step in `switch-to-configuration test` | Unit change (seconds) | Rule-filter change (seconds) |
| --- | --- | --- |
| Stop the old engine | 3 | 3 |
| Rule download: `suricata-update.service` (wanted by `multi-user.target`) | 19 | 19 |
| Rule download: `suricata-rules-sync`, only if the first one left the stamp stale | not run | 19 |
| Engine start, rule test and result check: `suricata.service` | 95 | 95 |
| **Activation total (limit 180)** | **117** | **136** |
| Yuba verify | 5 | 5 |
| External probe (full limit) | 45 | 45 |
| Confirm | 10 | 10 |
| **Rollback window total (limit 300)** | **177** | **196** |

A unit change also takes the second download if `suricata-rules-sync` was inactive and the stamp is stale. Its totals then equal the rule-filter column.

On the first apply, a rollback returns to the old units. Those run their own `suricata -T` before the engine start: 3 + 95 = 98 seconds, or 117 with a download. Both are estimates below the 180-second rollback limit.

**Recorded probe runs:**

In each command, `$IDS_PROBE` and `$GATEWAY_PROBE` are the third argv item of the `ids-stack` and `home-gateway-stack` probe in [`yuba.preview.yml`](../yuba.preview.yml). A YAML parser read them. Only the arguments after `_` differ from the file.

| Case | Command with target arguments | What the target served | Exit code | Duration (seconds) |
| --- | --- | --- | --- | --- |
| `ids-bad` | `bash -c "$IDS_PROBE" _ http://127.0.0.1:20011/metrics` | The real `suricata-exporter.py` with a `--socket` path that does not exist: HTTP 200, the line `# HELP suricata_up 1 when the command socket answered this scrape.` and the line `suricata_up 0`. | 1 | 35.31 |
| `ids-good` | `bash -c "$IDS_PROBE" _ http://127.0.0.1:20012/metrics` | The exporter's `render({})` output from `python3 -m http.server`, with the line `suricata_up 1`. | 0 | 0.18 |
| `ids-0-to-1` | `bash -c "$IDS_PROBE" _ http://127.0.0.1:20013/metrics` | `render(None)` output (`suricata_up 0`), replaced with `render({})` output (`suricata_up 1`) 10.14 seconds after the probe started. | 0 | 11.39 |
| `gateway-good` | `bash -c "$GATEWAY_PROBE" _ 10.0.2.2 443` | The real gateway (Caddy), not a local copy: HTTP 200 with `{"status":"success","data":[]}`. | 0 | 0.22 |
| `gateway-bad` | `bash -c "$GATEWAY_PROBE" _ 127.0.0.1 20019` | Nothing listens on the port: connection refused. | 1 | 35.43 |

- Run date: 2026-12-28 (UTC).
- SHA-256 of `$IDS_PROBE`: `e97c70edf0e8ab4e7600a532baf1ce7bef3685fd47f520060c026e54b7295cd7`
- SHA-256 of `$GATEWAY_PROBE`: `51028f81c43719dd03b78a95a16e42f6a9f22d8b0b9156e03459d2d029d417d8`
- These are local runs from a development sandbox with the Nix dev shell tools. They are not live activations. `gateway-good` sent read-only GET requests to the real gateway.

### Promotion steps

1. **Read the host's ed25519 public key over an already trusted path.**
   Never use a placeholder `host_key`, and never take the first reply from `ssh-keyscan`. Open a trusted session (such as the Proxmox host console / `qm guest exec` or an already verified SSH connection) and read:

   ```bash
   cat /etc/ssh/ssh_host_ed25519_key.pub
   ```

   Yuba parses this value with `ssh.ParseAuthorizedKey` (`internal/config/nixos.go:40`) and enforces `StrictHostKeyChecking=yes` with `HostKeyAlias=yuba-host` (`internal/engine/pinned_ssh.go:37`).

2. **Check selection and run a local plan.**
   `yuba plan` honors `YUBA_CONFIG` (`internal/config/config.go:243`) and runs on preview stacks with `preview_only: true` (`internal/engine/nixos.go:77`). Add the trusted `host_key` from step 1 to the host entry first. Without `host_key`, `withPinnedSSH` refuses to connect (`internal/engine/pinned_ssh.go:21-24`), and `yuba plan` reports the host status as `unknown` (`internal/engine/nixos.go:93-100`).

   Run the plan locally (with `nix`, `task login`, and `SSH_AUTH_SOCK` ready). You may also pass `--json <file>` to write a redacted JSON summary (`cmd/yuba/main.go:220-265`):

   ```bash
   YUBA_CONFIG=yuba.preview.yml yuba select nix/hosts/<host>/default.nix
   YUBA_CONFIG=yuba.preview.yml yuba plan --local <host>
   ```

   Do **not** pass `--profile remote` or `--remote` with `yuba.preview.yml`. That file defines no `profiles` or `runners` block, so `--profile remote` fails with `unknown profile "remote"` (`internal/config/config.go:376-379`) and `--remote` fails with `no remote runner configured for stack` (`internal/config/config.go:503-506`). Even with a profile added, the remote runner calls `config.Discover` on the unpacked bundle (`internal/runner/executor.go:48`), which reads `yuba.yml` rather than `YUBA_CONFIG`.

   Note that `yuba apply` refuses stacks with `apply_enabled: false` (`ErrPreviewOnly`, `internal/engine/nixos.go:23`, `internal/orchestrator/orchestrator.go:157-158`).

3. **Open the enabling MR (owner approval required).**
   In one change, update all four places together:
   - Move the stack from `yuba.preview.yml` into `yuba.yml` with `apply_enabled: true`, the trusted `host_key`, and the verified `probe`.
   - Add the stack keyword to the `verified` set in [`scripts/check-yuba-ci.bb`](../scripts/check-yuba-ci.bb).
   - Regenerate and update both manual-deploy lists (`.manual-deploy-yuba-changes` / `.manual-deploy-non-yuba-changes` in `.gitlab/ci/deploy.yml` and `[repo].manual_deploy_paths` in `.cicada/workflow.toml`) using `bb scripts/deploy-obligations.bb derive`.
   - Confirm `bb scripts/check-yuba-ci.bb` passes and `yuba-config-loads` passes in CI.

   Because the enabling MR edits `yuba.yml`, the manual `owner-approval` CI job (`.gitlab/ci/deploy.yml:97-120`) gates the merge.

   **Approval gate after enablement:** `nix/hosts/**` is not listed in `owner-approval` (`.gitlab/ci/deploy.yml:104-120`). Once a host is enabled in `yuba.yml`, later changes to its firewall rules or SSH trust (`aether.base.additionalPrincipals`) under `nix/hosts/<host>/**` deploy on merge via `yuba-apply`, with no laptop step and no `owner-approval` gate.

4. **Run the first real apply.**
   Because `yuba apply` refuses stacks with `apply_enabled: false` (`ErrPreviewOnly`), **merging the enabling MR triggers the first real apply automatically** via the `yuba-apply` CI job on `management-stack`. Make sure the preconditions above (trusted `host_key`, SSH trust) are complete before you merge.

   In CI, `scripts/ci-yuba-env.sh` starts an `ssh-agent` loaded with a short-lived `step-ca` SSH user cert (`STEP_SSH_TOKEN`), and `scripts/ci-yuba-apply.bb:37` runs under the `gitlab-runner` shell executor (which has both `nix` and `openssh` in `extraPackages`):

   ```bash
   yuba apply --local --changed --skip-local --defer-wip --wait-lease 10m --yes
   ```

   Do **not** use `yuba --profile remote apply <host>` for NixOS hosts at this revision. The `yuba-run@` unit has no `nix` in its `path` (`deploy/nix/module.nix:114-119`, `nix/hosts/management-stack/default.nix:323-333`), and Yuba SSH sets `IdentityFile=none` using an SSH agent (`internal/engine/pinned_ssh.go:20,35`) while `ForceCommand` disables forwarding (`AllowAgentForwarding no`, `deploy/nix/module.nix:86`).

   If you must run an approved first apply manually after moving the stack into `yuba.yml` with `apply_enabled: true`, run it with `--local` from a host that has `nix`, `task login` credentials, `SSH_AUTH_SOCK`, and `YUBA_ACTOR_KIND` unset (setting `YUBA_ACTOR_KIND=agent` hard-blocks `apply` and `reconcile`, `internal/orchestrator/orchestrator.go:545`):

   ```bash
   yuba apply --local <host>
   ```

   Available `apply` flags at `8256654` (`cmd/yuba/main.go:275-303`) are `--fast`, `--target`, `--local`, `--remote`, `--changed`, `--skip-local`, `--defer-wip`, `--wait-lease`, `--allow`, `--ack-revert`, `--take`, `--ignore-ttl`, and `--yes`.

   During `apply`, Yuba executes `dry-activate`, arms `yuba-nixos-rollback.timer` (5-minute default window, `internal/engine/nixos_apply.go:86`), runs `switch-to-configuration test`, runs `verify`, executes `probe` once (45-second timeout), then promotes the system profile and boot entry (`internal/engine/nixos_apply.go:126-190`, `internal/engine/nixos_watchdog.sh:191-238`).

5. **Read the receipt.**
   ```bash
   yuba runs list <host>
   yuba runs history
   yuba runs history <invocation-id>
   ```

   - `yuba runs list <host>` (`cmd/yuba/main.go:525-553`) lists up to 20 recent ledger run records (`RUN`, `MODE`, `STATUS`, `SHA`, `ACTOR`, `FINISHED`, `OUTCOME`, `REASON`, `INVOCATION`, `JOB`).
   - On pinned Yuba `8256654`, `yuba runs list` prints per-phase `receipts` (`timestamp target phase outcome`) inline **only** when `Status != "SUCCEEDED"` (`cmd/yuba/main.go:547`). For succeeded runs, check the JSONL audit file (`~/.aether-toolbox/yuba/` or `~/.local/state/yuba/`), ClickHouse via `nix develop --command bb scripts/yuba-history.bb <invocation-id>`, or the S3 ledger object under `prefix: yuba/`.
   - `yuba --profile remote runs show <run-id>` and `yuba --profile remote runs tail <run-id>` (`cmd/yuba/main.go:556,590`) apply only to runs executed on `yuba-runner` (using `yuba.yml`). Use `yuba runs list <host>` and `yuba runs history` for `yuba-apply` CI `--local` runs.
   - `yuba ledger repair <host>` prints receipts for an interrupted run (`cmd/yuba/main.go:756`).

6. **How rollback works and how to confirm it.**
   Before activation, `stage` installs `/var/lib/yuba/nixos/watch`, pins `/nix/var/nix/gcroots/yuba-nixos-old` (and `arm` pins `yuba-nixos-new`), and starts `yuba-nixos-rollback.timer` (`internal/engine/nixos_watchdog.sh:10,136-184,196`). If the probe fails, times out, or `confirm` fails, `recover()` sends `abort` (setting `deadline=0` and starting `yuba-nixos-rollback.service`), waits for a terminal status, and runs `old/bin/switch-to-configuration switch` (`internal/engine/nixos_apply.go:261-288`, `internal/engine/nixos_watchdog.sh:100-120`).

   Confirm rollback in two places:
   - Run `yuba runs list <host>` and `yuba status --why` (`cmd/yuba/main.go:342`). Expect a failed run with receipt `recover rolled_back` (or `recovery_probe failed` if the host entered `rollback_degraded`).
   - On the host, check that `/var/lib/yuba/nixos/state` records `rolled_back` (other terminal states are `promoted`, `rollback_degraded`, and `superseded`), `systemctl show -p ActiveState --value yuba-nixos-rollback.timer` prints `inactive`, and `/run/current-system`, `/nix/var/nix/profiles/system`, and the bootloader entry all match the previous generation.

7. **Disable the stack again.**
   Do not leave `apply_enabled: false` inside `yuba.yml` — pinned Yuba `8256654` still selects it during `yuba plan --changed`. In one MR (gated by `owner-approval`):
   - Move the stack back from `yuba.yml` to `yuba.preview.yml` with `apply_enabled: false`.
   - Remove the stack from `verified` in [`scripts/check-yuba-ci.bb`](../scripts/check-yuba-ci.bb).
   - Run `bb scripts/deploy-obligations.bb derive` and update `.gitlab/ci/deploy.yml` and `.cicada/workflow.toml`.
   - Verify `bb scripts/check-yuba-ci.bb` passes.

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

## Guarded release-pin files

Routine chart, CRD, and image digest pins live in `tofu/**/*_release.tf` (for example `tofu/k8s-apps/daimyo_release.tf`, `tofu/k8s-apps/metatron_release.tf`, and `tofu/k8s-apps/orion_release.tf`). This lets version bumps merge without owner approval while RBAC, secrets, network policies, and image repository paths remain in the owner-approval-gated `.tf` files.

`scripts/ci-yuba-release-pins.bb` checks every `tofu/**/*_release.tf` file against this grammar:

* Lines split on LF (`\n`) only. Carriage returns and other control characters fail, except tab (`\t`).
* Each line is blank, a whole-line `#` comment, exact `locals {`, exact `}`, or `<name> = "<value>"` inside an open `locals` block with an optional trailing `#` comment.
* `<name>` matches `[a-z][a-z0-9_]*`. Duplicate names in the same file fail.
* `<value>` matches a 40-hex commit SHA (`[0-9a-f]{40}`) or an immutable digest (`sha256:[0-9a-f]{64}`).
* Every `locals` block must close. Nested `locals` blocks, extra HCL blocks, interpolations, function calls, block comments, and image repository strings fail.
* Missing, unreadable, symlinked, or non-UTF-8 files fail closed with file, line, and reason on stderr.

Image repository names stay in the gated `.tf` file, which composes `repo@${local.<name>_digest}`. A pin bump cannot point a workload at another repository.

Enforcement:

* The `yuba-validate` job in `.gitlab/ci/yuba.yml` runs `bb scripts/ci-yuba-release-pins.bb` when any `tofu/**/*_release.tf` or `scripts/ci-yuba-release-pins.bb` changes.
* `scripts/ci-yuba-apply.bb` runs the same guard before any apply. A failure stops the apply in phase `release-pins`.
* `scripts/ci-yuba-release-pins.bb` matches the `scripts/ci-yuba-*` rule in `.gitlab/ci/deploy.yml`, so edits to the guard require owner approval.
* Changes to `tofu/k8s-apps/daimyo_release.tf` trigger `molecule-pin` in `.gitlab/ci/services.yml` and the ledger-lag diff in `scripts/ci-yuba-apply.bb`.
