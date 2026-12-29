# SeaweedFS object store for backup targets.
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  vm = facts.vm.seaweedfs;
  ports = vm.ports;
  weed = "${pkgs.seaweedfs}/bin/weed";
  dataRoot = "/mnt/hdd/seaweedfs";
  activeDataRoot = "${dataRoot}/current";
  masterDir = "/var/lib/seaweedfs/master";
  filerDir = "/var/lib/seaweedfs/filer";
  volumeDir = "${activeDataRoot}/volumes";
  indexDir = "${activeDataRoot}/index";
  secretDir = "${dataRoot}/secrets";
  s3Config = "${secretDir}/s3.json";
  iamConfig = "${secretDir}/iam.json";

  # Advanced IAM (OIDC -> STS -> temporary credentials) is opt-in on the
  # presence of iam.json, which ansible pushes alongside s3.json. The flag
  # cannot be unconditional: the gateway has to keep starting on a host where
  # that file has not landed yet, and this one serves every namespace's
  # backups.
  #
  # Enabling it does not disturb the legacy static identities in s3.json.
  # verifyV4Signature only takes the session-token path when the request
  # carries X-Amz-Security-Token and otherwise falls through to
  # lookupByAccessKey, and authorizationRoute keeps selecting legacy Actions
  # for identities that declare them (weed/s3api/auth_credentials.go, 4.38).
  #
  # Note the flag is -iam.config for standalone `weed s3`; -s3.iam.config is
  # the `weed server` spelling and is silently ignored here.
  s3Start = pkgs.writeShellScript "seaweedfs-s3-start" ''
    set -eu
    args=(
      -ip.bind=${vm.ip}
      -port=${toString ports.s3}
      -filer=${vm.ip}:${toString ports.filer}
      -config=${s3Config}
    )
    if [ -f ${iamConfig} ]; then
      args+=(-iam.config=${iamConfig})
    fi
    exec ${weed} s3 "''${args[@]}"
  '';
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../modules/base.nix
  ];

  networking.hostName = lib.mkOverride 10 vm.name;

  # The Proxmox container declares nameserver ${vm.gateway}, but nothing in
  # NixOS ever consumed it, so systemd-resolved fell through to its public
  # fallback list and this host has been resolving via 8.8.4.4.
  #
  # Internal names are split-horizon. oidc.k8s.home.shdr.ch answers as a
  # Cloudflare address publicly and as the VLAN gateway stack (10.0.2.2)
  # internally, so the advanced IAM provider could not fetch the cluster's
  # JWKS: it resolved the public record and failed the TLS handshake against
  # Cloudflare. Forcing the internal resolver fixes discovery; the internal
  # CA is already trusted, so nothing else was needed.
  networking.nameservers = [ vm.gateway ];
  services.resolved.settings.Resolve.FallbackDNS = [ ];

  users.groups.seaweed = { };
  users.users.seaweed = {
    isSystemUser = true;
    group = "seaweed";
    home = "/var/lib/seaweedfs";
    createHome = true;
  };

  environment.systemPackages = [ pkgs.seaweedfs ];

  networking.firewall.allowedTCPPorts = [
    ports.s3
    ports.filer
    (ports.filer + 10000) # filer gRPC (SubscribeMetadata for s3-jetstream)
    ports.master
    ports.volume
  ];

  environment.etc."seaweedfs/filer.toml".text = ''
    [filer.options]
    recursive_delete = false

    [leveldb2]
    enabled = true
    dir = "${filerDir}/leveldb2"
  '';

  systemd.tmpfiles.rules = [
    "d /etc/seaweedfs 0755 root root -"
    "d /var/lib/seaweedfs 0750 seaweed seaweed -"
    "d ${masterDir} 0750 seaweed seaweed -"
    "d ${filerDir} 0750 seaweed seaweed -"
    "d ${dataRoot} 0755 seaweed seaweed -"
    "d ${activeDataRoot} 0750 seaweed seaweed -"
    "d ${volumeDir} 0750 seaweed seaweed -"
    "d ${indexDir} 0750 seaweed seaweed -"
    "d ${secretDir} 0750 seaweed seaweed -"
  ];

  systemd.services.seaweedfs-master = {
    description = "SeaweedFS Master";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    serviceConfig = {
      Type = "simple";
      User = "seaweed";
      Group = "seaweed";
      WorkingDirectory = masterDir;
      ExecStart = ''
        ${weed} master \
          -ip=${vm.ip} \
          -port=${toString ports.master} \
          -mdir=${masterDir} \
          -volumeSizeLimitMB=30000
      '';
      Restart = "always";
      RestartSec = "2s";
    };
  };

  systemd.services.seaweedfs-volume = {
    description = "SeaweedFS Volume";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "seaweedfs-master.service" ];
    wants = [ "network-online.target" "seaweedfs-master.service" ];

    # All 400 volume slots were allocated while 7.52 TB (58.6%) of the backing
    # disk remained free (aether-db-dumps held 175 partly-filled volumes), leaving
    # mingus-clips unable to allocate a writable volume (HTTP 500). Raise slot
    # headroom to 800 and keep the 10% free-space guard below as the real cap.

    serviceConfig = {
      Type = "simple";
      User = "seaweed";
      Group = "seaweed";
      ExecStartPre = [
        "${pkgs.coreutils}/bin/test -d ${volumeDir}"
        "${pkgs.coreutils}/bin/test -d ${indexDir}"
      ];
      ExecStart = ''
        ${weed} volume \
          -ip=${vm.ip} \
          -port=${toString ports.volume} \
          -mserver=${vm.ip}:${toString ports.master} \
          -dir=${volumeDir} \
          -disk=hdd \
          -dir.idx=${indexDir} \
          -max=800 \
          -minFreeSpace=10
      '';
      Restart = "always";
      RestartSec = "2s";
    };
  };

  systemd.services.seaweedfs-filer = {
    description = "SeaweedFS Filer";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "seaweedfs-master.service" "seaweedfs-volume.service" ];
    wants = [ "network-online.target" "seaweedfs-master.service" "seaweedfs-volume.service" ];

    serviceConfig = {
      Type = "simple";
      User = "seaweed";
      Group = "seaweed";
      WorkingDirectory = filerDir;
      ExecStartPre = "${pkgs.coreutils}/bin/test -d ${filerDir}";
      ExecStart = ''
        ${weed} filer \
          -ip=${vm.ip} \
          -port=${toString ports.filer} \
          -master=${vm.ip}:${toString ports.master} \
          -defaultStoreDir=${filerDir}
      '';
      Restart = "always";
      RestartSec = "2s";
    };
  };

  systemd.services.seaweedfs-s3 = {
    description = "SeaweedFS S3 Gateway";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "seaweedfs-filer.service" ];
    wants = [ "network-online.target" "seaweedfs-filer.service" ];

    serviceConfig = {
      Type = "simple";
      User = "seaweed";
      Group = "seaweed";
      ExecStartPre = "${pkgs.coreutils}/bin/test -f ${s3Config}";
      ExecStart = s3Start;
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      Restart = "always";
      RestartSec = "2s";
    };
  };
}
