# =============================================================================
# acta — personal browser & activity history archive
# =============================================================================
# Sibling repo ../acta (GitLab so/acta) owns the two Go binaries (`acta-server`
# and `acta` CLI), Nix flake, and multi-arch container image pushed to
# registry.gitlab.home.shdr.ch/so/acta:latest (rolled automatically by Keel).
#
# Storage: single-instance CNPG PostgreSQL 17.9 with pg_trgm + pgvector
# (`halfvec(1024)` HNSW index), continuous Barman WAL archiving to SeaweedFS S3
# (`cnpg_backups.tf`), and a CNPG-managed `acta_readonly` role for `acta_sql`.
#
# Auth:
#   - Workstation CLI / sync (`POST /api/v1/*`): Keycloak OIDC device-flow JWT
#     (keycloak_acta.tf, `aud: acta`, pinned to `var.operator_oidc_subject`).
#   - Meridian MCP (`POST /mcp`): RFC 8693 OIDC token exchange (`exchange = "acta"`,
#     meridian.tf) — Keycloak operator tokens (`sub == operator_oidc_subject`),
#     Keycloak `meridian-exchange` client-credentials discovery tokens
#     (`tools/list` only), and Daimyo `personal` org ES256 agent tokens
#     (`https://daimyo.home.shdr.ch/orgs/personal`, read-only tools only).
#
# Prerequisites on first apply:
#   1. Push so/acta main so CI publishes registry.gitlab.home.shdr.ch/so/acta:latest
#   2. After applying namespace + backup target, run `task seaweedfs:s3-identities:deploy`
#      so SeaweedFS loads the scoped `acta-backup` identity for Barman WAL archiving.

locals {
  acta_ns     = module.namespace["acta"].name
  acta_host   = "acta.home.shdr.ch"
  acta_port   = 8080
  acta_labels = { app = "acta" }
  acta_image  = "${local.gitlab_registry_host}/so/acta:latest"

  acta_cnpg            = "acta-pg"
  acta_database        = "app"
  acta_cnpg_app_secret = "${local.acta_cnpg}-app"
  acta_readonly_user   = "acta_readonly"

  acta_oidc_issuer           = "https://auth.shdr.ch/realms/aether"
  acta_daimyo_issuer         = "https://daimyo.home.shdr.ch/orgs/personal"
  acta_oidc_audience         = "acta"
  acta_mcp_discovery_clients = "meridian-exchange"

  acta_litellm_url     = "http://litellm.${local.litellm_ns}.svc.cluster.local:4000"
  acta_embedding_model = "aether/qwen3-embedding:0.6b"
  acta_reranker_url    = "http://llama-swap.ai-serving.svc.cluster.local:8080"
  acta_reranker_model  = "qwen3-reranker-4b"

  acta_otlp_endpoint = "http://otel-daemonset-opentelemetry-collector.${module.namespace["observability"].name}.svc.cluster.local:4318"
}

# --- Secrets -----------------------------------------------------------------

resource "kubernetes_secret_v1" "acta_gitlab_registry" {
  depends_on = [module.namespace["acta"]]

  metadata {
    name      = "acta-gitlab-registry"
    namespace = local.acta_ns
    labels    = local.acta_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.gitlab_registry_host) = {
          username = var.secrets["gitlab.registry_pull_user"]
          password = var.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${var.secrets["gitlab.registry_pull_user"]}:${var.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# Dedicated read-only Postgres role credentials for `acta_sql` MCP queries.
resource "random_password" "acta_pg_readonly_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "acta_pg_readonly" {
  depends_on = [module.namespace["acta"]]

  metadata {
    name      = "acta-pg-readonly"
    namespace = local.acta_ns
    labels    = local.acta_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.acta_readonly_user
    password = random_password.acta_pg_readonly_password.result
  }
}

resource "kubernetes_secret_v1" "acta_runtime" {
  depends_on = [module.namespace["acta"]]

  metadata {
    name      = "acta-runtime"
    namespace = local.acta_ns
    labels    = local.acta_labels
  }

  type = "Opaque"
  data = {
    readonly_database_url = "postgresql://${local.acta_readonly_user}:${random_password.acta_pg_readonly_password.result}@${local.acta_cnpg}-rw.${local.acta_ns}.svc.cluster.local:5432/${local.acta_database}?sslmode=disable"
    litellm_api_key       = var.secrets["litellm.master_key"]
  }
}

# =============================================================================
# Postgres (CNPG) — PostgreSQL 17.9 + pg_trgm + pgvector
# =============================================================================

resource "kubectl_manifest" "acta_cnpg_cluster" {
  depends_on = [
    helm_release.cnpg,
    helm_release.cnpg_barman_cloud,
    kubectl_manifest.cnpg_require_ceph_rbd_storage,
    kubectl_manifest.cnpg_barman_object_store["acta"],
    kubernetes_secret_v1.acta_pg_readonly,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.acta_cnpg
      namespace = local.acta_ns
      labels    = local.acta_labels
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = "ghcr.io/cloudnative-pg/postgresql:17.9"
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { cpu = "2000m", memory = "2Gi" }
      }
      storage = {
        size         = "10Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["acta"]
      managed = {
        roles = [
          {
            name           = local.acta_readonly_user
            ensure         = "present"
            login          = true
            superuser      = false
            createdb       = false
            createrole     = false
            replication    = false
            bypassrls      = false
            passwordSecret = { name = kubernetes_secret_v1.acta_pg_readonly.metadata[0].name }
          },
        ]
      }
      bootstrap = {
        initdb = {
          database = local.acta_database
          owner    = "app"
          postInitApplicationSQL = [
            "CREATE EXTENSION IF NOT EXISTS pg_trgm",
            "CREATE EXTENSION IF NOT EXISTS vector",
          ]
        }
      }
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# acta-server Deployment & Service
# =============================================================================

resource "kubernetes_deployment_v1" "acta" {
  depends_on = [
    kubectl_manifest.acta_cnpg_cluster,
    kubernetes_secret_v1.acta_gitlab_registry,
    kubernetes_secret_v1.acta_runtime,
  ]

  metadata {
    name      = "acta"
    namespace = local.acta_ns
    labels    = local.acta_labels
    annotations = {
      "keel.sh/policy"   = "force"
      "keel.sh/trigger"  = "poll"
      "keel.sh/matchTag" = "true"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "RollingUpdate"
    }

    selector {
      match_labels = local.acta_labels
    }

    template {
      metadata {
        labels = local.acta_labels
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        security_context {
          run_as_user     = 10001
          run_as_group    = 10001
          run_as_non_root = true
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.acta_gitlab_registry.metadata[0].name
        }

        container {
          name              = "acta-server"
          image             = local.acta_image
          image_pull_policy = "Always"

          port {
            container_port = local.acta_port
            name           = "http"
          }

          env {
            name  = "ACTA_LISTEN_ADDR"
            value = ":${local.acta_port}"
          }
          env {
            name  = "ACTA_ROLE"
            value = "all"
          }
          env {
            name = "ACTA_DATABASE_URL"
            value_from {
              secret_key_ref {
                name = local.acta_cnpg_app_secret
                key  = "uri"
              }
            }
          }
          env {
            name = "ACTA_READONLY_DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.acta_runtime.metadata[0].name
                key  = "readonly_database_url"
              }
            }
          }
          env {
            name  = "ACTA_OIDC_ISSUER"
            value = local.acta_oidc_issuer
          }
          env {
            name  = "ACTA_DAIMYO_ISSUER"
            value = local.acta_daimyo_issuer
          }
          env {
            name  = "ACTA_OIDC_AUDIENCE"
            value = local.acta_oidc_audience
          }
          env {
            name  = "ACTA_OPERATOR_SUBJECTS"
            value = var.operator_oidc_subject
          }
          env {
            name  = "ACTA_MCP_DISCOVERY_CLIENTS"
            value = local.acta_mcp_discovery_clients
          }
          env {
            name  = "ACTA_EMBEDDING_BASE_URL"
            value = local.acta_litellm_url
          }
          env {
            name = "ACTA_EMBEDDING_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.acta_runtime.metadata[0].name
                key  = "litellm_api_key"
              }
            }
          }
          env {
            name  = "ACTA_EMBEDDING_MODEL"
            value = local.acta_embedding_model
          }
          env {
            name  = "ACTA_RERANKER_BASE_URL"
            value = local.acta_reranker_url
          }
          env {
            name  = "ACTA_RERANKER_MODEL"
            value = local.acta_reranker_model
          }
          env {
            name  = "ACTA_EMBED_BATCH_SIZE"
            value = "64"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = local.acta_otlp_endpoint
          }
          env {
            name  = "OTEL_SERVICE_NAME"
            value = "acta"
          }
          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "service.namespace=acta,deployment.environment=home"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = local.acta_port
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.acta_port
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 5
          }
        }

        volume {
          name = "tmp"
          empty_dir {}
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno owns priorityClassName via namespace-tier defaulting.
      spec[0].template[0].spec[0].priority_class_name,
      # Keel records force-update time on the pod template.
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
    ]
  }
}

resource "kubernetes_service_v1" "acta" {
  metadata {
    name      = "acta"
    namespace = local.acta_ns
    labels    = local.acta_labels
  }

  spec {
    selector = local.acta_labels

    port {
      port        = 80
      target_port = local.acta_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API (internal only via Home Caddy *.home.shdr.ch)
# =============================================================================

resource "kubernetes_manifest" "acta_route" {
  depends_on = [kubernetes_manifest.main_gateway, kubernetes_service_v1.acta]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "acta", namespace = local.acta_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.acta_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "acta", port = 80 }]
      }]
    }
  }
}

# =============================================================================
# CiliumNetworkPolicy — default-deny for the acta-server pod only
# =============================================================================
# Scoped to the acta pod (not the namespace) so the CNPG instance keeps its
# Barman WAL archiving egress to SeaweedFS S3.

resource "kubernetes_manifest" "acta_network" {
  depends_on = [
    helm_release.cilium,
    kubernetes_manifest.cilium_cluster_baseline_network,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "acta"
      namespace = local.acta_ns
    }
    spec = {
      endpointSelector = { matchLabels = local.acta_labels }
      ingress = [
        # Workstation CLI / sync API via Cilium Gateway.
        {
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.acta_port), protocol = "TCP" }] }]
        },
        # MCP solely from Meridian.
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"          = "meridian"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.acta_port), protocol = "TCP" }] }]
        },
      ]
      egress = [
        # kube-dns, with lookups visible to the FQDN policy below.
        {
          toEndpoints = [{
            matchLabels = {
              "k8s-app"                     = "kube-dns"
              "io.kubernetes.pod.namespace" = "kube-system"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        # Keycloak & Daimyo: OIDC discovery and JWKS.
        {
          toFQDNs = [
            { matchName = "auth.shdr.ch" },
            { matchName = "daimyo.home.shdr.ch" },
          ]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        # Namespace CNPG PostgreSQL cluster.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.acta_ns
              "cnpg.io/cluster"             = local.acta_cnpg
            }
          }]
          toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
        # LiteLLM for embeddings (aether/qwen3-embedding:0.6b).
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.litellm_ns
              app                           = "litellm"
            }
          }]
          toPorts = [{ ports = [{ port = "4000", protocol = "TCP" }] }]
        },
        # llama-swap for cross-encoder reranking (qwen3-reranker-4b).
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "ai-serving"
              app                           = "llama-swap"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        # OTLP/HTTP to node-local collector.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["observability"].name
              "app.kubernetes.io/instance"  = "otel-daemonset"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
