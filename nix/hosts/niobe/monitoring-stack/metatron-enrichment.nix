# Metatron estate updates sync timer on monitoring-stack (NixOS):
#   - metatron-sync-estate-updates.{service,timer}: 15-minute 100% agentless
#     patch & identity sync (PVE API, PBS API, Fleet API, VyOS/OTel NixOS attrs,
#     config/updates.yml policy, flake.lock pins, endoflife.date, identity_history)
#     powered by the pinned static-pie Rust `metatron-edge` binary.
#
# Note: `metatron-refresh-dicts` and `metatron-sync-tailscale` migrated to
# first-class Kubernetes CronJobs in `helm_release.metatron` (`enrichment.*`).
{ config, lib, pkgs, facts, ... }:

let
  rehearsal = config.aether.monitoring-stack.rehearsal;
  ports = facts.vm.monitoring_stack.ports;
  updatesJson = pkgs.runCommand "metatron-updates-policy.json" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    yq -o=json ${../../../../config/updates.yml} > "$out"
  '';
  flakeLockFile = ../../../../flake.lock;

  metatronEdge = pkgs.stdenvNoCC.mkDerivation {
    pname = "metatron-edge";
    version = "c7a849cf756c59ebd5e21de3bce2c58662be5c4d";
    src = pkgs.fetchurl {
      url = "https://gitlab.home.shdr.ch/api/v4/projects/so%2Fmetatron/packages/generic/metatron-edge/c7a849cf756c59ebd5e21de3bce2c58662be5c4d/metatron-edge-linux-amd64";
      sha256 = "d8bfbca2f3e5a659d3d92e75d3d87652c36e569ac978496fee6a2429ac97e484";
    };
    dontUnpack = true;
    installPhase = "install -Dm0755 $src $out/bin/metatron-edge";
  };

  kv = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} }}{{ end }}'';
in
{
  aether.openbao-agent.templates = {
    "metatron-clickhouse-admin.pw" = {
      contents = kv "monitoring-stack" "clickhouse_password";
      perms = "0400";
    };
  };

  systemd.services.metatron-sync-estate-updates = {
    description = "Agentless Metatron patch management (PVE/PBS/Fleet/OTel/VyOS) & identity sync";
    after = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    wants = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    unitConfig.ConditionPathExists = "/run/secrets/metatron-clickhouse-admin.pw";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.concatStringsSep " " [
        "${metatronEdge}/bin/metatron-edge"
        "sync-estate-updates"
        "--clickhouse-url" "http://127.0.0.1:${toString ports.clickhouse}"
        "--clickhouse-user" "aether"
        "--clickhouse-password-file" "/run/secrets/metatron-clickhouse-admin.pw"
        "--pve-env-file" "/run/secrets/pve-exporter.env"
        "--pbs-env-file" "/run/secrets/pbs-exporter.env"
        "--fleet-env-file" "/run/secrets/fleet-admin.env"
        "--fleet-url" "http://127.0.0.1:${toString ports.fleet}"
        "--updates-config" "${updatesJson}"
        "--flake-lock" "${flakeLockFile}"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      MemoryMax = "256M";
      CPUQuota = "30%";
      Nice = 15;
    };
  };

  systemd.timers.metatron-sync-estate-updates = lib.mkIf (!rehearsal) {
    description = "15-minute agentless sync of estate patch observations & identity history";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "15min";
      AccuracySec = "30s";
    };
  };
}
