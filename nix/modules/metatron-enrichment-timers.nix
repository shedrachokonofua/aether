# NixOS module for Metatron ClickHouse enrichment & Tailscale PQ sync timers.
# Ready for import into monitoring-stack once it migrates to NixOS.
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.aether.metatron-enrichment;
  refreshScript = ../../scripts/metatron-refresh-dicts.py;
  syncTailscaleScript = ../../scripts/metatron-sync-tailscale.py;
in
{
  options.aether.metatron-enrichment = {
    enable = mkEnableOption "Metatron ClickHouse enrichment dict refresh & Tailscale PQ sync timers";

    clickhouseUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:8123";
      description = "ClickHouse HTTP endpoint URL.";
    };

    clickhouseUser = mkOption {
      type = types.str;
      default = "aether";
      description = "ClickHouse writer user.";
    };

    clickhousePasswordFile = mkOption {
      type = types.str;
      default = "/run/secrets/clickhouse.password";
      description = "Path to file containing the ClickHouse writer password.";
    };

    ipinfoTokenFile = mkOption {
      type = types.str;
      default = "/run/secrets/ipinfo-lite.token";
      description = "Optional path to IPinfo Lite token (falls back to free iptoasn.com TSV if absent).";
    };

    tailscaleOAuthClientIdFile = mkOption {
      type = types.str;
      default = "/run/secrets/tailscale-cloud-audit.id";
      description = "Path to Tailscale cloud_audit OAuth client ID.";
    };

    tailscaleOAuthClientSecretFile = mkOption {
      type = types.str;
      default = "/run/secrets/tailscale-cloud-audit.secret";
      description = "Path to Tailscale cloud_audit OAuth client secret.";
    };

    dictsSchedule = mkOption {
      type = types.str;
      default = "*-*-* 04:15:00";
      description = "systemd OnCalendar schedule for 10-dictionary refresh.";
    };

    tailscaleInterval = mkOption {
      type = types.str;
      default = "5min";
      description = "Interval for Tailscale peer & hybrid-pq sync.";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.metatron-refresh-dicts = {
      description = "Metatron 10-dictionary ClickHouse threat/context refresh";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "${refreshScript}"
          "--clickhouse-url ${cfg.clickhouseUrl}"
          "--clickhouse-user ${cfg.clickhouseUser}"
          "--clickhouse-password-file ${cfg.clickhousePasswordFile}"
          "--ipinfo-token-file ${cfg.ipinfoTokenFile}"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        MemoryMax = "512M";
        CPUQuota = "50%";
        Nice = 15;
      };
    };

    systemd.timers.metatron-refresh-dicts = {
      description = "Daily refresh of Metatron 10 free ClickHouse enrichment dictionaries";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.dictsSchedule;
        RandomizedDelaySec = "15m";
        Persistent = true;
      };
    };

    systemd.services.metatron-sync-tailscale = {
      description = "Metatron Tailscale peer & hybrid-pq status sync to ClickHouse";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = {
        ConditionPathExists = [
          cfg.tailscaleOAuthClientIdFile
          cfg.tailscaleOAuthClientSecretFile
        ];
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "${syncTailscaleScript}"
          "--oauth-client-id-file ${cfg.tailscaleOAuthClientIdFile}"
          "--oauth-client-secret-file ${cfg.tailscaleOAuthClientSecretFile}"
          "--clickhouse-url ${cfg.clickhouseUrl}"
          "--clickhouse-user ${cfg.clickhouseUser}"
          "--clickhouse-password-file ${cfg.clickhousePasswordFile}"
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

    systemd.timers.metatron-sync-tailscale = {
      description = "Periodic sync of Tailscale peers & hybrid-pq status to ClickHouse";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.tailscaleInterval;
        AccuracySec = "15s";
      };
    };
  };
}
