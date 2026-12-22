# NixOS

NixOS is the preferred target OS for suitable long-lived Aether VMs and LXCs.
OpenTofu or Ansible still provisions the Proxmox guest; Nix declares the guest OS
and service configuration.

## Direction

Move most long-lived Fedora service VMs/LXCs to NixOS over time. Do not describe
a service as migrated until all of these exist:

1. A host configuration under `nix/hosts/`
2. An exposed `nixosConfigurations` entry in `flake.nix`
3. A reproducible provisioning and Taskfile deployment path
4. Secret and monitoring integration
5. Live verification after deployment

Until then, the current Tofu/Ansible path remains authoritative. NixOS migration
does not imply removing Ansible where it still owns provisioning or integration.

## Tool Responsibilities

| Concern | Current owner |
| --- | --- |
| Reproducible CLI environment | `flake.nix`, `flake.lock`, `nix develop` |
| VM/LXC provisioning | OpenTofu or the existing Ansible provisioning playbook |
| NixOS configuration | `nix/hosts/`, `nix/modules/`, `flake.nix` |
| Multi-step deployment | `Taskfile.yml` `_nixos-deploy` and public configure/deploy targets |
| Containers on NixOS | Podman/Quadlet where the host configuration declares them |
| NixOS secrets | OpenBao agent and/or sops-nix as declared by the host modules |
| Kubernetes secrets | OpenBao/Kubernetes resources declared by Tofu |
| Non-NixOS systems | Their established Ansible, Tofu, VyOS, Talos, or Proxmox path |

## Current NixOS Coverage

`flake.nix` currently exposes the deployable configurations below:

| Flake target | Placement | Taskfile path |
| --- | --- | --- |
| `adguard` | Oracle LXC | `task configure:adguard` / `task deploy:adguard` |
| `adguard-secondary` | Trinity LXC | `task configure:adguard-secondary` / `task deploy:adguard-secondary` |
| `bastion` | Oracle LXC | `task configure:bastion` / `task deploy:bastion` |
| `ids-stack` | Oracle VM | `task configure:ids-stack` / `task deploy:ids-stack` |
| `notifications-stack` | Niobe VM | `task configure:notifications-stack` |
| `iot-management-stack` | Niobe VM | `task configure:iot-management-stack` |
| `keycloak` | Oracle LXC | `task configure:keycloak` / `task provision:keycloak` |
| `openbao` | Oracle LXC | `task configure:openbao` / `task provision:openbao` |
| `step-ca` | Oracle LXC | `task configure:step-ca` / `task provision:step-ca` |
| `network-file-server` | Smith LXC | `task configure:network-file-server` / `task provision:network-file-server` |

Verify the list rather than relying on this table:

```bash
nix develop -c nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -r '.[]'
```

Files under `nix/hosts/` that are not exposed by `flake.nix` and lack a Taskfile
path are work in progress, not deployable coverage.

## Migration Candidates

The established direction is to migrate suitable Fedora services, including the
gateway, monitoring, and identity stacks. Other long-lived Fedora VMs should be
assessed using the same pattern. This is a target architecture, not a committed
order or statement of current runtime.

Keep purpose-built platforms on their established OS unless the IaC explicitly
changes:

- VyOS router
- Talos Kubernetes nodes
- Proxmox hosts
- Bazzite build/gaming workflows

Storage and hardware-sensitive guests require case-by-case migration plans.

## Repository Layout

```text
flake.nix                         dev shell and exposed NixOS configurations
flake.lock                        pinned inputs
nix/images/                       Proxmox VM/LXC base images
nix/hosts/common/                 shared host configuration
nix/hosts/oracle/                 AdGuard, bastion, and IDS configurations
nix/hosts/neo/                    generic Nix remote builder
nix/hosts/trinity/                secondary AdGuard configuration
nix/hosts/smith/                  blockchain and in-progress storage configs
nix/modules/                      base, VM, OTel, OpenBao, osquery, and secret modules
config/vm.yml                     shared placement, sizing, address, and port facts
Taskfile.yml                      supported build, provision, configure, and deploy flows
```

## Images

Build and upload the repository base images through Taskfile targets:

```bash
task nix:build-vm-image
task nix:upload-vm-image
task nix:build-lxc-image
task nix:upload-lxc-image
```

## Deployment

Use the target-specific Taskfile workflow, not a raw copied
`nixos-rebuild --target-host` command. `_nixos-deploy` obtains the SSH CA key,
rsyncs the repository without secrets/generated state, builds closures on the
generic `nix-builder`, and copies them to the destination so deployment works
from macOS without starving production VMs. The builder itself uses the direct
target-build fallback for initial provisioning and recovery.

The builder is an on-demand VM on Neo. Configure workflows start it through
Proxmox, refresh its activity marker, and reuse its persistent `/nix/store`.
An internal timer powers it off after one hour without an active Nix build.
Use `task nix:builder:start` and `task nix:builder:stop` for manual lifecycle
control.

Before running `qm start` on a stopped builder, `task nix:builder:start` reads
`MemAvailable` from `/proc/meminfo` on `neo` over SSH (converted from kB to
bytes by multiplying by 1024) and requires at least `12589934592` bytes
(8 GiB builder RAM plus the 4,000,000,000-byte host floor). It skips the read
when `qm status` already reports `running`. On low, empty, non-numeric, or
failed reads, the task exits non-zero without starting the VM and prints the
required value, the value read (or that it is unreadable), and the override.
Set `NIX_BUILDER_SKIP_MEMORY_CHECK=1` in the environment to skip the check and
print a warning. Nested `task` calls inherit the variable.

Tasks that call `nix:builder:start` and stop when it refuses:

- Direct callers: `morpheus:image:build-and-upload`, `configure:nix-builder`,
  and `_nixos-deploy` (when `BUILD_IP` is set and `REUSE_RUNNING_BUILDER` is
  not `1`).
- Indirect callers through `_nixos-deploy` with `BUILD_IP`:
  `configure:keycloak`, `configure:step-ca`, `configure:network-file-server`,
  `configure:seaweedfs`, `configure:adguard`, `configure:adguard-secondary`,
  `configure:bastion`, `configure:estate-scanner`, `configure:ids-stack`,
  `configure:notifications-stack`, `configure:iot-management-stack`,
  `configure:home-gateway-stack`, `configure:monitoring-stack`,
  `configure:management-stack`, and `configure:openbao`.
- Indirect `deploy:*` callers: `deploy:nix-builder`, `deploy:adguard`,
  `deploy:adguard-secondary`, `deploy:bastion`, `deploy:estate-scanner`, and
  `deploy:ids-stack`.

`_nixos-deploy` with `REUSE_RUNNING_BUILDER=1` does not start the builder and
skips the memory check.

```bash
task login:status
task deploy:nix-builder
task configure:adguard
task configure:bastion
task configure:ids-stack
```

Use `task deploy:<target>` only when both provisioning and configuration are
intended. Check `task --list-all` for the current supported targets.

## Machine Certificates

VMs seeded by `tofu/home/modules/nixos_cloud_config` (`ids-stack`,
`nix-builder`) get a 24-hour step-ca machine certificate through cloud-init.
`step-ca-cert-renew` keeps a valid certificate renewed but cannot recover an
expired one. cloud-init rewrites the seed certificate whenever the VM's
cloud-init instance-id changes, so such a boot can install an already-expired
certificate. Without a valid certificate, vault-agent cannot authenticate and
`/run/secrets` (tmpfs) stays empty after a reboot; on `ids-stack` that leaves
the osquery enroll secret unrendered. Reissue with the per-host target:

```bash
task configure:ids-stack-cert
task configure:nix-builder-cert
task configure:bastion-cert
```

## Migration Definition of Done

- Guest provisioning is reproducible from the current checkout.
- The flake evaluation and target build succeed.
- Secrets render without entering the Nix store.
- SSH CA trust, OTel, and Fleet/osquery coverage are present where applicable.
- Service data and rollback paths are documented and tested.
- DNS, proxy, identity, storage, and backup dependencies still work.
- The old Fedora guest/path is removed only after live verification.
- `docs/`, inventory, Taskfile targets, and obsolete Ansible ownership are updated.

## Binary Caches and Dev Sandbox

The Kubernetes `nix-cache` namespace (`tofu/home/kubernetes/nix_cache.tf`)
provides two shared Nix binary caches backed by SeaweedFS S3 on Smith's ZFS HDD
array and a shared CNPG Postgres metadata cluster (`nix-cache-cnpg`, 10Gi Ceph
RBD, backed up via `cnpg_backups.tf`):

| Service | External URL | In-cluster URL | Bucket | Public Key |
| --- | --- | --- | --- | --- |
| `ncps` (pull-through proxy for `cache.nixos.org` + `nix-community.cachix.org`) | `https://nix-cache.home.shdr.ch` | `http://ncps.nix-cache.svc.cluster.local:8501` | `nix-ncps` (200G LRU) | `nix-cache.home.shdr.ch:BA5cmYbaozhF1DkvUP1pD1dTiV8B/xMv2HSj/ve5XmI=` |
| `Attic` (private pushable cache `aether`, FastCDC + zstd, 90d GC) | `https://attic.home.shdr.ch/aether` | `http://attic.nix-cache.svc.cluster.local:8080/aether` | `nix-attic` | `aether:sKnCiTyMC76DhWv4pS0/8qjABTey/YJ1fA/evBUn1Xc=` |

Personal Daimyo development sandboxes use the NixOS 25.11 container image
built by sibling repo `so/dev-sandbox` (`registry.gitlab.home.shdr.ch/so/dev-sandbox/sandbox`,
wired to `SandboxClass/dev` and `Policy/user-sandbox-{create,use}` in
`org-personal`, `tofu/home/kubernetes/daimyo.tf`). The image pre-loads
`/nix/var/nix/db` at build time, runs single-user local Nix (`uid 10001`,
`NIX_REMOTE=local`, `sandbox = false`), and pulls through the in-cluster `ncps`
and `Attic` services via `daimyo_tasks_egress`.

## Related Documents

- [Virtual Machines](virtual-machines.md)
- [Monitoring](monitoring.md)
- [Trust Model](trust-model.md)
- [Secrets](secrets.md)
- [NixOS exploration](exploration/nixos.md) for historical design context
