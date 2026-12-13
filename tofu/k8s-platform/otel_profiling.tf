# =============================================================================
# OpenTelemetry eBPF Continuous CPU Profiling (Cluster-Wide Talos DaemonSet)
# =============================================================================
# Isolated from the ordinary node/cluster OTel collectors (otel_collector.tf) so
# hostPID, read-only tracefs and the six tested Linux capabilities remain scoped
# strictly to profiling. Ships OTLP/HTTP profiles over dedicated step-ca mTLS to
# the private central Contrib receiver on monitoring-stack:14319
# with client common name "otel-profiler".
#
# Rollout order (no per-node pilot):
#   1. Deploy and verify the central mTLS profiles receiver + ClickHouse schema
#      and access denials on monitoring-stack.
#   2. Optionally flip `otel_profiling_pki_ready = true` first to pre-issue the
#      client certificate and verify mTLS trust + renewal against :14319.
#   3. Enable `talos_ebpf_profiling_ready = true` in core (`talos_cluster.tf`)
#      immediately before enabling `otel_profiling_ready = true` here.
# Rollback:
#   1. Set `otel_profiling_ready = false` here first to remove the DaemonSet.
#   2. Set `talos_ebpf_profiling_ready = false` in core so all eight Talos nodes
#      return to kernel.kptr_restrict=2.
#
# Note on standalone OBI (opentelemetry-ebpf-instrumentation): intentionally not
# provisioned here until exact v1.0.1 Config v2 parameters, the SDK exclusion
# list and least-privilege capabilities on Talos 6.18.54-talos are verified.

variable "otel_profiling_ready" {
  type        = bool
  default     = true
  description = "Enable the cluster-wide otelcol-ebpf-profiler DaemonSet across all Talos nodes once central mTLS receiver trust and core kernel.kptr_restrict=1 are verified. No per-node rollout."
}

variable "otel_profiling_pki_ready" {
  type        = bool
  default     = true
  description = "Optional pre-flight switch to provision only the step-ca StepIssuer, CA bundle and otel-profiler client Certificate for mTLS verification before enabling the DaemonSet."
}

locals {
  otel_profiling_enabled     = var.otel_profiling_ready
  otel_profiling_pki_enabled = var.otel_profiling_ready || var.otel_profiling_pki_ready

  otel_profiler_name      = "otel-profiler"
  otel_profiler_namespace = module.namespace["observability"].name
  otel_profiler_version   = "0.167.0"
  otel_profiler_image     = "otel/opentelemetry-collector-ebpf-profiler:${local.otel_profiler_version}@sha256:03ac5a8e7efb99236b110e52327d5c3c43b789f3e67d7505fb7c0c68f15bc7d1"
  # The wildcard DNS record points to the gateway. Use the VM inventory
  # for the direct connection and its machine certificate name for TLS.
  otel_profiler_monitoring_vm         = yamldecode(file("${path.module}/../../config/vm.yml")).monitoring_stack
  otel_profiler_receiver_host         = local.otel_profiler_monitoring_vm.ip
  otel_profiler_receiver_port         = local.otel_profiler_monitoring_vm.ports.otel_profiles
  otel_profiler_receiver_name         = "${local.otel_profiler_monitoring_vm.name}.home.shdr.ch"
  otel_profiler_receiver_endpoint     = "https://${local.otel_profiler_receiver_name}:${local.otel_profiler_receiver_port}"
  otel_profiler_client_cn             = "otel-profiler"
  otel_profiler_step_issuer_name      = "otel-profiler-step-ca"
  otel_profiler_provisioner_secret    = "otel-profiler-step-ca-provisioner"
  otel_profiler_tls_secret_name       = "otel-profiler-client-tls"
  otel_profiler_ca_bundle_configmap   = "otel-profiler-ca-bundle"
  otel_profiler_config_configmap      = "otel-profiler-config"
  otel_profiler_cert_duration         = "24h"
  otel_profiler_cert_renew_before     = "8h"
  otel_profiler_health_port           = 13133
  otel_profiler_internal_metrics_port = 8888

  otel_profiler_selector_labels = {
    "app.kubernetes.io/name"      = local.otel_profiler_name
    "app.kubernetes.io/component" = "ebpf-profiler"
    "app.kubernetes.io/part-of"   = "observability"
  }

  otel_profiler_common_labels = merge(local.otel_profiler_selector_labels, {
    "app.kubernetes.io/managed-by" = "opentofu"
    "app.kubernetes.io/version"    = local.otel_profiler_version
  })

  # Collector 0.167.0 configuration for otelcol-ebpf-profiler:
  # - Profiling receiver at 19 Hz / 15s reporting, with no env-var collection.
  # - Node-filtered k8s_attributes associated strictly by container.id (never
  #   sender IP/connection) so host processes stay host processes and unmatched
  #   container samples remain explicitly separated.
  # - Stable workload identity via resource + transform/identity, preserving
  #   physical k8s.namespace.name alongside canonical seven30 tenant mapping.
  # - Dedicated mTLS OTLP/HTTP export with periodic TLS reload, bounded
  #   in-memory sending_queue (otelcol-ebpf-profiler lacks file_storage and
  #   redaction) and no general OTLP listener.
  otel_profiler_config = {
    extensions = {
      health_check = {
        endpoint = "0.0.0.0:${local.otel_profiler_health_port}"
      }
    }

    receivers = {
      profiling = {
        samples_per_second = 19
        reporter_interval  = "15s"
      }
    }

    processors = {
      memory_limiter = {
        # Busy nodes (e.g. talos-neo with 150+ pods and ~16 proc/s churn) hold
        # ~287 MiB live Go heap plus ~440 MiB kernel BPF maps in cgroup working
        # set. Keep soft limit (700 MiB) well above steady-state heap while
        # leaving ~1.1 GiB cgroup headroom under the 2 GiB limit. Pi workers
        # use ~100–140 MiB and never approach this ceiling.
        check_interval  = "5s"
        limit_mib       = 900
        spike_limit_mib = 200
      }

      k8s_attributes = {
        auth_type   = "serviceAccount"
        passthrough = false
        filter = {
          node_from_env_var = "K8S_NODE_NAME"
        }
        extract = {
          metadata = [
            "container.id",
            "k8s.container.name",
            "k8s.pod.name",
            "k8s.pod.uid",
            "k8s.namespace.name",
            "k8s.node.name",
            "k8s.deployment.name",
            "k8s.statefulset.name",
            "k8s.daemonset.name",
            "k8s.job.name",
            "k8s.cronjob.name",
            "k8s.replicaset.name",
          ]
          labels = [
            { tag_name = "aether.tier", key = "aether.shdr.ch/tier", from = "namespace" },
            { tag_name = "aether.owner", key = "aether.shdr.ch/owner", from = "namespace" },
            { tag_name = "aether.criticality", key = "aether.shdr.ch/criticality", from = "namespace" },
            { tag_name = "service.name", key = "app.kubernetes.io/name", from = "pod" },
            { tag_name = "service.version", key = "app.kubernetes.io/version", from = "pod" },
          ]
        }
        pod_association = [
          {
            sources = [
              { from = "resource_attribute", name = "container.id" },
            ]
          },
        ]
      }

      resource = {
        attributes = [
          { key = "k8s.cluster.name", value = local.cluster_name, action = "insert" },
          { key = "k8s.node.name", value = "$${env:K8S_NODE_NAME}", action = "insert" },
          { key = "host.name", value = "$${env:K8S_NODE_NAME}", action = "insert" },
        ]
      }

      "transform/identity" = {
        error_mode = "ignore"
        profile_statements = [
          {
            context = "resource"
            statements = [
              # Separate matched pods, unmatched containers and host processes explicitly.
              "set(attributes[\"aether.profile.scope\"], \"pod\") where attributes[\"k8s.pod.uid\"] != nil",
              "set(attributes[\"aether.profile.scope\"], \"unmatched_container\") where attributes[\"k8s.pod.uid\"] == nil and attributes[\"container.id\"] != nil",
              "set(attributes[\"aether.profile.scope\"], \"host\") where attributes[\"k8s.pod.uid\"] == nil and attributes[\"container.id\"] == nil",
              # Prefer stable workload owner names over ephemeral pod names.
              "set(attributes[\"service.name\"], attributes[\"k8s.deployment.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.deployment.name\"] != nil",
              "set(attributes[\"service.name\"], attributes[\"k8s.statefulset.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.statefulset.name\"] != nil",
              "set(attributes[\"service.name\"], attributes[\"k8s.daemonset.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.daemonset.name\"] != nil",
              "set(attributes[\"service.name\"], attributes[\"k8s.cronjob.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.cronjob.name\"] != nil",
              "set(attributes[\"service.name\"], attributes[\"k8s.job.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.job.name\"] != nil",
              "set(attributes[\"service.name\"], attributes[\"k8s.container.name\"]) where attributes[\"service.name\"] == nil and attributes[\"k8s.container.name\"] != nil",
              "set(attributes[\"service.name\"], \"unknown\") where attributes[\"service.name\"] == nil and attributes[\"k8s.pod.uid\"] != nil",
              # Preserve physical k8s.namespace.name while mapping vc-seven30 to canonical tenant.
              "set(attributes[\"service.namespace\"], attributes[\"k8s.namespace.name\"]) where attributes[\"service.namespace\"] == nil and attributes[\"k8s.namespace.name\"] != nil",
              "set(attributes[\"aether.tenant\"], \"seven30\") where attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
              "set(attributes[\"service.namespace\"], \"seven30\") where attributes[\"k8s.namespace.name\"] != nil and IsMatch(attributes[\"k8s.namespace.name\"], \"^vc-seven30($|-).*\")",
              "set(attributes[\"service.instance.id\"], attributes[\"k8s.pod.uid\"]) where attributes[\"service.instance.id\"] == nil and attributes[\"k8s.pod.uid\"] != nil",
            ]
          },
        ]
      }
    }

    exporters = {
      "otlp_http/profiles" = {
        endpoint    = local.otel_profiler_receiver_endpoint
        compression = "gzip"
        timeout     = "15s"
        tls = {
          ca_file         = "/etc/otel-profiler/ca/ca.crt"
          cert_file       = "/etc/otel-profiler/tls/tls.crt"
          key_file        = "/etc/otel-profiler/tls/tls.key"
          min_version     = "1.3"
          reload_interval = "15m"
        }
        keepalive = {
          enabled                 = true
          idle_conn_timeout       = "90s"
          max_idle_conns          = 10
          max_idle_conns_per_host = 10
        }
        retry_on_failure = {
          enabled          = true
          initial_interval = "5s"
          max_interval     = "30s"
          max_elapsed_time = "120s"
        }
        sending_queue = {
          enabled       = true
          num_consumers = 2
          queue_size    = 64
        }
      }
    }

    service = {
      extensions = ["health_check"]
      telemetry = {
        logs = {
          level = "warn"
        }
        metrics = {
          readers = [
            {
              pull = {
                exporter = {
                  prometheus = {
                    host = "$${env:MY_POD_IP}"
                    port = local.otel_profiler_internal_metrics_port
                  }
                }
              }
            },
          ]
        }
      }
      pipelines = {
        profiles = {
          receivers = ["profiling"]
          processors = [
            "memory_limiter",
            "k8s_attributes",
            "resource",
            "transform/identity",
          ]
          exporters = ["otlp_http/profiles"]
        }
      }
    }
  }

  otel_profiler_config_yaml = yamlencode(local.otel_profiler_config)
}

# =============================================================================
# Dedicated step-ca / cert-manager mTLS Identity (CN=otel-profiler)
# =============================================================================

resource "kubernetes_secret_v1" "otel_profiler_step_ca_provisioner" {
  count = local.otel_profiling_pki_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_profiler_provisioner_secret
    namespace = local.otel_profiler_namespace
    labels    = local.otel_profiler_common_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "otel_profiler_step_issuer" {
  count = local.otel_profiling_pki_enabled ? 1 : 0

  depends_on = [
    helm_release.step_issuer,
    kubernetes_secret_v1.otel_profiler_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = local.otel_profiler_step_issuer_name
      namespace = local.otel_profiler_namespace
      labels    = local.otel_profiler_common_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name = kubernetes_secret_v1.otel_profiler_step_ca_provisioner[0].metadata[0].name
          key  = "password"
        }
      }
    }
  })
}

resource "kubectl_manifest" "otel_profiler_client_cert" {
  count = local.otel_profiling_pki_enabled ? 1 : 0

  depends_on = [
    helm_release.cert_manager,
    kubectl_manifest.otel_profiler_step_issuer,
  ]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "${local.otel_profiler_name}-client"
      namespace = local.otel_profiler_namespace
      labels    = local.otel_profiler_common_labels
    }
    spec = {
      secretName  = local.otel_profiler_tls_secret_name
      commonName  = local.otel_profiler_client_cn
      dnsNames    = ["otel-ebpf-profiler.home.shdr.ch"]
      duration    = local.otel_profiler_cert_duration
      renewBefore = local.otel_profiler_cert_renew_before
      privateKey = {
        algorithm      = "ECDSA"
        size           = 256
        rotationPolicy = "Always"
      }
      usages = [
        "digital signature",
        "client auth",
      ]
      issuerRef = {
        name  = local.otel_profiler_step_issuer_name
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Authoritative step-ca root bundle for verifying monitoring-stack:14319.
resource "kubernetes_config_map_v1" "otel_profiler_ca_bundle" {
  count = local.otel_profiling_pki_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_profiler_ca_bundle_configmap
    namespace = local.otel_profiler_namespace
    labels    = local.otel_profiler_common_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

# =============================================================================
# Dedicated ServiceAccount & Least-Privilege RBAC
# =============================================================================

resource "kubernetes_service_account_v1" "otel_profiler" {
  count = local.otel_profiling_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_profiler_name
    namespace = local.otel_profiler_namespace
    labels    = local.otel_profiler_common_labels
  }

  automount_service_account_token = true

  lifecycle {
    # The namespace registry policy in kyverno.tf manages this attachment.
    ignore_changes = [image_pull_secret]
  }
}

resource "kubernetes_cluster_role_v1" "otel_profiler" {
  count = local.otel_profiling_enabled ? 1 : 0

  metadata {
    name   = local.otel_profiler_name
    labels = local.otel_profiler_common_labels
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "namespaces", "nodes"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["replicasets"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "otel_profiler" {
  count = local.otel_profiling_enabled ? 1 : 0

  metadata {
    name   = local.otel_profiler_name
    labels = local.otel_profiler_common_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.otel_profiler[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.otel_profiler[0].metadata[0].name
    namespace = local.otel_profiler_namespace
  }
}

# =============================================================================
# Collector Configuration & Restricted Network Policy
# =============================================================================

resource "kubernetes_config_map_v1" "otel_profiler_config" {
  count = local.otel_profiling_enabled ? 1 : 0

  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.otel_profiler_config_configmap
    namespace = local.otel_profiler_namespace
    labels    = local.otel_profiler_common_labels
  }

  data = {
    "config.yaml" = local.otel_profiler_config_yaml
  }
}

# Enforce zero public/cluster listeners (kubelet host probes on :13133 only)
# and allow only the API server and the private receiver IP on TCP 14319.
resource "kubectl_manifest" "otel_profiler_network_policy" {
  count = local.otel_profiling_enabled ? 1 : 0

  depends_on = [
    helm_release.cilium,
    module.namespace["observability"],
  ]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.otel_profiler_name
      namespace = local.otel_profiler_namespace
      labels    = local.otel_profiler_common_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = local.otel_profiler_selector_labels
      }
      ingress = [
        {
          fromEntities = ["host"]
          toPorts = [
            {
              ports = [
                {
                  port     = tostring(local.otel_profiler_health_port)
                  protocol = "TCP"
                },
              ]
            },
          ]
        },
        {
          # Allow only the singleton otel-cluster collector in observability
          # to scrape internal self-telemetry (:8888) for memory/refusal alerts.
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
                  port     = tostring(local.otel_profiler_internal_metrics_port)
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
          toCIDR = ["${local.otel_profiler_receiver_host}/32"]
          toPorts = [
            {
              ports = [
                {
                  port     = tostring(local.otel_profiler_receiver_port)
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
# Cluster-Wide eBPF Profiler DaemonSet (All 8 Talos Nodes, Including Control
# Planes and Raspberry Pi ARM Workers)
# =============================================================================

resource "kubernetes_daemon_set_v1" "otel_profiler" {
  count = local.otel_profiling_enabled ? 1 : 0

  depends_on = [
    helm_release.cilium,
    kubernetes_priority_class_v1.node_agent,
    kubectl_manifest.otel_profiler_client_cert,
    kubectl_manifest.otel_profiler_network_policy,
    kubernetes_cluster_role_binding_v1.otel_profiler,
  ]

  metadata {
    name      = local.otel_profiler_name
    namespace = local.otel_profiler_namespace
    labels    = local.otel_profiler_common_labels
  }

  spec {
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 1
      }
    }

    selector {
      match_labels = local.otel_profiler_selector_labels
    }

    template {
      metadata {
        labels = merge(local.otel_profiler_common_labels, {
          # Explicit ARM eligibility so Kyverno's unlabeled-off-arm-pool and
          # arm-pool-guardrails admit the DaemonSet onto all four Pi workers.
          "aether.sh/arm-ok" = "true"
        })
        annotations = {
          "aether.shdr.ch/config-sha"    = sha256(local.otel_profiler_config_yaml)
          "aether.shdr.ch/ca-bundle-sha" = sha256(local.step_ca_root_pem)
        }
      }

      spec {
        service_account_name             = kubernetes_service_account_v1.otel_profiler[0].metadata[0].name
        automount_service_account_token  = true
        priority_class_name              = local.node_agent_priority_class
        host_pid                         = true
        host_network                     = false
        host_ipc                         = false
        termination_grace_period_seconds = 30

        # Caddy requires the HTTP authority and TLS SNI to agree for mTLS.
        # Resolve the certificate name locally, bypassing wildcard gateway DNS.
        host_aliases {
          ip        = local.otel_profiler_receiver_host
          hostnames = [local.otel_profiler_receiver_name]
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
          name              = "otelcol-ebpf-profiler"
          image             = local.otel_profiler_image
          image_pull_policy = "IfNotPresent"

          args = [
            "--config=/etc/otel-profiler/config/config.yaml",
            "--feature-gates=+service.profilesSupport",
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
            name = "MY_POD_IP"
            value_from {
              field_ref {
                field_path = "status.podIP"
              }
            }
          }

          env {
            name  = "GOMEMLIMIT"
            value = "640MiB"
          }

          port {
            name           = "health"
            container_port = local.otel_profiler_health_port
            protocol       = "TCP"
          }

          port {
            name           = "metrics"
            container_port = local.otel_profiler_internal_metrics_port
            protocol       = "TCP"
          }

          # Tested minimal capability set on Talos 1.14.2 (Linux 6.18.54-talos)
          # across amd64 and arm64 (otel-profiles.md). No privileged mode and
          # no CAP_SYS_ADMIN.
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
                "SYSLOG",
                "SYS_RESOURCE",
                "SYS_PTRACE",
                "CHECKPOINT_RESTORE",
              ]
            }
          }

          # Requests satisfy Kyverno arm-pool-guardrails (explicit CPU+memory,
          # memory request <= 512Mi) while leaving headroom on 4 GiB Pi nodes.
          # Higher burst limits prevent busy amd64 nodes (talos-neo: 150+ pods,
          # ~440 MiB kernel BPF maps + ~290 MiB Go heap) from CFS-throttling
          # procfs parsing or tripping memory_limiter refusals.
          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1500m"
              memory = "2Gi"
            }
          }

          liveness_probe {
            http_get {
              path = "/"
              port = "health"
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            http_get {
              path = "/"
              port = "health"
            }
            initial_delay_seconds = 10
            period_seconds        = 15
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          volume_mount {
            name       = "tracefs"
            mount_path = "/sys/kernel/tracing"
            read_only  = true
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/otel-profiler/config"
            read_only  = true
          }

          volume_mount {
            name       = "ca-bundle"
            mount_path = "/etc/otel-profiler/ca"
            read_only  = true
          }

          # Mounted as a directory (no subPath) so kubelet atomically updates
          # tls.crt and tls.key on cert-manager renewal.
          volume_mount {
            name       = "tls"
            mount_path = "/etc/otel-profiler/tls"
            read_only  = true
          }
        }

        volume {
          name = "tracefs"
          host_path {
            path = "/sys/kernel/tracing"
            type = "Directory"
          }
        }

        volume {
          name = "config"
          config_map {
            name         = kubernetes_config_map_v1.otel_profiler_config[0].metadata[0].name
            default_mode = "0444"
          }
        }

        volume {
          name = "ca-bundle"
          config_map {
            name         = kubernetes_config_map_v1.otel_profiler_ca_bundle[0].metadata[0].name
            default_mode = "0444"
          }
        }

        volume {
          name = "tls"
          secret {
            secret_name  = local.otel_profiler_tls_secret_name
            default_mode = "0400"
          }
        }
      }
    }
  }
}
