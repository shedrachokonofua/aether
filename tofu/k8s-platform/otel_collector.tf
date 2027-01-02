# =============================================================================
# OpenTelemetry Collector for Kubernetes Observability
# =============================================================================
# Exports telemetry to external monitoring stack on Niobe (10.0.2.3)

locals {
  otlp_endpoint      = "https://otel.home.shdr.ch"
  otel_chart_version = "0.114.0"
  # Pin the K8s collector distribution explicitly to release 0.167.0 (chart 0.114.0
  # defaults to appVersion 0.118.0). Use the multi-architecture manifest for both node pools.
  otel_image = {
    repository = "otel/opentelemetry-collector-k8s"
    tag        = "0.167.0"
    digest     = "sha256:53f16a8cca602d54c74f5f54da68911ee3a18c04a7ad3be7ef8ec5877c50fa51"
  }

  # Chart 0.114.0 defaults to legacy service.telemetry.metrics.address, which
  # fails decoding on Collector >= 0.123.0 (including 0.167.0). Null out address
  # and configure the SDK declarative Prometheus pull reader explicitly.
  otel_telemetry = {
    logs = { level = "warn" }
    metrics = {
      address = null
      readers = [{
        pull = {
          exporter = {
            prometheus = {
              host = "$${env:MY_POD_IP}"
              port = 8888
            }
          }
        }
      }]
    }
  }

  # Resource normalization shared across logs, metrics, and traces:
  # - derives stable k8s.workload.name from owner metadata (host processes stay host processes)
  # - preserves valid SDK service.name while replacing missing/empty/unknown_service fallback
  # - preserves canonical seven30 tenant mapping while keeping physical vCluster identity separate
  otel_k8s_label_statements = [
    "set(attributes[\"host.name\"], attributes[\"k8s.node.name\"]) where attributes[\"host.name\"] == nil and attributes[\"k8s.node.name\"] != nil",
    "set(attributes[\"deployment.environment.name\"], attributes[\"deployment.environment\"]) where attributes[\"deployment.environment.name\"] == nil and attributes[\"deployment.environment\"] != nil",
    "set(attributes[\"deployment.environment.name\"], \"home\") where attributes[\"deployment.environment.name\"] == nil or attributes[\"deployment.environment.name\"] == \"\"",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.deployment.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.deployment.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.statefulset.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.statefulset.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.daemonset.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.daemonset.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.cronjob.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.cronjob.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.job.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.job.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.replicaset.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.replicaset.name\"] != nil",
    "set(attributes[\"k8s.workload.name\"], attributes[\"k8s.pod.name\"]) where attributes[\"k8s.workload.name\"] == nil and attributes[\"k8s.pod.name\"] != nil",
    "set(attributes[\"service.name\"], attributes[\"k8s.workload.name\"]) where (attributes[\"service.name\"] == nil or attributes[\"service.name\"] == \"\" or IsMatch(attributes[\"service.name\"], \"^unknown_service(:.*)?$\")) and attributes[\"k8s.workload.name\"] != nil",
    # Keep namespace on all k8s telemetry for logical service join key and tenant scoping.
    "set(attributes[\"service.namespace\"], attributes[\"k8s.namespace.name\"]) where (attributes[\"service.namespace\"] == nil or attributes[\"service.namespace\"] == \"\") and attributes[\"k8s.namespace.name\"] != nil",
    # Keep physical vCluster namespace separate while preserving canonical seven30 tenant mapping.
    "set(attributes[\"aether.vcluster.namespace\"], attributes[\"k8s.namespace.name\"]) where attributes[\"aether.vcluster.namespace\"] == nil and attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
    "set(attributes[\"service.namespace\"], \"seven30\") where attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
    "set(attributes[\"aether.tenant\"], \"seven30\") where attributes[\"service.namespace\"] == \"seven30\"",
  ]

  # Bounded identity completeness status for traces and logs only (not added to metrics).
  otel_identity_status_statements = [
    "set(attributes[\"aether.identity.status\"], \"missing_service\") where attributes[\"service.name\"] == nil or attributes[\"service.name\"] == \"\" or IsMatch(attributes[\"service.name\"], \"^unknown_service(:.*)?$\")",
    "set(attributes[\"aether.identity.status\"], \"missing_pod_uid\") where attributes[\"aether.identity.status\"] == nil and attributes[\"k8s.pod.name\"] != nil and attributes[\"k8s.pod.uid\"] == nil",
    "set(attributes[\"aether.identity.status\"], \"resolved\") where attributes[\"aether.identity.status\"] == nil and attributes[\"k8s.pod.uid\"] != nil",
    "set(attributes[\"aether.identity.status\"], \"unassociated\") where attributes[\"aether.identity.status\"] == nil",
  ]

  # Istio Ambient: map vc-seven30 workload namespaces to canonical tenant for scoping.
  otel_istio_seven30_datapoint_statements = [
    "set(resource.attributes[\"service.namespace\"], \"seven30\") where attributes[\"destination_workload_namespace\"] == \"vc-seven30\"",
    "set(resource.attributes[\"service.namespace\"], \"seven30\") where attributes[\"source_workload_namespace\"] == \"vc-seven30\"",
  ]

  # Prevent high-cardinality ephemeral pod identifiers (container, RS, pod IP) from entering metric dimensions.
  otel_metric_cardinality_guard_statements = [
    "delete_key(attributes, \"container.id\")",
    "delete_key(attributes, \"k8s.replicaset.name\")",
    "delete_key(attributes, \"k8s.pod.ip\")",
  ]

  # General OTLP application metrics also omit k8s.pod.uid (native kubeletstats/k8s_cluster
  # pod metrics retain theirs on the cluster/node metrics pipeline).
  otel_otlp_metric_cardinality_guard_statements = concat(
    local.otel_metric_cardinality_guard_statements,
    ["delete_key(attributes, \"k8s.pod.uid\")"],
  )

  # Uses only pods, namespaces, and apps/replicasets RBAC already granted by the
  # kubernetesAttributes preset (k8s.cronjob.name uses heuristic extraction without a Job informer).
  otel_k8sattributes_base = {
    auth_type   = "serviceAccount"
    passthrough = false
    extract = {
      otel_annotations = true
      metadata = [
        "k8s.namespace.name",
        "k8s.pod.name",
        "k8s.pod.uid",
        "k8s.pod.ip",
        "k8s.node.name",
        "k8s.deployment.name",
        "k8s.replicaset.name",
        "k8s.statefulset.name",
        "k8s.daemonset.name",
        "k8s.job.name",
        "k8s.cronjob.name",
        "k8s.container.name",
        "container.id",
        "service.namespace",
        "service.name",
        "service.version",
        "service.instance.id",
      ]
      labels = [
        { tag_name = "aether.tier", key = "aether.shdr.ch/tier", from = "namespace" },
        { tag_name = "aether.owner", key = "aether.shdr.ch/owner", from = "namespace" },
        { tag_name = "aether.criticality", key = "aether.shdr.ch/criticality", from = "namespace" },
      ]
    }
    pod_association = [
      { sources = [{ from = "resource_attribute", name = "k8s.pod.uid" }] },
      { sources = [{ from = "resource_attribute", name = "k8s.pod.ip" }] },
      { sources = [{ from = "resource_attribute", name = "k8s.pod.name" }, { from = "resource_attribute", name = "k8s.namespace.name" }] },
      { sources = [{ from = "resource_attribute", name = "container.id" }] },
      { sources = [{ from = "connection" }] },
    ]
  }

  otel_processors = {
    # Disable the chart's default batch processor; batching runs inside otlphttp
    # sending_queue.batch to avoid double buffering in Collector 0.167.0.
    batch = null
    resource = {
      attributes = [
        { key = "k8s.cluster.name", value = local.cluster_name, action = "insert" }
      ]
    }
    k8sattributes = local.otel_k8sattributes_base
    "transform/k8s_labels" = {
      error_mode = "ignore"
      metric_statements = [
        {
          context    = "resource"
          statements = concat(local.otel_k8s_label_statements, local.otel_metric_cardinality_guard_statements)
        },
        {
          context    = "datapoint"
          statements = local.otel_istio_seven30_datapoint_statements
        },
      ]
      log_statements = [{
        context    = "resource"
        statements = concat(local.otel_k8s_label_statements, local.otel_identity_status_statements)
      }]
      trace_statements = [{
        context    = "resource"
        statements = concat(local.otel_k8s_label_statements, local.otel_identity_status_statements)
      }]
    }
    "transform/redact_traces" = {
      error_mode = "ignore"
      trace_statements = [{
        context = "span"
        statements = [
          # Redact sensitive query params before spans leave the node.
          "replace_pattern(attributes[\"url.query\"], \"(?i)((?:^|&)(?:api_?key|token|access_token|refresh_token|id_token|client_secret|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&]+\", \"$$1[REDACTED]\") where attributes[\"url.query\"] != nil",
          "replace_pattern(attributes[\"url.full\"], \"(?i)([?&](?:api_?key|token|access_token|refresh_token|id_token|client_secret|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+\", \"$$1[REDACTED]\") where attributes[\"url.full\"] != nil",
          "replace_pattern(attributes[\"http.url\"], \"(?i)([?&](?:api_?key|token|access_token|refresh_token|id_token|client_secret|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+\", \"$$1[REDACTED]\") where attributes[\"http.url\"] != nil",
          "replace_pattern(attributes[\"http.target\"], \"(?i)([?&](?:api_?key|token|access_token|refresh_token|id_token|client_secret|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+\", \"$$1[REDACTED]\") where attributes[\"http.target\"] != nil",
          # Mask Kestra webhook secret path segment.
          "replace_pattern(attributes[\"url.path\"], \"(/executions/webhook/[^/]+/[^/]+/)[^/?#]+\", \"$$1[REDACTED]\") where attributes[\"url.path\"] != nil",
          "replace_pattern(attributes[\"url.full\"], \"(/executions/webhook/[^/]+/[^/]+/)[^/?#]+\", \"$$1[REDACTED]\") where attributes[\"url.full\"] != nil",
          "replace_pattern(attributes[\"http.url\"], \"(/executions/webhook/[^/]+/[^/]+/)[^/?#]+\", \"$$1[REDACTED]\") where attributes[\"http.url\"] != nil",
          "replace_pattern(attributes[\"http.target\"], \"(/executions/webhook/[^/]+/[^/]+/)[^/?#]+\", \"$$1[REDACTED]\") where attributes[\"http.target\"] != nil",
          # Drop sensitive HTTP headers and GenAI prompt/completion payloads.
          "delete_key(attributes, \"http.request.header.authorization\")",
          "delete_key(attributes, \"http.request.header.cookie\")",
          "delete_key(attributes, \"http.request.header.set_cookie\")",
          "delete_key(attributes, \"http.request.header.x_api_key\")",
          "delete_key(attributes, \"gen_ai.prompt\")",
          "delete_key(attributes, \"gen_ai.completion\")",
          "delete_key(attributes, \"gen_ai.input.messages\")",
          "delete_key(attributes, \"gen_ai.output.messages\")",
          "delete_key(attributes, \"gen_ai.tool.call.arguments\")",
          # Defensively drop raw SQL text on OBI spans so future OBI defaults or
          # upgrades cannot export unparameterized bind values (inventory forbids
          # sql_literals). OBI v1.0.1 currently omits these keys live.
          "delete_key(attributes, \"db.query.text\") where resource.attributes[\"telemetry.distro.name\"] == \"opentelemetry-ebpf-instrumentation\"",
          "delete_key(attributes, \"db.statement\") where resource.attributes[\"telemetry.distro.name\"] == \"opentelemetry-ebpf-instrumentation\"",
        ]
      }]
    }
    # OBI replaces client.address with a resolved peer name. Trace auditors need the socket IP.
    "transform/obi_client_address" = {
      error_mode = "ignore"
      trace_statements = [{
        context = "span"
        statements = [
          "set(attributes[\"client.address\"], attributes[\"network.peer.address\"]) where kind == SPAN_KIND_SERVER and resource.attributes[\"telemetry.distro.name\"] == \"opentelemetry-ebpf-instrumentation\" and attributes[\"network.peer.address\"] != nil",
        ]
      }]
    }
    memory_limiter = {
      check_interval         = "5s"
      limit_percentage       = 80
      spike_limit_percentage = 25
    }
  }

  otel_otlp_retry_on_failure = {
    enabled              = true
    initial_interval     = "5s"
    randomization_factor = 0.5
    multiplier           = 1.5
    max_interval         = "30s"
    max_elapsed_time     = "5m"
  }

  otel_otlp_batch = {
    flush_timeout = "5s"
    min_size      = 1000
    max_size      = 2000
    sizer         = "items"
  }

  # Bounded exporter queues buffer transient central monitoring-stack restarts
  # without exceeding container memory limits or double-buffering with batch processor.
  otel_daemonset_exporters = {
    # A whole scrape must fit before the exporter splits batches. Smith
    # produces ~71k cAdvisor points. Use the 100k queue for scraped metrics
    # only, keeping the smaller queue for logs, traces and OTLP metrics.
    "otlphttp/scrape" = local.otel_cluster_exporters.otlphttp
    debug             = null
    otlphttp = {
      endpoint    = local.otlp_endpoint
      compression = "gzip"
      timeout     = "30s"
      sending_queue = {
        enabled           = true
        num_consumers     = 4
        sizer             = "items"
        queue_size        = 25000
        block_on_overflow = false
        batch             = local.otel_otlp_batch
      }
      retry_on_failure = local.otel_otlp_retry_on_failure
    }
  }

  otel_cluster_exporters = {
    debug = null
    otlphttp = {
      endpoint    = local.otlp_endpoint
      compression = "gzip"
      timeout     = "30s"
      sending_queue = {
        enabled           = true
        num_consumers     = 4
        sizer             = "items"
        queue_size        = 100000
        block_on_overflow = false
        batch             = local.otel_otlp_batch
      }
      retry_on_failure = local.otel_otlp_retry_on_failure
    }
  }

  # memory_limiter starts to refuse at 55% of the memory limit (80% minus 25%).
  # With a 1536Mi limit, that refusal line is about 845 MiB (before: about 563 MiB at 1Gi).
  # 1000m CPU: 500m throttled 5.6% of CFS periods across 19 scrape pools.
  otel_resources = { requests = { cpu = "100m", memory = "1Gi" }, limits = { cpu = "1000m", memory = "1536Mi" } }
  # ARM-pool p95 152Mi, CPU p50 416m. The busiest x86 collector reached
  # 404Mi even before queueing the large scrape. Allow burst headroom.
  # Over 30d, old limit throttled 47-70% of CFS periods (CPU p95 341-429m); raised to 1500m for scrape/export bursts.
  otel_daemonset_resources = { requests = { cpu = "420m", memory = "160Mi" }, limits = { cpu = "1500m", memory = "1Gi" } }
  otel_processor_chain     = ["memory_limiter", "k8sattributes", "resource", "transform/k8s_labels"]
  # A separate list: metrics pipelines share otel_processor_chain.
  otel_daemonset_logs_processor_chain = concat(local.otel_processor_chain, ["transform/redact_pod_env", "transform/cnpg_log_severity", "transform/redact_logs"])
  otel_traces_processor_chain         = ["memory_limiter", "k8sattributes", "resource", "transform/k8s_labels", "transform/redact_traces", "filter/obi_db_http", "transform/obi_tls_conn", "transform/obi_client_address"]
  otel_otlp_metrics_processor_chain   = ["memory_limiter", "k8sattributes", "resource", "transform/k8s_otlp_metrics"]

  # Single authoritative condition for transform/obi_tls_conn. Every ordered
  # deletion reads server.port via this predicate, so server.port must be
  # deleted last.
  obi_tls_conn_condition = join(" and ", [
    "resource.attributes[\"telemetry.distro.name\"] == \"opentelemetry-ebpf-instrumentation\"",
    "kind == SPAN_KIND_CLIENT",
    "attributes[\"url.scheme\"] == \"https\"",
    "(Int(attributes[\"server.port\"]) == 6379 or Int(attributes[\"server.port\"]) == 53 or Int(attributes[\"server.port\"]) == 3000 or Int(attributes[\"server.port\"]) == 8080 or Int(attributes[\"server.port\"]) >= 32768)",
    # Narrow exclusions for confirmed legitimate HTTPS destinations configured
    # in this repo (match host and port together; never exempt a full port).
    # - Technitium DNS cluster HTTPS API (:53443) on ns1, ns2 and ns3
    #   (ansible/playbooks/oci_dns_stack/site.yml:52,99,
    #    ansible/playbooks/home_router/configure_router.yml:767-786,
    #    nix/hosts/common/technitium-resolver.nix:174,241-243)
    # - Sunshine HTTPS (:47984 streaming, :47990 Web UI) at local.game_server_vip
    #   (tofu/k8s-apps/game_server.tf:38-40, Sunshine v0.23.1 src/nvhttp.h:40)
    "not (((attributes[\"server.address\"] == \"ns1.dns.home.shdr.ch\" or attributes[\"server.address\"] == \"ns2.dns.home.shdr.ch\" or attributes[\"server.address\"] == \"ns3.dns.home.shdr.ch\") and Int(attributes[\"server.port\"]) == 53443) or (attributes[\"server.address\"] == \"${local.game_server_vip}\" and (Int(attributes[\"server.port\"]) == 47984 or Int(attributes[\"server.port\"]) == 47990)))",
  ])
}

# =============================================================================
# OTEL Collector - DaemonSet Mode
# =============================================================================

# Kept in a local so CI can evaluate and render the exact node collector config
# with the pinned chart and collector image without backend credentials or state.
locals {
  # Smith as the kubelet-cadvisor `instance` label, escaped for exact regex use.
  otel_smith_ip_regex = replace(yamldecode(file("${path.module}/../../config/vm.yml")).talos_smith.ip, ".", "\\.")

  otel_daemonset_values = {
    image = local.otel_image
    mode  = "daemonset"

    priorityClassName = local.node_agent_priority_class

    extraEnvs = [
      {
        name = "K8S_NODE_NAME"
        valueFrom = {
          fieldRef = {
            fieldPath = "spec.nodeName"
          }
        }
      },
      {
        name = "K8S_NODE_IP"
        valueFrom = {
          fieldRef = {
            fieldPath = "status.hostIP"
          }
        }
      }
    ]

    presets = {
      logsCollection       = { enabled = true, includeCollectorLogs = false }
      kubeletMetrics       = { enabled = true }
      hostMetrics          = { enabled = true }
      kubernetesAttributes = { enabled = true }
    }

    # Hubble flow export written by the Cilium agent (cilium.tf). Read-only:
    # the collector only tails the file.
    extraVolumes = [{
      name     = "hubble-flows"
      hostPath = { path = "/var/run/cilium/hubble", type = "DirectoryOrCreate" }
    }]
    extraVolumeMounts = [{
      name      = "hubble-flows"
      mountPath = "/hubble"
      readOnly  = true
    }]

    clusterRole = {
      create = true
      rules = [
        {
          apiGroups = [""]
          resources = ["nodes/metrics", "nodes/proxy"]
          verbs     = ["get"]
        }
      ]
    }

    config = {
      receivers = {
        jaeger = null
        zipkin = null
        # Trivy scan jobs return their report to the operator as bzip2+base64 on
        # stdout (scanJob.compressLogs), up to 458k lines/h. Drop only those
        # lines; scan failures print plain text and are kept. The preset's
        # operators list is replaced, so its container parser is repeated here.
        filelog = {
          operators = [
            { id = "container-parser", type = "container", max_log_size = 102400 },
            {
              id   = "drop-trivy-report-payload"
              type = "filter"
              expr = "resource[\"k8s.namespace.name\"] == \"${local.trivy_operator_namespace}\" and resource[\"k8s.pod.name\"] startsWith \"scan-vulnerabilityreport-\" and body matches \"^[A-Za-z0-9+/]+={0,2}$\""
            },
          ]
        }
        otlp = {
          protocols = {
            grpc = { endpoint = "0.0.0.0:4317" }
            http = { endpoint = "0.0.0.0:4318" }
          }
        }
        prometheus = {
          config = {
            scrape_configs = [
              {
                # cAdvisor metrics retain namespace/pod/container labels that
                # VPA's Prometheus history provider needs for per-container
                # recommendations. kubeletstats is useful for dashboards, but
                # it is not enough for VPA history on multi-container pods.
                job_name          = "kubelet-cadvisor"
                scrape_interval   = "30s"
                scheme            = "https"
                metrics_path      = "/metrics/cadvisor"
                bearer_token_file = "/var/run/secrets/kubernetes.io/serviceaccount/token"
                tls_config = {
                  insecure_skip_verify = true
                }
                static_configs = [{
                  targets = ["$${env:K8S_NODE_IP}:10250"]
                }]
                # Drop unused high-cardinality cAdvisor IO series (verified: no dashboard/alert/
                # recording-rule references, and VPA/Goldilocks only reads cpu+memory). Keeps
                # container_cpu/memory usage; drops network/fs/blkio IO (net forensics = ClickHouse/Zeek).
                # One-node exception: talos-smith keeps container_fs_writes_bytes_total to show
                # which cgroups write to its root disk. The temporary marker exempts it from the
                # drop and is removed from every sample.
                metric_relabel_configs = [
                  {
                    source_labels = ["__name__", "instance"]
                    separator     = "@"
                    regex         = "container_fs_writes_bytes_total@${local.otel_smith_ip_regex}:10250"
                    action        = "replace"
                    target_label  = "__tmp_keep_write"
                    replacement   = "yes"
                  },
                  {
                    source_labels = ["__name__", "__tmp_keep_write"]
                    separator     = "@"
                    regex         = "(container_tasks_state|container_memory_failures_total|container_network_.*|container_fs_.*|container_blkio.*)@"
                    action        = "drop"
                  },
                  {
                    regex  = "__tmp_keep_write"
                    action = "labeldrop"
                  }
                ]
              },
              {
                # Kubelet /metrics exposes canonical PVC-only gauges with
                # `namespace` and `persistentvolumeclaim` labels plus exact
                # `used_bytes`, `available_bytes`, `capacity_bytes`, and inode
                # counts — zero emptyDir/ConfigMap/Secret noise (~42 series/node).
                # Existing kubeletstats `k8s.volume.*` carries `k8s.volume.name`
                # without `k8s.persistentvolumeclaim.name` or `k8s.volume.type`.
                job_name          = "kubelet-volume-stats"
                scrape_interval   = "60s"
                scheme            = "https"
                metrics_path      = "/metrics"
                bearer_token_file = "/var/run/secrets/kubernetes.io/serviceaccount/token"
                tls_config = {
                  insecure_skip_verify = true
                }
                static_configs = [{
                  targets = ["$${env:K8S_NODE_IP}:10250"]
                }]
                metric_relabel_configs = [{
                  source_labels = ["__name__"]
                  action        = "keep"
                  regex         = "kubelet_volume_stats_(capacity_bytes|available_bytes|used_bytes|inodes|inodes_free|inodes_used)"
                }]
              }
            ]
          }
        }
        # Cilium Hubble flows (one JSON line each). The line is shipped as is;
        # ClickHouse parses and aggregates it (clickhouse/29-k8s-flows.sql).
        # start_at end: a restarted collector skips what was written while it
        # was down rather than replaying a rotated file.
        "filelog/hubble" = {
          include           = ["/hubble/k8s-flows.log"]
          start_at          = "end"
          include_file_path = false
        }
        # Explicit kubelet receiver config so container/node/volume usage metrics are always collected.
        kubeletstats = {
          collection_interval  = "20s"
          auth_type            = "serviceAccount"
          endpoint             = "https://$${env:K8S_NODE_IP}:10250"
          insecure_skip_verify = true
          metric_groups        = ["node", "pod", "container", "volume"]
        }
      }
      # The central collector routes on log.source (nix/hosts/niobe/monitoring-stack/collector.nix).
      # Pair the node-filtered k8sattributes cache with internal_traffic_policy = "Local" on the
      # DaemonSet Service so in-cluster OTLP stays node-local and pod association matches reliably.
      processors = merge(local.otel_processors, {
        k8sattributes = merge(local.otel_k8sattributes_base, {
          filter = { node_from_env_var = "K8S_NODE_NAME" }
        })
        "transform/k8s_otlp_metrics" = {
          error_mode = "ignore"
          metric_statements = [
            {
              context    = "resource"
              statements = concat(local.otel_k8s_label_statements, local.otel_otlp_metric_cardinality_guard_statements)
            },
            {
              context    = "datapoint"
              statements = local.otel_istio_seven30_datapoint_statements
            },
          ]
        }
        # Drop false incoming HTTP server spans that OBI emits from database
        # traffic on peer port 5432. Does not fix OBI HTTP metrics or create
        # missing database spans.
        "filter/obi_db_http" = {
          error_mode = "ignore"
          traces = {
            span = [
              "resource.attributes[\"telemetry.distro.name\"] == \"opentelemetry-ebpf-instrumentation\" and kind == SPAN_KIND_SERVER and attributes[\"http.request.method\"] != nil and Int(attributes[\"network.peer.port\"]) == 5432",
            ]
          }
        }
        # Remove suspect connection fields from OBI HTTPS CLIENT spans without
        # dropping spans. Keeps distinct server.address values. Deletes
        # server.address before network.peer.address (equality check), and
        # deletes server.port last because obi_tls_conn_condition reads it.
        "transform/obi_tls_conn" = {
          error_mode = "ignore"
          trace_statements = [{
            context = "span"
            statements = [
              "delete_key(attributes, \"server.address\") where ${local.obi_tls_conn_condition} and (attributes[\"server.address\"] == attributes[\"network.peer.address\"] or attributes[\"server.address\"] == \"127.0.0.1\" or attributes[\"server.address\"] == \"::1\")",
              "delete_key(attributes, \"network.peer.address\") where ${local.obi_tls_conn_condition}",
              "delete_key(attributes, \"network.peer.port\") where ${local.obi_tls_conn_condition}",
              "delete_key(attributes, \"server.port\") where ${local.obi_tls_conn_condition}",
            ]
          }]
        }
        # Pod specs in log text (kubelet and controller messages) carry literal env
        # values. Mask every one, both in plain JSON and in JSON nested in a string
        # such as the last-applied-configuration annotation.
        "transform/redact_pod_env" = {
          error_mode = "ignore"
          log_statements = [{
            context = "log"
            statements = [
              "replace_pattern(body, \"(\\\"name\\\":\\\"(?:[^\\\"\\\\\\\\]|\\\\\\\\.)*\\\",\\\"value\\\":\\\")(?:[^\\\"\\\\\\\\]|\\\\\\\\.)*\", \"$$1****\") where IsString(body) and IsMatch(body, \"\\\\\\\\?\\\"env\\\\\\\\?\\\":\\\\[\")",
              "replace_pattern(body, \"(\\\\\\\\\\\"name\\\\\\\\\\\":\\\\\\\\\\\"(?:[^\\\"\\\\\\\\]|\\\\\\\\\\\\\\\\(?:\\\\\\\\.|[^\\\"\\\\\\\\])|\\\\\\\\[^\\\"\\\\\\\\])*\\\\\\\\\\\",\\\\\\\\\\\"value\\\\\\\\\\\":\\\\\\\\\\\")(?:[^\\\"\\\\\\\\]|\\\\\\\\\\\\\\\\(?:\\\\\\\\.|[^\\\"\\\\\\\\])|\\\\\\\\[^\\\"\\\\\\\\])*\", \"$$1****\") where IsString(body) and IsMatch(body, \"\\\\\\\\?\\\"env\\\\\\\\?\\\":\\\\[\")",
            ]
          }]
        }
        # CNPG wraps PostgreSQL csvlog records as JSON with record.error_severity,
        # leaving OTel SeverityText empty. Map PostgreSQL severities into OTel
        # severity_text/severity_number without modifying the log body.
        "transform/cnpg_log_severity" = {
          error_mode = "ignore"
          log_statements = [{
            context = "log"
            conditions = [
              "resource.attributes[\"k8s.container.name\"] == \"postgres\" and IsString(body) and IsMatch(body, \"^\\\\s*\\\\{\") and IsMatch(body, \"\\\"error_severity\\\"\\\\s*:\")",
            ]
            statements = [
              "merge_maps(cache, ParseJSON(body), \"upsert\")",
              "set(cache[\"pg_sev\"], cache[\"record\"][\"error_severity\"]) where IsMap(cache[\"record\"]) and IsString(cache[\"record\"][\"error_severity\"])",
              "set(severity_text, \"DEBUG\") where IsString(cache[\"pg_sev\"]) and IsMatch(cache[\"pg_sev\"], \"^DEBUG\")",
              "set(severity_number, SEVERITY_NUMBER_DEBUG) where IsString(cache[\"pg_sev\"]) and IsMatch(cache[\"pg_sev\"], \"^DEBUG\")",
              "set(severity_text, \"INFO\") where IsString(cache[\"pg_sev\"]) and (cache[\"pg_sev\"] == \"INFO\" or cache[\"pg_sev\"] == \"NOTICE\" or cache[\"pg_sev\"] == \"LOG\")",
              "set(severity_number, SEVERITY_NUMBER_INFO) where IsString(cache[\"pg_sev\"]) and (cache[\"pg_sev\"] == \"INFO\" or cache[\"pg_sev\"] == \"NOTICE\" or cache[\"pg_sev\"] == \"LOG\")",
              "set(severity_text, \"WARN\") where IsString(cache[\"pg_sev\"]) and cache[\"pg_sev\"] == \"WARNING\"",
              "set(severity_number, SEVERITY_NUMBER_WARN) where IsString(cache[\"pg_sev\"]) and cache[\"pg_sev\"] == \"WARNING\"",
              "set(severity_text, \"ERROR\") where IsString(cache[\"pg_sev\"]) and cache[\"pg_sev\"] == \"ERROR\"",
              "set(severity_number, SEVERITY_NUMBER_ERROR) where IsString(cache[\"pg_sev\"]) and cache[\"pg_sev\"] == \"ERROR\"",
              "set(severity_text, \"FATAL\") where IsString(cache[\"pg_sev\"]) and (cache[\"pg_sev\"] == \"FATAL\" or cache[\"pg_sev\"] == \"PANIC\")",
              "set(severity_number, SEVERITY_NUMBER_FATAL) where IsString(cache[\"pg_sev\"]) and (cache[\"pg_sev\"] == \"FATAL\" or cache[\"pg_sev\"] == \"PANIC\")",
            ]
          }]
        }
        "transform/redact_logs" = {
          error_mode = "ignore"
          log_statements = [{
            context = "log"
            statements = [
              # Mask logins in string log bodies before export (path, query, resource, tuliprox order).
              "replace_pattern(body, \"(?i)(https?://[^/\\\\s\\\"']+/(?:m3u-stream/(?:(?:live|movie|series)/)?|(?:live|movie|series|timeshift|hls)/))[^/\\\\s\\\"'?]+/[^/\\\\s\\\"'?]+/([0-9]+)\", \"$$1[REDACTED]/[REDACTED]/$$2\") where IsString(body)",
              "replace_pattern(body, \"(?i)([?&](?:password|passwd|pwd|token|api_?key|secret)=)[^&#\\\\s\\\"'<>\\\\\\\\]+\", \"$$1[REDACTED]\") where IsString(body)",
              "replace_pattern(body, \"(?i)(https?://[^/\\\\s\\\"']+/resource/(?:m3u|epg|live|movie|series)/)[^/\\\\s\\\"'?]+/[^/\\\\s\\\"'?]+/\", \"$$1[REDACTED]/[REDACTED]/\") where IsString(body)",
              "replace_pattern(body, \"(?i)(\\\\btuliprox(?:\\\\.[a-z0-9-]+)*(?::[0-9]+)?/)[^/\\\\s\\\"'?]+/[^/\\\\s\\\"'?]+/([0-9]+)\", \"$$1[REDACTED]/[REDACTED]/$$2\") where IsString(body)",
            ]
          }]
        }
        "resource/k8s_flows" = { attributes = [{ key = "log.source", value = "k8s_flows", action = "upsert" }] }
      })
      exporters = local.otel_daemonset_exporters
      service = {
        telemetry = local.otel_telemetry
        pipelines = {
          logs             = { receivers = ["filelog", "otlp"], processors = local.otel_daemonset_logs_processor_chain, exporters = ["otlphttp"] }
          "logs/k8s_flows" = { receivers = ["filelog/hubble"], processors = ["memory_limiter", "resource/k8s_flows"], exporters = ["otlphttp"] }
          metrics          = { receivers = ["hostmetrics", "kubeletstats", "prometheus"], processors = local.otel_processor_chain, exporters = ["otlphttp/scrape"] }
          "metrics/otlp"   = { receivers = ["otlp"], processors = local.otel_otlp_metrics_processor_chain, exporters = ["otlphttp"] }
          traces           = { receivers = ["otlp"], processors = local.otel_traces_processor_chain, exporters = ["otlphttp"] }
        }
      }
    }

    resources = local.otel_daemonset_resources
    ports = {
      metrics   = { enabled = true, containerPort = 8888, servicePort = 8888, protocol = "TCP" }
      otlp      = { enabled = true, containerPort = 4317, servicePort = 4317, protocol = "TCP" }
      otlp-http = { enabled = true, containerPort = 4318, servicePort = 4318, protocol = "TCP" }
    }
  }
}

resource "helm_release" "otel_collector_daemonset" {
  depends_on = [
    helm_release.cilium,
    kubernetes_priority_class_v1.node_agent,
  ]

  name        = "otel-daemonset"
  repository  = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart       = "opentelemetry-collector"
  namespace   = module.namespace["observability"].name
  version     = local.otel_chart_version
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode(local.otel_daemonset_values)]
}

resource "kubernetes_service_v1" "otel_collector_daemonset" {
  depends_on = [helm_release.otel_collector_daemonset]

  metadata {
    name      = "otel-daemonset-opentelemetry-collector"
    namespace = module.namespace["observability"].name
    labels = {
      "app.kubernetes.io/instance" = "otel-daemonset"
      "app.kubernetes.io/name"     = "opentelemetry-collector"
      "component"                  = "agent-collector"
    }
  }

  spec {
    selector = {
      "app.kubernetes.io/instance" = "otel-daemonset"
      "app.kubernetes.io/name"     = "opentelemetry-collector"
      "component"                  = "agent-collector"
    }

    port {
      name        = "otlp"
      port        = 4317
      target_port = "otlp"
      protocol    = "TCP"
    }

    port {
      name        = "otlp-http"
      port        = 4318
      target_port = "otlp-http"
      protocol    = "TCP"
    }

    type                    = "ClusterIP"
    internal_traffic_policy = "Local"
  }
}

resource "kubernetes_service_v1" "otel_collector_daemonset_legacy_system" {
  depends_on = [module.namespace["system"]]

  metadata {
    name      = "otel-daemonset-opentelemetry-collector"
    namespace = module.namespace["system"].name
    labels = {
      "app.kubernetes.io/instance" = "otel-daemonset"
      "app.kubernetes.io/name"     = "opentelemetry-collector"
      "component"                  = "agent-collector"
    }
  }

  spec {
    type          = "ExternalName"
    external_name = "otel-daemonset-opentelemetry-collector.${module.namespace["observability"].name}.svc.cluster.local"

    port {
      name        = "otlp"
      port        = 4317
      target_port = "otlp"
      protocol    = "TCP"
    }

    port {
      name        = "otlp-http"
      port        = 4318
      target_port = "otlp-http"
      protocol    = "TCP"
    }
  }
}

# =============================================================================
# OTEL Collector - Deployment Mode
# =============================================================================

resource "helm_release" "otel_collector_deployment" {
  depends_on = [
    helm_release.cilium,
    helm_release.ztunnel,
    helm_release.tetragon,
    helm_release.trivy_operator,
  ]

  name        = "otel-cluster"
  repository  = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart       = "opentelemetry-collector"
  namespace   = module.namespace["observability"].name
  version     = local.otel_chart_version
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    image        = local.otel_image
    mode         = "deployment"
    replicaCount = 1

    presets = {
      clusterMetrics       = { enabled = true }
      kubernetesEvents     = { enabled = true }
      kubernetesAttributes = { enabled = true }
    }

    # The kubernetesAttributes preset's ClusterRole omits endpoints/services,
    # so any prometheus scrape job using kubernetes_sd_configs role=endpoints
    # silently fails with "endpoints is forbidden". Grant them explicitly.
    clusterRole = {
      create = true
      rules = [
        {
          apiGroups = [""]
          resources = ["endpoints", "services", "pods", "nodes", "namespaces"]
          verbs     = ["get", "list", "watch"]
        },
        # The 0.167 k8s_cluster receiver also watches volume lifecycle.
        # Chart 0.114 does not grant these informer permissions.
        {
          apiGroups = [""]
          resources = ["persistentvolumes", "persistentvolumeclaims"]
          verbs     = ["list", "watch"]
        },
        {
          apiGroups = ["discovery.k8s.io"]
          resources = ["endpointslices"]
          verbs     = ["get", "list", "watch"]
        },
        {
          nonResourceURLs = ["/metrics"]
          verbs           = ["get"]
        },
      ]
    }

    config = {
      receivers = {
        jaeger = null
        zipkin = null
        otlp   = null
        k8s_cluster = {
          metadata_collection_interval = "5m"
        }
        # Pull core v1 Pods every 30s so ClickHouse receives complete per-pod
        # request, init-order, restartPolicy, pod-level override, overhead, and
        # status/resize fields (uses existing pods get/list/watch RBAC).
        # transform/pod_requests strictly allowlists those keys before export.
        "k8sobjects/pods" = {
          auth_type = "serviceAccount"
          objects = [{
            name           = "pods"
            group          = ""
            mode           = "pull"
            interval       = "30s"
            field_selector = "status.phase!=Succeeded,status.phase!=Failed"
          }]
        }
        prometheus = {
          config = {
            scrape_configs = [
              {
                # Per-control-plane kube-apiserver /metrics (request rates,
                # latency histograms, inflight/APF saturation, etcd-via-apiserver
                # latency, workqueues, and Go heap/GC). Discovered via
                # control-plane nodes rather than the ClusterIP Service so every
                # apiserver is scraped individually with a stable `node` label
                # and `up` drops to 0 if an apiserver goes down.
                job_name          = "kube-apiserver"
                scrape_interval   = "30s"
                scrape_timeout    = "15s"
                scheme            = "https"
                bearer_token_file = "/var/run/secrets/kubernetes.io/serviceaccount/token"
                tls_config = {
                  ca_file              = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
                  insecure_skip_verify = false
                }
                kubernetes_sd_configs = [{
                  role = "node"
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_node_labelpresent_node_role_kubernetes_io_control_plane"]
                    action        = "keep"
                    regex         = "true"
                  },
                  {
                    source_labels = ["__meta_kubernetes_node_address_InternalIP"]
                    action        = "replace"
                    regex         = "(.+)"
                    replacement   = "$$1:6443"
                    target_label  = "__address__"
                  },
                  {
                    source_labels = ["__meta_kubernetes_node_name"]
                    target_label  = "node"
                  },
                ]
                # Bounded allowlist: raw kube-apiserver /metrics emits 15k+ series
                # (multiple redundant latency/size histograms and per-CRD buckets).
                metric_relabel_configs = [{
                  source_labels = ["__name__"]
                  action        = "keep"
                  regex         = "apiserver_request_total|apiserver_request_duration_seconds_(bucket|sum|count)|apiserver_request_terminations_total|apiserver_current_inflight_requests|apiserver_longrunning_requests|apiserver_dropped_requests_total|apiserver_flowcontrol_rejected_requests_total|apiserver_flowcontrol_current_inqueue_requests|apiserver_flowcontrol_current_executing_requests|apiserver_flowcontrol_dispatched_requests_total|apiserver_storage_objects|apiserver_storage_size_bytes|etcd_request_duration_seconds_(bucket|sum|count)|etcd_requests_total|etcd_db_total_size_in_bytes|workqueue_depth|workqueue_adds_total|workqueue_queue_duration_seconds_(bucket|sum|count)|workqueue_unfinished_work_seconds|process_resident_memory_bytes|process_cpu_seconds_total|process_open_fds|go_goroutines|go_gc_duration_seconds(_sum|_count)?|go_memstats_heap_inuse_bytes|go_memstats_heap_alloc_bytes|go_memstats_gc_sys_bytes"
                }]
              },
              {
                # Per-control-plane etcd metrics on :2381 (WAL fsync, BoltDB
                # backend commit, Raft leader changes/proposals, MVCC DB size,
                # peer RTT). Activated once `core` applies
                # cluster.etcd.extraArgs.listen-metrics-urls on control-plane
                # nodes (tofu/home/talos_cluster.tf).
                job_name        = "etcd"
                scrape_interval = "30s"
                scrape_timeout  = "10s"
                kubernetes_sd_configs = [{
                  role = "node"
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_node_labelpresent_node_role_kubernetes_io_control_plane"]
                    action        = "keep"
                    regex         = "true"
                  },
                  {
                    source_labels = ["__meta_kubernetes_node_address_InternalIP"]
                    action        = "replace"
                    regex         = "(.+)"
                    replacement   = "$$1:2381"
                    target_label  = "__address__"
                  },
                  {
                    source_labels = ["__meta_kubernetes_node_name"]
                    target_label  = "node"
                  },
                ]
                metric_relabel_configs = [{
                  source_labels = ["__name__"]
                  action        = "keep"
                  regex         = "etcd_server_has_leader|etcd_server_is_leader|etcd_server_leader_changes_seen_total|etcd_server_proposals_committed_total|etcd_server_proposals_applied_total|etcd_server_proposals_pending|etcd_server_proposals_failed_total|etcd_server_slow_apply_total|etcd_server_slow_read_indexes_total|etcd_server_read_indexes_failed_total|etcd_server_quota_backend_bytes|etcd_server_health_failures|etcd_disk_wal_fsync_duration_seconds_(bucket|sum|count)|etcd_disk_backend_commit_duration_seconds_(bucket|sum|count)|etcd_disk_backend_snapshot_duration_seconds_(bucket|sum|count)|etcd_disk_wal_write_bytes_total|etcd_mvcc_db_total_size_in_bytes|etcd_mvcc_db_total_size_in_use_in_bytes|etcd_mvcc_put_total|etcd_mvcc_range_total|etcd_mvcc_delete_total|etcd_mvcc_txn_total|etcd_mvcc_watcher_total|etcd_mvcc_slow_watcher_total|etcd_debugging_mvcc_db_compaction_total_duration_milliseconds_(bucket|sum|count)|etcd_debugging_mvcc_db_compaction_pause_duration_milliseconds_(bucket|sum|count)|etcd_debugging_mvcc_db_compaction_keys_total|etcd_network_peer_round_trip_time_seconds_(bucket|sum|count)|etcd_network_peer_sent_failures_total|etcd_network_active_peers|etcd_network_client_grpc_received_bytes_total|etcd_network_client_grpc_sent_bytes_total|etcd_network_snapshot_send_failures_total|grpc_server_handled_total|grpc_server_started_total|process_resident_memory_bytes|process_cpu_seconds_total|process_open_fds|go_goroutines"
                }]
              },
              {
                job_name        = "istiod"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["istiod.istio-system.svc.cluster.local:15014"]
                }]
              },
              {
                # deskplane-mcp agent-loop metrics: task outcomes, turn counts, and
                # llm/ttft/action/screenshot latency histograms from /metrics.
                job_name        = "deskplane-mcp"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["deskplane-mcp.deskplane.svc.cluster.local:8100"]
                }]
              },
              {
                # web tier http histograms + proxy/session gauges on the private metrics port.
                job_name        = "deskplane-serve"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["deskplane.deskplane.svc.cluster.local:9090"]
                }]
              },
              {
                # reconciler metrics (sessions_total, failures, create latency).
                job_name        = "deskplane-controller"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["deskplane-controller-metrics.deskplane.svc.cluster.local:8081"]
                }]
              },
              {
                # Cilium Hubble L7/L4 metrics — `hubble_*` series with
                # source/destination workload labels. Cilium-agent exposes
                # them on :9965 when hubble.metrics.enabled is set (see
                # cilium.tf). Same DaemonSet pattern as ztunnel below.
                job_name        = "hubble"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = ["kube-system"] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_k8s_app"]
                    action        = "keep"
                    regex         = "cilium"
                  },
                  {
                    source_labels = ["__address__"]
                    action        = "replace"
                    regex         = "([^:]+)(?::\\d+)?"
                    replacement   = "$$1:9965"
                    target_label  = "__address__"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
              },
              {
                # ztunnel is a DaemonSet with no Service in front — the
                # previous endpoints-based scrape silently matched nothing.
                # Discover pods directly and target the ztunnel-stats port
                # (15020) on each one.
                job_name        = "ztunnel"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = ["istio-system"] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app"]
                    action        = "keep"
                    regex         = "ztunnel"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "ztunnel-stats"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # DaemonSet on talos-neo + talos-smith. Do NOT scrape the
                # ClusterIP Service DNS — kube-proxy picks one endpoint per
                # scrape, so the other GPU series goes null and Grafana shows
                # white stripes (especially visible once GPUs are idle).
                job_name        = "dcgm-exporter"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [module.namespace["gpu-system"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "dcgm-exporter"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
              },
              {
                # Per-process GPU VRAM (`nvidia_smi_compute_app_used_memory_bytes` +
                # `container_id`) and clock throttle reasons / pstate on GPU nodes.
                job_name        = "nvidia-gpu-exporter"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [module.namespace["gpu-system"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "nvidia-gpu-exporter"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
              },
              {
                # Read-only stat() metadata for model weights & config files on
                # gpu-model-storage (size, mtime, presence; zero file contents).
                job_name        = "gpu-model-filestat-exporter"
                scrape_interval = "60s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.gpu_model_storage_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "gpu-model-filestat-exporter"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
              },
              {
                # Per-cgroup kernel memory pressure (PSI) from Telegraf on
                # talos-smith. Preserves Telegraf measurement timestamps via
                # honor_timestamps and strips the /sys/fs/cgroup mount prefix.
                job_name         = "node-cgroup-pressure"
                scrape_interval  = "2s"
                scrape_timeout   = "2s"
                honor_timestamps = true
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.node_cgroup_pressure_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = local.node_cgroup_pressure_name
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
                metric_relabel_configs = [
                  {
                    source_labels = ["__name__"]
                    action        = "keep"
                    regex         = "cgroup_memory_pressure_(some_total|full_total|full_avg10)"
                  },
                  {
                    source_labels = ["path"]
                    action        = "replace"
                    regex         = "^/sys/fs/cgroup(/.*)$"
                    replacement   = "$$1"
                    target_label  = "cgroup"
                  },
                  {
                    regex  = "^path$"
                    action = "labeldrop"
                  },
                ]
              },
              {
                # Per-group memory counters from the talos-neo reader. A separate job
                # keeps its sample_limit away from talos-smith: growth past 4000 samples
                # fails this scrape only. The root group gets cgroup="/".
                job_name         = "node-cgroup-memory"
                scrape_interval  = "5s"
                scrape_timeout   = "5s"
                honor_timestamps = true
                sample_limit     = 4000
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.node_cgroup_pressure_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = local.node_cgroup_memory_name
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
                metric_relabel_configs = [
                  {
                    source_labels = ["__name__"]
                    action        = "keep"
                    regex         = "cgroup_memory_(pressure_some_total|pressure_full_total|pressure_full_avg10|stat_anon|stat_file|stat_shmem|stat_workingset_refault_file|stat_pgscan|stat_pgsteal|current|max|high|events_high|events_max|events_oom|events_oom_kill)"
                  },
                  {
                    source_labels = ["path"]
                    action        = "replace"
                    regex         = "^/sys/fs/cgroup$"
                    replacement   = "/"
                    target_label  = "cgroup"
                  },
                  {
                    source_labels = ["path"]
                    action        = "replace"
                    regex         = "^/sys/fs/cgroup(/.*)$"
                    replacement   = "$$1"
                    target_label  = "cgroup"
                  },
                  {
                    regex  = "^path$"
                    action = "labeldrop"
                  },
                ]
              },
              {
                job_name        = "node-exporter"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [module.namespace["observability"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = local.node_exporter_name
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                ]
              },
              {
                job_name        = "kube-state-metrics"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["${local.kube_state_metrics_name}.${module.namespace["observability"].name}.svc.cluster.local:${local.kube_state_metrics_port}"]
                }]
              },
              {
                # cert-manager already exposes certificate lifecycle metrics
                # on its controller service. Scrape the existing endpoint into
                # the central Prometheus path; do not add a second in-cluster
                # certificate exporter for Kubernetes Secrets.
                job_name        = "cert-manager"
                scrape_interval = "60s"
                static_configs = [{
                  targets = ["cert-manager.cert-manager.svc.cluster.local:9402"]
                }]
              },
              {
                job_name        = "cnpg"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role = "pod"
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_cnpg_io_cluster"]
                    action        = "keep"
                    regex         = ".+"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_label_cnpg_io_cluster"]
                    target_label  = "cluster"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
                # Keep cnpg_pg_settings_setting{name="max_connections"} for
                # CNPG connection-% dashboards and alerts (!496); drop all other
                # static pg_settings (~99.7%, ~45.8M rows/day) and extension
                # update flags (~3.1M rows/day).
                metric_relabel_configs = [
                  {
                    source_labels = ["__name__", "name"]
                    separator     = ";"
                    regex         = "cnpg_pg_settings_setting;max_connections"
                    action        = "replace"
                    target_label  = "__tmp_keep_setting"
                    replacement   = "yes"
                  },
                  {
                    source_labels = ["__name__", "__tmp_keep_setting"]
                    separator     = ";"
                    regex         = "cnpg_pg_settings_setting;|cnpg_pg_extensions_update_available;.*"
                    action        = "drop"
                  },
                  {
                    regex  = "__tmp_keep_setting"
                    action = "labeldrop"
                  },
                ]
              },
              {
                # mnemo PromEx /metrics (search/RAG latency + quality histograms,
                # Phoenix/Ecto/Oban/BEAM). Added 2026-07-09 with the Postgres
                # search cutover — PromEx existed before but was never scraped.
                job_name        = "mnemo"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [local.mnemo_namespace] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app", "__meta_kubernetes_pod_label_component"]
                    action        = "keep"
                    regex         = "mnemo;app"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "http"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Daimyo control plane §15.4 metrics on the private :9090
                # port. Per pod, not the Service: counters are per replica.
                job_name        = "daimyo"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = ["daimyo-system"] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name", "__meta_kubernetes_pod_label_app_kubernetes_io_component"]
                    action        = "keep"
                    regex         = "daimyo;server"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Daimyo molecule runner pool metrics on the private :9090 port.
                # Per pod, not the headless Service: gauges/counters are per runner.
                job_name        = "daimyo-molecule"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = ["daimyo-system"] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name", "__meta_kubernetes_pod_label_app_kubernetes_io_component"]
                    action        = "keep"
                    regex         = "daimyo;molecule"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Delphi unified Search, RAG, Graph & Analytical SQL server
                # private :9090 /metrics. Per pod, not the Service: counters,
                # histograms, and pgxpool stats are per replica.
                job_name        = "delphi"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [module.namespace["delphi"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
                    action        = "keep"
                    regex         = "delphi"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Augur stall detection needs only the committed-step age. /metrics
                # needs no headers; never send auth headers here because Augur
                # trusts X-Forwarded-User from any peer that can reach it.
                job_name        = "augur"
                scrape_interval = "30s"
                scrape_timeout  = "10s"
                scheme          = "http"
                metrics_path    = "/metrics"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = ["augur"] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "augur"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "http"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
                metric_relabel_configs = [{
                  source_labels = ["__name__"]
                  action        = "keep"
                  regex         = "augur_(last_step_age_seconds|jemalloc_bytes|jemalloc_opt|collection_entries|live_runtime_state_bytes|engine_checkpoint_bytes|miss_replay_.*)"
                }]
              },
              {
                # Tetragon agent is a DaemonSet behind a Service. Scrape
                # endpoints directly so every node agent is represented rather
                # than one load-balanced service target.
                job_name        = "tetragon"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.tetragon_namespace] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "tetragon"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                job_name        = "tetragon-operator"
                scrape_interval = "30s"
                static_configs = [{
                  targets = ["tetragon-operator-metrics.${local.tetragon_namespace}.svc.cluster.local:2113"]
                }]
              },
              {
                job_name = "trivy-operator"
                # 5m: the endpoint carries ~88k per-CVE samples since
                # metricsVulnIdEnabled; parsing that at 30s tripped the
                # collector memory_limiter and refused ALL scrape pools.
                # CVE findings change on scan cadence, not seconds.
                scrape_interval = "5m"
                scrape_timeout  = "1m"
                static_configs = [{
                  targets = ["trivy-operator.${local.trivy_operator_namespace}.svc.cluster.local:80"]
                }]
                # Keep only Critical rows of trivy_vulnerability_id (used by the
                # fixable-criticals alert); drop the rest at scrape time.
                metric_relabel_configs = [{
                  source_labels = ["__name__", "severity"]
                  regex         = "trivy_vulnerability_id;(Unknown|Low|Medium|High)"
                  action        = "drop"
                }]
              },
              {
                job_name        = "nut_exporter"
                scrape_interval = "30s"
                metrics_path    = "/ups_metrics"
                params          = { ups = ["ups"] }
                static_configs = [{
                  targets = ["${kubernetes_service_v1.ups_management.metadata[0].name}.${local.ups_namespace}.svc.cluster.local:${local.ups_exporter_port}"]
                }]
              },
              {
                job_name        = "qbittorrent-exporter"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.qbittorrent_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "qbittorrent-exporter"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                ]
              },
              {
                job_name        = "jellyfin-exporter"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.jellyfin_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "jellyfin-exporter"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                ]
              },
              {
                # Moira router: per-replica route/refusal/upstream counters (endpoints
                # SD so each of the 2 replicas is scraped, not one via the Service).
                job_name        = "moira"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "endpoints"
                  namespaces = { names = [local.litellm_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_service_name"]
                    action        = "keep"
                    regex         = "moira"
                  },
                  {
                    source_labels = ["__meta_kubernetes_endpoint_port_name"]
                    action        = "keep"
                    regex         = "http"
                  },
                ]
              },
              {
                # Moira quota poller: poll failures and per-provider window usage.
                job_name        = "moira-poller"
                scrape_interval = "60s"
                static_configs = [{
                  targets = ["moira-poller-metrics.${local.litellm_ns}.svc.cluster.local:${local.moira_poller_metrics_port}"]
                }]
              },
              {
                # Shared Aether NATS JetStream event fabric (`events` namespace):
                # per-pod prometheus-nats-exporter sidecar on :7777 (port `prom-metrics`).
                job_name        = "aether-nats"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [local.events_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name", "__meta_kubernetes_pod_label_app_kubernetes_io_instance"]
                    action        = "keep"
                    regex         = "nats;aether-nats"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "prom-metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Unified S3 object event bridge (`events` namespace): :9096/metrics.
                job_name        = "s3-jetstream"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [local.events_ns] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name", "__meta_kubernetes_pod_label_app_kubernetes_io_instance"]
                    action        = "keep"
                    regex         = "s3-jetstream;s3-jetstream"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "http"
                  },
                  {
                    source_labels = ["__meta_kubernetes_namespace"]
                    target_label  = "namespace"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Kyverno admission/background/cleanup/reports controller metrics on :8000.
                job_name        = "kyverno"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [module.namespace["kyverno"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_part_of"]
                    action        = "keep"
                    regex         = "kyverno"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics-port"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_component"]
                    target_label  = "component"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
              {
                # Self-telemetry for in-cluster OTel collectors (otel-daemonset
                # and otel-cluster) on :8888 so queue fullness, refused items,
                # and exporter failures are visible in ClickHouse and alerts.
                job_name        = "otel-k8s-collectors"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [module.namespace["observability"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
                    action        = "keep"
                    regex         = "opentelemetry-collector"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_instance"]
                    target_label  = "collector"
                  },
                ]
              },
              {
                # Self-telemetry for the all-node eBPF CPU profiler DaemonSet on
                # :8888 (memory_limiter refusals, heap, BPF map load, parse lag).
                job_name        = "otel-profiler"
                scrape_interval = "30s"
                kubernetes_sd_configs = [{
                  role       = "pod"
                  namespaces = { names = [module.namespace["observability"].name] }
                }]
                relabel_configs = [
                  {
                    source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
                    action        = "keep"
                    regex         = local.otel_profiler_name
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_container_port_name"]
                    action        = "keep"
                    regex         = "metrics"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_node_name"]
                    target_label  = "node"
                  },
                  {
                    source_labels = ["__meta_kubernetes_pod_name"]
                    target_label  = "pod"
                  },
                ]
              },
            ]
          }
        }
      }
      processors = merge(local.otel_processors, {
        "transform/entity_events" = {
          error_mode = "ignore"
          log_statements = [{
            context = "resource"
            statements = [
              "set(attributes[\"service.name\"], \"k8s-cluster\") where attributes[\"service.name\"] == nil",
              "set(attributes[\"service.namespace\"], \"observability\") where attributes[\"service.namespace\"] == nil",
              "set(attributes[\"aether.vcluster.namespace\"], attributes[\"k8s.namespace.name\"]) where attributes[\"aether.vcluster.namespace\"] == nil and attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
              "set(attributes[\"service.namespace\"], \"seven30\") where attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
              "set(attributes[\"aether.tenant\"], \"seven30\") where attributes[\"service.namespace\"] == \"seven30\"",
            ]
          }]
        }
        # Strict allowlist minimization for pulled v1 Pod objects: exports only
        # identity, container/init-container request specs (preserving index and
        # restartPolicy), pod-level requests, overhead, and Kubernetes v1.36.5
        # PodRequests status/resize fields. A present requests, overhead,
        # resources or allocatedResources object that has no other exported key
        # exports <path>.present=true.
        # Never exports env, command, args, annotations, labels, images, volumes,
        # or messages. error_mode=propagate ensures a transform failure drops the
        # record instead of exporting a full Pod object.
        "transform/pod_requests" = {
          error_mode = "propagate"
          log_statements = [
            {
              context = "resource"
              statements = [
                "set(attributes[\"service.name\"], \"k8s-pod-requests\")",
                "set(attributes[\"service.namespace\"], \"observability\")",
                "set(attributes[\"log.source\"], \"k8s_pod_requests\")",
              ]
            },
            {
              context = "log"
              statements = [
                "set(attributes[\"aether.pod_requests.schema\"], \"1\")",
                "set(body, \"{}\") where not IsMap(body)",
                # flatten drops empty maps, but Kubernetes reads a present
                # resources object differently from a missing one. Mark every
                # present object, then drop the marker where a cpu, memory or
                # requests key already proves presence (row size). Quotes inside
                # string values are escaped, so these match only real keys.
                "set(cache[\"pod\"], String(body)) where IsMap(body)",
                "replace_pattern(cache[\"pod\"], \"\\\"(requests|overhead|resources|allocatedResources)\\\":\\\\{\", \"\\\"$$1\\\":{\\\"present\\\":true,\") where IsMap(body)",
                "replace_pattern(cache[\"pod\"], \"\\\"present\\\":true,\\\\}\", \"\\\"present\\\":true}\") where IsMap(body)",
                "replace_pattern(cache[\"pod\"], \"\\\"present\\\":true,\\\"(cpu|memory)\\\":\", \"\\\"$$1\\\":\") where IsMap(body)",
                "replace_pattern(cache[\"pod\"], \"\\\"present\\\":true,((?:\\\"claims\\\":\\\\[[^\\\\[\\\\]]*\\\\],)?(?:\\\"limits\\\":\\\\{[^{}]*\\\\},)?\\\"requests\\\":\\\\{)\", \"$$1\") where IsMap(body)",
                "set(body, ParseJSON(cache[\"pod\"])) where IsMap(body)",
                "flatten(body) where IsMap(body)",
                "keep_matching_keys(body, \"^(metadata\\\\.(namespace|name|uid)|spec\\\\.(nodeName|resources\\\\.present|(resources\\\\.requests|overhead)\\\\.(cpu|memory|present)|(containers|initContainers)\\\\.\\\\d+\\\\.(name|resources\\\\.present|resources\\\\.requests\\\\.(cpu|memory|present))|initContainers\\\\.\\\\d+\\\\.restartPolicy)|status\\\\.(phase|resources\\\\.present|(allocatedResources|resources\\\\.requests)\\\\.(cpu|memory|present)|(containerStatuses|initContainerStatuses)\\\\.\\\\d+\\\\.(name|resources\\\\.present|(allocatedResources|resources\\\\.requests)\\\\.(cpu|memory|present))|conditions\\\\.\\\\d+\\\\.(type|reason|status)|nodeAllocatableResourceClaimStatuses\\\\.\\\\d+\\\\.resources\\\\.(cpu|memory|present)))$\") where IsMap(body)",
              ]
            },
          ]
        }
      })
      exporters = local.otel_cluster_exporters
      service = {
        telemetry = local.otel_telemetry
        pipelines = {
          logs                 = { receivers = ["k8sobjects"], processors = local.otel_processor_chain, exporters = ["otlphttp"] }
          "logs/entity_events" = { receivers = ["k8s_cluster"], processors = ["memory_limiter", "resource", "transform/entity_events"], exporters = ["otlphttp"] }
          "logs/pod_requests"  = { receivers = ["k8sobjects/pods"], processors = ["memory_limiter", "resource", "transform/pod_requests"], exporters = ["otlphttp"] }
          metrics              = { receivers = ["k8s_cluster", "prometheus"], processors = local.otel_processor_chain, exporters = ["otlphttp"] }
          traces               = null
        }
      }
    }

    resources = local.otel_resources
    ports = {
      metrics   = { enabled = true, containerPort = 8888, servicePort = 8888, protocol = "TCP" }
      otlp      = { enabled = false }
      otlp-http = { enabled = false }
    }
  })]
}
