# =============================================================================
# Kestra OSS — host aether-k8s automation plane (Inquest prerequisite)
# =============================================================================
# YAML-first orchestrator for alert→ticket→investigate flows and future
# platform glue (replacing n8n/Windmill/cron per docs/exploration).
#
# Auth planes:
#   UI:     HTTPRoute at kestra.home.shdr.ch (gateway; Keycloak forward_auth
#           can be layered on the home gateway later — OSS has no native OIDC)
#   API:    basic auth (Terraform provider + operators)
#   Webhook: path key + basic auth (Grafana contact point)
#
# DB: CNPG Postgres in this namespace. Storage: local PVC for OSS file storage.

locals {
  kestra_ns             = module.namespace["kestra"].name
  kestra_host           = "kestra.home.shdr.ch"
  kestra_chart_version  = "2.0.3"
  kestra_cnpg_cluster   = "kestra-cnpg"
  kestra_db             = "kestra"
  kestra_db_user        = "kestra"
  kestra_db_host        = "${local.kestra_cnpg_cluster}-rw.${local.kestra_ns}.svc.cluster.local"
  kestra_jdbc_url       = "jdbc:postgresql://${local.kestra_db_host}:5432/${local.kestra_db}"
  kestra_basic_user     = local.secrets["kestra.basic_auth_username"]
  kestra_basic_password = local.secrets["kestra.basic_auth_password"]
  kestra_labels         = { app = "kestra" }
}

resource "random_password" "kestra_postgres_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "kestra_cnpg_app" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-cnpg-app"
    namespace = local.kestra_ns
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = local.kestra_db_user
    password = random_password.kestra_postgres_password.result
  }
}

resource "kubernetes_secret_v1" "kestra_config" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-config"
    namespace = local.kestra_ns
  }

  type = "Opaque"

  data = {
    "application-secrets.yml" = yamlencode({
      datasources = {
        postgres = {
          url             = local.kestra_jdbc_url
          username        = local.kestra_db_user
          password        = random_password.kestra_postgres_password.result
          driverClassName = "org.postgresql.Driver"
        }
      }
      kestra = {
        server = {
          basic-auth = {
            enabled  = true
            username = local.kestra_basic_user
            password = local.kestra_basic_password
          }
        }
      }
    })
  }
}

resource "kubernetes_secret_v1" "kestra_inquest" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-inquest"
    namespace = local.kestra_ns
  }

  type = "Opaque"

  data = {
    # Non-secret flow vars: ENV_* → {{ envs.<lowercase> }}
    ENV_INQUEST_GITLAB_URL     = "https://gitlab.home.shdr.ch"
    ENV_INQUEST_GITLAB_PROJECT = "so/incidents"
    ENV_LITELLM_URL            = "https://litellm.home.shdr.ch"
    ENV_APPRISE_NOTIFY_URL     = "https://apprise.home.shdr.ch/notify/aether"
    ENV_APPRISE_TAG            = "standard"
    # Secrets: SECRET_* must be base64 → {{ secret('NAME') }} (no SECRET_ prefix)
    SECRET_INQUEST_GITLAB_TOKEN = base64encode(local.secrets["inquest.gitlab_token"])
    SECRET_INQUEST_WEBHOOK_KEY  = base64encode(local.secrets["inquest.webhook_key"])
  }
}

resource "kubernetes_secret_v1" "kestra_estate_scan" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-estate-scan"
    namespace = local.kestra_ns
  }

  type = "Opaque"

  data = {
    ENV_ESTATE_SCANNER_HOST = "10.0.2.13"
    ENV_ESTATE_SCANNER_USER = "kestra-estate-scanner"
    # SECRET_* → {{ secret('NAME') }} (no SECRET_ prefix); base64 required by Kestra.
    SECRET_ESTATE_SCANNER_SSH_KEY = base64encode(local.secrets["estate_scan.kestra_ssh_private_key"])
  }
}

resource "kubernetes_secret_v1" "kestra_crowdsec_sync" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-crowdsec-sync"
    namespace = local.kestra_ns
  }

  type = "Opaque"

  data = {
    ENV_CROWDSEC_GATEWAY_HOST = "10.1.0.10"
    ENV_CROWDSEC_GATEWAY_USER = "kestra-crowdsec"
    # Reuse the constrained Kestra SSH identity; the gateway key is forced-command only.
    SECRET_CROWDSEC_GATEWAY_SSH_KEY = base64encode(local.secrets["estate_scan.kestra_ssh_private_key"])
  }
}

resource "kubernetes_secret_v1" "kestra_router_drift" {
  depends_on = [module.namespace["kestra"]]

  metadata {
    name      = "kestra-router-drift"
    namespace = local.kestra_ns
  }

  type = "Opaque"

  data = {
    # Read-only Grafana SA token — the router-drift flow queries ClickHouse
    # (live + declared config snapshots) through the Grafana datasource proxy.
    SECRET_GRAFANA_SA_TOKEN = base64encode(grafana_service_account_token.automation.key)
  }
}

resource "kubectl_manifest" "kestra_cnpg_cluster" {
  depends_on = [
    helm_release.cnpg,
    kubectl_manifest.cnpg_require_ceph_rbd_storage_cel,
    kubectl_manifest.cnpg_barman_object_store,
    kubernetes_secret_v1.kestra_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.kestra_cnpg_cluster
      namespace = local.kestra_ns
      labels    = local.kestra_labels
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5"
      # No arch pin: ghcr.io/cloudnative-pg/postgresql:17.9 and the CNPG
      # sidecars publish linux/arm64. Placement is decided by
      # aether-k8s-arch-labeler + Kyverno arm-pool-guardrails.
      resources = {
        requests = { memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      storage = {
        size         = "20Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["kestra"]
      bootstrap = {
        initdb = {
          database = local.kestra_db
          owner    = local.kestra_db_user
          secret = {
            name = kubernetes_secret_v1.kestra_cnpg_app.metadata[0].name
          }
        }
      }
    }
  })
}

resource "kubernetes_persistent_volume_claim_v1" "kestra_storage" {
  depends_on = [module.namespace["kestra"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "kestra-storage"
    namespace = local.kestra_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      requests = {
        storage = "20Gi"
      }
    }
  }
}

resource "helm_release" "kestra" {
  depends_on = [
    kubectl_manifest.kestra_cnpg_cluster,
    kubernetes_secret_v1.kestra_config,
    kubernetes_secret_v1.kestra_inquest,
    kubernetes_secret_v1.kestra_estate_scan,
    kubernetes_secret_v1.kestra_crowdsec_sync,
    kubernetes_persistent_volume_claim_v1.kestra_storage,
  ]

  name             = "kestra"
  repository       = "https://helm.kestra.io/"
  chart            = "kestra"
  version          = local.kestra_chart_version
  namespace        = local.kestra_ns
  create_namespace = false
  wait             = true
  timeout          = 900
  max_history      = 5

  values = [yamlencode({
    fullnameOverride = "kestra"
    # Pin the patched 2.0 image independently of the Helm chart.
    image = { tag = "v2.0.16@sha256:3d190982b172913f85e7dffb30b4e2e86a554eeaa0a3a0c20e469519203e96ac" }

    common = {
      # No arch pin: kestra/kestra:v2.0.16 publishes linux/arm64. Placement is
      # decided by aether-k8s-arch-labeler + Kyverno arm-pool-guardrails.

      # Recreate (not RollingUpdate): the standalone pod mounts the RWO ceph-rbd
      # kestra-storage PVC. A surge pod can never mount the volume the old pod
      # holds, so a rolling update deadlocks until the old pod is force-killed —
      # which orphans in-flight taskruns (executor+worker die together in
      # standalone) and leaks the alert-intake concurrency slot. Recreate stops
      # the old pod (releasing the PVC) before starting the new one.
      strategy = { type = "Recreate" }
      podAnnotations = {
        "aether.shdr.ch/kestra-inquest-sha"       = sha256(jsonencode(nonsensitive(kubernetes_secret_v1.kestra_inquest.data)))
        "aether.shdr.ch/kestra-estate-scan-sha"   = sha256(jsonencode(nonsensitive(kubernetes_secret_v1.kestra_estate_scan.data)))
        "aether.shdr.ch/kestra-crowdsec-sync-sha" = sha256(jsonencode(nonsensitive(kubernetes_secret_v1.kestra_crowdsec_sync.data)))
        "aether.shdr.ch/kestra-router-drift-sha"  = sha256(jsonencode(nonsensitive(kubernetes_secret_v1.kestra_router_drift.data)))
      }
      # JVM heap sizing must accompany the container limit below: a
      # container-aware JVM defaults to MaxRAMPercentage=25 (1Gi heap of a
      # 4Gi limit) which is below Kestra's observed working set. 50% -> 2Gi
      # heap, matching the 40h observed profile (median 1.62Gi, peak 2.74Gi).
      extraEnv = [
        { name = "JAVA_TOOL_OPTIONS", value = "-XX:MaxRAMPercentage=50.0" },
        { name = "OTEL_SERVICE_NAME", value = "kestra" },
        { name = "OTEL_RESOURCE_ATTRIBUTES", value = "service.namespace=kestra,deployment.environment.name=home" },
      ]
      extraEnvFrom = [
        { secretRef = { name = kubernetes_secret_v1.kestra_inquest.metadata[0].name } },
        { secretRef = { name = kubernetes_secret_v1.kestra_estate_scan.metadata[0].name } },
        { secretRef = { name = kubernetes_secret_v1.kestra_crowdsec_sync.metadata[0].name } },
        { secretRef = { name = kubernetes_secret_v1.kestra_router_drift.metadata[0].name } },
      ]
      extraVolumeMounts = [{
        name      = "kestra-storage"
        mountPath = "/app/storage"
      }]
      extraVolumes = [{
        name = "kestra-storage"
        persistentVolumeClaim = {
          claimName = kubernetes_persistent_volume_claim_v1.kestra_storage.metadata[0].name
        }
      }]
      # Sized from the 40h Prometheus profile (working set: median 1.62Gi,
      # p100 2.74Gi, n=476 samples). BestEffort QoS made kestra the
      # top-scored victim of Talos's PSI OOM sweeps: 122 SIGKILLs between
      # 2026-08-03 10:02 and 2026-08-04 23:42 despite never exceeding
      # 2.74Gi on a 64Gi node. A full-pod memory limit sets pod-level
      # memory.max, which scores this cgroup 0.0 (immune) in the Talos
      # ranking expression (chart schema: resources lives under `common`).
      resources = {
        requests = { cpu = "250m", memory = "2Gi" }
        limits   = { memory = "4Gi" }
      }
    }

    configurations = {
      application = {
        # Kestra's own access log prints the request line, and the key of a
        # webhook trigger is part of that path, so webhook requests are left
        # out of it (the home gateway still logs them, with the key masked).
        # This list replaces the image's default, so the defaults are repeated.
        micronaut = {
          otel = {
            enabled = true
          }
          server = {
            netty = {
              access-logger = {
                exclusions = [
                  "/ui/.+",
                  "/health",
                  "/health/.+",
                  "/metrics",
                  "/metrics/.+",
                  "/prometheus(\\?.*)?",
                  "/api/v1/[^/]+/executions/webhook/.+",
                ]
              }
            }
          }
        }
        otel = {
          exporter = {
            otlp = {
              endpoint = "http://otel-daemonset-opentelemetry-collector.${module.namespace["observability"].name}.svc.cluster.local:4317"
            }
          }
          traces = {
            exporter = "otlp"
          }
          metrics = {
            exporter = "none"
          }
          logs = {
            exporter = "none"
          }
        }
        kestra = {
          traces     = { root = "DEFAULT" }
          queue      = { type = "postgres" }
          repository = { type = "postgres" }
          storage = {
            type  = "local"
            local = { basePath = "/app/storage" }
          }

          # Self-heal orphaned taskruns if the pod dies mid-execution anyway.
          # In standalone the executor+worker share a process; on an abnormal
          # kill, worker tasks are resubmitted once the dead service's heartbeat
          # goes stale (liveness), and the concurrency slot is reconciled on the
          # execution's terminal event instead of leaking.
          server = {
            liveness = {
              enabled = true
              timeout = "45s"
            }
            workerTaskRestartStrategy = "AFTER_TERMINATION_GRACE_PERIOD"
          }
        }
      }
      secrets = [{
        name = kubernetes_secret_v1.kestra_config.metadata[0].name
        key  = "application-secrets.yml"
      }]
    }

    deployments = {
      standalone = {
        enabled = true
        # No dind for Inquest MVP (HTTP + Go glue only).
        dind = { enabled = false }
      }
    }
  })]
}

# =============================================================================
# Kestra — constrained SSH automation
# =============================================================================
# Estate scan: SERVICES (Talos) → TRUSTED rule 26 → estate-scanner:22.
# CrowdSec sync: SERVICES (Talos) → CLOUD rule 20 → link:22 over
# WireGuard. The same private key is safe to reuse because each destination
# binds it to a distinct forced command.
#
# Flow YAML: kestra/flows/{estate-scan-home,crowdsec-home-ip-sync}.yaml
# Flow IaC: tofu/home/kestra-flows/ (separate S3 state).
# Router policy is declared in ansible/playbooks/home_router/configure_router.yml.
# =============================================================================

resource "kubernetes_manifest" "kestra_route" {
  depends_on = [kubernetes_manifest.main_gateway, helm_release.kestra]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "kestra"
      namespace = local.kestra_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.kestra_host]
      rules = [{
        backendRefs = [{
          name = "kestra"
          port = 8080
        }]
      }]
    }
  }
}
