# Suricata network IDS
#
# Reads the same mirrored trunk traffic as Zeek (ens19, promiscuous; see
# zeek.nix). EVE JSON is written to /var/log/suricata and shipped by the OTel
# agent with log.source=suricata. The monitoring stack routes that source to
# the ClickHouse `suricata` database; nothing downstream depends on which host
# the events come from.
#
# History: Suricata ran on this VM until 2026-01-09, then on the VyOS router
# (`set service suricata`) to make room for Wazuh. Wazuh left in 2026-11, and
# VyOS dropped its Suricata service with the scutum line (Stream 2026.11,
# installed on the router on 2026-12-05), so it is back here.
#
# Estate scanner (docs/exploration/estate-scanning.md): do not add a blanket
# suppress/exclude for estate_scanner.ip (10.0.2.13). Expected failed
# authorized probes aggregate into ClickHouse estate_scan.probe_aggregates;
# retain successful, unexpected, off-schedule, and out-of-scope scanner
# traffic.
{ config, lib, pkgs, ... }:

let
  # config/vm.yml: ids_stack.ports.suricata_metrics
  metricsPort = 9917;
in
{
  services.suricata = {
    enable = true;

    # ET Open only: the rule set the router loaded (`update suricata` on VyOS
    # is suricata-update with its default source). The module's default list
    # adds eight more sources; the alert rules and the severity soak were
    # tuned against ET Open.
    enabledSources = [ "et/open" ];

    # Suricata's own event rules for parsers that stay off (the default for
    # both, here and on the router). A rule for a disabled parser cannot be
    # loaded, and the unit's start-up test (`suricata -T`) treats that as
    # fatal: with the eight Modbus rules left in, the service never started.
    disabledRules = [
      "group:dnp3-events.rules"
      "group:modbus-events.rules"
    ];

    settings = {
      # HOME_NET keeps the module default (10/8, 172.16/12, 192.168/16), the
      # same three ranges the router declared.

      af-packet = [
        {
          interface = "ens19";
          cluster-id = 99;
          cluster-type = "cluster_flow";
          defrag = true;
          tpacket-v3 = true;
          # Room for bursts on the mirror (the router playbook set the same).
          ring-size = 16384;
          # The mirror copies same-host VM frames before their offloaded TCP
          # checksums exist (measured for Zeek on 2026-09-14, see zeek.nix).
          # With validation on, those packets are dropped without a trace.
          checksum-checks = false;
        }
      ];
      stream.checksum-validation = false;

      # The ClickHouse tls view reads ja3/ja3s.
      app-layer.protocols.tls = {
        enabled = "yes";
        ja3-fingerprints = "yes";
      };

      outputs = [
        {
          eve-log = {
            enabled = true;
            filetype = "regular";
            # One file an hour; suricata-log-cleanup below removes old ones.
            filename = "eve-%Y-%m-%d-%H.json";
            rotate-interval = "hour";
            # The event types the typed ClickHouse tables and dashboards
            # consume. Keep flow for the pipeline stall check and
            # alert/anomaly/drop for security evidence. Do not enable netflow:
            # it duplicates flow records.
            types = [
              { alert.tagged-packets = true; }
              "anomaly"
              "drop"
              "flow"
              "dns"
              { http.extended = true; }
              { tls.extended = true; }
            ];
          };
        }
      ];
    };
  };

  # Capture starts once the mirror interface is up and promiscuous.
  systemd.services.suricata = {
    after = [ "zeek-interface-setup.service" ];
    wants = [ "zeek-interface-setup.service" ];
  };

  # EVE JSON to the monitoring stack. Same record shape the router's collector
  # sent: json_parser puts the EVE fields into log attributes, nested objects
  # arrive in ClickHouse as JSON strings.
  aether.otel-agent.jsonFilelogs.suricata = {
    include = [ "/var/log/suricata/eve-*.json" ];
    timestampField = "timestamp";
    timestampLayoutType = "gotime";
    timestampLayout = "2006-01-02T15:04:05.000000-0700";
    resourceAttributes."log.source" = "suricata";
  };

  # Engine counters (capture drops, alert rate, rules loaded) as metrics. The
  # router's exporter used to publish these as vyos_suricata_*; Suricata itself
  # only offers them on its command socket.
  systemd.services.suricata-exporter = {
    description = "Suricata counters as Prometheus metrics";
    wantedBy = [ "multi-user.target" ];
    after = [ "suricata.service" ];
    serviceConfig = {
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.python3}/bin/python3"
        "${./suricata-exporter.py}"
        "--socket ${config.services.suricata.settings.unix-command.filename}"
        "--listen-port ${toString metricsPort}"
      ];
      # The command socket is mode 0660, owned by Suricata's user.
      User = config.services.suricata.settings.run-as.user;
      Group = config.services.suricata.settings.run-as.group;
      Restart = "always";
      RestartSec = 5;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" ];
      MemoryMax = "64M";
    };
  };
  aether.otel-agent.prometheusScrapeConfigs = [
    { job_name = "suricata"; scrape_interval = "30s"; targets = [ "127.0.0.1:${toString metricsPort}" ]; }
  ];

  # The OTel agent ingests within seconds; a day of files is the buffer for a
  # collector outage.
  systemd.services.suricata-log-cleanup = {
    description = "Clean up old Suricata EVE files";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.findutils}/bin/find /var/log/suricata -name 'eve-*.json' -mmin +1440 -delete";
    };
  };
  systemd.timers.suricata-log-cleanup = {
    description = "Timer for Suricata EVE cleanup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };
}
