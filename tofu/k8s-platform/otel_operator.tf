# =============================================================================
# OpenTelemetry Operator (Opt-In Runtime Instrumentation CRs)
# =============================================================================
# Manages the OpenTelemetry Operator in the `observability` namespace strictly
# for runtime `Instrumentation` CRs (Java, .NET, Node.js, Python).
#
# Ownership boundaries:
#   - Collectors (node DaemonSet + cluster Deployment + eBPF profiler) remain
#     exclusively owned by `otel_collector.tf` and `otel_profiling.tf`. The
#     operator's collectorImage/targetAllocatorImage/opampBridgeImage are
#     intentionally cleared so the operator does not provision or manage
#     OpenTelemetryCollector CRs.
#   - Workload injection is STRICTLY opt-in via pod/namespace annotations
#     targeting the canonical `observability/aether-default` Instrumentation CR
#     (e.g., `instrumentation.opentelemetry.io/inject-python: "observability/aether-default"`).
#     Never annotate workloads that already ship native OTel SDKs
#     (config/observability-inventory.yaml -> native_sdk: true).
#   - Webhook TLS is managed by cert-manager (`admissionWebhooks.certManager.enabled = true`,
#     `autoGenerateCert.enabled = false`), and pod mutation fails open
#     (`failurePolicy = "Ignore"`) so operator downtime can never block scheduling.
#
# Rollback:
#   1. Remove `instrumentation.opentelemetry.io/inject-*` annotations from any
#      opted-in workloads and roll them out so initContainers are removed.
#   2. Set `otel_operator_ready = false` here and apply `k8s-platform` via yuba
#      to cleanly remove the Instrumentation CR and operator Helm release without
#      disturbing `otel-daemonset`, `otel-cluster`, or `otel-profiler`.

variable "otel_operator_ready" {
  type        = bool
  default     = true
  description = "Enable the OpenTelemetry Operator and canonical aether-default Instrumentation CR in observability. Set to false to roll back without affecting core collectors."
}

locals {
  otel_operator_enabled       = var.otel_operator_ready
  otel_operator_namespace     = module.namespace["observability"].name
  otel_operator_release_name  = "otel-operator"
  otel_operator_chart_version = "0.131.0"
  otel_operator_app_version   = "0.165.0"

  # Verified multi-arch GHCR images & digests matching opentelemetry-operator v0.165.0
  # (upstream versions.txt). Registry `ghcr.io` is allowlisted in kyverno_image_registries.tf.
  otel_operator_manager_image = {
    repository = "ghcr.io/open-telemetry/opentelemetry-operator/opentelemetry-operator"
    tag        = "${local.otel_operator_app_version}@sha256:9e842bba0132797da1b75d1baafd00ac14a1047155ce0d4fab02ab4ed8db59f6"
  }

  otel_operator_autoinstr = {
    java = {
      repository = "ghcr.io/open-telemetry/opentelemetry-operator/autoinstrumentation-java"
      tag        = "2.34.0@sha256:9e32040d5521bc5771c1290e7757131f7f4032fb3ecdece37781a5f118d4ae64"
    }
    nodejs = {
      repository = "ghcr.io/open-telemetry/opentelemetry-operator/autoinstrumentation-nodejs"
      tag        = "0.83.1-2@sha256:05272d1e22ffcc09eb15344e89de62947256107fb3d8c59a453eff21e3ff4932"
    }
    python = {
      repository = "ghcr.io/open-telemetry/opentelemetry-operator/autoinstrumentation-python"
      tag        = "0.66b3@sha256:a7ded29acf700c2177af8f655281d6f98254762dfe3da4adb4945845b8602f21"
    }
    dotnet = {
      repository = "ghcr.io/open-telemetry/opentelemetry-operator/autoinstrumentation-dotnet"
      tag        = "1.20.0@sha256:0b03b28662fe84a8301563575ce620b64d69d1db51fdd4ca284157825d9f3652"
    }
  }

  otel_operator_otlp_http_endpoint = "http://otel-daemonset-opentelemetry-collector.${local.otel_operator_namespace}.svc.cluster.local:4318"

  # Explicit initContainer resources so injected pods also satisfy Kyverno's
  # arm-pool-guardrails (every container/initContainer must declare CPU + memory
  # requests with memory <= 512Mi).
  otel_operator_init_resources = {
    requests = {
      cpu    = "10m"
      memory = "32Mi"
    }
    limits = {
      cpu    = "100m"
      memory = "128Mi"
    }
  }

  otel_operator_common_labels = {
    "app.kubernetes.io/part-of"    = "observability"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

resource "helm_release" "otel_operator" {
  count = local.otel_operator_enabled ? 1 : 0

  depends_on = [
    helm_release.cilium,
    helm_release.cert_manager,
    module.namespace["observability"],
    kubernetes_priority_class_v1.aether_platform,
  ]

  name             = local.otel_operator_release_name
  repository       = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart            = "opentelemetry-operator"
  namespace        = local.otel_operator_namespace
  create_namespace = false
  version          = local.otel_operator_chart_version
  wait             = true
  timeout          = 600
  max_history      = 5

  values = [yamlencode({
    replicaCount      = 1
    priorityClassName = local.aether_priority_classes.platform
    additionalLabels  = local.otel_operator_common_labels

    crds = {
      create = true
    }

    manager = {
      image = {
        repository      = local.otel_operator_manager_image.repository
        tag             = local.otel_operator_manager_image.tag
        imagePullPolicy = "IfNotPresent"
      }

      # Collectors are managed exclusively by otel_collector.tf and otel_profiling.tf.
      # Clearing collector/targetAllocator/opampBridge images keeps the operator
      # scoped strictly to runtime Instrumentation CRs.
      collectorImage = {
        repository = ""
        tag        = ""
      }
      targetAllocatorImage = {
        repository = ""
        tag        = ""
      }
      opampBridgeImage = {
        repository = ""
        tag        = ""
      }
      createRbacPermissions = false

      # Pin default runtime agent images in the manager flags as well as the CR.
      autoInstrumentationImage = {
        java   = local.otel_operator_autoinstr.java
        nodejs = local.otel_operator_autoinstr.nodejs
        python = local.otel_operator_autoinstr.python
        dotnet = local.otel_operator_autoinstr.dotnet
      }

      # Owned Go uses compile-time/native SDK instrumentation; PHP/Ruby unused.
      autoInstrumentation = {
        go   = { enabled = false }
        php  = { enabled = false }
        ruby = { enabled = false }
      }

      # Explicit ARM eligibility and bounded requests (memory <= 256Mi) for
      # Kyverno arm-pool-guardrails.
      podLabels = {
        "aether.sh/arm-ok" = "true"
      }

      resources = {
        requests = {
          cpu    = "50m"
          memory = "128Mi"
        }
        limits = {
          cpu    = "500m"
          memory = "384Mi"
        }
      }

      securityContext = {
        allowPrivilegeEscalation = false
        readOnlyRootFilesystem   = true
        runAsNonRoot             = true
        capabilities = {
          drop = ["ALL"]
        }
        seccompProfile = {
          type = "RuntimeDefault"
        }
      }
    }

    admissionWebhooks = {
      create        = true
      failurePolicy = "Fail"

      certManager = {
        enabled = true
      }

      autoGenerateCert = {
        enabled = false
      }

      # Fail-open pod mutation and exclude core control-plane namespaces so
      # operator unavailability never blocks critical cluster scheduling.
      pods = {
        failurePolicy = "Ignore"
        namespaceSelector = {
          matchExpressions = [
            {
              key      = "kubernetes.io/metadata.name"
              operator = "NotIn"
              values = [
                "kube-system",
                "kube-public",
                "kube-node-lease",
                "cert-manager",
                "kyverno",
                "istio-system",
                "tetragon",
                "observability",
              ]
            },
          ]
        }
      }
    }

    # Pin helm test hook image to a fixed non-floating tag (chart default is :latest).
    testFramework = {
      image = {
        repository = "docker.io/library/busybox"
        tag        = "1.37.0"
      }
    }
  })]
}

# =============================================================================
# Canonical Opt-In Instrumentation CR (`observability/aether-default`)
# =============================================================================
# Compatible workloads opt in explicitly via pod template annotations:
#   instrumentation.opentelemetry.io/inject-java:   "observability/aether-default"
#   instrumentation.opentelemetry.io/inject-nodejs: "observability/aether-default"
#   instrumentation.opentelemetry.io/inject-python: "observability/aether-default"
#   instrumentation.opentelemetry.io/inject-dotnet: "observability/aether-default"
#
# Namespaces requiring custom sampling or env overrides may define their own
# Instrumentation CR locally and reference it by name. Never attach injection
# annotations to workloads that already carry native OTel SDKs.
resource "kubectl_manifest" "otel_instrumentation_aether_default" {
  count = local.otel_operator_enabled ? 1 : 0

  depends_on = [
    helm_release.otel_operator,
    kubernetes_service_v1.otel_collector_daemonset,
  ]

  yaml_body = yamlencode({
    apiVersion = "opentelemetry.io/v1alpha1"
    kind       = "Instrumentation"
    metadata = {
      name      = "aether-default"
      namespace = local.otel_operator_namespace
      labels    = local.otel_operator_common_labels
    }
    spec = {
      exporter = {
        endpoint = local.otel_operator_otlp_http_endpoint
      }
      propagators = [
        "tracecontext",
        "baggage",
      ]
      sampler = {
        type = "parentbased_always_on"
      }
      resource = {
        addK8sUIDAttributes = true
        resourceAttributes = {
          "deployment.environment.name" = "home"
        }
      }
      env = [
        {
          name  = "OTEL_EXPORTER_OTLP_PROTOCOL"
          value = "http/protobuf"
        },
        {
          name  = "OTEL_METRICS_EXEMPLAR_FILTER"
          value = "trace_based"
        },
      ]
      initContainerSecurityContext = {
        allowPrivilegeEscalation = false
        runAsNonRoot             = true
        capabilities = {
          drop = ["ALL"]
        }
        seccompProfile = {
          type = "RuntimeDefault"
        }
      }
      java = {
        image     = "${local.otel_operator_autoinstr.java.repository}:${local.otel_operator_autoinstr.java.tag}"
        resources = local.otel_operator_init_resources
        env = [
          {
            name  = "OTEL_INSTRUMENTATION_COMMON_DEFAULT_ENABLED"
            value = "true"
          },
          {
            name  = "OTEL_JAVAAGENT_LOGGING"
            value = "application"
          },
        ]
      }
      nodejs = {
        image                = "${local.otel_operator_autoinstr.nodejs.repository}:${local.otel_operator_autoinstr.nodejs.tag}"
        resourceRequirements = local.otel_operator_init_resources
        env = [
          {
            name  = "OTEL_NODE_DISABLED_INSTRUMENTATIONS"
            value = "fs,dns,net"
          },
        ]
      }
      python = {
        image                = "${local.otel_operator_autoinstr.python.repository}:${local.otel_operator_autoinstr.python.tag}"
        resourceRequirements = local.otel_operator_init_resources
        env = [
          {
            name  = "OTEL_PYTHON_LOG_CORRELATION"
            value = "true"
          },
          {
            name  = "OTEL_PYTHON_EXCLUDED_URLS"
            value = "/health,/healthz,/ready,/readyz,/livez,/metrics"
          },
        ]
      }
      dotnet = {
        image                = "${local.otel_operator_autoinstr.dotnet.repository}:${local.otel_operator_autoinstr.dotnet.tag}"
        resourceRequirements = local.otel_operator_init_resources
        env = [
          {
            name  = "OTEL_DOTNET_AUTO_LOGS_INCLUDE_FORMATTED_MESSAGE"
            value = "true"
          },
        ]
      }
    }
  })
}
