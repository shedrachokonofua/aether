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

  # Host- and subnet-scoped suppressions calibrated against live ClickHouse
  # suricata.alert + suricata.http evidence on 2026-12-08 (14d / 24h windows).
  # Rules stay globally enabled so WAN and out-of-scope LAN traffic still
  # alerts; suricata-exporter tracks suppressed hits via
  # suricata_alerts_suppressed_total. Never suppress estate_scanner (10.0.2.13).
  #
  # Intentionally NOT suppressed here:
  # - SID 2100498 (GPL ATTACK_RESPONSE id check returned root; 1,881/1,891
  #   hits/14d on TCP 6802/6810 between Proxmox Ceph OSDs 192.168.2.{202,204,205}
  #   and Talos nodes 10.0.3.{16,17,22}) and Heartbleed 2018377/2018378/2018373
  #   on the same ports: unencrypted Ceph OSD storage blocks (msgr2 crc mode).
  #   threshold.conf cannot filter by TCP port, so IP-level suppression would
  #   blind real HTTP/management responses on those hosts.
  thresholdFile = pkgs.writeText "suricata-threshold.conf" ''
    # 1. RFC1918 UPnP/SSDP discovery (UDP :1900 to VLAN gateways: home-gateway-stack
    #    10.0.2.2 Tailscale port-mapping discovery, 10.0.4.2, 10.0.4.52;
    #    measured 2026-12-08: 5,418 hits/14d, 1,834/24h, 0 WAN hits).
    #    SID 2019102 stays active for external/WAN sources.
    suppress gen_id 1, sig_id 2019102, track by_src, ip 10.0.0.0/8
    suppress gen_id 1, sig_id 2019102, track by_src, ip 192.168.0.0/16

    # 2. Apache 2.4.0 -> 2.4.55 HTTP Smuggling M1-M5 (CVE-2023-25690) on
    #    Caddy (10.0.2.2) -> GitLab (config/vm.yml gitlab.ip: 10.0.3.7:{80,5050})
    #    CI job trace streams (PATCH /api/v4/jobs/<id>/trace; measured 2026-12-08:
    #    1,169 hits/14d, 943/24h across M1/M2/M4/M5, 100% to 10.0.3.7; M3 2056425
    #    included for the same family). GitLab runs NGINX + Go Workhorse (no
    #    Apache). Scoped strictly by_dst to 10.0.3.7 so Nextcloud on 10.0.3.19
    #    (Apache) retains full CVE-2023-25690 coverage.
    suppress gen_id 1, sig_id 2056423, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2056424, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2056425, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2056426, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2056427, track by_dst, ip 10.0.3.7

    # 3. PHP php2shell Chunked/Multipart Request without Content-Length
    #    (CVE-2026-109618) on Caddy (10.0.2.2) -> GitLab (10.0.3.7:80) CI
    #    artifact uploads (POST /api/v4/jobs/<id>/artifacts; measured 2026-12-08:
    #    2,335 hits/14d, 1,388/24h, 99.8% of 14d and 100% of 72h). GitLab runs
    #    Ruby/Go/NGINX (no PHP). Scoped strictly by_dst to 10.0.3.7 so Nextcloud
    #    on 10.0.3.19 (PHP) retains full CVE-2026-109618 coverage.
    suppress gen_id 1, sig_id 2072551, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2072553, track by_dst, ip 10.0.3.7

    # 4. Post-TLS internal reverse-proxy cleartext credential rules (ET INFO
    #    Basic Auth 2006380, pass= 2012887, pwd= 2012888, pin= 2035089).
    #    Clients terminate TLS at Caddy (10.0.2.2), which proxies over internal
    #    HTTP to GitLab (10.0.3.7:{80,5050}: 864 hits/14d) and the K8s Gateway
    #    VIP (10.0.3.19:80: 284 hits/14d, incl. grok/turmeric/litellm/grafana
    #    JSON/SQL bodies). Scoped by_dst to those two internal backends so
    #    outbound cleartext credential leaks to WAN (including via 10.0.2.2's
    #    outbound proxy) still alert. (link 10.1.0.10 -> 10.0.2.2 moved to TLS
    #    :9444 in 05ccaea6 on 2026-12-07 22:06Z, so 10.0.2.2 is not suppressed.)
    suppress gen_id 1, sig_id 2006380, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2006380, track by_dst, ip 10.0.3.19
    suppress gen_id 1, sig_id 2012887, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2012887, track by_dst, ip 10.0.3.19
    suppress gen_id 1, sig_id 2012888, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2012888, track by_dst, ip 10.0.3.19
    suppress gen_id 1, sig_id 2035089, track by_dst, ip 10.0.3.7
    suppress gen_id 1, sig_id 2035089, track by_dst, ip 10.0.3.19

    # 5. ET USER_AGENTS Steam HTTP Client User-Agent (policy/AUP alert;
    #    measured 2026-12-08: 52 hits/14d, 25/24h, 100% from talos-neo 10.0.3.17
    #    Sunshine/Steam game-server pod fetching clientconfig.akamai.steamstatic.com).
    #    Scoped to GPU game nodes (talos-neo 10.0.3.17, fallback talos-smith
    #    10.0.3.22) and Personal VLAN (10.0.4.0/24); IoT/infra hosts still alert.
    suppress gen_id 1, sig_id 2028651, track by_src, ip 10.0.3.17
    suppress gen_id 1, sig_id 2028651, track by_src, ip 10.0.3.22
    suppress gen_id 1, sig_id 2028651, track by_src, ip 10.0.4.0/24
  '';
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
      # Progress MOVEit File Transfer Stage 4 (CVE-2023-34362, Windows IIS/.NET):
      # Aether runs no MOVEit, and OpenWebUI's chat-folders API
      # (GET /api/v1/folders/ and /api/v1/folders/shared on openwebui.home.shdr.ch
      # and ai.shdr.ch) trips this rule (measured 2026-12-08: 92 hits/24h).
      "2046195"
    ];

    settings = {
      # HOME_NET keeps the module default (10/8, 172.16/12, 192.168/16), the
      # same three ranges the router declared.
      threshold-file = "${thresholdFile}";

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
