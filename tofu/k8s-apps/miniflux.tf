# =============================================================================
# Miniflux — RSS reader
# =============================================================================
# Postgres-backed RSS reader, wired to Keycloak OIDC for daily login. A local
# admin account is bootstrapped from a generated password as a break-glass for
# Keycloak outages. OAUTH2_USER_CREATION=1 lets first OIDC login auto-create
# a user; the realm is private so that's safe.


resource "random_password" "miniflux_postgres_password" {
  length  = 32
  special = false
}

resource "random_password" "miniflux_admin_password" {
  length  = 32
  special = false
}

locals {
  miniflux_image          = "miniflux/miniflux:latest"
  miniflux_postgres_image = "postgres:17-alpine"

  miniflux_host    = "miniflux.home.shdr.ch"
  miniflux_port    = 8080
  miniflux_pg_port = 5432

  miniflux_ns        = local.namespaces["miniflux"]
  miniflux_labels    = { app = "miniflux" }
  miniflux_pg_labels = { app = "miniflux-postgres" }

  miniflux_cnpg_cluster = "miniflux-cnpg"
  miniflux_db_host      = "${local.miniflux_cnpg_cluster}-rw.${local.miniflux_ns}.svc.cluster.local"
  miniflux_db_url       = "postgres://miniflux:${random_password.miniflux_postgres_password.result}@${local.miniflux_db_host}:${local.miniflux_pg_port}/miniflux?sslmode=disable"
}

# =============================================================================
# Secrets
# =============================================================================

resource "kubernetes_secret_v1" "miniflux_postgres" {
  metadata {
    name      = "miniflux-postgres"
    namespace = local.miniflux_ns
  }
  type = "Opaque"
  data = {
    POSTGRES_PASSWORD = random_password.miniflux_postgres_password.result
    POSTGRES_USER     = "miniflux"
    POSTGRES_DB       = "miniflux"
  }
}

resource "kubernetes_secret_v1" "miniflux" {
  metadata {
    name      = "miniflux"
    namespace = local.miniflux_ns
  }
  type = "Opaque"
  data = {
    DATABASE_URL         = local.miniflux_db_url
    ADMIN_PASSWORD       = random_password.miniflux_admin_password.result
    OAUTH2_CLIENT_SECRET = local.miniflux_oauth_client_secret
  }
}

resource "kubernetes_secret_v1" "miniflux_cnpg_app" {
  metadata {
    name      = "miniflux-cnpg-app"
    namespace = local.miniflux_ns
  }
  type = "kubernetes.io/basic-auth"
  data = {
    username = "miniflux"
    password = random_password.miniflux_postgres_password.result
  }
}

# =============================================================================
# Postgres — StatefulSet + Service
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "miniflux_postgres_data" {
  metadata {
    name      = "miniflux-postgres-data"
    namespace = local.miniflux_ns
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources { requests = { storage = "5Gi" } }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_service_v1" "miniflux_postgres" {
  metadata {
    name      = "miniflux-postgres"
    namespace = local.miniflux_ns
    labels    = local.miniflux_pg_labels
  }
  spec {
    selector = local.miniflux_pg_labels
    port {
      port        = local.miniflux_pg_port
      target_port = local.miniflux_pg_port
    }
    type = "ClusterIP"
  }
}

# =============================================================================
# CloudNativePG — target Postgres cluster
# =============================================================================

resource "kubectl_manifest" "miniflux_cnpg_cluster" {
  depends_on = [
    kubernetes_secret_v1.miniflux_cnpg_app,
    kubernetes_service_v1.miniflux_postgres,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.miniflux_cnpg_cluster
      namespace = local.miniflux_ns
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5"
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "1Gi" }
      }
      storage = {
        size         = "10Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["miniflux"]
      bootstrap = {
        initdb = {
          database = "miniflux"
          owner    = "miniflux"
          secret = {
            name = kubernetes_secret_v1.miniflux_cnpg_app.metadata[0].name
          }
          import = {
            type      = "microservice"
            databases = ["miniflux"]
            source = {
              externalCluster = "miniflux-source"
            }
          }
        }
      }
      externalClusters = [{
        name = "miniflux-source"
        connectionParameters = {
          host    = "miniflux-postgres.${local.miniflux_ns}.svc.cluster.local"
          user    = "miniflux"
          dbname  = "miniflux"
          sslmode = "disable"
        }
        password = {
          name = kubernetes_secret_v1.miniflux_postgres.metadata[0].name
          key  = "POSTGRES_PASSWORD"
        }
      }]
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Miniflux app
# =============================================================================

resource "kubernetes_deployment_v1" "miniflux" {
  depends_on = [
    kubectl_manifest.miniflux_cnpg_cluster,
    kubernetes_secret_v1.miniflux,
  ]

  metadata {
    name      = "miniflux"
    namespace = local.miniflux_ns
    labels    = local.miniflux_labels
  }

  spec {
    replicas = 1
    strategy { type = "Recreate" }

    selector { match_labels = local.miniflux_labels }

    template {
      metadata { labels = local.miniflux_labels }

      spec {
        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "miniflux"
          image = local.miniflux_image

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
            run_as_non_root = true
            run_as_user     = 65534
            run_as_group    = 65534
          }

          env_from {
            secret_ref { name = kubernetes_secret_v1.miniflux.metadata[0].name }
          }

          env {
            name  = "LISTEN_ADDR"
            value = ":${local.miniflux_port}"
          }
          env {
            name  = "BASE_URL"
            value = "https://${local.miniflux_host}"
          }
          env {
            name  = "HTTPS"
            value = "1"
          }
          env {
            name  = "RUN_MIGRATIONS"
            value = "1"
          }
          env {
            name  = "CREATE_ADMIN"
            value = "1"
          }
          env {
            name  = "ADMIN_USERNAME"
            value = "shedrach"
          }

          # OIDC
          env {
            name  = "OAUTH2_PROVIDER"
            value = "oidc"
          }
          env {
            name  = "OAUTH2_CLIENT_ID"
            value = "miniflux"
          }
          env {
            name  = "OAUTH2_REDIRECT_URL"
            value = "https://${local.miniflux_host}/oauth2/oidc/callback"
          }
          env {
            name  = "OAUTH2_OIDC_DISCOVERY_ENDPOINT"
            value = local.oidc_issuer_url
          }
          env {
            name  = "OAUTH2_OIDC_PROVIDER_NAME"
            value = "Keycloak"
          }
          env {
            name  = "OAUTH2_USER_CREATION"
            value = "1"
          }

          port {
            container_port = local.miniflux_port
            name           = "http"
          }

          # 30d p95 45Mi +20% (was 128Mi).
          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          readiness_probe {
            http_get {
              path = "/healthcheck"
              port = local.miniflux_port
            }
            initial_delay_seconds = 10
            period_seconds        = 15
          }

          liveness_probe {
            http_get {
              path = "/healthcheck"
              port = local.miniflux_port
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            failure_threshold     = 5
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "miniflux" {
  metadata {
    name      = "miniflux"
    namespace = local.miniflux_ns
    labels    = local.miniflux_labels
  }
  spec {
    selector = local.miniflux_labels
    port {
      port        = local.miniflux_port
      target_port = local.miniflux_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "miniflux_route" {
  depends_on = [kubernetes_service_v1.miniflux]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "miniflux", namespace = local.miniflux_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.miniflux_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "miniflux", port = local.miniflux_port }]
      }]
    }
  }
}

# First default-deny canary. Miniflux is small, health-checked, and has a
# same-namespace CNPG backend; egress stays intentionally broad during the
# observation window so this step validates gateway/same-namespace ingress
# before tightening feed-fetch egress.
resource "kubernetes_manifest" "miniflux_cilium_network_canary" {
  depends_on = [
    kubernetes_deployment_v1.miniflux,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "namespace-canary"
      namespace = local.miniflux_ns
    }
    spec = {
      endpointSelector = {}
      ingress = [
        {
          fromEntities = ["ingress"]
          toPorts = [{
            ports = [
              { port = tostring(local.miniflux_port), protocol = "TCP" },
            ]
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.miniflux_ns
            }
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "system"
            }
          }]
        },
        {
          # Collector metrics scrape grant.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{
            ports = [
              { port = "9187", protocol = "TCP" },
            ]
          }]
        },
        {
          # CloudNativePG operator polls each instance manager on :8000; without
          # this, the default-deny canary leaves clusters healthy but unreconciled.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.cnpg_namespace
            }
          }]
          toPorts = [{
            ports = [
              { port = "8000", protocol = "TCP" },
            ]
          }]
        },
      ]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.miniflux_ns
            }
          }]
        },
        {
          toEntities = ["world"]
        },
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [
              { port = "443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}
