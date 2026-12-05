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
  # The settings below were checked against 8.0.7 (stream, flow, HTTP parser;
  # see the comments on each). A flake change that moves the engine fails
  # here.
  assertions = [{
    assertion = config.services.suricata.package.version == "8.0.8";
    message = "Suricata is ${config.services.suricata.package.version}; ids-stack settings are checked against 8.0.8";
  }];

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
    # Both parsers are still off by default in 8.0.8 and both groups still
    # fail `-T` there; 8.0's new event groups (ldap, mdns, pgsql, pop3,
    # snmp, websocket, bittorrent) load, and its suricata-update does not
    # fetch them anyway.
    disabledRules = [
      "group:dnp3-events.rules"
      "group:modbus-events.rules"
      # Engine-event rules new in 8.0 that only add noise on this mirror
      # (measured 2026-12-05 in the first 15 minutes on 8.0.8): HTTP response
      # and request header repetition (192 and 27 alerts a minute, ordinary
      # web traffic) and unknown ethertype (52 a minute, frames the mirror
      # carries that are not IP). Every other 8.0 event rule stays on.
      "2221036"
      "2221035"
      "2200121"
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

      # The stock suricata.yaml's values for stream, flow and HTTP parsing.
      # The module builds the config from these settings alone, so whatever
      # is left out falls back to the engine's built-in value, and several of
      # those are not the stock ones (src/stream-tcp.c, src/stream-tcp.h,
      # src/app-layer-htp.h, src/flow-private.h; the same in 7.0.10 and
      # 8.0.7): reassembly depth is unlimited instead of 1 MiB, HTTP bodies
      # are inspected up to 4 KiB instead of 100 KiB, TCP flows time out
      # after 300 s instead of 600 s, and TCP urgent data is handled inline
      # instead of out-of-band.
      # Without the depth, the first 30 minutes here (2026-12-05) reassembled
      # every large download in full: 44,000 segments were refused at the
      # reassembly memory cap, 4% of packets were dropped at capture, and 23
      # flows produced 400,000 stream-event alerts.
      stream = {
        memcap = "64mb";
        # See checksum-checks above.
        checksum-validation = false;
        reassembly = {
          memcap = "256mb";
          depth = "1mb";
          toserver-chunk-size = 2560;
          toclient-chunk-size = 2560;
          randomize-chunk-size = true;
          # Stock since 8.0 (commented out in 7.0's file). The built-in
          # default, inline, leaves the CVE-2024-55629 evasion open; 8.0.8
          # fixes that default (#8990), 8.0.7 needs it set.
          urgent = {
            policy = "oob";
            oob-limit-policy = "drop";
          };
        };
      };
      flow = {
        memcap = "128mb";
        hash-size = 65536;
        prealloc = 10000;
        emergency-recovery = 30;
      };
      flow-timeouts = {
        default = {
          new = 30;
          established = 300;
          closed = 0;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-closed = 0;
          emergency-bypassed = 50;
        };
        tcp = {
          new = 60;
          established = 600;
          closed = 60;
          bypassed = 100;
          emergency-new = 5;
          emergency-established = 100;
          emergency-closed = 10;
          emergency-bypassed = 50;
        };
        udp = {
          new = 30;
          established = 300;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-bypassed = 50;
        };
        icmp = {
          new = 30;
          established = 300;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-bypassed = 50;
        };
      };
      app-layer.protocols.http = {
        enabled = "yes";
        # 8.0 replaced the libhtp C library with a Rust port built into
        # Suricata; the configuration keeps the libhtp.* names and keys
        # (src/app-layer-htp.c in 8.0.7).
        libhtp.default-config = {
          personality = "IDS";
          request-body-limit = "100kb";
          response-body-limit = "100kb";
          request-body-minimal-inspect-size = "32kb";
          request-body-inspect-window = "4kb";
          response-body-minimal-inspect-size = "40kb";
          response-body-inspect-window = "16kb";
          response-body-decompress-layer-limit = 2;
          http-body-inline = "auto";
          double-decode-path = false;
          double-decode-query = false;
        };
      };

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
            # it duplicates flow records. dns uses 8.0's default format,
            # version 3 (queries[] instead of a top-level rrname; responses
            # logged from the responder's side); the ClickHouse dns view
            # reads both layouts.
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
