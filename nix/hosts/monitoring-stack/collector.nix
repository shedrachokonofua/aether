# Central OpenTelemetry Collector: the ingest point for every VM, the
# Kubernetes collectors, the router, the journal forwarder and Talos kernel
# logs, and the scraper of every Prometheus target outside Kubernetes.
#
# contrib 0.167.0 (tag@index digest; VM 1003 ran 0.156.0). The exporter's
# insert column lists for logs/traces/metrics are unchanged since 0.156 and
# create_schema stays off, so the repo's otel.* tables need nothing. Raw
# profiles are isolated in otel_private.otel_profiles via a dedicated
# least-privilege writer (otel_profiles_writer) with both the loopback SSH
# receiver (127.0.0.1:14318) and a separate mTLS private ingress (:14319).
#
# Two differences from ansible/playbooks/monitoring_stack/otel_config.yml.j2,
# neither visible to a sender:
# - ClickHouse passwords are read from the environment (${env:...}), so the
#   rendered configs have no secrets and live in the store;
# - the blackbox HTTP targets come from a file_sd file that vault-agent renders
#   from kv/aether/monitoring-stack-probes (the playbook inlined the tofu
#   output at deploy time). Same targets, same labels.
{ config, lib, pkgs, facts, ... }:

let
  cfg = config.aether.monitoring-stack;
  pi = cfg.profilesIngress;
  eti = cfg.edgeTracesIngress;
  derivedMetricsEnabled = cfg.spanMetrics.enable || cfg.serviceGraph.enable;

  vm = facts.vm;
  ports = vm.monitoring_stack.ports;
  image = lib.removeSuffix "\n" (builtins.readFile ../../../config/otel-collector-image.txt);
  probeDir = "/run/secrets/monitoring-probes";

  talosNodes = lib.filterAttrs (key: _: lib.hasPrefix "talos_" key) vm;

  blackboxRelabel = [
    { source_labels = [ "__address__" ]; target_label = "__param_target"; }
    { source_labels = [ "__param_target" ]; target_label = "instance"; }
    { target_label = "__address__"; replacement = "localhost:9115"; }
  ];

  # Authoritative Proxmox hypervisor inventory (ansible/inventory/hosts.yml).
  proxmoxNodes = [
    { name = "niobe"; ip = "192.168.2.201"; }
    { name = "trinity"; ip = "192.168.2.202"; }
    { name = "oracle"; ip = "192.168.2.203"; }
    { name = "smith"; ip = "192.168.2.204"; }
    { name = "neo"; ip = "192.168.2.205"; }
  ];
  proxmoxHosts = map (n: n.ip) proxmoxNodes;

  # Sensitive URL query parameter redaction (shared pattern for url.query and full URLs).
  sensitiveQueryKeys = "api_key|apikey|token|access_token|refresh_token|id_token|client_secret|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key";

  site = host: siteName: role: service: {
    fabric = "aether"; site = siteName; inherit host service; topology_role = role;
  };

  # Exporter timeouts must exceed ClickHouse's async-insert flush window
  # (async_insert_busy_timeout_max_ms = 30 s, aether-default-profile.xml):
  # with wait_for_async_insert=1 an insert can wait that long for its flush.
  # At 30 s every metrics batch timed out and was retried forever once the
  # adaptive window grew to its max under load (2026-12-06), so no host
  # metric landed for hours. Hence 90 s on every ClickHouse exporter.
  #
  # Contrib 0.167.0 enables exporterhelper sending_queue.batch by default on
  # clickhouseexporter. Existing pipelines retain their batch processors, so
  # disable exporter-level batching by default here to avoid double buffering
  # and startup conflicts; batch-processor-free pipelines opt in explicitly.
  # file_storage extension is intentionally omitted on otel-central and
  # otel-profiles-ingress: both Quadlet containers mount only read-only config/
  # probe files with no persistent bounded writable queue volume (UID 10001 on
  # ephemeral container overlay), and export over loopback to local ClickHouse.
  # Durable disk-backed queues live on VM edge agents (nix/modules/otel-agent.nix).
  chExporter = database: extra: lib.recursiveUpdate {
    endpoint = "tcp://localhost:9000";
    username = "aether";
    password = "\${env:CLICKHOUSE_PASSWORD}";
    inherit database;
    async_insert = true;
    connection_params.wait_for_async_insert = "1";
    compress = "lz4";
    create_schema = false;
    sending_queue = {
      enabled = true;
      batch.enabled = false;
    };
  } extra;

  # Dedicated least-privilege writer for otel_private.otel_profiles. Never sees
  # the admin ClickHouse password and has INSERT + SHOW COLUMNS on
  # otel_private.otel_profiles only.
  chProfilesExporter = extra: lib.recursiveUpdate {
    endpoint = "tcp://localhost:9000";
    username = "otel_profiles_writer";
    password = "\${env:CLICKHOUSE_PROFILES_PASSWORD}";
    database = "otel_private";
    profiles_table_name = "otel_profiles";
    compress = "lz4";
    create_schema = false;
  } extra;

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

      # Talos system service & controller logs (machine.logging.destinations,
      # tofu/home/talos_cluster.tf): json_lines over TCP for controller-runtime
      # (including runtime.OOMController kills), etcd, kubelet, containerd, cri,
      # and machined. Reachable only from TALOS-NODES (router rule 27).
      "tcp_log/talos_service" = {
        listen_address = "0.0.0.0:${toString ports.talos_service}";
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
          { type = "move"; "if" = ''attributes["msg"] != nil''; from = "attributes.msg"; to = "body"; }
        ] ++ lib.mapAttrsToList (_: node: {
          type = "add";
          "if" = ''attributes["net.peer.ip"] == "${node.ip}"'';
          field = ''resource["host.name"]'';
          value = node.name;
        }) talosNodes ++ [
          { type = "add"; "if" = ''resource["host.name"] == nil''; field = ''resource["host.name"]''; value = ''EXPR(attributes["net.peer.ip"])''; }
          { type = "copy"; from = ''resource["host.name"]''; to = ''resource["service.name"]''; }
          { type = "copy"; from = ''resource["host.name"]''; to = ''resource["k8s.node.name"]''; }
          { type = "copy"; "if" = ''attributes["talos-service"] != nil''; from = ''attributes["talos-service"]''; to = ''resource["talos.service"]''; }
          { type = "add"; field = ''resource["log.stream"]''; value = "talos-service"; }
        ];
      };

      prometheus.config = {
        global.scrape_interval = "30s";
        scrape_configs = [
          { job_name = "otel-collector"; static_configs = [ { targets = [ "localhost:8888" ]; } ]; }
        ] ++ lib.optional pi.enable {
          job_name = "otel-profiles-ingress";
          static_configs = [ { targets = [ "localhost:8890" ]; } ];
        } ++ [
          {
            job_name = "proxmox-hosts-node";
            static_configs = map (n: {
              targets = [ "${n.ip}:9100" ];
              labels = {
                instance_type = "proxmox_host";
                host = n.name;
                host_name = n.name;
              };
            }) proxmoxNodes;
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
            static_configs = map (n: {
              targets = [ "${n.ip}:9633" ];
              labels = {
                instance_type = "proxmox_host";
                host = n.name;
                host_name = n.name;
              };
            }) proxmoxNodes;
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
      # Dedicated metrics-only batching: decouples ~10k+ pts/s metric ingest
      # from logs/traces so the 8 clickhouse/otel consumers (2s async-insert
      # flush) pack ~6-8x more points per RPC without raising concurrency or
      # queue_size.
      "batch/metrics" = {
        timeout = "5s";
        send_batch_size = 16384;
        send_batch_max_size = 32768;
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
      "transform/scrape_host_identity" = {
        error_mode = "ignore";
        metric_statements = [ {
          context = "datapoint";
          statements = [
            ''set(resource.attributes["host.name"], attributes["host"]) where (resource.attributes["host.name"] == nil or resource.attributes["host.name"] == "") and attributes["host"] != nil and attributes["host"] != ""''
            ''set(resource.attributes["host.name"], attributes["host_name"]) where (resource.attributes["host.name"] == nil or resource.attributes["host.name"] == "") and attributes["host_name"] != nil and attributes["host_name"] != ""''
            ''set(attributes["host_name"], attributes["host"]) where (attributes["host_name"] == nil or attributes["host_name"] == "") and attributes["host"] != nil and attributes["host"] != ""''
          ];
        } ];
      };
      "transform/journal_forwarder_identity" = {
        error_mode = "ignore";
        log_statements = [ {
          context = "resource";
          statements = [
            ''set(attributes["service.name"], attributes["host.name"]) where attributes["instance_type"] != nil and attributes["host.name"] != nil''
          ];
        } ];
      };
      # Map Caddy JSON access-log traceID/spanID into native OTLP trace_id/span_id
      # for logs arriving via otel-journal-gatewayd-forwarder (e.g. link) or agents
      # without altering log bodies, attributes, or non-Caddy logs.
      "transform/caddy_trace_context" = {
        error_mode = "ignore";
        log_statements = [ {
          context = "log";
          conditions = [
            ''attributes["journald.unit.name"] == "caddy.service"''
            ''IsString(attributes["journald.unit.name"]) and IsMatch(attributes["journald.unit.name"], "^(podman|container)-caddy\\.service$")''
            ''attributes["systemd.unit"] == "caddy.service"''
            ''attributes["_SYSTEMD_UNIT"] == "caddy.service"''
            ''attributes["syslog.identifier"] == "caddy"''
            ''attributes["container.name"] == "caddy"''
            ''resource.attributes["log.source"] == "caddy"''
            ''IsString(attributes["log.file.name"]) and IsMatch(attributes["log.file.name"], "^caddy.*\\.log$")''
            ''IsString(attributes["log.file.path"]) and IsMatch(attributes["log.file.path"], "(^|/)caddy(/|[^/]*\\.log$)")''
            ''IsString(attributes["log.file.name"]) and IsString(body) and IsMatch(body, "\\x22logger\\x22\\s*:\\s*\\x22http\\.log\\.access(\\.|\\x22)")''
          ];
          statements = [
            ''merge_maps(cache, ParseJSON(body), "upsert") where IsString(body) and IsMatch(body, "^\\s*\\{")''
            ''set(trace_id.string, cache["traceID"]) where trace_id == TraceID(0x00000000000000000000000000000000) and IsString(cache["logger"]) and IsMatch(cache["logger"], "^http\\.log\\.access(\\.|$)") and IsString(cache["traceID"]) and IsMatch(cache["traceID"], "^[0-9a-fA-F]{32}$") and cache["traceID"] != "00000000000000000000000000000000"''
            ''set(span_id.string, cache["spanID"]) where span_id == SpanID(0x0000000000000000) and IsString(cache["logger"]) and IsMatch(cache["logger"], "^http\\.log\\.access(\\.|$)") and IsString(cache["spanID"]) and IsMatch(cache["spanID"], "^[0-9a-fA-F]{16}$") and cache["spanID"] != "0000000000000000"''
          ];
        } ];
      };
      # Mask logins that URLs carry in log bodies (query keys, IPTV paths) before
      # storage. The node collectors apply the same rules except the two gateway
      # ones: Caddy access logs hold `host` and `uri` apart, `uri` right after
      # `host`. The key list is narrower than sensitiveQueryKeys so that other
      # log text stays readable. The statements are order-dependent: the gateway
      # logo rule must run before the gateway playback rule. The playback prefix
      # is optional, so it reads `/resource/m3u/<digits...>` as user, password
      # and id, which damages the route and leaves the login readable.
      "transform/redact_logs" = {
        error_mode = "ignore";
        log_statements = [ {
          context = "log";
          statements = [
            # Playback paths: /live/<user>/<password>/<id> and the like.
            ''replace_pattern(log.body, "(?i)(https?://[^/\\s\"']+/(?:m3u-stream/(?:(?:live|movie|series)/)?|(?:live|movie|series|timeshift|hls)/))[^/\\s\"'?]+/[^/\\s\"'?]+/([0-9]+)", "$1[REDACTED]/[REDACTED]/$2") where IsString(log.body)''
            # Query parameters.
            ''replace_pattern(log.body, "(?i)([?&](?:password|passwd|pwd|token|api_?key|secret)=)[^&#\\s\"'<>\\\\]+", "$1[REDACTED]") where IsString(log.body)''
            # Gateway access log, logo and icon paths.
            ''replace_pattern(log.body, "(?i)(\"host\":\\s*\"tuliprox(?:\\.[a-z0-9-]+)*(?::[0-9]+)?\",\\s*\"uri\":\\s*\"/resource/(?:m3u|epg|live|movie|series)/)[^/\\s\"'?]+/[^/\\s\"'?]+/", "$1[REDACTED]/[REDACTED]/") where IsString(log.body)''
            # Gateway access log, playback paths.
            ''replace_pattern(log.body, "(?i)(\"host\":\\s*\"tuliprox(?:\\.[a-z0-9-]+)*(?::[0-9]+)?\",\\s*\"uri\":\\s*\"/(?:m3u-stream/(?:(?:live|movie|series)/)?|(?:live|movie|series|timeshift|hls)/)?)[^/\\s\"'?]+/[^/\\s\"'?]+/([0-9]+)", "$1[REDACTED]/[REDACTED]/$2") where IsString(log.body)''
            # Logo and icon paths.
            ''replace_pattern(log.body, "(?i)(https?://[^/\\s\"']+/resource/(?:m3u|epg|live|movie|series)/)[^/\\s\"'?]+/[^/\\s\"'?]+/", "$1[REDACTED]/[REDACTED]/") where IsString(log.body)''
            # Tuliprox short playback paths: tuliprox.<domain>/<user>/<password>/<id>.
            ''replace_pattern(log.body, "(?i)(\\btuliprox(?:\\.[a-z0-9-]+)*(?::[0-9]+)?/)[^/\\s\"'?]+/[^/\\s\"'?]+/([0-9]+)", "$1[REDACTED]/[REDACTED]/$2") where IsString(log.body)''
          ];
        } ];
      };
      # Defense-in-depth trace redaction: scrub sensitive query parameters,
      # mask Kestra webhook path keys, and strip auth/cookie/GenAI content
      # attributes before storage or derived metric/graph generation.
      "transform/redact_traces" = {
        error_mode = "ignore";
        trace_statements = [ {
          context = "span";
          statements = [
            ''replace_pattern(span.attributes["url.query"], "(?i)((?:^|&)(?:${sensitiveQueryKeys})=)[^&#]*", "$1[REDACTED]") where IsString(span.attributes["url.query"])''
            ''replace_pattern(span.attributes["url.full"], "(?i)((?:[?&])(?:${sensitiveQueryKeys})=)[^&#]*", "$1[REDACTED]") where IsString(span.attributes["url.full"])''
            ''replace_pattern(span.attributes["http.url"], "(?i)((?:[?&])(?:${sensitiveQueryKeys})=)[^&#]*", "$1[REDACTED]") where IsString(span.attributes["http.url"])''
            ''replace_pattern(span.attributes["http.target"], "(?i)((?:[?&])(?:${sensitiveQueryKeys})=)[^&#]*", "$1[REDACTED]") where IsString(span.attributes["http.target"])''
            ''replace_pattern(span.attributes["url.path"], "(/executions/webhook/[^/?#]+/[^/?#]+/)[^/?#]+", "$1[REDACTED]") where IsString(span.attributes["url.path"])''
            ''replace_pattern(span.attributes["url.full"], "(/executions/webhook/[^/?#]+/[^/?#]+/)[^/?#]+", "$1[REDACTED]") where IsString(span.attributes["url.full"])''
            ''replace_pattern(span.attributes["http.url"], "(/executions/webhook/[^/?#]+/[^/?#]+/)[^/?#]+", "$1[REDACTED]") where IsString(span.attributes["http.url"])''
            ''replace_pattern(span.attributes["http.target"], "(/executions/webhook/[^/?#]+/[^/?#]+/)[^/?#]+", "$1[REDACTED]") where IsString(span.attributes["http.target"])''
            ''replace_pattern(span.attributes["http.route"], "(/executions/webhook/[^/?#]+/[^/?#]+/)[^/?#]+", "$1[REDACTED]") where IsString(span.attributes["http.route"])''
            ''delete_key(span.attributes, "http.request.header.authorization")''
            ''delete_key(span.attributes, "http.request.header.cookie")''
            ''delete_key(span.attributes, "http.request.header.set_cookie")''
            ''delete_key(span.attributes, "http.response.header.set_cookie")''
            ''delete_key(span.attributes, "http.request.header.x_api_key")''
            ''delete_key(span.attributes, "http.request.header.proxy_authorization")''
            ''delete_key(span.attributes, "gen_ai.prompt")''
            ''delete_key(span.attributes, "gen_ai.completion")''
            ''delete_key(span.attributes, "gen_ai.input.messages")''
            ''delete_key(span.attributes, "gen_ai.output.messages")''
            ''delete_key(span.attributes, "gen_ai.tool.call.arguments")''
          ];
        } ];
      };
    } // lib.optionalAttrs cfg.rollingSpanLatency.enable {
      # Non-lossy latency enrichment on SERVER/CONSUMER spans with bounded
      # baseline cardinality; labels outliers as slow / very_slow without
      # dropping spans or affecting independent SLO alerting.
      rolling_span_latency = {
        attribute_key = "latency.category";
        resource_key_attributes = [
          "deployment.environment.name"
          "service.namespace"
          "service.name"
        ];
        span_kinds = [ "SERVER" "CONSUMER" ];
        warmup_count = 30;
        min_stddev = "1ms";
        max_baselines = 2048;
        half_life = "2h";
        idle_timeout = "8h";
        eviction_interval = "10m";
        slow_threshold = 3.0;
        very_slow_threshold = 4.0;
        churn_warning_ratio = 0.5;
      };
      # Drop high-volume SELinux permissive AVC chatter (auditd, ~10k rows/min)
      # and kernel messages (already shipped on :5140 via talos-kmsg) from the
      # Talos system service stream.
      "filter/talos_service" = {
        error_mode = "ignore";
        logs.log_record = [
          ''resource.attributes["talos.service"] == "auditd"''
          ''resource.attributes["talos.service"] == "kernel"''
        ];
      };
    } // lib.optionalAttrs cfg.spanMetrics.enable {
      # Restrict the derived RED branch to SERVER/CONSUMER spans only. Raw
      # traces are exported directly from the primary traces pipeline intact.
      "filter/span_metrics_server_consumer" = {
        error_mode = "ignore";
        trace_conditions = [
          "span.kind != SPAN_KIND_SERVER and span.kind != SPAN_KIND_CONSUMER"
        ];
      };
    };

    connectors = {
      "routing/logs" = {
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
    } // lib.optionalAttrs cfg.spanMetrics.enable {
      "forward/span_metrics" = { };
      span_metrics = {
        namespace = "traces.span.metrics";
        aggregation_temporality = "AGGREGATION_TEMPORALITY_CUMULATIVE";
        metrics_flush_interval = "30s";
        metrics_expiration = "15m";
        series_expiration = "15m";
        aggregation_cardinality_limit = 5000;
        resource_metrics_cache_size = 1000;
        resource_metrics_key_attributes = [
          "service.name"
          "service.namespace"
          "deployment.environment.name"
        ];
        add_resource_attributes = true;
        # Bounded canonical dimensions only (service.name, span.name, span.kind,
        # status.code are included by default). Never include trace/pod/user IDs
        # or raw paths.
        dimensions = [
          { name = "service.namespace"; }
          { name = "deployment.environment.name"; }
          { name = "http.request.method"; }
          { name = "http.route"; }
          { name = "http.response.status_code"; }
          { name = "rpc.system"; }
          { name = "rpc.method"; }
          { name = "rpc.grpc.status_code"; }
          { name = "messaging.system"; }
          { name = "messaging.operation.name"; }
        ];
        histogram = {
          unit = "ms";
          explicit.buckets = [
            "5ms" "10ms" "25ms" "50ms" "100ms" "250ms" "500ms"
            "1s" "2500ms" "5s" "10s"
          ];
        };
        exemplars = {
          enabled = true;
          max_per_data_point = 5;
        };
        events.enabled = false;
      };
    } // lib.optionalAttrs cfg.serviceGraph.enable {
      service_graph = {
        latency_histogram_buckets = [
          "5ms" "10ms" "25ms" "50ms" "100ms" "250ms" "500ms"
          "1s" "2500ms" "5s" "10s"
        ];
        dimensions = [
          "service.namespace"
          "deployment.environment.name"
        ];
        # max_items sized for observed peak of ~21.7k edge spans per 15s ttl window
        # (ncps CI bursts + caddy-home-gateway tracing, 2026-12-13); 10000 overflowed and fired otel-servicegraph-drops.
        store = {
          ttl = "15s";
          max_items = 50000;
        };
        cache_loop = "2m";
        store_expiration_loop = "10s";
        metrics_flush_interval = "30s";
        virtual_node_extra_label = true;
        # The connector's six default peer attributes, then server.address so an
        # unmatched client span is named by its host instead of "unknown".
        # Setting this list replaces the defaults, and the first match wins.
        virtual_node_peer_attributes = [
          "peer.service.name" "peer.service"
          "db.name" "db.namespace"
          "db.system" "db.system.name"
          "server.address"
        ];
        database_name_attributes = [ "db.namespace" "db.name" ];
      };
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
        # Cap async-insert flush wait to 2s for otel.* tables: small tables like
        # otel_metrics_histogram / otel_metrics_summary never reach the global
        # 50 MiB async_insert_max_data_size, so the 30s default (for Zeek/Suricata)
        # held all 8 consumers asleep for 20-30s per batch and backed up the queue.
        connection_params = {
          wait_for_async_insert = "1";
          async_insert_busy_timeout_ms = "2000";
          async_insert_busy_timeout_max_ms = "2000";
        };
        # 8 concurrent consumers avoid self-stalling against ClickHouse's
        # adaptive async_insert flush window (wait_for_async_insert=1), and
        # bounding queue_size to 512 keeps a brief ClickHouse restart from
        # pinning >6.6 GiB of queued metric batches and tripping memory_limiter
        # across logs/traces/metrics.
        sending_queue = { enabled = true; num_consumers = 8; queue_size = 512; };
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
    } // lib.optionalAttrs derivedMetricsEnabled {
      # Separate bounded queue and exporter-level batching for trace-derived
      # RED/graph metrics so backpressure here never competes with primary
      # clickhouse/otel ingest.
      "clickhouse/otel_derived" = chExporter "otel" {
        metrics_tables = {
          gauge.name = "otel_metrics_gauge";
          sum.name = "otel_metrics_sum";
          histogram.name = "otel_metrics_histogram";
          exponential_histogram.name = "otel_metrics_exponential_histogram";
          summary.name = "otel_metrics_summary";
        };
        ttl = 0;
        timeout = "90s";
        sending_queue = {
          enabled = true;
          num_consumers = 1;
          queue_size = 512;
          sizer = "requests";
          block_on_overflow = false;
          batch = {
            enabled = true;
            flush_timeout = "5s";
            min_size = 1024;
            max_size = 4096;
            sizer = "items";
          };
        };
        retry_on_failure = retry "60s";
      };
    };

    service = {
      telemetry.logs.level = "warn";
      pipelines = {
        metrics = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "transform/metrics" "batch/metrics" ];
          exporters = [ "clickhouse/otel" ];
        };
        "metrics/scrape" = {
          receivers = [ "prometheus" ];
          processors = [ "memory_limiter" "metric_start_time" "transform/scrape_host_identity" "batch/metrics" ];
          exporters = [ "clickhouse/otel" ];
        };
        logs = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "transform/journal_forwarder_identity" "transform/caddy_trace_context" "transform/redact_logs" "batch" ];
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
        "logs/talos_service" = {
          receivers = [ "tcp_log/talos_service" ];
          processors = [ "memory_limiter" "filter/talos_service" "batch" ];
          exporters = [ "clickhouse/otel" ];
        };
        traces = {
          receivers = [ "otlp" ];
          processors = [ "memory_limiter" "transform/redact_traces" ]
            ++ lib.optional cfg.rollingSpanLatency.enable "rolling_span_latency"
            ++ [ "batch" ];
          exporters = [ "clickhouse/otel" ]
            ++ lib.optional cfg.spanMetrics.enable "forward/span_metrics"
            ++ lib.optional cfg.serviceGraph.enable "service_graph";
        };
      } // lib.optionalAttrs cfg.spanMetrics.enable {
        "traces/span_metrics" = {
          receivers = [ "forward/span_metrics" ];
          processors = [ "filter/span_metrics_server_consumer" ];
          exporters = [ "span_metrics" ];
        };
        "metrics/span_metrics" = {
          receivers = [ "span_metrics" ];
          processors = [ "memory_limiter" "transform/metrics" ];
          exporters = [ "clickhouse/otel_derived" ];
        };
      } // lib.optionalAttrs cfg.serviceGraph.enable {
        "metrics/service_graph" = {
          receivers = [ "service_graph" ];
          processors = [ "memory_limiter" ];
          exporters = [ "clickhouse/otel_derived" ];
        };
      };
    };
  };

  # One-shot kubelet captures arrive over SSH on loopback. A separate process
  # keeps the development signal and its feature gate out of central ingest.
  # A successful response must mean ClickHouse accepted the samples.
  profilesConfig = (pkgs.formats.yaml { }).generate "otel-profiles.yaml" {
    receivers.otlp.protocols.http.endpoint = "127.0.0.1:14318";
    exporters.clickhouse = chProfilesExporter {
      async_insert = false;
      timeout = "20s";
      retry_on_failure.enabled = false;
      sending_queue.enabled = false;
    };
    service = {
      telemetry.metrics.level = "none";
      pipelines.profiles = {
        receivers = [ "otlp" ];
        exporters = [ "clickhouse" ];
      };
    };
  };

  # Continuous profiler ingest backend on loopback only, fronted by the mTLS
  # proxy on :14319. Uses exporter-level queue batching (no batch processor)
  # and a separate memory/failure budget from central ingest.
  profilesIngressConfig = (pkgs.formats.yaml { }).generate "otel-profiles-ingress.yaml" {
    receivers.otlp.protocols.http.endpoint = "127.0.0.1:${toString pi.backendPort}";
    processors.memory_limiter = {
      check_interval = "5s";
      limit_mib = 320;
      spike_limit_mib = 64;
    };
    exporters.clickhouse = chProfilesExporter {
      async_insert = true;
      connection_params.wait_for_async_insert = "1";
      timeout = "90s";
      retry_on_failure = retry "120s";
      sending_queue = {
        enabled = true;
        num_consumers = 2;
        queue_size = 256;
        sizer = "requests";
        block_on_overflow = false;
        batch = {
          enabled = true;
          flush_timeout = "5s";
          min_size = 512;
          max_size = 32768;
          sizer = "items";
        };
      };
    };
    service = {
      telemetry = {
        logs.level = "warn";
        resource."host.name" = config.networking.hostName;
        metrics = {
          level = "normal";
          readers = [ {
            pull.exporter.prometheus = {
              host = "127.0.0.1";
              port = 8890;
            };
          } ];
        };
      };
      pipelines.profiles = {
        receivers = [ "otlp" ];
        processors = [ "memory_limiter" ];
        exporters = [ "clickhouse" ];
      };
    };
  };

  caddyQuote = s: ''"${lib.escape [ "\\" "\"" ] s}"'';

  mkCaddyMtlsMatcherBlock = { path, backendPort }: name: field: values: lib.optionalString (values != [ ]) ''
    @${name} {
      method POST
      path ${path}
      vars {${field}} ${lib.concatMapStringsSep " " caddyQuote values}
    }
    handle @${name} {
      reverse_proxy 127.0.0.1:${toString backendPort}
    }
  '';

  profilesMatcherBlock = mkCaddyMtlsMatcherBlock {
    path = "/v1development/profiles";
    backendPort = pi.backendPort;
  };

  edgeTracesMatcherBlock = mkCaddyMtlsMatcherBlock {
    path = "/v1/traces";
    backendPort = eti.backendPort;
  };

  # Private OTLP HTTP mTLS ingress (:14319): accepts only certificates signed
  # by the existing trusted machine CA AND matching an explicit authorized
  # profiler client identity (SAN DNS, SAN URI, or Subject DN) on
  # POST /v1development/profiles. All other callers/paths receive 403.
  profilesIngressCaddyfile = pkgs.writeText "otel-profiles-ingress.Caddyfile" ''
    {
      admin off
      auto_https off
    }
    https://:${toString pi.port} {
      tls {$CREDENTIALS_DIRECTORY}/server.crt {$CREDENTIALS_DIRECTORY}/server.key {
        protocols tls1.2 tls1.3
        client_auth {
          mode require_and_verify
          trust_pool file {
            pem_file {$CREDENTIALS_DIRECTORY}/client-ca.crt
          }
        }
      }
      request_body {
        max_size ${pi.maxBodySize}
      }
      ${profilesMatcherBlock "authorized_dns" "http.request.tls.client.san.dns_names.0" pi.allowedClientDnsNames}
      ${profilesMatcherBlock "authorized_uri" "http.request.tls.client.san.uris.0" pi.allowedClientUris}
      ${profilesMatcherBlock "authorized_subject" "http.request.tls.client.subject" pi.allowedClientSubjects}
      handle {
        respond "forbidden" 403
      }
    }
  '';

  # Private OTLP HTTP mTLS trace ingress (:14321) for the public edge gateway
  # (link): accepts only TLS 1.3 certificates signed by the existing trusted
  # machine CA AND matching an explicit authorized client identity (default:
  # link.home.shdr.ch) on POST /v1/traces, forwarding to loopback otel-central
  # (127.0.0.1:4318, which already runs transform/redact_traces,
  # rolling_span_latency, span_metrics, and service_graph). All other callers
  # or paths receive 403.
  edgeTracesIngressCaddyfile = pkgs.writeText "otel-edge-traces-ingress.Caddyfile" ''
    {
      admin off
      auto_https off
    }
    https://:${toString eti.port} {
      tls {$CREDENTIALS_DIRECTORY}/server.crt {$CREDENTIALS_DIRECTORY}/server.key {
        protocols tls1.3
        client_auth {
          mode require_and_verify
          trust_pool file {
            pem_file {$CREDENTIALS_DIRECTORY}/client-ca.crt
          }
        }
      }
      request_body {
        max_size ${eti.maxBodySize}
      }
      ${edgeTracesMatcherBlock "authorized_dns" "http.request.tls.client.san.dns_names.0" eti.allowedClientDnsNames}
      ${edgeTracesMatcherBlock "authorized_uri" "http.request.tls.client.san.uris.0" eti.allowedClientUris}
      ${edgeTracesMatcherBlock "authorized_subject" "http.request.tls.client.subject" eti.allowedClientSubjects}
      handle {
        respond "forbidden" 403
      }
    }
  '';

  configFile = (pkgs.formats.yaml { }).generate "otel-central.yaml" settings;

  waitForSecret = file: pkgs.writeShellScript "wait-for-${baseNameOf file}" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s ${file} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "vault-agent has not rendered ${file}" >&2
    exit 1
  '';

  # Collector 0.167.0 runs `DESC TABLE "otel"."otel_logs"` once at exporter
  # start (exporter/clickhouseexporter/exporter_logs.go and internal/clickhouse.go).
  # If that query fails, it logs "schema detection failed", starts anyway, and
  # omits EventName until the next restart. /ping returning Ok. is not enough.
  # Trade-off: while ClickHouse is down at collector start, intake stays closed
  # and senders can drop data during a long outage.
  waitForClickHouse = envFile: pkgs.writeShellScript "wait-for-clickhouse-otel-logs" ''
    set -uo pipefail

    env_file=${lib.escapeShellArg envFile}
    url="http://127.0.0.1:${toString ports.clickhouse}/"
    # 145s leaves headroom under the 150s wall-clock cap (120s secret wait + gate < TimeoutStartSec=300s).
    deadline=145
    interval=2
    max_probe=5

    start_ts=$(${pkgs.coreutils}/bin/date +%s)

    pw=""
    if [ -r "$env_file" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          CLICKHOUSE_PASSWORD=*) pw="''${line#CLICKHOUSE_PASSWORD=}" ;;
        esac
      done < "$env_file"
    fi

    if [ -z "$pw" ]; then
      elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - start_ts ))
      echo "clickhouse not ready after ''${elapsed}s" >&2
      exit 1
    fi

    # Escape backslash and double quote for curl --config - on stdin so the
    # password never appears in process arguments, the Nix store, or the journal.
    pw_escaped="''${pw//\\/\\\\}"
    pw_escaped="''${pw_escaped//\"/\\\"}"

    while true; do
      elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - start_ts ))
      remaining=$(( deadline - elapsed ))
      if [ "$remaining" -le 0 ]; then
        break
      fi

      probe_timeout=$max_probe
      if [ "$remaining" -lt "$probe_timeout" ]; then
        probe_timeout=$remaining
      fi

      if out=$(
        printf 'header = "X-ClickHouse-User: aether"\nheader = "X-ClickHouse-Key: %s"\n' "$pw_escaped" \
          | ${pkgs.curl}/bin/curl -fsS \
              --connect-timeout "$probe_timeout" \
              --max-time "$probe_timeout" \
              --config - \
              --data-binary 'DESCRIBE TABLE otel.otel_logs FORMAT TSVRaw' \
              "$url" 2>/dev/null
      ); then
        while IFS=$'\t' read -r col _; do
          if [ "$col" = "EventName" ]; then
            elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - start_ts ))
            echo "clickhouse ready: otel.otel_logs has EventName after ''${elapsed}s"
            exit 0
          fi
        done <<< "$out"
      fi

      elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - start_ts ))
      remaining=$(( deadline - elapsed ))
      if [ "$remaining" -le 0 ]; then
        break
      fi

      sleep_for=$interval
      if [ "$remaining" -lt "$sleep_for" ]; then
        sleep_for=$remaining
      fi
      ${pkgs.coreutils}/bin/sleep "$sleep_for"
    done

    elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - start_ts ))
    echo "clickhouse not ready after ''${elapsed}s" >&2
    exit 1
  '';
in
{
  options.aether.monitoring-stack = {
    rollingSpanLatency.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable central rolling_span_latency enrichment on SERVER/CONSUMER spans.";
    };

    spanMetrics.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable the isolated central span_metrics branch (SERVER/CONSUMER RED metrics and exemplars).";
    };

    serviceGraph.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable the isolated central service_graph branch (service dependency edges and latency histograms).";
    };

    profilesIngress = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable private OTLP HTTP mTLS profiles ingress on port 14319 backed by otel-profiles-ingress.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = ports.otel_profiles;
        description = "Publicly firewalled private mTLS listen port for OTLP HTTP profiles ingest.";
      };
      backendPort = lib.mkOption {
        type = lib.types.port;
        default = 14320;
        description = "Loopback-only OTLP HTTP backend port between the mTLS proxy and otel-profiles-ingress.";
      };
      serverCertFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/certs/machine.crt";
        description = "Server certificate path issued by the existing trusted machine CA (monitoring-stack.home.shdr.ch).";
      };
      serverKeyFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/private/machine.key";
        description = "Private key path matching serverCertFile.";
      };
      clientCaFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/certs/step-ca-root.crt";
        description = "Existing trusted machine CA certificate bundle used exclusively for mTLS client verification.";
      };
      allowedClientDnsNames = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "otel-ebpf-profiler.home.shdr.ch"
          "monitoring-stack.home.shdr.ch"
          "home-gateway-stack.home.shdr.ch"
          "intrusion-detection-stack.home.shdr.ch"
          "nix-builder.home.shdr.ch"
          "build-stack.home.shdr.ch"
          "management-stack.home.shdr.ch"
          "iot-management-stack.home.shdr.ch"
          "notifications-stack.home.shdr.ch"
          "gitlab.home.shdr.ch"
          "niobe.home.shdr.ch"
          "trinity.home.shdr.ch"
          "oracle.home.shdr.ch"
          "smith.home.shdr.ch"
          "neo.home.shdr.ch"
          "rama.home.shdr.ch"
        ];
        description = "Authorized profiler client certificate SAN DNS names permitted to push profiles.";
      };
      allowedClientUris = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Authorized profiler client certificate SAN URIs permitted to push profiles.";
      };
      allowedClientSubjects = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Authorized profiler client certificate Subject DNs (e.g. CN=...) permitted to push profiles.";
      };
      maxBodySize = lib.mkOption {
        type = lib.types.str;
        default = "16MB";
        description = "Maximum OTLP HTTP profiles request body size accepted by the mTLS proxy.";
      };
    };

    edgeTracesIngress = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable private OTLP HTTP mTLS trace ingress on port 14321 for the public gateway (link), forwarding to loopback otel-central (:4318).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = ports.otel_edge_traces;
        description = "Private mTLS listen port for public-edge OTLP HTTP trace ingest.";
      };
      backendPort = lib.mkOption {
        type = lib.types.port;
        default = ports.otel_http;
        description = "Loopback OTLP HTTP backend port on otel-central (127.0.0.1:4318).";
      };
      serverCertFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/certs/machine.crt";
        description = "Server certificate path issued by the existing trusted machine CA (monitoring-stack.home.shdr.ch).";
      };
      serverKeyFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/private/machine.key";
        description = "Private key path matching serverCertFile.";
      };
      clientCaFile = lib.mkOption {
        type = lib.types.str;
        default = "/etc/ssl/certs/step-ca-root.crt";
        description = "Existing trusted machine CA certificate bundle used exclusively for mTLS client verification.";
      };
      allowedClientDnsNames = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "link.home.shdr.ch"
          "vigilant.home.shdr.ch"
          "rama.home.shdr.ch"
        ];
        description = "Authorized cloud-edge client certificate SAN DNS names permitted to push traces.";
      };
      allowedClientUris = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Authorized public-edge client certificate SAN URIs permitted to push traces.";
      };
      allowedClientSubjects = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Authorized public-edge client certificate Subject DNs permitted to push traces.";
      };
      maxBodySize = lib.mkOption {
        type = lib.types.str;
        default = "8MB";
        description = "Maximum OTLP HTTP trace request body size accepted by the edge mTLS proxy.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !pi.enable || (pi.allowedClientDnsNames != [ ] || pi.allowedClientUris != [ ] || pi.allowedClientSubjects != [ ]);
        message = "aether.monitoring-stack.profilesIngress requires at least one authorized client identity (DNS SAN, URI SAN, or Subject DN).";
      }
      {
        assertion = !pi.enable || (pi.port != 14318 && pi.backendPort != 14318 && pi.port != pi.backendPort);
        message = "aether.monitoring-stack.profilesIngress ports must not collide with loopback 14318 or each other.";
      }
      {
        assertion = !eti.enable || (eti.allowedClientDnsNames != [ ] || eti.allowedClientUris != [ ] || eti.allowedClientSubjects != [ ]);
        message = "aether.monitoring-stack.edgeTracesIngress requires at least one authorized client identity (DNS SAN, URI SAN, or Subject DN).";
      }
      {
        assertion = !eti.enable || (eti.port != 14318 && eti.port != pi.port && eti.port != pi.backendPort && eti.port != eti.backendPort);
        message = "aether.monitoring-stack.edgeTracesIngress port must not collide with profiles ports or its backend port.";
      }
    ];

    aether.openbao-agent.templates = {
      "otel-central.env" = {
        contents = ''
          CLICKHOUSE_PASSWORD={{ with secret "kv/data/aether/monitoring-stack" }}{{ .Data.data.clickhouse_password }}{{ end }}
        '';
        perms = "0400";
        restartServices = [ "otel-central.service" ];
      };
      "otel-profiles.env" = {
        contents = ''
          CLICKHOUSE_PROFILES_PASSWORD={{ with secret "kv/data/aether/monitoring-stack" }}{{ .Data.data.clickhouse_profiles_writer_password }}{{ end }}
        '';
        perms = "0400";
        restartServices = [ "otel-profiles.service" ] ++ lib.optional pi.enable "otel-profiles-ingress.service";
      };
      # Not a secret; read by the collector's own user (10001) in the container.
      "monitoring-probes/http.json" = {
        contents = ''{{ with secret "kv/data/aether/monitoring-stack-probes" }}{{ .Data.data.http_targets }}{{ end }}'';
        perms = "0444";
      };
    };

    aether.step-ca-cert.onRenew =
      lib.optional pi.enable "otel-profiles-ingress-proxy.service"
      ++ lib.optional eti.enable "otel-edge-traces-ingress-proxy.service";

    networking.firewall.allowedTCPPorts =
      lib.optional pi.enable pi.port
      ++ lib.optional eti.enable eti.port;

    systemd.tmpfiles.rules = [ "d ${probeDir} 0755 root root -" ];

    virtualisation.quadlet.containers.otel-profiles = {
      autoStart = true;
      containerConfig = {
        inherit image;
        exec = "--config=/etc/otel.yaml --feature-gates=+service.profilesSupport";
        volumes = [ "${profilesConfig}:/etc/otel.yaml:ro" ];
        environmentFiles = [ "/run/secrets/otel-profiles.env" ];
        environments.GOMEMLIMIT = "192MiB";
        podmanArgs = [ "--network=host" "--memory=256m" "--cpus=0.5" ];
      };
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "30s";
        ExecStartPre = [ "${waitForSecret "/run/secrets/otel-profiles.env"}" ];
      };
      unitConfig = {
        Description = "Local OTLP profiles receiver (loopback)";
        After = [ "vault-agent.service" "clickhouse.service" ];
        Wants = [ "vault-agent.service" ];
      };
    };

    virtualisation.quadlet.containers.otel-profiles-ingress = lib.mkIf pi.enable {
      autoStart = true;
      containerConfig = {
        inherit image;
        exec = "--config=/etc/otel.yaml --feature-gates=+service.profilesSupport";
        volumes = [ "${profilesIngressConfig}:/etc/otel.yaml:ro" ];
        environmentFiles = [ "/run/secrets/otel-profiles.env" ];
        environments.GOMEMLIMIT = "384MiB";
        podmanArgs = [ "--network=host" "--memory=512m" "--cpus=1.0" ];
      };
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "30s";
        ExecStartPre = [ "${waitForSecret "/run/secrets/otel-profiles.env"}" ];
      };
      unitConfig = {
        Description = "Private OTLP profiles backend collector (loopback behind mTLS proxy)";
        After = [ "vault-agent.service" "clickhouse.service" ];
        Wants = [ "vault-agent.service" ];
      };
    };

    systemd.services.otel-profiles-ingress-proxy = lib.mkIf pi.enable {
      description = "Private mTLS OTLP HTTP profiles ingress proxy (:${toString pi.port})";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "otel-profiles-ingress.service" ];
      wants = [ "network-online.target" "otel-profiles-ingress.service" ];
      serviceConfig = {
        DynamicUser = true;
        LoadCredential = [
          "server.crt:${pi.serverCertFile}"
          "server.key:${pi.serverKeyFile}"
          "client-ca.crt:${pi.clientCaFile}"
        ];
        ExecStart = "${pkgs.caddy}/bin/caddy run --config ${profilesIngressCaddyfile} --adapter caddyfile";
        Restart = "on-failure";
        RestartSec = "15s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        CapabilityBoundingSet = "";
      };
    };

    systemd.services.otel-edge-traces-ingress-proxy = lib.mkIf eti.enable {
      description = "Private mTLS OTLP HTTP edge traces ingress proxy (:${toString eti.port})";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "otel-central.service" ];
      wants = [ "network-online.target" "otel-central.service" ];
      serviceConfig = {
        DynamicUser = true;
        LoadCredential = [
          "server.crt:${eti.serverCertFile}"
          "server.key:${eti.serverKeyFile}"
          "client-ca.crt:${eti.clientCaFile}"
        ];
        ExecStart = "${pkgs.caddy}/bin/caddy run --config ${edgeTracesIngressCaddyfile} --adapter caddyfile";
        Restart = "on-failure";
        RestartSec = "15s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        CapabilityBoundingSet = "";
      };
    };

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
        ExecStartPre = [
          "${waitForSecret "/run/secrets/otel-central.env"}"
          "${waitForClickHouse "/run/secrets/otel-central.env"}"
        ];
      };
      unitConfig = {
        Description = "Central OpenTelemetry Collector";
        After = [ "vault-agent.service" "clickhouse.service" ];
        Wants = [ "vault-agent.service" ];
        StartLimitIntervalSec = 0;
      };
    };

    environment.etc."otel-central/config.yaml".source = configFile;
    environment.etc."otel-profiles/config.yaml".source = profilesConfig;
    environment.etc."otel-profiles-ingress/config.yaml" = lib.mkIf pi.enable {
      source = profilesIngressConfig;
    };
    environment.etc."otel-profiles-ingress/Caddyfile" = lib.mkIf pi.enable {
      source = profilesIngressCaddyfile;
    };
    environment.etc."otel-edge-traces-ingress/Caddyfile" = lib.mkIf eti.enable {
      source = edgeTracesIngressCaddyfile;
    };
  };
}
