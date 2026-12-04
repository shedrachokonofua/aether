# step-ca

The CA runs as a NixOS LXC on oracle (CT 1042, 192.168.2.235, GigaHub LAN) since
2026-12-04.

- Host config: `nix/hosts/oracle/step-ca` (`ca.json` holds the provisioners;
  edit it and run `task configure:step-ca`)
- Container: `provision_nixos_lxc.yml` (`task provision:step-ca`); creates or
  reconciles, never deletes
- Online secrets live only in `/etc/step-ca/secrets` on the guest:
  `intermediate_ca_key`, `ssh_user_ca_key`, `ssh_host_ca_key`, `password.txt`.
  The root key is not on the guest; the running CA does not need it
- `backup_keys.yml` (`task backup:step-ca`) and `provision_aws_trust.yml` are
  unchanged
