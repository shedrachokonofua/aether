# Metatron Zero-False-Positive Internal Canaries Module
#
# Provides two lateral-movement / LAN poisoning tripwires:
# 1. sshesame (Go SSH honeypot): listens on a dedicated decoy port (default 2222)
#    and logs every connection, auth attempt, and fake-shell command as JSON.
#    Any hit on an internal LAN or tailnet canary is a high-signal lateral alarm.
# 2. Passive Responder -A (Analyze-only): listens passively for LLMNR, NBT-NS,
#    and mDNS name-resolution poisoning / credential-coercion activity.
#    HARD INVARIANT: ALWAYS runs in analyze-only mode (-A) AND generates a
#    Responder.conf with every active poisoner/server explicitly Off.
#    NEVER answers queries or poisons hosts on the LAN.
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.aether.metatron-canaries;

  sshesameConfig = pkgs.writeText "sshesame.yaml" ''
    server:
      listen_address: "${cfg.sshesame.listenAddress}"
      host_keys:
        - /var/lib/sshesame/host_ed25519_key
    logging:
      file: "/var/log/metatron-canaries/sshesame.json"
      json: true
      timestamps: true
      debug: false
      split_host_port: true
      metrics_address: "${cfg.sshesame.metricsAddress}"
    auth:
      max_tries: 5
      no_auth: false
      # sshesame's commands.go is 100% synthetic Go with zero OS execution:
      # accepting password and public-key auth captures full post-auth attacker
      # commands, lateral recon, and dropped payloads instead of bouncing them
      # at the banner. Strictly LAN-bound (asserted below).
      password_auth:
        enabled: true
        accepted: true
      public_key_auth:
        enabled: true
        accepted: true
      keyboard_interactive_auth:
        enabled: true
        accepted: false
    ssh_proto:
      version: "${cfg.sshesame.banner}"
      banner: "${cfg.sshesame.motd}"
  '';

  # Defense-in-depth Responder.conf: every active server/poisoner is hard Off
  # even though the service ALSO unconditionally passes `-A` (analyze-only).
  responderAnalyzeConf = pkgs.writeText "Responder-analyze.conf" ''
    [Responder Core]
    SQL = Off
    SMB = Off
    RDP = Off
    Kerberos = Off
    FTP = Off
    POP = Off
    SMTP = Off
    IMAP = Off
    HTTP = Off
    HTTPS = Off
    DNS = Off
    LDAP = Off
    DCERPC = Off
    WINRM = Off
    SNMP = Off
    MQTT = Off
    ProxyAuth = Off

    Analyze = On
    AutoIgnoreAfterSuccess = On
    CaptureMultipleCredentials = Off
    CaptureMultipleHashFromSameHost = Off

    SessionLog = /var/log/metatron-canaries/responder/Responder-Session.log
    PoisonersLog = /var/log/metatron-canaries/responder/Poisoners-Session.log
    AnalyzeLog = /var/log/metatron-canaries/responder/Analyzer-Session.log
    ResponderConfigDump = /var/log/metatron-canaries/responder/Config-Responder.log
  '';

  listenParts = lib.splitString ":" cfg.sshesame.listenAddress;
  listenHost = lib.concatStringsSep ":" (lib.init listenParts);
  listenPort = lib.toInt (lib.last listenParts);
  isLanOrLoopback = host:
    lib.hasPrefix "10." host
    || lib.hasPrefix "192.168." host
    || lib.hasPrefix "127." host
    || builtins.match "^172\\.(1[6-9]|2[0-9]|3[0-1])\\..*" host != null
    || host == "[::1]";
  isLoopbackAddr = addr:
    lib.hasPrefix "127.0.0.1:" addr || lib.hasPrefix "[::1]:" addr;
in
{
  options.aether.metatron-canaries = {
    sshesame = {
      enable = mkEnableOption "sshesame Go SSH lateral-movement honeypot canary";

      listenAddress = mkOption {
        type = types.str;
        default = "127.0.0.1:2222";
        description = ''
          LAN-bound address:port for the sshesame decoy SSH listener (must be an
          RFC1918 LAN IP or loopback — never 0.0.0.0 or a WAN address, and never
          port 22 which is reserved for the real OpenSSH daemon).
        '';
      };

      metricsAddress = mkOption {
        type = types.str;
        default = "127.0.0.1:9442";
        description = ''
          Loopback-only address:port for sshesame Prometheus metrics
          (scraped by the local OTel agent).
        '';
      };

      openFirewall = mkOption {
        type = types.bool;
        default = true;
        description = "Open the sshesame canary TCP port in the host firewall.";
      };

      banner = mkOption {
        type = types.str;
        default = "SSH-2.0-OpenSSH_9.9";
        description = "SSH protocol version banner presented by the canary.";
      };

      motd = mkOption {
        type = types.str;
        default = "Authorized infrastructure access only.";
        description = "Pre-auth SSH banner presented by the canary.";
      };
    };

    responderAnalyze = {
      enable = mkEnableOption "passive Responder -A (analyze-only) LLMNR/NBT-NS/mDNS canary";

      interface = mkOption {
        type = types.str;
        default = "ens18";
        description = ''
          Network interface with an assigned IPv4 address for passive
          Responder -A monitoring. (Do not point at an IP-less mirror tap like
          ens19; Responder requires an IP on -I. Zeek mdns/arp cover ens19.)
        '';
      };
    };
  };

  config = mkIf (cfg.sshesame.enable || cfg.responderAnalyze.enable) {
    assertions = [
      {
        assertion = !cfg.sshesame.enable || listenPort != 22;
        message = "aether.metatron-canaries.sshesame.listenAddress must not use port 22 (collides with real sshd).";
      }
      {
        assertion = !cfg.sshesame.enable || isLanOrLoopback listenHost;
        message = "aether.metatron-canaries.sshesame.listenAddress (${cfg.sshesame.listenAddress}) must bind strictly to an RFC1918 LAN IP or loopback (never 0.0.0.0 or WAN).";
      }
      {
        assertion = !cfg.sshesame.enable || isLoopbackAddr cfg.sshesame.metricsAddress;
        message = "aether.metatron-canaries.sshesame.metricsAddress (${cfg.sshesame.metricsAddress}) must bind strictly to localhost (127.0.0.1 or [::1]).";
      }
    ];

    users.groups.metatron-canary = { };
    users.users.metatron-canary = {
      isSystemUser = true;
      group = "metatron-canary";
      home = "/var/lib/sshesame";
      description = "Metatron unprivileged canary service account";
    };

    systemd.tmpfiles.rules = [
      "d /var/log/metatron-canaries 0750 metatron-canary metatron-canary -"
      "d /var/log/metatron-canaries/responder 0750 root root -"
      "d /var/lib/sshesame 0700 metatron-canary metatron-canary -"
      "d /var/lib/responder-analyze 0750 root root -"
    ];

    # --- sshesame SSH honeypot canary ---
    networking.firewall.allowedTCPPorts = mkIf (cfg.sshesame.enable && cfg.sshesame.openFirewall) [
      listenPort
    ];

    aether.otel-agent.jsonFilelogs = mkIf cfg.sshesame.enable {
      metatron_sshesame = {
        include = [ "/var/log/metatron-canaries/sshesame.json" ];
        timestampField = null;
        resourceAttributes = {
          "log.source" = "metatron_canary";
          "metatron.canary" = "sshesame";
        };
      };
    };

    aether.otel-agent.prometheusScrapeConfigs = mkIf cfg.sshesame.enable (lib.mkAfter [
      {
        job_name = "metatron-sshesame";
        scrape_interval = "30s";
        metrics_path = "/metrics";
        targets = [ cfg.sshesame.metricsAddress ];
      }
    ]);

    systemd.services.sshesame-canary = mkIf cfg.sshesame.enable {
      description = "Metatron sshesame SSH lateral-movement canary";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      preStart = ''
        if [ ! -f /var/lib/sshesame/host_ed25519_key ]; then
          ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -N "" -f /var/lib/sshesame/host_ed25519_key >/dev/null
        fi
      '';
      serviceConfig = {
        User = "metatron-canary";
        Group = "metatron-canary";
        ExecStart = "${pkgs.sshesame}/bin/sshesame -config ${sshesameConfig}";
        Restart = "always";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [
          "/var/lib/sshesame"
          "/var/log/metatron-canaries"
        ];
        CapabilityBoundingSet = "";
        MemoryMax = "128M";
        CPUQuota = "20%";
      };
    };

    # --- Passive Responder -A (analyze-only, NEVER answering/poisoning) ---
    aether.otel-agent.filelog.patterns = mkIf cfg.responderAnalyze.enable [
      "/var/log/metatron-canaries/responder/Analyzer-Session.log"
    ];

    systemd.services.responder-analyze-canary = mkIf cfg.responderAnalyze.enable {
      description = "Metatron passive Responder -A (analyze-only, NEVER poisons)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.iproute2 ];
      preStart = ''
        install -m 0640 ${responderAnalyzeConf} /var/lib/responder-analyze/Responder.conf
      '';
      serviceConfig = {
        Type = "simple";
        WorkingDirectory = "/var/lib/responder-analyze";
        # -A (--analyze) MUST NEVER be removed: strictly passive observation.
        ExecStart = "${pkgs.responder}/bin/responder -I ${cfg.responderAnalyze.interface} -A -v";
        Restart = "always";
        RestartSec = "10s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [
          "/var/lib/responder-analyze"
          "/var/log/metatron-canaries/responder"
        ];
        CapabilityBoundingSet = [ "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" ];
        AmbientCapabilities = [ "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" ];
        MemoryMax = "256M";
        CPUQuota = "25%";
      };
    };
  };
}
