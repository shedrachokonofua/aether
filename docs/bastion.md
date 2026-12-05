# bastion

Break-glass admin host. Sits on **VLAN 2 (INFRA, 10.0.2.10)** as an unprivileged
NixOS LXC on `oracle`. Carries the lab toolchain (tofu, ansible, kubectl,
talosctl, bao, step, sops, glab, …). SSH only: the browser terminal (termix
behind oauth2-proxy at `bastion.home.shdr.ch`) was retired on 2026-12-05,
with its gateway route, Keycloak client `bastion` and `kv/aether/bastion`.

The point of this box is to be reachable on a day everything else is on fire —
specifically, when the Talos cluster is broken. So it lives off k8s,
self-contained on Proxmox.

## Layout

| Layer | Where | Notes |
|---|---|---|
| LXC | `oracle`, id `1010`, VLAN tag `2` | NixOS image `nixos-base-lxc.tar.xz`; NixOS 26.11 since 2026-12-05 |
| NixOS module | `nix/hosts/oracle/bastion.nix` | flake target `.#bastion` |
| Provisioning | `ansible/playbooks/bastion/site.yml` | clones the adguard pattern, plus step-ca cert bootstrap (the LXC analogue of cloud-init `write_files`) |

## Access

`step ssh login` → SSH cert good for 16h → `ssh admin@bastion.home.shdr.ch`.
Works when Keycloak, the gateway and Kubernetes are down; that is the point
of this host. The firewall admits only port 22.

## Deploy

```bash
task deploy:bastion          # provision + nixos-rebuild
# or in pieces:
task provision:bastion       # destroy + recreate the LXC, mint cert, push to /etc/ssl/
task configure:bastion       # nixos-rebuild via _nixos-deploy (rsync + remote build)
```

## Things that bit during initial setup

- **OpenBao server cert was already expired** when bastion's vault-agent first
  tried to authenticate. Fixed via re-issuing through `task configure:openbao`,
  but only after a follow-on bug took bao down: the playbook regenerated
  `start-with-aws.sh` from `secrets/aws/openbao-kms.yml` (which didn't exist
  on the controller) and templated empty AWS ARNs. Recovery: `task
  provision:openbao-kms` regenerates the file from the live CloudFormation
  stack outputs (the dev shell now has `boto3` so this works without manual
  awscli fallback). Playbook is now idempotent on the leaf/chain split too —
  `cb005e4`.
- The browser-terminal setup also hit a cookie-name collision with the
  gateway's oauth2-proxy and container egress/DNS problems under podman;
  moot since termix was retired.

## Cert expiry monitoring

The Apr 2026 outage is the reason `blackbox-exporter` is now in the monitoring
pod. The `blackbox-tls` job probes OpenBao (`vm.openbao`) and step-ca
(`vm.step_ca`) with the `tls_connect` module, which trusts only the Aether
step-ca root (copied from `/etc/ssl/certs/step-ca-root.crt` on
monitoring-stack). Their certs live 24h and renew at ~2/3 lifetime, so the
`tls-short-lived-cert-renewal-stalled` alert fires below 4h remaining or when
the handshake fails. Public-CA endpoints (the Caddy gateway) are covered by
`blackbox-http-apps` and the 14-day `tls-cert-expiring-soon` alert. To add an
internal endpoint, edit the `blackbox-tls` targets in
`ansible/playbooks/monitoring_stack/otel_config.yml.j2` and run
`task configure:monitoring -- --tags otel`.
