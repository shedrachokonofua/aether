# Agent guide — aether

Private cloud IaC. Code is the source of truth. Docs drift; the repo doesn't.

## Tooling

This is a **Nix + go-task** workspace. All CLI tools come from `flake.nix` — do not `brew install` or `pip install` anything.

- Enter the dev shell: `nix develop` (or use direnv). Inside it: `tofu`, `ansible`, `sops`, `bao`, `kubectl`, `talosctl`, `step`, `aws`, `yq`, `jq`, `bb`, `task`, etc.
- **Run every command inside the dev shell.** None of these tools exist on the bare host. Prefer `nix develop --command <tool> ...`; for shell expressions use `nix develop --command bash -c '<command>'`. Keep the inner shell non-login: on macOS, `bash -lc` or `zsh -lc` reruns `path_helper`, which moves `/opt/homebrew/bin` ahead of the Nix store and can silently select Homebrew tools. Don't fall back to `brew`-installed versions — they'll have wrong versions or be missing entirely.
- Workflows live in `Taskfile.yml`. Prefer `task <name>` over raw commands when one exists (e.g. `task tofu:plan`, `task login`, `task se`), and run `yuba` directly inside the dev shell (`yuba status`, `yuba plan`, `yuba apply`). See `docs/yuba.md` for multiplayer OpenTofu plans/applies, WIP leases, and the `management-stack` remote runner.
- `task login` gets AWS, Google WIF, OpenBao, Ceph RGW, OCI, and an SSH certificate in one shot. Credentials are cached; only re-run when `task login:status` or a command shows missing or expired access. (OCI: Keycloak->UPST token-exchange into profile `oci-aether`; the UPST lasts ~1h. Interactive dev shells alias `oci` to `scripts/aether-oci`, a wrapper that silently re-mints before each call - but the alias does NOT apply to non-interactive use: with `nix develop --command`, bare `oci` is the real CLI and can 401 on a stale token, so invoke the wrapper by path (`nix develop --command ./scripts/aether-oci <args>`) or run `task login:oci-renew` first.)
- `task login` starts the SSH cert in an agent at `~/.aether-toolbox/ssh/agent.sock` (note the `ssh/` — **not** `~/.aether-toolbox/agent.sock`, which is a stale/wrong path). A non-interactive shell won't have it wired, so `ssh`/`ssh-add -l` fail with "Error connecting to agent" or "Permission denied". Export it first: `export SSH_AUTH_SOCK=$HOME/.aether-toolbox/ssh/agent.sock`, then `ssh root@<node>` (e.g. the Proxmox hosts) presents the cert and connects.
- Do not use Ansible `--start-at-task` on secret-dependent playbooks. It can skip `common : Load secrets` and leave SOPS ciphertext in variables; use the playbook's tags so prerequisite loaders still run.

## Where to look

- **Hosts / IPs** → `ansible/inventory/hosts.yml` (resolves from `config/vm.yml` and `secrets/tf-outputs.json`). Don't hardcode IPs; reference them by name.
- **Lab overview** → `README.md` and `docs/` for context only. If docs and code disagree, **trust the code**.
- **Updating docs:** after every major task (migration, decommission, new component, topology change), sweep `docs/` for anything the change invalidated and update it. Only write what you've confirmed via code, command output, or direct user statement — no speculation. If you can't verify a section, leave it alone or flag it to the user.

## Repo skills

Repo-local agent skills live under `.agents/skills/`:

- **`$navigate-aether`** maps a component to its runtime, authoritative IaC,
  configuration owner, Taskfile workflow, dependencies, observability, and
  relevant docs. Use it for architecture, placement, ownership, and source
  discovery.
- **`$investigate-aether`** performs read-only, evidence-first incident and
  health investigations through Grafana, ClickHouse, Kubernetes, Fleet,
  Talos, SSH, and service APIs.
- **`$yuba`** guides safe multiplayer OpenTofu planning, drift/WIP/ancestry
  checks, remote `management-stack` execution, and read-only `yuba mcp` usage.

Use `$navigate-aether` first when placement or ownership is unclear,
`$investigate-aether` when the question requires current live evidence, and
`$yuba` for any OpenTofu plan/apply or multi-worktree coordination. The
guardrails in this file still apply to all skills. The unattended alert path
lives in sibling `../inquest`; treat its Holmes RCA as evidence to verify, not
as a substitute for an interactive investigation.

## kubectl context

The host Talos cluster is `aether-k8s`; expected context is `admin@aether-k8s`. Before any `kubectl` / `helm` / `talosctl` work, verify:

```bash
kubectl config current-context       # expect: admin@aether-k8s
```

If it's wrong (or if `KUBECONFIG` is set to something outside this repo, e.g. by another project's direnv), fix it:

```bash
unset KUBECONFIG && task k8s:auth    # re-exports kubeconfig + talosconfig from tofu state
```

`task k8s:auth` **overwrites** `~/.kube/config` rather than merging. A reachable cluster is not the same as the right cluster — verify the context, not just connectivity.

## Multiplayer IaC with `yuba`

All OpenTofu stacks declared in `yuba.yml` (`identity`, `core`, `k8s-platform`, `k8s-apps`, `kestra-flows`) should be planned and applied through **`yuba`** (available directly inside `nix develop`, no wrapper task needed) rather than raw `tofu` / `task tofu:plan` / `task tofu:apply`:

- **Before editing or planning a stack**, run `yuba status` (or the read-only `yuba` MCP tools `yuba_status` / `yuba_check_branch`) to check for active WIP leases from other machines/worktrees or out-of-band state drift.
- **Agents plan; humans approve:** set `YUBA_ACTOR_KIND=agent` for unattended/autonomous runs (the `yuba` binary itself hard-blocks `apply` and `reconcile` when `YUBA_ACTOR_KIND=agent`). Only run `yuba apply` when the user explicitly requests it.
- **Guardrails:** never pass `--take`, `--ack-revert`, `--allow`, or run `yuba reconcile` without explicit user confirmation.
- **Execution:** `core` is pinned `run: local` (bootstrap protection for `management-stack`), and `k8s-apps` is `run: local` (sibling Helm charts `../daimyo`, `../pop`, `../turmeric` and local SeaweedFS config rendering). `identity`, `k8s-platform`, and `kestra-flows` default to `runner: management-stack` over `step-ca` SSH CA with zero standing creds. Use `yuba plan --fast <stack>` for rapid targeted feedback. See `.agents/skills/yuba/SKILL.md` and `docs/yuba.md`.

## OpenTofu state locks — read this

State is remote (S3 + DynamoDB). If a `tofu` command fails with a lock error:

1. **Wait your turn.** Someone (or CI) is mid-apply. Poll every **30 seconds** until the lock clears.
2. **Never run `tofu force-unlock` on your own.** Even if you're confident the lock is stale, **ask the user first.** Force-unlocking a live apply corrupts state.
3. Only after the user confirms the lock is stuck (not just slow) should you run `task tofu:unlock -- <lock-id>`.

## Live patching — explicit approval required

Live patching means changing live infrastructure outside the declared IaC path, including `kubectl patch`, `kubectl set`, ad hoc `kubectl apply -f -`, imperative Gateway/Grafana/Keycloak/API mutations, or SSH-host changes that bypass the repo's normal workflow.

- Always request explicit user approval before any live patch. Include the exact command or mutation, the reason IaC cannot be used first, expected impact, rollback path, and what verification will prove it worked.
- A locked or failing OpenTofu/Terraform apply is **not** a valid reason by itself to live patch. Wait for the lock, fix the plan/provider issue, or stop and explain the blocker unless the user explicitly approves the live patch after seeing the justification.
- If approval is granted, keep the change as small as possible, record the resulting drift, and follow up with the matching IaC change so live state and code converge.

## Monitoring & observability

The monitoring stack VM (`monitoring-stack`, `10.0.2.3`, deployed by `ansible/playbooks/monitoring_stack/`) hosts ClickHouse, the single telemetry store — use it before guessing. When debugging an issue ("is the cluster slow?", "did this deploy break something?", "what's eating the GPU?"), check here first. Grafana now runs in Kubernetes (namespace `grafana`) with ONLY a ClickHouse datasource (uid `clickhouse`); HyperDX is the admin-only second UI over the same tables. Prometheus, Loki, Tempo, Greptime, and Janus are removed.

What's collected:

- **ClickHouse `otel` DB** — metrics, logs, traces (ClickStack). The OTel collector writes via its `clickhouse` exporter and takes over scraping via the `prometheus` receiver; tables `otel_metrics_gauge`/`otel_metrics_sum`/`otel_metrics_histogram`, `otel_logs` (120d), `otel_traces` (30d), metrics 30d. Query with SQL, not PromQL/LogQL — see `.agents/skills/investigate-aether/references/clickhouse.md` for the label→column mapping and counter semantics.
- **ClickHouse Zeek/Suricata DBs** — network/security data. Init scripts in `monitoring_stack/clickhouse/` define the schemas (raw ingest tables, typed tables, materialized views, aggregations) for both. Use this for network forensics, IDS investigation, or any "who talked to what" question.
- **Fleet** — osquery fleet manager. Live host introspection for the VMs (processes, packages, file integrity, etc.).
- **OTel collector** — central ingestion for metrics/logs/traces from VMs and the k8s cluster. Receivers on `:4317` (gRPC) and `:4318` (HTTP).

How to access:

| Service       | URL                                  | Notes                                                              |
| ------------- | ------------------------------------ | ------------------------------------------------------------------ |
| Grafana       | `https://grafana.home.shdr.ch`       | Primary entry point (k8s). SSO via Keycloak. Single ClickHouse datasource (uid `clickhouse`). |
| HyperDX       | `https://hyperdx.home.shdr.ch`       | ClickHouse UI over the `otel` DB. Admin-only, local accounts.      |
| ClickHouse    | `https://clickhouse.home.shdr.ch`    | HTTP interface (port 8123 via Caddy). The SOPS-backed `aether` identity is reserved for ingestion/admin; investigations use Grafana's `grafana_readonly` datasource identity. |
| Fleet         | `https://fleet.home.shdr.ch`         | osquery management UI + API.                                       |
| OTel ingest   | `https://otel-metrics.home.shdr.ch`  | HTTP/gRPC receivers (for shipping, not querying).                  |

For browser investigation, hit `https://grafana.home.shdr.ch` — Keycloak SSO, datasources/dashboards pre-wired.

For programmatic access (CLI / scripts), use the Grafana service-account token stored as `grafana_sa_token` in `secrets/secrets.yml` (SOPS):

```bash
TOKEN=$(sops -d secrets/secrets.yml | yq '.grafana_sa_token')
curl -H "Authorization: Bearer $TOKEN" https://grafana.home.shdr.ch/api/datasources
# Query ClickHouse via the Grafana datasource (uid clickhouse) with SQL
curl -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -X POST https://grafana.home.shdr.ch/api/ds/query -d '{"queries":[{"datasource":{"type":"grafana-clickhouse-datasource","uid":"clickhouse"},"format":1,"rawSql":"SELECT 1","refId":"A","queryType":"sql","editorType":"sql"}]}'
```

The token is **read-only** (Viewer role) — fine for querying datasources, listing dashboards, exporting panel data. Any mutation (creating dashboards, editing datasources, alert rules, users, orgs, etc.) must go through IaC (Ansible/Terraform), not the API. **Do not** use the `grafana_password` secret — that's the localhost basic-auth password the provisioning playbook uses on the VM (`127.0.0.1:3000`); it does not work against the public URL.

When you're not sure what's available, browse the provisioned dashboards in Grafana (`/dashboards`) — there's usually one for the layer you care about (Proxmox, Ceph, k8s, network, per-app).

## General etiquette

- Be a good neighbor. Other agents, humans, and CI share this repo's state. Wait your turn on locks; don't race.
- Destructive ops (force-push, `tofu destroy`, credential rotation, `kubectl delete` on shared resources) require explicit user confirmation every time.
- When a Taskfile target exists for what you're doing, use it — it bundles env setup (Bao token export, kubeconfig, etc.) you'll otherwise miss.
