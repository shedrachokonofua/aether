# Central OpenTelemetry Collector: the ingest point for every VM, the
# Kubernetes collectors, the router, the journal forwarder and Talos kernel
# logs, and the scraper of every Prometheus target outside Kubernetes.
#
# contrib 0.166.0 (tag@index digest; VM 1003 ran 0.156.0). The exporter's
# insert column lists are unchanged since 0.156 and create_schema stays off,
# so the repo's otel.* tables need nothing. The configuration is
# ansible/playbooks/monitoring_stack/otel_config.yml.j2 written in Nix: same
# receivers, processors, connectors, exporters and pipelines. Two differences,
# neither visible to a sender:
# - the ClickHouse password is read from the environment (${env:...}), so the
#   file has no secret and lives in the store;
# - the blackbox HTTP targets come from a file_sd file that vault-agent renders
#   from kv/aether/monitoring-stack-probes (the playbook inlined the tofu
#   output at deploy time). Same targets, same labels.
{ config, lib, pkgs, facts, ... }:

let
  vm = facts.vm;
  ports = vm.monitoring_stack.ports;
  image = "docker.io/otel/opentelemetry-collector-contrib:0.166.0@sha256:3e18fe04181de50bdd72e23ad4a4d6214b54351e63d496f1c58127cc4541ad7f";
  probeDir = "/run/secrets/monitoring-probes";

  talosNodes = lib.filterAttrs (key: _: lib.hasPrefix "talos_" key) vm;

  blackboxRelabel = [
    { source_labels = [ "__address__" ]; target_label = "__param_target"; }
    { source_labels = [ "__param_target" ]; target_label = "instance"; }
    { target_label = "__address__"; replacement = "localhost:9115"; }
  ];

  proxmoxHosts = [ "192.168.2.201" "192.168.2.202" "192.168.2.203" "192.168.2.204" "192.168.2.205" ];

  site = host: siteName: role: service: {
    fabric = "aether"; site = siteName; inherit host service; topology_role = role;
  };

  # Exporter timeouts must exceed ClickHouse's async-insert flush window
  # (async_insert_busy_timeout_max_ms = 30 s, aether-default-profile.xml):
  # with wait_for_async_insert=1 an insert can wait that long for its flush.
  # At 30 s every metrics batch timed out and was retried forever once the
  # adaptive window grew to its max under load (2026-12-06), so no host
  # metric landed for hours. Hence 90 s on every ClickHouse exporter.
  chExporter = database: extra: {
    endpoint = "tcp://localhost:9000";
    username = "aether";
    password = "\${env:CLICKHOUSE_PASSWORD}";
    inherit database;
    async_insert = true;
    connection_params.wait_for_async_insert = "1";
    compress = "lz4";
    create_schema = false;
  } // extra;

  retry = maxElapsed: {
    enabled = true;
    initial_interval = "5s";
    max_interval = "30s";
    max_elapsed_time = maxElapsed;
  };

  settings = {
    receivers = {
      otlp.protocols = {
        grpc.endpoint = "0.0.0.0:4317";
        http.endpoint = "0.0.0.0:4318";
      };

      loki = {
        protocols.http.endpoint = "0.0.0.0:${toString ports.loki_push}";
        use_incoming_timestamp = true;
      };

      "tcp_log/talos_kmsg" = {
        listen_address = "0.0.0.0:${toString ports.talos_kmsg}";
        add_attributes = true;
        operators = [
          {
            type = "json_parser";
            timestamp = {
              parse_from = ''attributes["talos-time"]'';
              layout_type = "gotime";
              layout = "2006-01-02T15:04:05.999999999Z07:00";
            };
            severity.parse_from = ''attributes["talos-level"]'';
          }
          { type = "move"; from = "attributes.msg"; to = "body"; }
        ] ++ lib.mapAttrsToList (_: node: {
          type = "add";
          "if" = ''attributes["net.peer.ip"] == "${node.ip}"'';
          field = ''resource["host.name"]'';
          value = node.name;
        }) talosNodes ++ [
          { type = "add"; "if" = ''resource["host.name"] == nil''; field = ''resource["host.name"]''; value = ''EXPR(attributes["net.peer.ip"])''; }
          { type = "copy"; from = ''resource["host.name"]''; to = ''resource["service.name"]''; }
          { type = "copy"; from = ''resource["host.name"]''; to = ''resource["k8s.node.name"]''; }
          { type = "add"; field = ''resource["log.stream"]''; value = "talos-kmsg"; }
        ];
      };

      prometheus.config = {
        global.scrape_interval = "30s";
        scrape_configs = [
          { job_name = "otel-collector"; static_configs = [ { targets = [ "localhost:8888" ]; } ]; }
          {
            job_name = "proxmox-hosts-node";
            static_configs = [ { targets = map (h: "${h}:9100") proxmoxHosts; labels.instance_type = "proxmox_host"; } ];
          }
          {
            job_name = "site-node-exporter";
            static_configs = [
              { targets = [ "10.1.0.10:9100" ]; labels = site "link" "aws" "hub" "node-exporter"; }
              { targets = [ "10.2.0.10:9100" ]; labels = site "vigilant" "gcp" "spoke" "node-exporter"; }
              { targets = [ "10.3.0.10:9100" ]; labels = site "rama" "oci" "spoke" "node-exporter"; }
            ];
          }
          {
            job_name = "site-wireguard-exporter";
            static_configs = [
              { targets = [ "10.1.0.10:9586" ]; labels = site "link" "aws" "hub" "wireguard-exporter"; }
              { targets = [ "10.2.0.10:9586" ]; labels = site "vigilant" "gcp" "spoke" "wireguard-exporter"; }
              { targets = [ "10.3.0.10:9586" ]; labels = site "rama" "oci" "spoke" "wireguard-exporter"; }
            ];
          }
          {
            job_name = "site-crowdsec";
            static_configs = [ { targets = [ "10.1.0.10:6060" ]; labels = site "link" "aws" "hub" "crowdsec"; } ];
          }
          {
            job_name = "proxmox-hosts-smart";
            scrape_interval = "60s";
            static_configs = [ { targets = map (h: "${h}:9633") proxmoxHosts; labels.instance_type = "proxmox_host"; } ];
          }
          {
            job_name = "proxmox-cluster";
            static_configs = [ { targets = proxmoxHosts; } ];
            metrics_path = "/pve";
            params = { module = [ "default" ]; cluster = [ "1" ]; node = [ "1" ]; };
            relabel_configs = [
              { source_labels = [ "__address__" ]; target_label = "__param_target"; }
              { source_labels = [ "__param_target" ]; target_label = "instance"; }
              { target_label = "__address__"; replacement = "localhost:9221"; }
            ];
          }
          {
            job_name = "proxmox-backup";
            static_configs = [ { targets = [ "localhost:10019" ]; labels.instance_type = "pbs"; } ];
          }
          {
            job_name = "ceph";
            honor_labels = true;
            static_configs = [ {
              targets = [ "192.168.2.202:9926" "192.168.2.204:9926" "192.168.2.205:9926" ];
              labels.instance_type = "ceph";
            } ];
          }
          {
            job_name = "blackbox-tls";
            metrics_path = "/probe";
            params.module = [ "tls_connect" ];
            static_configs = [ {
              targets = [
                "${vm.openbao.ip}:${toString vm.openbao.ports.https}"
                "${vm.step_ca.ip}:${toString vm.step_ca.ports.https}"
              ];
            } ];
            relabel_configs = blackboxRelabel;
          }
          {
            job_name = "blackbox-http-apps";
            metrics_path = "/probe";
            params.module = [ "http_2xx" ];
            file_sd_configs = [ { files = [ "${probeDir}/http.json" ]; refresh_interval = "1m"; } ];
            relabel_configs = blackboxRelabel;
          }
        ];
      };
    };

    processors = {
      memory_limiter = {
        check_interval = "5s";
        # 8 GiB since 2026-12-06: at 4 GiB a fleet-wide backlog replay held
        # it at the limit, refusing all data while GC used ~5 cores.
        limit_mib = 8192;
        spike_limit_mib = 1536;
      };
      metric_start_time.strategy = "true_reset_point";
      batch = {
        timeout = "10s";
        send_batch_size = 2048;
        send_batch_max_size = 4096;
      };
      "batch/vyos_observations" = {
        timeout = "5s";
        send_batch_size = 10000;
        send_batch_max_size = 20000;
      };
      # Hubble flow lines (Kubernetes pod connections): large batches mean
      # fewer partial rows for the aggregating view (about 100 lines/s
      # cluster-wide, measured 2026-12-04).
      "batch/k8s_flows" = {
        timeout = "10s";
        send_batch_size = 10000;
        send_batch_max_size = 20000;
      };
      # Tailscale network flow logs from vigil (cloud-audit): bursts of up to
      # 500 records per request every 5 minutes; each record expands to up to
      # 256 rows in ClickHouse.
      "batch/tailnet_flows" = {
        timeout = "10s";
        send_batch_size = 2000;
        send_batch_max_size = 4000;
      };
      "transform/metrics".metric_statements = [ {
        context = "datapoint";
        statements = [
          ''set(attributes["host_name"], resource.attributes["host.name"]) where resource.attributes["host.name"] != nil''
          ''set(attributes["service_name"], resource.attributes["service.name"]) where resource.attributes["service.name"] != nil''
          ''set(attributes["exported_job"], resource.attributes["service.name"]) where resource.attributes["service.name"] != nil''
          ''set(attributes["container_name"], resource.attributes["container.name"]) where resource.attributes["container.name"] != nil''
          ''set(attributes["container_image_name"], resource.attributes["container.image.name"]) where resource.attributes["container.image.name"] != nil''
          ''set(attributes["container_id"], resource.attributes["container.id"]) where resource.attributes["container.id"] != nil''
          ''set(attributes["service_namespace"], resource.attributes["service.namespace"]) where resource.attributes["service.namespace"] != nil''
          ''set(attributes["pod_name"], resource.attributes["k8s.pod.name"]) where attributes["pod_name"] == nil and resource.attributes["k8s.pod.name"] != nil''
          ''set(attributes["deployment_name"], resource.attributes["k8s.deployment.name"]) where resource.attributes["k8s.deployment.name"] != nil''
          ''set(attributes["statefulset_name"], resource.attributes["k8s.statefulset.name"]) where resource.attributes["k8s.statefulset.name"] != nil''
          ''set(attributes["daemonset_name"], resource.attributes["k8s.daemonset.name"]) where resource.attributes["k8s.daemonset.name"] != nil''
          ''set(attributes["replicaset_name"], resource.attributes["k8s.replicaset.name"]) where resource.attributes["k8s.replicaset.name"] != nil''
          ''set(attributes["cronjob_name"], resource.attributes["k8s.cronjob.name"]) where resource.attributes["k8s.cronjob.name"] != nil''
          ''set(attributes["job_name"], resource.attributes["k8s.job.name"]) where resource.attributes["k8s.job.name"] != nil''
          ''set(attributes["hpa_name"], resource.attributes["k8s.hpa.name"]) where resource.attributes["k8s.hpa.name"] != nil''
          ''set(attributes["process_executable_name"], resource.attributes["process.executable.name"]) where resource.attributes["process.executable.name"] != nil''
          ''set(attributes["process_pid"], String(resource.attributes["process.pid"])) where resource.attributes["process.pid"] != nil''
          ''set(attributes["container_name"], resource.attributes["k8s.container.name"]) where attributes["container_name"] == nil and resource.attributes["k8s.container.name"] != nil''
        ];
      } ];
      "transform/journal_forwarder_identity" = {
        error_mode = "ignore";
        log_statements = [ {
          context = "resource";
          statements = [
            ''set(attributes["service.name"], attributes["host.name"]) where attributes["instance_type"] != nil and attributes["host.name"] != nil''
          ];
        } ];
      };
    };

    connectors."routing/logs" = {
      default_pipelines = [ "logs/default" ];
      error_mode = "ignore";
      table = map ({ source, pipeline }: {
        context = "resource";
        condition = ''attributes["log.source"] == "${source}"'';
        pipelines = [ pipeline ];
      }) [
        { source = "zeek"; pipeline = "logs/clickhouse/zeek"; }
        { source = "suricata"; pipeline = "logs/clickhouse/suricata"; }
        { source = "vyos_observations"; pipeline = "logs/clickhouse/vyos_observations"; }
        { source = "qss_observations"; pipeline = "logs/clickhouse/qss_observations"; }
        { source = "gigahub_observations"; pipeline = "logs/clickhouse/gigahub_observations"; }
        # Cilium Hubble flows from the Kubernetes node collectors
        # (tofu/home/kubernetes/otel_collector.tf), aggregated per minute by
        # clickhouse/29-k8s-flows.sql into aether.k8s_flows.
        { source = "k8s_flows"; pipeline = "logs/clickhouse/k8s_flows"; }
        # Tailscale network flow logs from vigil's tailscale.flow_logs
        # collector, one row per flow via clickhouse/31-tailnet-flow-logs.sql
        # into aether.tailnet_flow_logs (never otel.otel_logs).
        { source = "tailnet_flow_logs"; pipeline = "logs/clickhouse/tailnet_flows"; }
        # Router config-drift channel, landing in network.ingest (17-* MV).
        { source = "router_drift"; pipeline = "logs/clickhouse/vyos_observations"; }
      ];
    };

    exporters = {
      "clickhouse/otel" = chExporter "otel" {
        logs_table_name = "otel_logs";
        traces_table_name = "otel_traces";
        metrics_tables = {
          gauge.name = "otel_metrics_gauge";
          sum.name = "otel_metrics_sum";
          histogram.name = "otel_metrics_histogram";
          exponential_histogram.name = "otel_metrics_exponential_histogram";
          summary.name = "otel_metrics_summary";
        };
        ttl = 0;
        timeout = "90s";
        sending_queue = { enabled = true; num_consumers = 1; queue_size = 5000; };
        retry_on_failure = retry "600s";
      };
      "clickhouse/zeek" = chExporter "zeek" {
        logs_table_name = "ingest";
        timeout = "90s";
        retry_on_failure = retry "300s";
      };
      "clickhouse/suricata" = chExporter "suricata" {
        logs_table_name = "ingest";
        timeout = "90s";
        sending_queue = { enabled = true; num_consumers = 1; queue_size = 5000; };
        retry_on_failure = retry "600s";
      };
      # Null-engine ingest; wait_for_async_insert (chExporter) acks only after
      # the aggregating view has run.
      "clickhouse/k8s_flows" = chExporter "aether" {
        logs_table_name = "k8s_flow_ingest";
        timeout = "90s";
        sending_queue = { enabled = true; num_consumers = 1; queue_size = 5000; };
        retry_on_failure = retry "300s";
      };
      "clickhouse/tailnet_flows" = chExporter "aether" {
        logs_table_name = "tailnet_flow_ingest";
        timeout = "90s";
        sending_queue = { enabled = true; num_consumers = 1; queue_size = 1000; };
        retry_on_failure = retry "300s";
      };
      "clickhouse/network_observations" = chExporter "network" {
        logs_table_name = "ingest";
        timeout = "90s";
        retry_on_failure = retry "300s";
      };
    };

    service = {
      telemetry.logs.level = "warn";
      pipelines = {
        metrics = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "transform/metrics" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
        "metrics/scrape" = {
          receivers = [ "prometheus" ];
          processors = [ "memory_limiter" "metric_start_time" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
        logs = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "transform/journal_forwarder_identity" "batch" ];
          exporters = [ "routing/logs" ];
        };
        "logs/clickhouse/zeek" = { receivers = [ "routing/logs" ]; exporters = [ "clickhouse/zeek" ]; };
        "logs/clickhouse/suricata" = { receivers = [ "routing/logs" ]; exporters = [ "clickhouse/suricata" ]; };
        "logs/clickhouse/vyos_observations" = {
          receivers = [ "routing/logs" ];
          processors = [ "batch/vyos_observations" ];
          exporters = [ "clickhouse/network_observations" ];
        };
        "logs/clickhouse/qss_observations" = {
          receivers = [ "routing/logs" ];
          processors = [ "batch/vyos_observations" ];
          exporters = [ "clickhouse/network_observations" ];
        };
        "logs/clickhouse/gigahub_observations" = {
          receivers = [ "routing/logs" ];
          processors = [ "batch/vyos_observations" ];
          exporters = [ "clickhouse/network_observations" ];
        };
        "logs/clickhouse/k8s_flows" = {
          receivers = [ "routing/logs" ];
          processors = [ "batch/k8s_flows" ];
          exporters = [ "clickhouse/k8s_flows" ];
        };
        "logs/clickhouse/tailnet_flows" = {
          receivers = [ "routing/logs" ];
          processors = [ "batch/tailnet_flows" ];
          exporters = [ "clickhouse/tailnet_flows" ];
        };
        "logs/default" = { receivers = [ "routing/logs" ]; exporters = [ "clickhouse/otel" ]; };
        "logs/loki_push" = {
          receivers = [ "loki" ];
          processors = [ "memory_limiter" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
        "logs/talos_kmsg" = {
          receivers = [ "tcp_log/talos_kmsg" ];
          processors = [ "memory_limiter" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
        traces = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
      };
    };
  };

  configFile = (pkgs.formats.yaml { }).generate "otel-central.yaml" settings;

  # Only the password is required. A missing probe file leaves the
  # blackbox-http-apps job without targets until vault-agent renders it.
  waitForSecret = pkgs.writeShellScript "wait-for-otel-central-env" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s /run/secrets/otel-central.env ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "vault-agent has not rendered the collector's files" >&2
    exit 1
  '';
in
{
  aether.openbao-agent.templates = {
    "otel-central.env" = {
      contents = ''
        CLICKHOUSE_PASSWORD={{ with secret "kv/data/aether/monitoring-stack" }}{{ .Data.data.clickhouse_password }}{{ end }}
      '';
      perms = "0400";
      restartServices = [ "otel-central.service" ];
    };
    # Not a secret; read by the collector's own user (10001) in the container.
    "monitoring-probes/http.json" = {
      contents = ''{{ with secret "kv/data/aether/monitoring-stack-probes" }}{{ .Data.data.http_targets }}{{ end }}'';
      perms = "0444";
    };
  };

  systemd.tmpfiles.rules = [ "d ${probeDir} 0755 root root -" ];

  # The node agent and this collector share the host network here, and the
  # unit name opentelemetry-collector.service belongs to the node agent.
  virtualisation.quadlet.containers.otel-central = {
    autoStart = true;
    containerConfig = {
      inherit image;
      name = "otel_collector";
      environments = {
        # GOMEMLIMIT stays below the memory_limiter soft limit (8192-1536 MiB),
        # see otel_config.yml.j2 (2026-07-11 incident).
        GOGC = "200";
        GOMEMLIMIT = "6GiB";
      };
      environmentFiles = [ "/run/secrets/otel-central.env" ];
      volumes = [
        "${configFile}:/etc/otelcol-contrib/config.yaml:ro"
        # The directory, not the file: vault-agent replaces the file on change.
        "${probeDir}:${probeDir}:ro"
      ];
      ulimits = [ "nofile=524288:524288" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = "30s";
      TimeoutStartSec = "300s";
      ExecStartPre = [ "${waitForSecret}" ];
    };
    unitConfig = {
      Description = "Central OpenTelemetry Collector";
      After = [ "vault-agent.service" "clickhouse.service" ];
      Wants = [ "vault-agent.service" ];
      StartLimitIntervalSec = 0;
    };
  };

  environment.etc."otel-central/config.yaml".source = configFile;
}
