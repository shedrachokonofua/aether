# Network file server (NixOS LXC on smith).
#
# Serves the ZFS dataset hdd/data, bind-mounted from smith, over NFS to the
# Kubernetes nodes and the Mac mini and over Samba to the client VLANs.
#
# The container is privileged with AppArmor off (the kernel NFS server needs
# both), so root here is in effect root on smith. It is a declared, patched
# service, not an isolation boundary.
#
# Two network legs:
# - eth1, VLAN 2 (facts.vm.nfs.ip.vyos): the only default route; NFS and Samba
#   are served here.
# - eth0, GigaHub LAN (facts.vm.nfs.ip.gigahub): no gateway, SSH only. It is
#   the way in when the router is down.
#
# NFS file handles carry an id that mountd derives from the dataset itself, so
# clients keep their mounts across a rebuild of this container as long as the
# same dataset is exported at the same path.
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  vm = facts.vm.nfs;
  dataPath = "/mnt/hdd/data";
  exportOpts = "rw,sync,no_subtree_check,no_root_squash";
  # Kubernetes nodes (NFS CSI) and the Mac mini.
  nfsClients = vm.nfs_clients;
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../../modules/base.nix
  ];

  networking.hostName = lib.mkOverride 10 vm.name;
  networking.nameservers = [ vm.gateway.vyos ];
  services.resolved.settings.Resolve.FallbackDNS = [ ];

  # --- NFS ------------------------------------------------------------------
  services.nfs.server = {
    enable = true;
    # Fixed ports so the firewall can name them (NFSv3 clients need all three).
    mountdPort = 20048;
    statdPort = 4000;
    lockdPort = 4001;
    exports = ''
      ${dataPath} ${lib.concatMapStringsSep " " (c: "${c}(${exportOpts})") nfsClients}
    '';
  };

  # --- Samba ----------------------------------------------------------------
  # Accounts live in /var/lib/samba/private/passdb.tdb, which is state: it was
  # copied from the Fedora guest and is not in the repo.
  users.groups.smbusers.gid = 994;
  users.groups.aether-smb.gid = 995;
  users.users.aether.extraGroups = [ "smbusers" ];
  users.users.aether-smb = {
    isSystemUser = true;
    uid = 996;
    group = "aether-smb";
    extraGroups = [ "smbusers" ];
  };
  services.samba = {
    enable = true;
    # NetBIOS name service, as on the Fedora container.
    nmbd.enable = true;
    winbindd.enable = false;
    settings = {
      global = {
        workgroup = "WORKGROUP";
        "server string" = "Aether Samba Server %v";
        security = "user";
        "map to guest" = "Bad User";
        "dns proxy" = "no";
        "hosts allow" = "10.0.3.0/24 10.0.4.0/24 10.0.5.0/24 127.0.0.1";
        "bind interfaces only" = "yes";
        interfaces = "lo eth1";
      };
      hdd_data = {
        comment = "HDD data storage";
        path = dataPath;
        browseable = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0644";
        "valid users" = "@smbusers";
        # Files keep the owner they had on the Fedora guest (uid 996), whichever
        # Samba account wrote them.
        "force user" = "aether-smb";
        "force group" = "smbusers";
      };
    };
  };

  # Discovery for current Windows and macOS clients (WS-Discovery); the Fedora
  # container only had NetBIOS.
  services.samba-wsdd = {
    enable = true;
    interface = "eth1";
  };

  # --- Firewall: storage on VLAN 2 only, SSH everywhere (base.nix) -----------
  networking.firewall.interfaces.eth1 = {
    allowedTCPPorts = [ 111 2049 4000 4001 20048 445 139 5357 ];
    allowedUDPPorts = [ 111 2049 4000 4001 20048 137 138 3702 ];
  };
}
