# =============================================================================
# Metatron `morpheus` — Stateless OCI A1 Outside-In Vantage (NixOS aarch64)
# =============================================================================
# Flat Nix host layout (`nix/hosts/morpheus/`, Decision D2).
# Placement & cloud infra live in `tofu/oci/morpheus.tf`.
#
# Security & Trust Invariants (DO NOT RELAX):
#   - 0 inbound firewall ports (TCP/UDP/ICMP all dropped; OCI SL is 0-inbound)
#   - NO SSH daemon (`services.openssh.enable = false`)
#   - NO WireGuard, NO Tailscale, NO step-ca certs, NO OpenBao agent, NO home keys
#   - Stateless execution: pulls signed manifests from `metatron-morpheus-in`
#     (read-only) and pushes results to `metatron-morpheus-out` (OBJECT_CREATE
#     write-only) via OCI Instance Principal.
#   - Post-quantum only: manifest/upgrade verification uses FIPS 204 ML-DSA-87/65;
#     L7 scan auth toward `link` uses 256-bit BLAKE3-MAC or ML-DSA-87/65 (ZERO ES256).
{ config, lib, pkgs, modulesPath, ... }:

let
  pqProbe = pkgs.writeScriptBin "metatron-pq-probe" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./pq-probe.py}
  '';

  metatronVantage = pkgs.writeShellApplication {
    name = "metatron-vantage";
    runtimeInputs = with pkgs; [
      bash
      coreutils
      curl
      gnugrep
      gnutar
      gzip
      jq
      openssl
      oci-cli
      hurl
      nmap
      naabu
      dnsx
      baddns
      bind.dnsutils # dig
      ssh-audit
      nuclei
      b3sum
      pqProbe
    ];
    text = builtins.readFile ./metatron-vantage.sh;
  };

  metatronSelfUpgrade = pkgs.writeShellApplication {
    name = "metatron-self-upgrade";
    runtimeInputs = with pkgs; [
      bash
      coreutils
      curl
      gawk
      iproute2 # ss
      jq
      openssl
      oci-cli
      hurl
      nixos-rebuild
      systemd
    ];
    text = builtins.readFile ./self-upgrade.sh;
  };

  # Common systemd hardening applied to every non-root vantage unit.
  vantageHardening = {
    User = "metatron";
    Group = "metatron";
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = false; # Go/Python runtimes (nuclei/prowler) require W^X JIT/runtime
    SystemCallArchitectures = "native";
    RuntimeDirectory = "metatron-vantage";
    RuntimeDirectoryMode = "0700";
    UMask = "0077";
  };
in
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    (modulesPath + "/profiles/headless.nix")
  ];

  # --- Identity & Hardware (OCI VM.Standard.A1.Flex ARM64 UEFI) --------------

  networking.hostName = "morpheus";
  networking.domain = "oci.metatron.invalid";
  time.timeZone = "UTC";

  # Compressed in-RAM swap gives comfortable headroom on 1 OCPU / 4 GB A1 during
  # staggered Nuclei / Prowler sweeps with zero disk swap wear.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = false;
  boot.growPartition = true;
  boot.kernelParams = [ "console=ttyAMA0,115200n8" "console=tty1" ];
  boot.initrd.availableKernelModules = [
    "virtio_pci"
    "virtio_scsi"
    "virtio_blk"
    "virtio_net"
    "sd_mod"
  ];

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/ESP";
    fsType = "vfat";
    options = [ "umask=0077" ];
  };

  # Cloud-init configures OCI VNIC DHCPv4/DHCPv6 only — never SSH keys or users.
  services.cloud-init = {
    enable = true;
    network.enable = true;
    settings = {
      disable_root = true;
      ssh_pwauth = false;
      cloud_init_modules = [ "migrator" "growpart" "resizefs" ];
      cloud_config_modules = [ "set-passwords" ];
      cloud_final_modules = [ "final-message" ];
    };
  };

  # Dual-stack IPv4 + IPv6 for complete outside-in port/TLS/DNS visibility.
  networking.useNetworkd = true;
  networking.useDHCP = lib.mkDefault true;
  networking.enableIPv6 = true;
  networking.tempAddresses = "disabled"; # Keep deterministic OCI GUA source IP

  # --- Zero-Inbound, Zero-SSH, Zero-Home-Keys Hardening ----------------------

  services.openssh.enable = lib.mkForce false;
  networking.wireguard.enable = lib.mkForce false;
  services.tailscale.enable = lib.mkForce false;

  # Stateless & zero-login: lock root, create only unprivileged service account.
  users.mutableUsers = false;
  users.allowNoPasswordLogin = true;
  users.users.root.hashedPassword = "!";

  users.groups.metatron = { };
  users.users.metatron = {
    isSystemUser = true;
    group = "metatron";
    home = "/var/empty";
    shell = "${pkgs.shadow}/bin/nologin";
    description = "Unprivileged Metatron outside-in vantage runner";
  };

  # Strict 0-inbound nftables firewall (no SSH, no ICMP echo, no TCP/UDP ports).
  networking.nftables.enable = true;
  networking.firewall = {
    enable = lib.mkForce true;
    allowPing = lib.mkForce false;
    allowedTCPPorts = lib.mkForce [ ];
    allowedUDPPorts = lib.mkForce [ ];
    allowedTCPPortRanges = lib.mkForce [ ];
    allowedUDPPortRanges = lib.mkForce [ ];
    rejectPackets = false; # Silent drop on every unsolicited inbound packet
  };

  boot.kernel.sysctl = {
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv6.conf.all.accept_redirects" = 0;
    "net.ipv6.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.all.accept_source_route" = 0;
    "net.ipv6.conf.all.accept_source_route" = 0;
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    "net.ipv4.tcp_syncookies" = 1;
    "kernel.kptr_restrict" = 2;
    "kernel.dmesg_restrict" = 1;
    "kernel.unprivileged_bpf_disabled" = 1;
  };

  # --- Nix & Minimal Package Footprint ---------------------------------------

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    auto-optimise-store = true;
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  environment.systemPackages = [
    metatronVantage
    metatronSelfUpgrade
    pqProbe
    pkgs.hurl
    pkgs.nmap
    pkgs.naabu
    pkgs.dnsx
    pkgs.baddns
    pkgs.ssh-audit
    pkgs.nuclei
    pkgs.oci-cli
    pkgs.openssl
    pkgs.b3sum
    pkgs.jq
    pkgs.curl
  ];

  # Static invariant suite + pinned public ML-DSA-87 manifest verification key
  # (public key ONLY — private signing key lives exclusively in OpenBao / Metatron Core).
  environment.etc = {
    "metatron/invariants.hurl".source = ./invariants.hurl;
    "metatron/manifest-verify-mldsa.pub".source = ./manifest-verify-mldsa.pub;
    "metatron/README.md".source = ./README.md;
  };

  # --- Resource Isolation Slice ----------------------------------------------

  systemd.slices.metatron-vantage = {
    description = "Resource boundary for stateless Metatron outside-in sweeps";
    sliceConfig = {
      CPUQuota = "85%";
      MemoryHigh = "4G";
      MemoryMax = "5G";
      TasksMax = 256;
    };
  };

  # --- 1. 15-Minute "Closed Means Closed" Hurl Invariants --------------------

  systemd.services.metatron-invariants = {
    description = "Metatron 15-minute outside-in Hurl invariant verification";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = vantageHardening // {
      Type = "oneshot";
      Slice = "metatron-vantage.slice";
      ExecStart = "${metatronVantage}/bin/metatron-vantage invariants";
      TimeoutStartSec = "4m";
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
    };
  };

  systemd.timers.metatron-invariants = {
    description = "Run Metatron outside-in Hurl invariants every 15 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2m";
      OnUnitActiveSec = "15m";
      RandomizedDelaySec = "30s";
      Persistent = false;
    };
  };

  # --- 2. Hourly Outside-In Sweeps (Ports, PQ TLS/SSH/JWKS, DNS, Canary) -----

  systemd.services.metatron-vantage-hourly = {
    description = "Metatron hourly outside-in vantage sweep (IPv4+IPv6, PQC, DNS, canary)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = vantageHardening // {
      Type = "oneshot";
      Slice = "metatron-vantage.slice";
      ExecStart = "${metatronVantage}/bin/metatron-vantage hourly";
      TimeoutStartSec = "30m";
      # CAP_NET_RAW only if naabu/nmap raw sockets are needed; TCP connect works unprivileged too.
      CapabilityBoundingSet = "CAP_NET_RAW";
      AmbientCapabilities = "CAP_NET_RAW";
    };
  };

  systemd.timers.metatron-vantage-hourly = {
    description = "Run Metatron hourly outside-in sweep";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3m";
      OnCalendar = "hourly";
      RandomizedDelaySec = "3m";
      Persistent = false;
    };
  };

  # --- 3. Daily Signed Nuclei + Prowler (OCI + Cloudflare) -------------------

  systemd.services.metatron-vantage-daily = {
    description = "Metatron daily signed Nuclei and Prowler (OCI + Cloudflare) sweep";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = vantageHardening // {
      Type = "oneshot";
      Slice = "metatron-vantage.slice";
      ExecStart = "${metatronVantage}/bin/metatron-vantage daily";
      TimeoutStartSec = "2h";
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
    };
  };

  systemd.timers.metatron-vantage-daily = {
    description = "Run Metatron daily signed Nuclei + Prowler sweep";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:15:00 UTC";
      RandomizedDelaySec = "10m";
      Persistent = false;
    };
  };

  # --- 4. Nightly Signed Self-Upgrade + Automatic Canary Rollback ------------

  systemd.services.metatron-self-upgrade = {
    description = "Metatron morpheus nightly signed NixOS self-upgrade with canary rollback";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${metatronSelfUpgrade}/bin/metatron-self-upgrade";
      TimeoutStartSec = "25m";
      RuntimeDirectory = "metatron-upgrade";
      RuntimeDirectoryMode = "0700";
      PrivateTmp = true;
    };
  };

  systemd.timers.metatron-self-upgrade = {
    description = "Run Metatron morpheus nightly signed self-upgrade";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:30:00 UTC";
      RandomizedDelaySec = "15m";
      Persistent = false;
    };
  };

  # Keep journald strictly bounded in RAM (stateless, zero disk bloat).
  services.journald.extraConfig = ''
    Storage=volatile
    RuntimeMaxUse=128M
    MaxRetentionSec=7day
  '';

  system.stateVersion = "26.11";
}
