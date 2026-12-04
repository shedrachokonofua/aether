# OpenBao

OpenBao runs as a NixOS LXC on oracle (CT 1043, 10.0.2.9) since 2026-12-04.

- Host config: `nix/hosts/oracle/openbao` (`task configure:openbao`). A deploy
  never restarts the server; restart it by hand (a few seconds, it unseals by
  itself) when the unit changed.
- Container: `provision_nixos_lxc.yml` (`task provision:openbao`); creates or
  reconciles, seeds the machine identity when the guest has none, never deletes.
- Auto-unseal: AWS KMS. Credentials come from IAM Roles Anywhere with the
  machine certificate, served to OpenBao on 127.0.0.1:9911 by the socket unit
  `openbao-aws-credentials` (the container-credentials URL). If the
  certificate has expired, `openbao-cert-ensure` mints a new one at boot.
- Audit log: `/var/log/openbao/audit.log`, rotated daily, 14 kept.
- `provision_aws_kms.yml` and `cf/` (the KMS key and the Roles Anywhere trust)
  are unchanged.
