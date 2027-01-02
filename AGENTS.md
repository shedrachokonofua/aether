# Agent guide — aether

Private cloud IaC. Code is the source of truth. Docs drift; the repo doesn't.

## Tooling

This is a **Nix + go-task + yuba** workspace. All CLI tools come from `flake.nix` — do not `brew install` or `pip install` anything.

- **Run every command inside the Nix dev shell.** Prefer `nix develop --command <tool> ...`; for shell expressions use `nix develop --command bash -c '<command>'`. Keep the inner shell non-login: on macOS, `bash -lc` or `zsh -lc` reruns `path_helper`, which moves `/opt/homebrew/bin` ahead of the Nix store and can silently select Homebrew tools.
  - **Ephemeral CI / builder sandboxes:** when running targeted checks (`tofu fmt`, `babashka`, `yq-go`, `gitleaks`, `ansible`, `goose`, etc.) in a fresh sandbox where the monolithic `flake.nix` dev shell is not pre-realized in `/nix/store`, use `sh scripts/ci-nix-run.sh <pkg>... -- <cmd>` (pinned to `flake.lock`'s nixpkgs revision) instead of cold-running `nix develop`, which can take 30+ minutes.
- **Use `yuba` for all OpenTofu work** (`yuba status`, `yuba plan`, `yuba apply`), never raw `tofu` / `task tofu:plan` / `task tofu:apply` unless explicitly doing low-level init or recovery. `flake.nix` exports `YUBA_LEDGER_BUCKET`, `YUBA_LEDGER_KMS_KEY`, and `YUBA_RUNNER_MANAGEMENT_STACK_HOST` inside `nix develop`, and `scripts/yuba-cred` resolves short-lived credentials automatically.
- **Use `task <name>` for login, NixOS deploys, Ansible playbooks, and helpers** (`Taskfile.yml`).
- **`task login`** caches short-lived AWS, Google WIF, OpenBao, Ceph RGW, OCI, and `step-ca` SSH cert credentials under `~/.aether-toolbox/`. Only re-run when `task login:status` or a command reports missing/expired access (`task login:aws-renew` and `task login:oci-renew` refresh silently without a browser while the Keycloak session is active).
  - Non-interactive OCI calls: `flake.nix` only aliases `oci` interactively; under `nix develop --command`, invoke `./scripts/aether-oci <args>` or run `task login:oci-renew` first.
  - Non-interactive SSH: if `SSH_AUTH_SOCK` is not already populated by your ambient agent, export `SSH_AUTH_SOCK=$HOME/.aether-toolbox/ssh/agent.sock` (note the `ssh/` subdirectory).
- **Ansible playbooks:** never use `--start-at-task` on secret-dependent playbooks (it can skip `common : Load secrets` and leave SOPS ciphertext in variables); use playbook tags instead.

## OpenTofu Stacks & Multiplayer IaC (`yuba`)

Aether is decomposed into **5 independent OpenTofu root stacks** declared in `yuba.yml` (strict acyclic DAG, S3 CAS ledger under `prefix: yuba/`, server-side execution on `management-stack` over `step-ca` SSH CA with zero standing credentials):

| Stack | Directory | State Key | Dependencies | Default Runner | Owns |
| --- | --- | --- | --- | --- | --- |
| **`identity`** | `tofu/identity/` | `identity.tfstate` | — | `management-stack` | Keycloak realms/clients/scopes, shared OpenBao mounts/policies/auth/PKI |
| **`core`** | `tofu/` | `terraform.tfstate` | `identity` | `local` (`run: local`) | Proxmox VMs/LXCs, Talos cluster, AWS/GCP/OCI/Cloudflare/Tailscale, VM/cloud OpenBao KV secrets (protects `management_stack`) |
| **`k8s-platform`** | `tofu/k8s-platform/` | `k8s-platform.tfstate` | `identity`, `core` | `management-stack` | Cilium, Istio, Gateway, CSI, CNPG operator, Kyverno, cert-manager, ESO, Grafana, OTel, HyperDX, NATS, Temporal, Kestra, GitLab Runner, Nix Cache, vCluster, WasmCloud, namespaces, platform DB backups |
| **`k8s-apps`** | `tofu/k8s-apps/` | `k8s-apps.tfstate` | `identity`, `core`, `k8s-platform` | `management-stack` | All Kubernetes workloads (OCI charts from `registry.gitlab.home.shdr.ch`), app CNPG/DB backups, SeaweedFS S3/IAM config (`kv/aether/seaweedfs-config`) |
| **`kestra-flows`** | `tofu/home/kestra-flows/` | `kestra-flows.tfstate` | `identity`, `k8s-platform` | `management-stack` | Aether-owned Kestra YAML flows |

Rules for every agent working on IaC:

1. **Orient first:** run `yuba status` (or read-only MCP tools `yuba_status` / `yuba_check_branch` via `.mcp.json`) before editing or planning any stack. Never trample another machine/worktree's active WIP lease or ignore out-of-band drift.
2. **Agents plan; humans approve:** export `YUBA_ACTOR_KIND=agent` during autonomous work (`yuba` itself hard-blocks `apply` and `reconcile` when `YUBA_ACTOR_KIND=agent`). Only run `yuba apply` when the user explicitly requests it.
3. **Never bypass `yuba` safety gates without explicit user approval:** never pass `--take`, `--ack-revert`, `--allow`, or run `yuba reconcile` / `yuba ledger repair` on your own.
4. **Remote vs local:** 4 of 5 stacks (`identity`, `k8s-platform`, `k8s-apps`, `kestra-flows`) run remotely on `management-stack` (`192.168.2.241`) by default (`--local` is break-glass only). `core` is pinned `run: local` to protect `management-stack` from modifying itself. Use `yuba plan --fast <stack>` for rapid targeted plans.
5. **Cross-stack wiring & outputs:** downstream stacks read upstream outputs via `data.terraform_remote_state` — keep the DAG strictly acyclic (`identity` → `core` → `k8s-platform` → `k8s-apps` / `kestra-flows`). `task tofu:write-outputs` atomically merges outputs from all initialized stacks into `secrets/tf-outputs.json`.
6. **App Helm charts & secrets:** `daimyo`, `pop`, `turmeric`, `orion`, `inquest`, and `metatron` pull OCI charts pinned to `0.1.0-g<commit-sha>` from `registry.gitlab.home.shdr.ch/so/<repo>/charts` (zero local sibling checkouts required). SeaweedFS S3/IAM configs are written to OpenBao `kv/aether/seaweedfs-config` and deployed by `task seaweedfs:s3-identities:deploy`.
7. **Providers & lockfiles:** every stack commits a multi-platform `.terraform.lock.hcl` (`darwin_arm64` + `linux_amd64`). After changing provider constraints or versions, re-lock with `tofu -chdir=<dir> providers lock -platform=darwin_arm64 -platform=linux_amd64` and refresh the remote mirror with `task yuba:mirror-providers`.
8. **No Python test scripts for IaC:** never create `scripts/test-*.py`, `test_*.py`, or ad hoc Python unittest/regex harnesses to test OpenTofu, Nix, Ansible, Caddy, Grafana, or SQL IaC files. Validate IaC with its native tooling (`yuba plan`, `tofu fmt`/`validate`, `nix eval`/`nix flake check`, `ansible-playbook --check`, `caddy validate`, `otelcol validate`) and verify live state after apply. The one exception is `scripts/test-siren-caddyfile.py`. The owner directed the Siren checks into merge request CI. The test runs the real stock Caddy binary because the gateway binary carries custom modules. Agents cannot check out the change for verification.

See `.agents/skills/yuba/SKILL.md` and `docs/yuba.md` for full command recipes and collision handling.

## OpenTofu state locks — read this

Remote state uses S3 + DynamoDB (`aether-bootstrap-tofu-remote-backend`; S3 `DeleteObject` is denied by bucket policy, so never enable `use_lockfile = true`). If a command fails with a lock error:

1. **Wait your turn.** Someone (or CI) is mid-apply. Poll every **30 seconds** until the lock clears.
2. **Never run `tofu force-unlock` on your own.** Even if you are confident the lock is stale, **ask the user first.** Force-unlocking a live apply corrupts state.
3. Only after the user confirms the lock is stuck should you run `tofu -chdir=<stack-dir> force-unlock <lock-id>`.

## Live patching — explicit approval required

Live patching means changing live infrastructure outside the declared IaC path, including `kubectl patch`, `kubectl set`, ad hoc `kubectl apply -f -`, imperative Gateway/Grafana/Keycloak/API mutations, or SSH-host changes that bypass the repo's normal workflow.

- Always request explicit user approval before any live patch. Include the exact command or mutation, the reason IaC cannot be used first, expected impact, rollback path, and what verification will prove it worked.
- A locked or failing OpenTofu/yuba apply is **not** a valid reason by itself to live patch. Wait for the lock, fix the plan/provider issue, or stop and explain the blocker unless the user explicitly approves the live patch after seeing the justification.
- If approval is granted, keep the change minimal, record the drift, and follow up with the matching IaC change.

## Where to look & repo skills

- **Hosts / IPs** → `ansible/inventory/hosts.yml` (resolves from `config/vm.yml` and `secrets/tf-outputs.json`). Never hardcode IPs; reference them by name.
- **Lab overview** → `README.md` and `docs/` for context only. If docs and code disagree, **trust the code**.
- **Updating docs:** after every major change (migration, decommission, new component, topology change), sweep `docs/` for anything invalidated and update it. Only document facts confirmed via code, command output, or direct user statement — no speculation.

Repo-local agent skills under `.agents/skills/`:

- **`$navigate-aether`** — maps a component to its runtime, authoritative stack/IaC file, Taskfile workflow, dependencies, observability, and docs. Use first when ownership or placement is unclear.
- **`$investigate-aether`** — read-only, evidence-first live investigations across Grafana/ClickHouse, Kubernetes, Fleet, Talos, SSH, and service APIs. (Unattended incident triage lives in sibling `../inquest`; verify its RCA independently rather than trusting it blindly.)
- **`$yuba`** — multiplayer OpenTofu planning, WIP/drift/ancestry checks, remote `management-stack` execution, and read-only `yuba mcp` usage.

## kubectl context

The host Talos cluster is `aether-k8s`; expected context is `admin@aether-k8s`. Before any `kubectl` / `helm` / `talosctl` work, verify:

```bash
kubectl config current-context       # expect: admin@aether-k8s
```

If it is wrong (or if `KUBECONFIG` points outside this repo), fix it:

```bash
unset KUBECONFIG && task k8s:auth    # re-exports kubeconfig + talosconfig from core state
```

`task k8s:auth` **overwrites** `~/.kube/config` rather than merging. Verify the context name, not just cluster reachability.

## Monitoring & observability

The monitoring stack VM (`monitoring-stack`, `10.0.2.3`, deployed by `ansible/playbooks/monitoring_stack/`) hosts ClickHouse, the single telemetry store — check it before guessing. Grafana runs in Kubernetes (namespace `grafana`) with a single ClickHouse datasource (`uid: clickhouse`); HyperDX is the admin-only second UI over the same tables. Prometheus, Loki, Tempo, Greptime, and Janus are removed.

- **ClickHouse `otel` DB** — metrics (`otel_metrics_gauge`/`otel_metrics_sum`/`otel_metrics_histogram`, 30d), logs (`otel_logs`, 120d), traces (`otel_traces`, 30d). Query with SQL, not PromQL/LogQL (see `.agents/skills/investigate-aether/references/clickhouse.md`).
- **ClickHouse Zeek/Suricata DBs** — network/security telemetry (schema SQL for every DB: repo-root `clickhouse/`).
- **What a query may cost.** ClickHouse is shared by monitoring, people and agents, so one large check slows everyone down. Run at most 2 queries at a time, and no more than about 50 queries or 50 GiB for one check or question. Compute a time series or a replay in one `GROUP BY toStartOfInterval(...)` query, never one query per time step. Do not plan or run a check that replays an alert at every evaluation step over hours or days: name the few moments or windows that would show the difference. If a required check needs more, do not run it: report it as unverified, quote this rule, and name the smaller check that would prove the same.
- **Fleet** (`https://fleet.home.shdr.ch`) — osquery live host introspection for VMs.
- **OTel collector** (`https://otel-metrics.home.shdr.ch`) — central ingestion (`:4317` gRPC, `:4318` HTTP).

| Service    | URL                                 | Notes                                                                    |
| ---------- | ----------------------------------- | ------------------------------------------------------------------------ |
| Grafana    | `https://grafana.home.shdr.ch`      | Primary entry point (k8s, Keycloak SSO, ClickHouse datasource `clickhouse`). |
| HyperDX    | `https://hyperdx.home.shdr.ch`      | Admin-only ClickHouse UI over `otel` DB.                                 |
| ClickHouse | `https://clickhouse.home.shdr.ch`   | HTTP `:8123` via Caddy (`grafana_readonly` for investigations).          |
| Fleet      | `https://fleet.home.shdr.ch`        | osquery management UI + API.                                             |

Programmatic read-only queries use `grafana_sa_token` from `secrets/secrets.yml` (Viewer role; **do not** use `grafana_password`, which is localhost-only):

```bash
TOKEN=$(sops -d secrets/secrets.yml | yq '.grafana_sa_token')
curl -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -X POST https://grafana.home.shdr.ch/api/ds/query \
  -d '{"queries":[{"datasource":{"type":"grafana-clickhouse-datasource","uid":"clickhouse"},"format":1,"rawSql":"SELECT 1","refId":"A","queryType":"sql","editorType":"sql"}]}'
```

All Grafana dashboard/alert/datasource mutations must go through IaC (`tofu/k8s-platform/grafana.tf` and `tofu/k8s-platform/grafana_assets/`), never the API.

## General etiquette

- Be a good neighbor. Multiple machines, worktrees, agents, and CI share this repo's state — check `yuba status`, wait on locks, and never race.
- Destructive ops (`git push --force`, `tofu destroy`, `yuba reconcile`, credential rotation, `kubectl delete` on shared resources) require explicit user confirmation every time.
- Run `gitleaks protect --staged --redact` before committing and ensure no account IDs, KMS ARNs, or secrets leak into public-exported files.
