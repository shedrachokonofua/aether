# Home Network File Server

A NixOS LXC on smith that serves the ZFS dataset `hdd/data` over NFS and Samba.
See the [storage overview](../../../docs/storage.md).

- Host config: `nix/hosts/smith/network-file-server` (`task configure:network-file-server`)
- Container: `provision_nixos_lxc.yml` (`task provision:network-file-server`); it creates
  the container or reconciles its mounts and addresses, and never deletes one
- ZFS pools and datasets on smith: `configure_zfs.yml`
- CephFS directories: `configure_cephfs.yml`

The data is not in the container. Samba accounts are the only state inside it
(`/var/lib/samba/private`).
