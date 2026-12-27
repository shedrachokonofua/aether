# Zeek Network Security Monitor (Metatron 10-package NDR + PQC wire telemetry)
# Two sensors from the same image and site policy, each in promiscuous mode:
#   zeek       ens19, VyOS mirror (vmbr_mirror)      logs /var/lib/zeek/logs
#              sensor "ids-stack-ens19"
#   zeek-span  ens20, rack switch mirror of port 1,  logs /var/lib/zeek-span/logs
#              the GigaHub uplink (vmbr_span, see     sensor "ids-stack-span"
#              ansible/playbooks/rack_switch/)
# Logs are JSON for OTEL ingestion; both land in the zeek database, told apart
# by zeek.conn.sensor (clickhouse/30-zeek-sensor.sql).
#
# Estate scanner (docs/exploration/estate-scanning.md):
# Do NOT blanket-exclude the scanner source IP (config/vm.yml estate_scanner.ip,
# currently 10.0.2.13). Expected closed/timeout authorized probes are aggregated
# into ClickHouse estate_scan.probe_aggregates; successful handshakes, unexpected
# responses, off-schedule, and out-of-scope scanner traffic must remain visible
# in Zeek evidence. OTEL filter / MV wiring lands in Phase 1–2 after the guest
# exists. VyOS mirrors eth1 only — same-L2 VLAN 2 probes may not appear here.
{ config, lib, pkgs, ... }:

let
  zeekContext = pkgs.runCommand "aether-zeek-context" { } ''
    mkdir -p $out
    cp ${./zeek.Dockerfile} $out/Dockerfile
  '';

  # Content-addressed local tag: rebuilds only when zeek.Dockerfile changes;
  # subsequent boots require zero outbound network access.
  zeekImage = "localhost/aether-zeek:${builtins.substring 0 12 (builtins.baseNameOf zeekContext)}";
in
{
  # Zeek JSON logs with proper parsing (extracts fields into LogAttributes)
  aether.otel-agent.jsonFilelogs.zeek = {
    include = [ "/var/lib/zeek/logs/*.log" "/var/lib/zeek/logs/**/*.log" ];
    exclude = [ "/var/lib/zeek/logs/stats.log" ];
    timestampField = "ts";
    resourceAttributes = {
      "log.source" = "zeek";
      "zeek.sensor" = "ids-stack-ens19";
    };
    retryOnFailure = { enabled = true; max_elapsed_time = 0; };
  };

  # The span sensor sees the MGMT network's traffic to and from the GigaHub.
  # The router's PPPoE session crosses the same port and the VyOS mirror
  # already shows that traffic decapsulated, so the capture filter drops PPPoE
  # (discovery and session) here instead of counting those flows twice.
  aether.otel-agent.jsonFilelogs.zeek-span = {
    include = [ "/var/lib/zeek-span/logs/*.log" "/var/lib/zeek-span/logs/**/*.log" ];
    exclude = [ "/var/lib/zeek-span/logs/stats.log" ];
    timestampField = "ts";
    resourceAttributes = {
      "log.source" = "zeek";
      "zeek.sensor" = "ids-stack-span";
    };
    retryOnFailure = { enabled = true; max_elapsed_time = 0; };
  };

  # Declarative Metatron Zeek site policy (10 packages + PQ TLS/SSH/X509/DHCP/ARP)
  environment.etc."zeek/site/metatron.zeek" = {
    source = ./metatron.zeek;
    mode = "0444";
  };

  # Data directories for Zeek
  systemd.tmpfiles.rules = [
    "d /var/lib/zeek 0755 root root -"
    "d /var/lib/zeek/logs 0755 root root -"
    "d /var/lib/zeek/spool 0755 root root -"
    "d /var/lib/zeek-span 0755 root root -"
    "d /var/lib/zeek-span/logs 0755 root root -"
    "d /var/lib/zeek-span/spool 0755 root root -"
  ];

  # Build the 10-package Metatron Zeek container image whenever Dockerfile changes
  systemd.services.zeek-image = {
    description = "Build the Metatron 10-package Zeek container image";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ config.virtualisation.podman.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "30min";
      Restart = "on-failure";
      RestartSec = "30";
    };
    unitConfig.StartLimitIntervalSec = 0;
    script = ''
      podman image exists ${zeekImage} || podman build --pull=missing -t ${zeekImage} ${zeekContext}
    '';
  };

  # Set ens19 (mirror interface) to promiscuous mode on boot
  systemd.services.zeek-interface-setup = {
    description = "Configure ens19 for Zeek packet capture";
    after = [ "network-online.target" "sys-subsystem-net-devices-ens19.device" ];
    wants = [ "network-online.target" ];
    requires = [ "sys-subsystem-net-devices-ens19.device" ];
    wantedBy = [ "multi-user.target" ];
    before = [ "zeek.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.iproute2}/bin/ip link set ens19 up promisc on";
      ExecStop = "${pkgs.iproute2}/bin/ip link set ens19 promisc off";
    };
  };

  # Zeek container via quadlet
  virtualisation.quadlet.containers.zeek = {
    autoStart = true;
    containerConfig = {
      image = zeekImage;
      pull = "never";
      volumes = [
        "/var/lib/zeek/logs:/logs:Z"
        "/var/lib/zeek/spool:/var/spool/zeek:Z"
        "/etc/zeek/site/metatron.zeek:/usr/local/zeek/share/zeek/site/metatron.zeek:ro,Z"
      ];
      # 2026-09-14: the mirror copies same-host VM frames before their offloaded
      # TCP checksums exist — 2,900 of 6,000 sampled TCP packets on the IDS tap
      # were "cksum incorrect" — and Zeek drops those silently, which showed up
      # as 41–63% CaptureLoss. -C ignores checksums. Pcap::snaplen=65535 keeps
      # GSO super-frames whole (48,251 truncated_tcp_payload weirds/day at the
      # default 9,216).
      exec = "zeek -C -i ens19 local metatron.zeek LogAscii::use_json=T Log::default_rotation_interval=1day Pcap::snaplen=65535";
      podmanArgs = [
        "--network=host"
        "--cap-add=NET_ADMIN"
        "--cap-add=NET_RAW"
        "--workdir=/logs"
        "--env=ZEEK_INTERFACE=ens19"
      ];
    };
    serviceConfig = {
      Restart = "always";
      RestartSec = "10";
    };
    unitConfig = {
      Description = "Zeek Network Security Monitor (Metatron 10-package stack)";
      After = [ "zeek-image.service" "zeek-interface-setup.service" ];
      Requires = [ "zeek-image.service" "zeek-interface-setup.service" ];
    };
  };

  # Span sensor (see the header): ens20 on vmbr_span.
  systemd.services.zeek-span-interface-setup = {
    description = "Configure ens20 for Zeek packet capture (rack switch mirror)";
    after = [ "network-online.target" "sys-subsystem-net-devices-ens20.device" ];
    wants = [ "network-online.target" ];
    requires = [ "sys-subsystem-net-devices-ens20.device" ];
    wantedBy = [ "multi-user.target" ];
    before = [ "zeek-span.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.iproute2}/bin/ip link set ens20 up promisc on";
      ExecStop = "${pkgs.iproute2}/bin/ip link set ens20 promisc off";
    };
  };

  virtualisation.quadlet.containers.zeek-span = {
    autoStart = true;
    containerConfig = {
      image = zeekImage;
      pull = "never";
      volumes = [
        "/var/lib/zeek-span/logs:/logs:Z"
        "/var/lib/zeek-span/spool:/var/spool/zeek:Z"
        "/etc/zeek/site/metatron.zeek:/usr/local/zeek/share/zeek/site/metatron.zeek:ro,Z"
      ];
      # Same flags as zeek above, plus the PPPoE capture filter.
      exec = ''zeek -C -i ens20 -f "not (pppoed or pppoes)" local metatron.zeek LogAscii::use_json=T Log::default_rotation_interval=1day Pcap::snaplen=65535'';
      podmanArgs = [
        "--network=host"
        "--cap-add=NET_ADMIN"
        "--cap-add=NET_RAW"
        "--workdir=/logs"
        "--env=ZEEK_INTERFACE=ens20"
      ];
    };
    serviceConfig = {
      Restart = "always";
      RestartSec = "10";
    };
    unitConfig = {
      Description = "Zeek span sensor (rack switch mirror of the GigaHub uplink)";
      After = [ "zeek-image.service" "zeek-span-interface-setup.service" ];
      Requires = [ "zeek-image.service" "zeek-span-interface-setup.service" ];
    };
  };

  # Restart Zeek automatically when metatron.zeek changes
  systemd.services.zeek.restartTriggers = [ ./metatron.zeek ];
  systemd.services.zeek-span.restartTriggers = [ ./metatron.zeek ];

  # Cleanup old Zeek logs (OTEL ingests them quickly, 24h retention is plenty)
  systemd.services.zeek-log-cleanup = {
    description = "Clean up old Zeek log files";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.findutils}/bin/find /var/lib/zeek/logs /var/lib/zeek-span/logs -name '*.log' -mtime +1 -delete";
    };
  };
  systemd.timers.zeek-log-cleanup = {
    description = "Timer for Zeek log cleanup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };
}
