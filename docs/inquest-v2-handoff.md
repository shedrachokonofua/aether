# Inquest v2 — Aether Platform Rollout Handoff (`aether-71`)

Branch `feat/inquest-v2-platform` prepares the Aether platform layer for Inquest v2 (Daimyo-native incident triage + Orion approvals + Cicada locked-path guardrails) without disturbing live Kestra alert delivery until the cutover flags are flipped.

## What ships on this branch

- **Active immediately once applied:**
  - `tofu/home/kubernetes/mcp.tf`: `k8s-ro` MCP server (`quay.io/containers/kubernetes_mcp_server:v0.1.3@sha256:6347155616c49c78512114500688b50d275ddde7597b6a38cefe6f40a8c42c16`, port `8018`) with `read_only = true`, `toolsets = ["core", "helm"]`, `[[denied_resources]]` denying `v1/Secret`, dedicated `ServiceAccount`/`ClusterRole`/`ClusterRoleBinding` `k8s-ro-mcp` (explicit `get`/`list`/`watch`-only, zero `secrets`, zero `pods/exec`, zero `pods/portforward`, zero write verbs), and pod-scoped CiliumNetworkPolicy (`k8s-ro`: ingress from `meridian` only, egress to `kube-apiserver` + `kube-dns` only).
  - `tofu/home/kubernetes/meridian.tf`: registers `k8s-ro` in `meridian_mcp_servers` and grants `"daimyo/inquest-planner" = ["clickstack", "sourcegull", "turmeric", "metatron", "k8s-ro"]`.
  - `tofu/home/kubernetes/daimyo.tf`: `org-personal` `tokenExchange` already permits `from = "meridian"` -> `to = ["deskplane", "pop", "turmeric"]` (Turmeric's `defaultRole = "viewer"` gives `inquest-planner` read-only scopes automatically).
  - `tofu/home/kubernetes/cicada.tf`: appends `daimyo-system` (`app.kubernetes.io/name = daimyo`, `app.kubernetes.io/component = server`) to `cicada_ingress` on TCP `8080` so Daimyo workflow `call` steps (such as Inquest v2 dispatching `POST /v1/goals`) can reach Cicada in-cluster.
- **Dark behind `false` feature flags (zero `tofu plan` diff until flipped):**
  - `local.inquest_v2_daimyo_webhooks = false` in `tofu/home/kubernetes/daimyo.tf`: declares `signal-grafana` (parameterized `hmacSha256` matching Grafana 13.2 `X-Grafana-Alerting-Signature` / `X-Grafana-Alerting-Signature-Timestamp`, `separator = ":"`, `prefix = ""`), `signal-turmeric`, and `signal-metatron` on `Org/personal`.
  - `local.inquest_v2_chart_enabled = false` in `tofu/home/kubernetes/inquest.tf`: installs the `so/inquest` OCI Helm chart (`oci://registry.gitlab.home.shdr.ch/so/inquest/charts/inquest:0.1.0-g<sha>`) into `org-personal` (`Project`, `ConfigBundle`, `Agent`, `Workflow`).
  - `local.inquest_v2_webhook_enabled = false` in `tofu/home/kubernetes/grafana.tf`: switches `inquest-standard`, `inquest-webhook`, `inquest-digest`, and `inquest-security` in `grafana/alerting/contact-points.yml.tftpl` to `http://daimyo-api.daimyo-system.svc.cluster.local/v1/orgs/personal/webhooks/signal-grafana` with Grafana 13.2 native `hmacConfig`, and adds the additive `grafana-daimyo-webhook-egress` CiliumNetworkPolicy (`grafana` -> `daimyo-api` :80/:8080). Note: the live Daimyo HTTP Service is `daimyo-api` (`local.daimyo_svc_name`), not `daimyo-server`.

---

## Rollout checklist (execute in order)

### 1. Release Daimyo + Orion + Cicada
- [ ] **Daimyo** (`feat/inquest-workflow-primitives`): bump server/sidecar digests in `tofu/home/kubernetes/daimyo.tf`, ensure sibling `../daimyo` checkout is updated, and apply `kubectl_manifest.daimyo_org_crd`, `kubectl_manifest.daimyo_agent_crd`, and `kubectl_manifest.daimyo_workflow_crd` **first** so `Org.spec.webhooks[].verify.hmacSha256` (`header`/`timestampHeader`/`separator`/`prefix`), `Workflow.spec.grants` (including `oauth2ClientCredentials`), `Workflow.spec.triggers[]` (`key`/`onOverlap`/`cooldown`/`batchWindow`/`batchMaxEvents`), and `Workflow.spec.steps[].call` are accepted by the apiserver, then apply `helm_release.daimyo` (migrations `0075` & `0076` run automatically).
- [ ] **Orion** (`feat/workflow-approvals`): deploy Orion release supporting Daimyo workflow approvals in Needs You (`/api/needs-you` + `/api/approvals/:id`).
- [ ] **Cicada** (`feat/locked-paths-autoland-gate`): deploy Cicada release enforcing `[repo].locked_paths`, per-goal `auto_land`, and multi-repo `safe_paths` gates, and apply `kubernetes_manifest.cicada_ingress` so `daimyo-system` can reach `cicada:8080`.

### 2. Apply `k8s-ro` MCP + Meridian access
Safe to run before webhook secrets exist (`inquest_v2_*` flags remain `false`):
- [ ] Run targeted plan/apply for `k8s-ro` resources in `mcp.tf` (`kubernetes_service_account_v1.mcp_k8s_ro`, `kubernetes_cluster_role_v1.mcp_k8s_ro`, `kubernetes_cluster_role_binding_v1.mcp_k8s_ro`, `kubernetes_config_map_v1.mcp_k8s_ro_config`, `kubernetes_manifest.mcp_k8s_ro_cilium_network`, `kubernetes_manifest.mcp_cilium_network`, `kubernetes_service_v1.mcp["k8s-ro"]`, `kubernetes_deployment_v1.mcp_k8s_ro`) and `helm_release.meridian`.
- [ ] Verify RBAC + network boundary on `admin@aether-k8s`:
  ```bash
  nix develop --command kubectl -n mcp rollout status deploy/k8s-ro
  nix develop --command kubectl -n mcp get cnp k8s-ro -o wide
  nix develop --command kubectl auth can-i --as=system:serviceaccount:mcp:k8s-ro-mcp list secrets -A            # expect: no
  nix develop --command kubectl auth can-i --as=system:serviceaccount:mcp:k8s-ro-mcp create pods/exec -n default # expect: no
  nix develop --command kubectl auth can-i --as=system:serviceaccount:mcp:k8s-ro-mcp list pods -A               # expect: yes
  ```
- [ ] Confirm Meridian discovers `k8s-ro` tools without errors (`kubectl -n meridian logs deploy/meridian --tail=50`).

### 3. Add webhook HMAC & workflow grant secrets to SOPS + OpenBao
Daimyo's `daimyo-server` OpenBao policy (`tofu/home/openbao_daimyo.tf`) already grants `read` on `kv/data/orgs/*`; Daimyo reads webhook secrets at key `token`.
- [ ] Generate three 32-byte hex HMAC secrets (no shell history / never print to logs):
  - Grafana shared secret -> add `inquest.grafana_hmac_secret` to `secrets/secrets.yml` via `sops` **and** write the exact same value to OpenBao `kv/orgs/personal/webhooks/signal-grafana` (`token=<secret>`).
  - Turmeric shared secret -> write to OpenBao `kv/orgs/personal/webhooks/signal-turmeric` (`token=<secret>`) and configure Turmeric's webhook sender with the matching secret.
  - Metatron shared secret -> write to OpenBao `kv/orgs/personal/webhooks/signal-metatron` (`token=<secret>`) and configure Metatron's webhook sender with the matching secret.
- [ ] Provision the remaining OpenBao secret used by Inquest v2's `record` grant (note: `kv/orgs/personal/cicada-automation` and `kv/orgs/personal/orion-feed-ingest` are auto-provisioned by `tofu/home/openbao_daimyo.tf`, and `FEED_INGEST_TOKEN` is wired into Orion via `orion.tf`):
  - GitLab incident-recording PAT (project access token on `so/aether/incidents` with `api` scope) -> `kv/orgs/personal/inquest-gitlab-incidents` (`token=<pat>`).

### 4. Flip `inquest_v2_*` flags and cut over
- [ ] Set `inquest_v2_chart_enabled = true` in `tofu/home/kubernetes/inquest.tf` (after `so/inquest` main CI publishes `0.1.0-g<sha>`), plan and apply `helm_release.inquest`. Verify `kubectl -n org-personal get project,configbundle,agent,workflow -l app.kubernetes.io/part-of=inquest` shows all 4 CRs Ready.
- [ ] Set `inquest_v2_daimyo_webhooks = true` in `tofu/home/kubernetes/daimyo.tf`, plan and apply `kubectl_manifest.daimyo_org["personal"]`. Verify `kubectl get dorg personal -o wide` is `Ready` and a signed test POST to `/v1/orgs/personal/webhooks/signal-grafana` returns `200`.
- [ ] Set `inquest_v2_webhook_enabled = true` in `tofu/home/kubernetes/grafana.tf`, plan and apply `kubernetes_manifest.grafana_daimyo_egress`, `kubernetes_secret_v1.grafana_provisioning`, and `helm_release.grafana`.
- [ ] Verify `kubectl -n grafana get cnp` shows `grafana-daimyo-webhook-egress` valid, trigger a Grafana contact-point test on `apprise-standard`, and confirm `daimyo-api` accepts the HMAC-signed delivery (`200`) and starts the Inquest v2 workflow run.
- **Rollback:** flip `inquest_v2_webhook_enabled = false` in `tofu/home/kubernetes/grafana.tf` and re-apply to restore Kestra delivery immediately.

### 5. Unwedge and retire Kestra + Holmes + Argos
Once Inquest v2 handles live Grafana/Turmeric/Metatron alerts cleanly across a burn-in window:
- [ ] **HolmesGPT:** remove `tofu/home/kubernetes/holmesgpt.tf`, `grafana_service_account.holmes` / `grafana_service_account_token.holmes` in `grafana.tf`, the `holmesgpt` namespace contract, and the `litellm.virtual_keys.holmes` key once unused.
- [ ] **Kestra:** before retiring `tofu/home/kubernetes/kestra.tf`, account for the three non-Inquest flows still hosted there (`estate-scan-home`, `crowdsec-home-ip-sync`, `router-drift` in `tofu/home/kestra-flows/`). Retire `kestra_inquest` Secret, legacy `inquest.webhook_key` / `openbao_so_ci.tf` `inquest-ci` resources, and remove `kestra.tf` once the remaining flows are migrated or retired.
- [ ] **Argos:** confirm retirement per `docs/todos.md` (Metatron NDR replaces beacon detection; Inquest v2 handles incident triage) and prune any remaining references in `docs/`.
