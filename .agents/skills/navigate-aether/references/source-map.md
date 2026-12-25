# Aether Source Map

Use docs to learn intent and vocabulary. Use the authoritative paths to decide what the repo declares.

| Question | Read first | Verify in |
| --- | --- | --- |
| Overall topology and workflows | `README.md`, `docs/nixos.md`, `docs/yuba.md` | `flake.nix`, `flake.lock`, `yuba.yml`, `Taskfile.yml`, repo roots |
| Physical hardware | `docs/hosts.md` | `ansible/inventory/hosts.yml`; live Proxmox/Talos for current status |
| VM/LXC placement and sizing | `docs/virtual-machines.md` | `config/vm.yml`, `tofu/home/*.tf`, provisioning playbooks |
| Talos cluster | `docs/paas.md` | `tofu/home/talos_cluster.tf`, Talos entries in `config/vm.yml` |
| Kubernetes platform | `docs/paas.md` | `tofu/k8s-platform/*.tf` |
| Kubernetes applications | `docs/paas.md` | `tofu/k8s-apps/*.tf` |
| Namespace governance | `docs/namespace-strategy.md` | `tofu/k8s-platform/namespaces.tf`, `namespace_contracts.tf`, Kyverno resources |
| Network, VLAN, DNS, edge | `docs/networking.md` | `ansible/playbooks/home_router/`, gateway Caddy, Nix AdGuard, `tofu/cloudflare.tf` |
| Tailscale | `docs/tailscale.md` | `tofu/tailscale.tf`, gateway/public-gateway playbooks |
| Storage and Ceph | `docs/storage.md`, `docs/ceph-implementation.md` | storage playbooks, `tofu/k8s-platform/*ceph*`, live Ceph |
| Backups | `docs/backups.md` | backup playbooks, `tofu/aws/offsite-backup.tf`, `tofu/k8s-platform/{cnpg_backups,db_backup_s3_keys}.tf`, `tofu/k8s-apps/{cnpg_backups,db_backups}.tf` |
| Monitoring and security telemetry | `docs/monitoring.md` | `clickhouse/` (schema SQL), `nix/hosts/monitoring-stack/`, `ansible/playbooks/monitoring_stack/` (ClickHouse/OTel), monitoring roles, `tofu/k8s-platform/grafana_assets/`, Kubernetes OTel/security resources |
| Automated alert investigation (Inquest) | `../inquest/README.md`, `../inquest/docs/operator.md` | Flow behavior and state in `../inquest/flows/`, `../inquest/tofu/main.tf`; platform integration in `tofu/k8s-platform/kestra.tf`, `tofu/k8s-platform/grafana_assets/alerting/contact-points.yml.tftpl`, `tofu/k8s-apps/inquest.tf`, and `tofu/identity/openbao_so_ci.tf` |
| Identity and trust | `docs/trust-model.md`, `docs/secrets.md` | `tofu/identity/*.tf` (Keycloak/OpenBao), step-ca/Keycloak/OpenBao playbooks, `.sops.yaml` |
| NixOS systems | `docs/nixos.md` | `flake.nix` `nixosConfigurations`, `nix/hosts/`, `nix/modules/`, Taskfile deploy targets |
| AWS | `docs/aws.md` | `tofu/aws/*.tf` |
| Google Cloud | `docs/google-cloud.md` | `tofu/google/*.tf`, root `tofu/main.tf` module wiring |
| Cloudflare | `docs/cloudflare.md` | `tofu/cloudflare.tf` |
| AI/GPU services | `docs/ai-ml.md` | `tofu/k8s-platform/{nvidia,gpu_model_storage}.tf`, matching `tofu/k8s-apps/*.tf`, GPU node declarations in `config/vm.yml` |
| Communications | `docs/communication.md` | Kubernetes Matrix resources, notifications playbooks/Tofu, AWS SES |

## Authoritative Roots

| Path | Ownership |
| --- | --- |
| `config/vm.yml` | Shared VM/LXC/Talos facts such as names, placement, sizing, addresses, and ports |
| `ansible/inventory/hosts.yml` | SSH inventory and host grouping; it resolves many values from shared facts |
| `tofu/identity/*.tf` | Standalone `identity` stack (`identity.tfstate`): Keycloak realms/clients/scopes and shared OpenBao mounts/policies/auth/PKI |
| `tofu/main.tf`, `tofu/home/*.tf` | Standalone `core` stack (`terraform.tfstate`): AWS, GCP, OCI, Cloudflare, Tailscale, Proxmox VMs/LXCs, Talos cluster, and VM/cloud OpenBao KV secrets |
| `tofu/k8s-platform/*.tf` | Standalone `k8s-platform` stack (`k8s-platform.tfstate`): CNI, mesh, gateway, CSI, CNPG operator, Kyverno, ESO, Grafana, OTel, NATS, Temporal, Kestra, GitLab Runner, Nix Cache, vCluster, WasmCloud, namespaces |
| `tofu/k8s-apps/*.tf` | Standalone `k8s-apps` stack (`k8s-apps.tfstate`): Kubernetes applications, app CNPG backups, and SeaweedFS S3/IAM config rendering |
| `tofu/home/kestra-flows/*.tf` | Standalone `kestra-flows` stack (`kestra-flows.tfstate`): Aether-owned Kestra YAML flows |
| `tofu/aws/*.tf`, `tofu/google/*.tf` | Cloud-specific resources |
| `tofu/cloudflare.tf`, `tofu/tailscale.tf` | Root Cloudflare and Tailscale resources |
| `ansible/playbooks/`, `ansible/roles/` | Host and service configuration still owned by Ansible |
| `nix/hosts/`, `nix/modules/` | Declarative NixOS host and reusable module configuration |
| `flake.nix` | Dev-shell tools (including `yuba`), env hooks, and exposed NixOS configurations |
| `yuba.yml`, `scripts/yuba-cred` | Multiplayer OpenTofu stack definitions, S3 ledger config, `management-stack` remote runner, and zero-standing-cred helpers |
| `Taskfile.yml` | Supported compound workflows and environment setup |
| `.sops.yaml`, `secrets/secrets.yml` | Encrypted secret declarations; never print values |

## Non-authoritative Material

- `docs/exploration/`: design exploration and historical analysis.
- `docs/worklogs/`: point-in-time implementation records.
- `docs/todos.md`: planned work, not deployed state.
- `docs/backup-strategy-brief.md`: strategy and rollout context; confirm current backup code.
- `*.tfplan`, `.terraform/`, `tofu/home/secrets/`, `secrets/tf-outputs.json`: saved, generated, cached, or derived artifacts.

If a doc and code disagree, state the conflict and follow code. If code and live state disagree, describe the drift rather than silently choosing one.
