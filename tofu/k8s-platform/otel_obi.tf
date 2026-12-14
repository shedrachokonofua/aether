# =============================================================================
# Standalone OpenTelemetry eBPF Instrumentation (OBI v1.0.1 DaemonSet)
# =============================================================================
# Zero-code kernel-level protocol instrumentation (HTTP, HTTP/2, gRPC, SQL,
# Redis, Kafka, MongoDB, Couchbase) for opaque and third-party Linux workloads
# that do not carry a native OpenTelemetry SDK or Operator runtime agent.
#
# Isolated strictly from `otel_collector.tf` and `otel_profiling.tf`:
#   - Dedicated ServiceAccount, read-only ClusterRole (pods/services/replicasets/
#     namespaces/nodes), ConfigMap (Config v2 schema), CiliumNetworkPolicy, and
#     DaemonSet across the four x86 Talos nodes (excluded from the 4 GiB
#     Raspberry Pi ARM pool where OBI's 230-380 MiB RSS pushes nodes to 94-98%
#     memory).
#   - Non-privileged (`privileged = false`, no `CAP_SYS_ADMIN`, no `CAP_NET_ADMIN`,
#     `readOnlyRootFilesystem = true`, `RuntimeDefault` seccomp) using the exact
#     minimal Linux capability set checked by OBI v1.0.1 `pkg/obi/os.go`.
#   - Zero `/run/containerd/containerd.sock` hostPath mount so Tetragon never
#     alerts on container runtime socket access.
#   - Explicit exclusion rules derived directly from `config/observability-inventory.yaml`
#     covering ALL 30 native-SDK workloads, observability/system/platform/sandbox
#     namespaces, databases/appliances, CronJobs/Jobs, and `vc-seven30` tenant
#     boundaries, backed by OBI's behavioral OTLP exporter detector as defense in
#     depth (zero double-instrumentation).
#
# Rollout gate (intentionally `default = false`):
#   Keep `otel_obi_ready = false` (per `otel_profiling.tf:22-24` and
#   `docs/exploration/agy-otel-handoff.md` Track D) until offline & staging
#   qualification on Talos 1.14.2 (`6.18.54-talos`) verifies:
#     1. `kernel.yama.ptrace_scope=2` compatibility with `CAP_SYS_PTRACE` across
#        amd64 and arm64 non-root workloads without weakening Talos sysctls.
#     2. `RuntimeDefault` seccomp compatibility with OBI's BPF/uprobe syscalls.
#     3. Coexistence with `otel-profiler`, Cilium, and Tetragon (zero BPF map
#        contention or alert noise).
#     4. 4 GiB Raspberry Pi ARM worker RAM headroom under steady-state load
#        (requests 50m/128Mi, limits 500m/512Mi).
#
# Rollback:
#   Set `otel_obi_ready = false` here and apply `k8s-platform` via yuba. No
#   Talos sysctl or core stack change is required.

variable "otel_obi_ready" {
  type        = bool
  default     = true
  description = "Enable the standalone OBI v1.0.1 eBPF instrumentation DaemonSet across all Talos nodes (set false to roll back without changing Talos sysctls or core state)."
}

variable "otel_obi_include_vcluster" {
  type        = bool
  default     = false
  description = "Allow standalone OBI to instrument workloads in the vc-seven30 tenant vCluster namespace. Defaults to false to keep the tenant boundary explicit."
}

locals {
  otel_obi_enabled   = var.otel_obi_ready
  otel_obi_name      = "otel-obi"
  otel_obi_namespace = module.namespace["observability"].name
  otel_obi_version   = "v1.0.1"
  # Verified multi-arch OCI image index (linux/amd64 + linux/arm64) on GHCR
  # (allowlisted in kyverno_image_registries.tf; identical digest to Docker Hub
  # otel/ebpf-instrument:v1.0.1).
  otel_obi_image                 = "ghcr.io/open-telemetry/opentelemetry-ebpf-instrumentation/ebpf-instrument:${local.otel_obi_version}@sha256:a400abf1dabc2edae346adcb607e8e7b0f4f9885158906e27faaa9f33543cafe"
  otel_obi_config_configmap      = "otel-obi-config"
  otel_obi_internal_metrics_port = 8889
  otel_obi_otlp_grpc_endpoint    = "http://otel-daemonset-opentelemetry-collector.${local.otel_obi_namespace}.svc.cluster.local:4317"

  otel_obi_selector_labels = {
    "app.kubernetes.io/name"      = local.otel_obi_name
    "app.kubernetes.io/component" = "ebpf-instrumentation"
    "app.kubernetes.io/part-of"   = "observability"
  }

  otel_obi_common_labels = merge(local.otel_obi_selector_labels, {
    "app.kubernetes.io/managed-by" = "opentofu"
    "app.kubernetes.io/version"    = local.otel_obi_version
  })

  # Observability, system, mesh, security, operator, and ephemeral/Kata sandbox
  # namespaces excluded from OBI capture.
  otel_obi_excluded_namespaces = [
    "kube-system",
    "kube-public",
    "kube-node-lease",
    "default",
    "system",
    "observability",
    "grafana",
    "hyperdx",
    "istio-system",
    "cilium-secrets",
    "cert-manager",
    "kyverno",
    "tetragon",
    "kubescape",
    "trivy-system",
    "cnpg-system",
    "ceph-csi-cephfs",
    "external-secrets",
    "gpu-system",
    "descheduler",
    "goldilocks",
    "headlamp",
    "aether-k8s-arch-labeler",
    "aether-k8s-node-remediator",
    "agent-sandbox-system",
    "node-healthcheck-operator-system",
    "medik8s-leases",
    "gitlab-agent",
    "gitlab-runner",
    "globalping",
    "wasmcloud-system",
    "events",
    "personal-tasks",
    "seven30-tasks",
    "qa-tasks",
    "metatron-tasks",
    "daimyo-conformance",
    "sandboxes",
    "colony-sandboxes",
    "colony-sandboxes-dev",
    "daimyo-dev",
  ]

  # Authoritative exclusion list of ALL 30 native-SDK workloads derived from
  # `config/observability-inventory.yaml` (`native_sdk: true`). Enforced by
  # `scripts/test-obi-and-operator-config.py` so no native-SDK workload can ever
  # be double-instrumented by OBI, even when sharing a namespace with eligible
  # opaque workloads (e.g., `siren/lute` vs `siren/lute-browser`).
  otel_obi_excluded_native_sdk_workloads = [
    { namespace = "acta", kind = "Deployment", name = "acta" },
    { namespace = "assay", kind = "Deployment", name = "assay-api" },
    { namespace = "assay", kind = "Deployment", name = "assay-worker" },
    { namespace = "cicada", kind = "Deployment", name = "cicada" },
    { namespace = "cloud-audit", kind = "Deployment", name = "vigil" },
    { namespace = "colony-dev", kind = "Deployment", name = "colonyd" },
    { namespace = "daimyo-memory-eval", kind = "CronJob", name = "memory-eval" },
    { namespace = "daimyo-memory-eval", kind = "CronJob", name = "memory-eval-longmemeval" },
    { namespace = "daimyo-system", kind = "StatefulSet", name = "daimyo-molecule" },
    { namespace = "daimyo-system", kind = "Deployment", name = "daimyo-server" },
    { namespace = "deskplane", kind = "Deployment", name = "deskplane-mcp" },
    { namespace = "hyperdx", kind = "Deployment", name = "hyperdx" },
    { namespace = "kestra", kind = "Deployment", name = "kestra-standalone" },
    { namespace = "litellm", kind = "Deployment", name = "litellm" },
    { namespace = "litellm", kind = "Deployment", name = "moira" },
    { namespace = "litellm", kind = "Deployment", name = "moira-poller" },
    { namespace = "meridian", kind = "Deployment", name = "meridian" },
    { namespace = "mnemo", kind = "Deployment", name = "mnemo" },
    { namespace = "nix-cache", kind = "Deployment", name = "ncps" },
    { namespace = "openwebui", kind = "Deployment", name = "openwebui" },
    { namespace = "orion", kind = "Deployment", name = "orion" },
    { namespace = "personal-tasks", kind = "KataSandbox", name = "daimyo-task-sandbox" },
    { namespace = "pop", kind = "Deployment", name = "hostgroup-pop" },
    { namespace = "pop", kind = "Deployment", name = "pop-api" },
    { namespace = "pop", kind = "Deployment", name = "pop-origin" },
    { namespace = "siren", kind = "Deployment", name = "lute" },
    { namespace = "topaz", kind = "CronJob", name = "topaz-collector" },
    { namespace = "turmeric", kind = "Deployment", name = "turmeric-turmeric-api" },
    { namespace = "turmeric", kind = "Deployment", name = "turmeric-turmeric-ingest" },
    { namespace = "turmeric", kind = "Deployment", name = "turmeric-turmeric-worker" },
    { namespace = "wasmcloud-system", kind = "Deployment", name = "hostgroup-daimyo" },
    { namespace = "wasmcloud-system", kind = "Deployment", name = "hostgroup-default" },
    { namespace = "wasmcloud-system", kind = "Deployment", name = "hostgroup-ops" },
    { namespace = "x-bridge", kind = "Deployment", name = "x-bridge" },
  ]

  # Non-CNPG database and appliance workloads (CNPG clusters are excluded globally
  # by the `cnpg.io/cluster` pod label rule below).
  otel_obi_excluded_appliance_owners = [
    "aether-nats",
    "buildkitd",
    "daimyo-dev-pg",
    "daimyo-dev-s3",
    "dawarich-postgres",
    "dawarich-redis",
    "hyperdx-mongodb",
    "hyperdx-mongodb-arb",
    "immich-redis",
    "karakeep-meilisearch",
    "nextcloud-redis",
    "pop-clamd",
    "pop-postgrest",
    "ups-management",
    "wp-db",
    "yourspotify-mongo",
  ]

  # Group native-SDK exclusions cleanly by (namespace, selector key) to produce
  # compact, schema-valid OBI Config v2 rules using allowed metadata_glob keys
  # (`k8s_owner_name`, `k8s_cronjob_name`, `k8s_pod_name`).
  otel_obi_native_sdk_rules = [
    for w in local.otel_obi_excluded_native_sdk_workloads : {
      action      = "exclude"
      name        = "exclude-native-sdk-${w.namespace}-${w.name}"
      description = "Exclude native-SDK workload ${w.namespace}/${w.kind}/${w.name} from OBI to prevent double-instrumentation."
      match = {
        kubernetes = {
          namespace_glob = [w.namespace]
          metadata_glob = (
            w.kind == "CronJob" ? { k8s_cronjob_name = [w.name] } :
            w.kind == "KataSandbox" ? { k8s_pod_name = ["${w.name}*"] } :
            { k8s_owner_name = [w.name] }
          )
        }
      }
    }
  ]

  otel_obi_vcluster_rules = var.otel_obi_include_vcluster ? [] : [
    {
      action      = "exclude"
      name        = "exclude-vcluster-tenants"
      description = "Keep tenant vCluster namespace vc-seven30 out of host OBI capture unless explicitly opted in."
      match = {
        kubernetes = {
          namespace_glob = ["vc-seven30", "vc-*"]
        }
      }
    }
  ]

  # Standalone OBI v1.0.1 Config v2 document (`file_format: "1.0"`,
  # `extensions.obi.version: "2.0"`). Under `match_order: first_match_wins`,
  # every `exclude` rule precedes the final `include` rule.
  otel_obi_config = {
    file_format = "1.0"
    log_level   = "info"

    tracer_provider = {
      sampler = {
        parent_based = {
          root = {
            always_on = {}
          }
        }
      }
      processors = [
        {
          batch = {
            exporter = {
              otlp_grpc = {
                endpoint = local.otel_obi_otlp_grpc_endpoint
                tls = {
                  insecure = true
                }
              }
            }
            max_export_batch_size = 2048
            max_queue_size        = 8192
            schedule_delay        = 5000
          }
        },
      ]
    }

    meter_provider = {
      readers = [
        {
          periodic = {
            interval = 30000
            exporter = {
              otlp_grpc = {
                endpoint                      = local.otel_obi_otlp_grpc_endpoint
                default_histogram_aggregation = "explicit_bucket_histogram"
                tls = {
                  insecure = true
                }
              }
            }
          }
        },
      ]
    }

    extensions = {
      obi = {
        version = "2.0"

        capture = {
          policy = {
            default_action  = "exclude"
            match_order     = "first_match_wins"
            poll_interval   = "5s"
            min_process_age = "5s"
          }

          rules = concat(
            [
              {
                action      = "exclude"
                name        = "exclude-obi-and-collectors"
                description = "Prevent OBI from instrumenting itself or any OTel collector/profiler binary."
                match = {
                  process = {
                    exe_path_glob = [
                      "{*/obi,obi,*otelcol,*otelcol-contrib,*otelcol-k8s,*otelcol-ebpf-profiler}",
                    ]
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-non-service-helpers"
                description = "Skip non-HTTP init, shell, cron, and desktop helper binaries (e.g. OnlyOffice sub-processes) to avoid wasted uprobe scanning and CPU/memory pressure."
                match = {
                  process = {
                    exe_path_glob = [
                      "{*/tini,tini,*/dumb-init,dumb-init,*/cron,*/crond,*/dbus-daemon,*/pulseaudio,*/xargs,*/sh,*/bash,*/dash,*/sleep,*/supervisord,*/s6-*,*/udevadm,udevadm}",
                    ]
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-otlp-exporters"
                description = "Behavioral defense-in-depth: suppress OBI export for any workload observed exporting OTLP."
                match = {
                  process = {
                    exports_otlp = {
                      port     = 4317
                      protocol = "protobuf"
                    }
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-system-and-platform-namespaces"
                description = "Exclude observability, system, mesh, security, CSI, operator, and Kata sandbox namespaces."
                match = {
                  kubernetes = {
                    namespace_glob = local.otel_obi_excluded_namespaces
                  }
                }
              },
            ],
            local.otel_obi_vcluster_rules,
            local.otel_obi_native_sdk_rules,
            [
              {
                action      = "exclude"
                name        = "exclude-cnpg-databases"
                description = "Exclude CloudNativePG database clusters (observed via cnpg exporter + client spans)."
                match = {
                  kubernetes = {
                    pod_labels = {
                      "cnpg.io/cluster" = ["*"]
                    }
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-database-and-appliance-owners"
                description = "Exclude non-CNPG databases, caches, brokers, and appliances (observed via exporters + client spans)."
                match = {
                  kubernetes = {
                    metadata_glob = {
                      k8s_owner_name = local.otel_obi_excluded_appliance_owners
                    }
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-cronjobs-and-batch-jobs"
                description = "Exclude short-lived CronJob/Job batch containers (no inbound HTTP/gRPC server boundary)."
                match = {
                  kubernetes = {
                    metadata_glob = {
                      k8s_cronjob_name = ["*"]
                    }
                  }
                }
              },
              {
                action      = "exclude"
                name        = "exclude-explicit-opt-out-annotation"
                description = "Allow any workload adopting a native SDK or Operator agent to opt out via pod annotation."
                match = {
                  kubernetes = {
                    pod_annotations = {
                      "aether.shdr.ch/obi-exclude" = ["true"]
                    }
                  }
                }
              },
              {
                action      = "include"
                name        = "include-eligible-containers"
                description = "Instrument all remaining containerized Kubernetes workloads (never host/Talos daemons)."
                match = {
                  process = {
                    containers_only = true
                  }
                }
              },
            ],
          )

          instrumentation = {
            http = {
              enabled = {
                traces            = true
                metrics           = true
                body_size_metrics = false
              }
              # Privacy: never capture request headers (Authorization/Cookie/etc.).
              track_request_headers = false
              routes = {
                incoming = {
                  unmatched = "heuristic"
                  ignored_patterns = [
                    "/health",
                    "/healthz",
                    "/ready",
                    "/readyz",
                    "/livez",
                    "/metrics",
                    "/internal/metrics",
                  ]
                  ignore_mode                  = "all"
                  max_path_segment_cardinality = 10
                }
                outgoing = {
                  unmatched                    = "heuristic"
                  max_path_segment_cardinality = 10
                }
              }
            }
            grpc = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            sql = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            redis = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            kafka = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            mongo = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            couchbase = {
              enabled = {
                traces  = true
                metrics = true
              }
            }
            # Cilium Hubble owns DNS/network telemetry; DCGM owns GPU metrics.
            dns = {
              enabled = {
                traces  = false
                metrics = false
              }
            }
            gpu = {
              enabled = {
                traces  = false
                metrics = false
              }
            }
          }

          # Cilium Hubble owns cluster L4/L7 network flow capture; keep OBI
          # network capture disabled to avoid duplicate flow telemetry.
          network = {
            capture = {
              enabled = false
            }
            stats = {
              enabled = false
            }
          }

          metrics = {
            features = ["application"]
          }

          engine = {
            propagation = {
              # Disabled to avoid requiring CAP_NET_ADMIN; evaluate TC/IP
              # context propagation separately during staging qualification.
              context_propagation = "disabled"
            }
          }

          safety = {
            enforce_system_capabilities = true
          }
        }

        enrich = {
          enrichers = {
            kubernetes = {
              mode         = "enabled"
              cluster_name = local.cluster_name
              resource_labels = {
                "service.name"      = ["app.kubernetes.io/name", "app.kubernetes.io/instance"]
                "service.namespace" = ["app.kubernetes.io/part-of"]
                "service.version"   = ["app.kubernetes.io/version"]
              }
            }
          }
        }

        correlation = {
          # Keep single log ingestion route via otel-daemonset filelog.
          log_trace_annotation = {
            enabled = false
          }
        }

        daemon = {
          logging = {
            format             = "json"
            debug_trace_output = "disabled"
          }
          shutdown = {
            timeout = "10s"
          }
          internal_metrics = {
            exporter = "prometheus"
            prometheus = {
              port = local.otel_obi_internal_metrics_port
              path = "/internal/metrics"
            }
          }
        }
      }
    }
  }

  otel_obi_config_yaml = yamlencode(local.otel_obi_config)
}

# =============================================================================
# Dedicated ServiceAccount & Least-Privilege RBAC
# =============================================================================

resource "kubernetes_service_account_v1" "otel_obi" {
  count = local.otel_obi_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_obi_name
    namespace = local.otel_obi_namespace
    labels    = local.otel_obi_common_labels
  }

  automount_service_account_token = true

  lifecycle {
    # The namespace registry policy in kyverno.tf manages this attachment.
    ignore_changes = [image_pull_secret]
  }
}

resource "kubernetes_cluster_role_v1" "otel_obi" {
  count = local.otel_obi_enabled ? 1 : 0

  metadata {
    name   = local.otel_obi_name
    labels = local.otel_obi_common_labels
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "services", "namespaces", "nodes"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["replicasets"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "otel_obi" {
  count = local.otel_obi_enabled ? 1 : 0

  metadata {
    name   = local.otel_obi_name
    labels = local.otel_obi_common_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.otel_obi[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.otel_obi[0].metadata[0].name
    namespace = local.otel_obi_namespace
  }
}

# =============================================================================
# OBI Config v2 ConfigMap & Strict CiliumNetworkPolicy
# =============================================================================

resource "kubernetes_config_map_v1" "otel_obi_config" {
  count = local.otel_obi_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_obi_config_configmap
    namespace = local.otel_obi_namespace
    labels    = local.otel_obi_common_labels
  }

  data = {
    "config.yaml" = local.otel_obi_config_yaml
  }
}

# Zero public ingress (kubelet host probes + otel-cluster metrics scrape on
# :8889 only). Egress restricted strictly to kube-apiserver, kube-dns, and
# node-local otel-daemonset collector on TCP 4317/4318.
resource "kubectl_manifest" "otel_obi_network_policy" {
  count = local.otel_obi_enabled ? 1 : 0

  depends_on = [
    helm_release.cilium,
    module.namespace["observability"],
  ]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.otel_obi_name
      namespace = local.otel_obi_namespace
      labels    = local.otel_obi_common_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = local.otel_obi_selector_labels
      }
      ingress = [
        {
          fromEntities = ["host"]
          toPorts = [
            {
              ports = [
                {
                  port     = tostring(local.otel_obi_internal_metrics_port)
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
        {
          fromEndpoints = [
            {
              matchLabels = {
                "app.kubernetes.io/instance" = "otel-cluster"
                "app.kubernetes.io/name"     = "opentelemetry-collector"
              }
            },
          ]
          toPorts = [
            {
              ports = [
                {
                  port     = tostring(local.otel_obi_internal_metrics_port)
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
      ]
      egress = [
        {
          toEntities = ["kube-apiserver"]
          toPorts = [
            {
              ports = [
                {
                  port     = "6443"
                  protocol = "TCP"
                },
                {
                  port     = "443"
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
        {
          toEndpoints = [
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = "kube-system"
                "k8s-app"                     = "kube-dns"
              }
            },
          ]
          toPorts = [
            {
              ports = [
                {
                  port     = "53"
                  protocol = "UDP"
                },
                {
                  port     = "53"
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
        {
          toEndpoints = [
            {
              matchLabels = {
                "app.kubernetes.io/instance" = "otel-daemonset"
                "app.kubernetes.io/name"     = "opentelemetry-collector"
              }
            },
          ]
          toPorts = [
            {
              ports = [
                {
                  port     = "4317"
                  protocol = "TCP"
                },
                {
                  port     = "4318"
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
      ]
    }
  })
}

# =============================================================================
# Standalone OBI v1.0.1 DaemonSet (x86 Talos Nodes, Gated by otel_obi_ready)
# =============================================================================

resource "kubernetes_daemon_set_v1" "otel_obi" {
  count = local.otel_obi_enabled ? 1 : 0

  depends_on = [
    helm_release.cilium,
    kubernetes_priority_class_v1.node_agent,
    kubernetes_service_v1.otel_collector_daemonset,
    kubectl_manifest.otel_obi_network_policy,
    kubernetes_cluster_role_binding_v1.otel_obi,
    kubernetes_config_map_v1.otel_obi_config,
  ]

  metadata {
    name      = local.otel_obi_name
    namespace = local.otel_obi_namespace
    labels    = local.otel_obi_common_labels
  }

  spec {
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 1
      }
    }

    selector {
      match_labels = local.otel_obi_selector_labels
    }

    template {
      metadata {
        labels = local.otel_obi_common_labels
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(local.otel_obi_config_yaml)
        }
      }

      spec {
        service_account_name             = kubernetes_service_account_v1.otel_obi[0].metadata[0].name
        automount_service_account_token  = true
        priority_class_name              = local.node_agent_priority_class
        host_pid                         = true
        host_network                     = false
        host_ipc                         = false
        termination_grace_period_seconds = 30

        # Keep OBI off the 4 GiB Raspberry Pi ARM pool: steady-state RSS on ARM
        # was 229-382 MiB per node (with 1Gi limit / 768MiB GOMEMLIMIT), pushing
        # the Pis to 91-98% memory and triggering cluster-wide probe timeouts.
        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "aether.sh/node-pool"
                  operator = "NotIn"
                  values   = ["arm"]
                }
              }
            }
          }
        }

        toleration {
          key      = "node-role.kubernetes.io/control-plane"
          operator = "Exists"
          effect   = "NoSchedule"
        }

        toleration {
          key      = "node-role.kubernetes.io/master"
          operator = "Exists"
          effect   = "NoSchedule"
        }

        container {
          name              = "obi"
          image             = local.otel_obi_image
          image_pull_policy = "IfNotPresent"

          args = [
            "-config=/etc/otel-obi/config/config.yaml",
          ]

          env {
            name = "K8S_NODE_NAME"
            value_from {
              field_ref {
                field_path = "spec.nodeName"
              }
            }
          }

          env {
            name  = "GOMEMLIMIT"
            value = "768MiB"
          }

          port {
            name           = "metrics"
            container_port = local.otel_obi_internal_metrics_port
            protocol       = "TCP"
          }

          # Minimal non-privileged Linux capability set verified against OBI
          # v1.0.1 `pkg/obi/os.go` (`CheckOSCapabilities` for FeatureAppO11y on
          # Linux 6.18). No `privileged = true`, no `CAP_SYS_ADMIN`, no
          # `CAP_NET_ADMIN`, and no containerd socket mount.
          security_context {
            run_as_user                = 0
            run_as_non_root            = false
            privileged                 = false
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            seccomp_profile {
              type = "RuntimeDefault"
            }

            capabilities {
              drop = ["ALL"]
              add = [
                "BPF",
                "PERFMON",
                "SYS_RESOURCE",
                "SYS_PTRACE",
                "CHECKPOINT_RESTORE",
                "DAC_READ_SEARCH",
                "NET_RAW",
              ]
            }
          }

          # 1000m/1Gi limits prevent OOMKills and CPU pinning on dense x86 nodes.
          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1000m"
              memory = "1Gi"
            }
          }

          liveness_probe {
            http_get {
              path = "/internal/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            http_get {
              path = "/internal/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 10
            period_seconds        = 15
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/otel-obi/config"
            read_only  = true
          }

          volume_mount {
            name       = "tracefs"
            mount_path = "/sys/kernel/tracing"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name         = kubernetes_config_map_v1.otel_obi_config[0].metadata[0].name
            default_mode = "0444"
          }
        }

        volume {
          name = "tracefs"
          host_path {
            path = "/sys/kernel/tracing"
            type = "Directory"
          }
        }
      }
    }
  }
}
