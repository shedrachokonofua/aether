# Shared config for all VMs (base image + host configs)
# - cloud-init for network/hostname
# - QEMU guest agent
# - Hostname from cloud-init
{ config, lib, pkgs, ... }:

{
  # cloud-init for runtime configuration (IP, hostname)
  services.cloud-init = {
    enable = true;
    network.enable = true;
    # Host keys belong to the machine, not to the cloud-init instance. With
    # cloud-init's defaults a new instance id (seed or VM change) deletes and
    # regenerates them while sshd may already be up serving the old ones
    # (monitoring-stack, 2026-12-05). NixOS's sshd creates keys on first boot.
    settings.ssh_deletekeys = lib.mkDefault false;
    settings.ssh_genkeytypes = lib.mkDefault [ ];
  };

  # Set hostname from cloud-init user-data after cloud-init runs
  systemd.services.cloud-init-hostname = {
    description = "Set hostname from cloud-init";
    after = [ "cloud-init.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      if [ -f /var/lib/cloud/instance/user-data.txt ]; then
        HOSTNAME=$(${pkgs.yq-go}/bin/yq -r '.hostname // ""' /var/lib/cloud/instance/user-data.txt 2>/dev/null || true)
        if [ -n "$HOSTNAME" ] && [ "$HOSTNAME" != "null" ]; then
          echo "$HOSTNAME" > /proc/sys/kernel/hostname
        fi
      fi
    '';
  };

  # cloud-init writes the static systemd-networkd config for each interface.
  # NixOS's default of also running dhcpcd gave every VM a second, leased
  # address and a second default route beside the declared one.
  networking.useDHCP = lib.mkDefault false;

  # QEMU guest agent for Proxmox integration
  services.qemuGuest.enable = true;

  # Enable growpart for automatic partition resize
  boot.growPartition = true;
}

