# Metatron enrichment timers on monitoring-stack (NixOS):
#   1. metatron-refresh-dicts.{service,timer}: daily refresh of the free
#      ClickHouse threat/context enrichment dictionaries + CISA KEV & FIRST EPSS v4.
#   2. metatron-sync-tailscale.{service,timer}: 5-minute sync of Tailscale peer
#      inventory and ML-KEM-768 hybrid-pq posture into
#      metatron.tailscale_devices_history + metatron.tailscale_devices_dict.
#   3. metatron-sync-estate-updates.{service,timer}: 15-minute 100% agentless
#      patch & identity sync (PVE API, PBS API, Fleet API, VyOS/OTel NixOS attrs,
#      config/updates.yml policy, flake.lock pins, endoflife.date, identity_history).
#
# All scripts use Python 3 stdlib only and read credentials rendered by
# vault-agent from kv/aether/monitoring-stack under /run/secrets/.
{ config, lib, pkgs, facts, ... }:

let
  rehearsal = config.aether.monitoring-stack.rehearsal;
  ports = facts.vm.monitoring_stack.ports;
  scriptsDir = ../../../../scripts;
  updatesJson = pkgs.runCommand "metatron-updates-policy.json" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    yq -o=json ${../../../../config/updates.yml} > "$out"
  '';
  flakeLockFile = ../../../../flake.lock;

  kv = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} }}{{ end }}'';
in
{
  aether.openbao-agent.templates = {
    "metatron-clickhouse-admin.pw" = {
      contents = kv "monitoring-stack" "clickhouse_password";
      perms = "0400";
    };
    "metatron-tailscale-oauth.id" = {
      contents = kv "monitoring-stack" "tailscale_cloud_audit_client_id";
      perms = "0400";
    };
    "metatron-tailscale-oauth.secret" = {
      contents = kv "monitoring-stack" "tailscale_cloud_audit_client_secret";
      perms = "0400";
    };
    "metatron-ipinfo.token" = {
      contents = kv "monitoring-stack" "ipinfo_lite_token";
      perms = "0400";
    };
  };

  systemd.services.metatron-refresh-dicts = {
    description = "Metatron 10-dictionary ClickHouse threat/context refresh";
    after = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    wants = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    unitConfig.ConditionPathExists = "/run/secrets/metatron-clickhouse-admin.pw";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.python3}/bin/python3"
        "${scriptsDir}/metatron-refresh-dicts.py"
        "--clickhouse-url" "http://127.0.0.1:${toString ports.clickhouse}"
        "--clickhouse-user" "aether"
        "--clickhouse-password-file" "/run/secrets/metatron-clickhouse-admin.pw"
        "--ipinfo-token-file" "/run/secrets/metatron-ipinfo.token"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      MemoryMax = "768M";
      CPUQuota = "50%";
      Nice = 15;
    };
  };

  systemd.timers.metatron-refresh-dicts = lib.mkIf (!rehearsal) {
    description = "Daily refresh of Metatron 10 free ClickHouse enrichment dictionaries";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:15:00";
      RandomizedDelaySec = "15m";
      Persistent = true;
    };
  };

  systemd.services.metatron-sync-tailscale = {
    description = "Metatron Tailscale peer & hybrid-pq status sync to ClickHouse";
    after = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    wants = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    unitConfig.ConditionPathExists = [
      "/run/secrets/metatron-clickhouse-admin.pw"
      "/run/secrets/metatron-tailscale-oauth.id"
      "/run/secrets/metatron-tailscale-oauth.secret"
    ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.python3}/bin/python3"
        "${scriptsDir}/metatron-sync-tailscale.py"
        "--oauth-client-id-file" "/run/secrets/metatron-tailscale-oauth.id"
        "--oauth-client-secret-file" "/run/secrets/metatron-tailscale-oauth.secret"
        "--clickhouse-url" "http://127.0.0.1:${toString ports.clickhouse}"
        "--clickhouse-user" "aether"
        "--clickhouse-password-file" "/run/secrets/metatron-clickhouse-admin.pw"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      MemoryMax = "128M";
      CPUQuota = "20%";
      Nice = 15;
    };
  };

  systemd.timers.metatron-sync-tailscale = lib.mkIf (!rehearsal) {
    description = "5-minute sync of Tailscale peers & hybrid-pq status to ClickHouse";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      AccuracySec = "15s";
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
        "${pkgs.python3}/bin/python3"
        "${scriptsDir}/metatron-sync-estate-updates.py"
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
