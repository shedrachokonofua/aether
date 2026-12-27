# Monitoring stack (NixOS): ClickHouse (the single telemetry store), the
# central OpenTelemetry Collector, the blackbox, PVE and PBS exporters, the
# journal forwarder, the QSS and GigaHub exporters, Argos (staged, disabled)
# and Fleet.
#
# DRAFT, not created yet. Built to replace the Fedora guest of the same name
# (VM 1003, rootless podman pods `monitoring-stack` and `fleet`) and to run
# beside it at 10.0.2.19 until the switch, when it takes over 10.0.2.3.
#
# Versions: every container is pinned as tag@digest (the multi-arch index
# digest where the project publishes one), brought current on 2026-12-05:
# ClickHouse 26.8 LTS, collector 0.166.0, blackbox 0.29.1, Fleet 4.96.0 (see
# each file). Native packages would be older or built from source and move
# on every flake update.
# The host binaries (journal forwarder, QSS and GigaHub exporters) are the same
# pinned release files, checked against the same SHA-256.
#
# State: all of ClickHouse lives on the 2 TiB data disk (XFS, UUID below),
# reassigned from VM 1003 at the switch:
#   /var/lib/telemetry/clickhouse          -> /var/lib/telemetry/clickhouse (disk `telemetry`, otel.*)
#   /var/lib/telemetry/clickhouse-default  -> /var/lib/clickhouse (disk `default`: zeek, suricata,
#                                             network, argos, estate_scan, aether, turmeric, metrics,
#                                             system, access storage, metadata)
# On VM 1003 the second one is the `clickhouse_storage` podman volume on the
# root disk; it is copied onto the data disk on VM 1003 before the disk moves.
# Paths inside the container are unchanged, so no ClickHouse setting changes.
#
# Rehearsal (`aether.monitoring-stack.rehearsal = true`, the build state):
# no data disk, ClickHouse initialised empty from the repo schema, and the
# parts that act on shared devices or state (journal forwarder, QSS and GigaHub
# exporters, Argos) are not started. The switch commit sets it to false.
#
# Secrets Flow:
# - SOPS -> Terraform -> OpenBao kv/aether/{monitoring-stack,monitoring-stack-fleet,
#   monitoring-stack-probes,argos} -> vault-agent -> /run/secrets/
# - pki-journal-client -> a second vault-agent (role journal-forwarder, needs
#   the machine certificate CN monitoring-stack.home.shdr.ch) -> forwarder TLS
{ config, lib, pkgs, facts, ... }:

let
  cfg = config.aether.monitoring-stack;
in
{
  imports = [
    ../../modules/vm-hardware.nix
    ../../modules/vm-common.nix
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
    ../../modules/openbao-agent.nix
    ../../modules/osquery-agent.nix
    ../../modules/metatron-podman-trivy.nix
    ./clickhouse.nix
    ./metatron-enrichment.nix
    ./certspotter.nix
    ./collector.nix
    ./exporters.nix
    ./host-services.nix
    # Fleet (osquery manager), self-contained. Its future is undecided; drop
    # this line (and kv/aether/monitoring-stack-fleet) to remove it.
    ./fleet.nix
  ];

  options.aether.monitoring-stack.rehearsal = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Build state: no data disk, empty ClickHouse, and the services that act
      on shared devices or state are not started. False after the switch.
    '';
  };

  options.aether.monitoring-stack.gigahubObservations = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Write and ship the GigaHub exporter's host observations
      (log.source=gigahub_observations -> network.observations). Needs an
      exporter release newer than the pinned v0.2.0, whose config parser
      rejects the [observations] table (deny_unknown_fields). Keep false
      until that pin is bumped here and in ansible/roles/gigahub_exporter.
    '';
  };

  config = {
    # The cloud-init seed carries the build-time name; the Grafana rules match
    # ServiceName = 'monitoring-stack'.
    networking.hostName = "monitoring-stack";
    systemd.services.cloud-init-hostname.enable = false;
    services.cloud-init.settings.preserve_hostname = true;

    aether.step-ca-cert = {
      enable = true;
      onRenew = [ "vault-agent.service" ] ++ lib.optional (!cfg.rehearsal) "vault-agent-journal.service";
    };
    # Allow protected so/aether main CI (yuba-apply on management-stack) to
    # activate this host and run yuba-clickhouse-goose via short-lived step-ca
    # SSH user certs.
    aether.base.additionalPrincipals = [ "gitlab-ci/so/aether/main" ];
    aether.osquery-agent.enable = true;
    aether.metatron-podman-trivy.enable = true;

    time.timeZone = "America/Toronto";

    # --- Data disk --------------------------------------------------------------
    # VM 1003's /dev/vdb, XFS. By UUID, not by device name. Absent while
    # rehearsing; then the same paths are plain directories on the root disk.
    # nofail: a missing disk must not stop the host from booting (ssh, the node
    # agent and the alert path stay up); clickhouse.service refuses to start
    # without it (RequiresMountsFor plus the guard in clickhouse.nix).
    fileSystems."/var/lib/telemetry" = lib.mkIf (!cfg.rehearsal) {
      device = "/dev/disk/by-uuid/29796ed8-d219-493e-9cdb-8099c2cdb610";
      fsType = "xfs";
      options = [ "defaults" "noatime" "nofail" ];
    };
    # Weekly TRIM, as fstrim.timer on VM 1003 (the disk has discard=on).
    services.fstrim.enable = true;

    # One-time import at the first boot after the switch. VM 1003 stages its
    # root-disk state under /var/lib/telemetry/.migration on the data disk
    # before the disk moves (runbook); this unit puts it in place before the
    # services that own it start, then renames the staging directory so it
    # never runs again. It also gives the ClickHouse trees the image's UID 101
    # (they arrive owned by VM 1003's rootless-podman subordinate UID 524388).
    systemd.services.monitoring-stack-import = lib.mkIf (!cfg.rehearsal) {
      description = "Import VM 1003 state staged on the data disk (first boot after the switch)";
      wantedBy = [ "multi-user.target" ];
      before = [
        "clickhouse.service"
        "fleet-mysql.service"
        "fleet-redis.service"
        "otel-journal-gatewayd-forwarder.service"
        "qss-exporter.service"
        "gigahub-exporter.service"
        "opentelemetry-collector.service"
      ];
      unitConfig = {
        RequiresMountsFor = [ "/var/lib/telemetry" ];
        ConditionPathExists = "/var/lib/telemetry/.migration";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      path = [ pkgs.rsync pkgs.coreutils pkgs.findutils ];
      script = ''
        set -eu
        m=/var/lib/telemetry/.migration
        put() { if [ -d "$m/$1" ]; then mkdir -p "$2"; rsync -aH --numeric-ids --delete "$m/$1/" "$2/"; fi; }
        put fleet-mysql /var/lib/fleet/mysql
        put fleet-redis /var/lib/fleet/redis
        put journal-forwarder /var/lib/otel-journal-gatewayd-forwarder
        put qss-exporter /var/lib/qss-exporter
        put argos-release /var/lib/argos-release
        # Image users (mysql and redis are 999). The forwarder and QSS
        # directories are re-owned by systemd (StateDirectory) at unit start.
        chown -R 999:999 /var/lib/fleet/mysql /var/lib/fleet/redis
        for d in /var/lib/telemetry/clickhouse /var/lib/telemetry/clickhouse-default; do
          [ "$(stat -c %u "$d")" = 101 ] || chown -R 101:101 "$d"
        done
        mv "$m" "$m-imported-$(date -u +%Y%m%dT%H%M%SZ)"
      '';
    };

    virtualisation.podman.enable = true;
    # The API socket the node agent's podman_stats receiver reads.
    systemd.sockets.podman.wantedBy = [ "sockets.target" ];

    # --- Firewall ---------------------------------------------------------------
    # VM 1003 had no packet filter; every published pod port was reachable on
    # the LAN. Opened here: the ports with consumers off this host (live
    # connections and repo references, 2026-12-04). Not opened: 8888 (collector
    # self-metrics, bound to 127.0.0.1 inside the pod already, so
    # otel-metrics.home.shdr.ch answers 502 today), 8889 (nothing listens),
    # 9115/9221/10019 (scraped only by the local collector), ClickHouse
    # 9000/9004/9005/9009 (never published).
    networking.firewall.allowedTCPPorts = let p = facts.vm.monitoring_stack.ports; in [
      p.otel_grpc # 4317 OTLP gRPC (Caddy otel-grpc.home.shdr.ch)
      p.otel_http # 4318 OTLP HTTP (Caddy otel.home.shdr.ch, the router direct)
      p.loki_push # 3500 Loki push (unpoller on home-gateway-stack)
      p.talos_kmsg # 5140 Talos kernel logs (router rule SERVICES-to-TRUSTED 27)
      p.talos_service # 5141 Talos service/controller/OOM logs (router rule SERVICES-to-TRUSTED 27)
      p.clickhouse # 8123 (Caddy clickhouse.home.shdr.ch, estate-scanner, Uptime Kuma)
      p.fleet # 8084 (Caddy fleet.home.shdr.ch)
    ];

    # --- Node agent (this host's own logs and metrics) --------------------------
    # As on VM 1003: OTLP receiver off (the central collector owns 4317/4318 on
    # this host), runs as root (it deletes the QSS exporter's sealed
    # observation files after export, which needs write access to that
    # exporter's 0700 state directory), and sends its own telemetry by OTLP
    # instead of serving it on 127.0.0.1:8888, where the central collector
    # serves its own (one network namespace here, two on VM 1003).
    aether.otel-agent = {
      otlpReceiver.enable = false;
      runAsRoot = true;
      featureGates = [ "filelog.allowFileDeletion" ];
      selfTelemetryOtlp = true;
      podmanStats.endpoint = "unix:///run/podman/podman.sock";
      prometheusScrapeConfigs = [
        { job_name = "otel-journal-forwarder"; scrape_interval = "30s"; metrics_path = "/metrics"; targets = [ "127.0.0.1:9091" ]; }
        # 60s/55s: each scrape is a live HTTPS fetch from the Bell CPE, which
        # overruns 10s (inventory comment, 2026-07-28).
        { job_name = "gigahub-exporter"; scrape_interval = "60s"; scrape_timeout = "55s"; metrics_path = "/metrics"; targets = [ "127.0.0.1:9343" ]; }
        { job_name = "qss-exporter"; scrape_interval = "30s"; metrics_path = "/metrics"; targets = [ "127.0.0.1:9344" ]; }
      ];
      extraLogPipelines.qss_observations = {
        receiver = {
          include = [ "/var/lib/qss-exporter/observations/*.ndjson" ];
          exclude = [
            "/var/lib/qss-exporter/observations/*.tmp"
            "/var/lib/qss-exporter/observations/quarantine/*"
          ];
          start_at = "beginning";
          delete_after_read = true;
          retry_on_failure = { enabled = true; max_elapsed_time = 0; };
          operators = [
            {
              type = "json_parser";
              parse_from = "body";
              parse_to = "attributes";
              timestamp = { parse_from = "attributes.timestamp"; layout = "%Y-%m-%dT%H:%M:%S.%LZ"; };
            }
            { type = "add"; field = ''attributes["log.source"]''; value = "qss_observations"; }
          ];
          max_log_size = "1MiB";
        };
        storage = {
          directory = "/var/lib/qss-exporter/otel-storage";
          create_directory = true;
          timeout = "1s";
          compaction = { on_start = true; directory = "/var/lib/qss-exporter/otel-storage"; };
        };
        resourceAttributes = { "log.source" = "qss_observations"; };
      };

      # The rack switch's own event log (host-services.nix, collectors.syslog),
      # as service `rack-switch` in otel.otel_logs: no log.source, so the
      # central collector keeps it in its default log pipeline. `timestamp` is
      # when the exporter read the line; the switch's own time is kept in the
      # device_time attribute, because the switch clock drifts.
      extraLogPipelines.qss_syslog = {
        receiver = {
          include = [ "/var/lib/qss-exporter/syslog/*.ndjson" ];
          start_at = "beginning";
          delete_after_read = true;
          retry_on_failure = { enabled = true; max_elapsed_time = 0; };
          resource = { "service.name" = "rack-switch"; };
          operators = [
            {
              type = "json_parser";
              parse_from = "body";
              parse_to = "attributes";
              timestamp = { parse_from = "attributes.timestamp"; layout = "%Y-%m-%dT%H:%M:%S.%LZ"; };
              severity = {
                parse_from = "attributes.severity";
                mapping = { fatal = [ "emerg" "alert" "crit" ]; error = "err"; warn = "warning"; info = [ "notice" "info" ]; };
              };
            }
            { type = "move"; from = "attributes.message"; to = "body"; }
          ];
          max_log_size = "1MiB";
        };
        storage = {
          directory = "/var/lib/qss-exporter/otel-storage";
          create_directory = true;
          timeout = "1s";
          compaction = { on_start = true; directory = "/var/lib/qss-exporter/otel-storage"; };
        };
      };

      # Same shape as qss_observations; the central collector already routes
      # log.source=gigahub_observations (collector.nix) into network.ingest,
      # where 16-gigahub-observations.sql's MV feeds network.observations.
      extraLogPipelines.gigahub_observations = lib.mkIf cfg.gigahubObservations {
        receiver = {
          include = [ "/var/lib/gigahub-exporter/observations/*.ndjson" ];
          exclude = [
            "/var/lib/gigahub-exporter/observations/*.tmp"
            "/var/lib/gigahub-exporter/observations/quarantine/*"
          ];
          start_at = "beginning";
          delete_after_read = true;
          retry_on_failure = { enabled = true; max_elapsed_time = 0; };
          operators = [
            {
              type = "json_parser";
              parse_from = "body";
              parse_to = "attributes";
              timestamp = { parse_from = "attributes.timestamp"; layout = "%Y-%m-%dT%H:%M:%S.%LZ"; };
            }
            { type = "add"; field = ''attributes["log.source"]''; value = "gigahub_observations"; }
          ];
          max_log_size = "1MiB";
        };
        storage = {
          directory = "/var/lib/gigahub-exporter/otel-storage";
          create_directory = true;
          timeout = "1s";
          compaction = { on_start = true; directory = "/var/lib/gigahub-exporter/otel-storage"; };
        };
        resourceAttributes = { "log.source" = "gigahub_observations"; };
      };
    };
  };
}
