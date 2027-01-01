# =============================================================================
# x-bridge — read-only X/Twitter bridge
# =============================================================================
# Sibling repo ../x-bridge (GitLab so/x-bridge) owns the code and image. It
# drives a Deskplane `chrome-cdp` session over CDP (through deskplane-serve's
# /api/sessions/{n}/cdp proxy), stores what it reads in Postgres, and serves it
# through an OIDC-protected API at https://x-bridge.home.shdr.ch.
#
# Callers authenticate with Keycloak access tokens from realm `aether`
# (keycloak.tf keycloak_openid_client.x_bridge, device grant, `aud: x-bridge`);
# only the operator's subject (operator_oidc_subject) may use the API.
#
# Deskplane access: a static API token for `svc:x-bridge`, limited to
# /api/sessions, is minted in deskplane.tf (random_password.deskplane_x_bridge_token)
# and copied into this namespace as Secret x-bridge-deskplane-token.
#
# Single replica, Recreate: one worker per database (advisory lock) and one
# browser session.
#
# Media: photos are copied to the SeaweedFS bucket `x-bridge-media` as tweets are
# stored; `video` jobs add videos (yt-dlp, as a guest). The scoped S3 identity is
# in db_backups.tf; after changing it run `task seaweedfs:s3-identities:deploy`.
#
# Image: :latest in the GitLab registry, rolled by Keel when CI pushes a new
# digest (keel.tf), like instacart-mcp.

locals {
  x_bridge_ns     = local.namespaces["x-bridge"]
  x_bridge_host   = "x-bridge.home.shdr.ch"
  x_bridge_port   = 8080
  x_bridge_labels = { app = "x-bridge" }
  x_bridge_image  = "${local.gitlab_registry_host}/so/x-bridge:latest"

  x_bridge_cnpg     = "x-bridge-pg"
  x_bridge_database = "app"
  # CNPG generates this Secret (bootstrap.initdb without `secret`); key `uri`
  # is the full connection URI for the owner role.
  x_bridge_cnpg_app_secret = "${local.x_bridge_cnpg}-app"

  x_bridge_deskplane_url     = "http://deskplane.deskplane.svc.cluster.local"
  x_bridge_deskplane_session = "x-bridge"
  x_bridge_oidc_issuer       = "https://auth.shdr.ch/realms/aether"
  x_bridge_oidc_audience     = "x-bridge"
  x_bridge_s3_endpoint       = "https://s3.seaweed.home.shdr.ch"
  x_bridge_s3_bucket         = "x-bridge-media"
  x_bridge_delphi_url        = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
  x_bridge_delphi_collection = "x-bridge"
  x_bridge_otlp_endpoint     = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
}

# --- Secrets -----------------------------------------------------------------

resource "kubernetes_secret_v1" "x_bridge_gitlab_registry" {

  metadata {
    name      = "x-bridge-gitlab-registry"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.gitlab_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# Same value as the Deskplane-side token Secret (deskplane.tf), so both sides
# always agree.
resource "kubernetes_secret_v1" "x_bridge_deskplane_token" {

  metadata {
    name      = "x-bridge-deskplane-token"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
  }

  type = "Opaque"
  data = {
    token = random_password.deskplane_x_bridge_token.result
  }
}

# Bearer for x-bridge's /mcp endpoint. LiteLLM is its only client: the same
# value is rendered into litellm_config.yaml.tftpl (`x_bridge` MCP server).
resource "random_password" "x_bridge_mcp_token" {
  length  = 64
  special = false
}

resource "kubernetes_secret_v1" "x_bridge_mcp_token" {

  metadata {
    name      = "x-bridge-mcp-token"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
  }

  type = "Opaque"
  data = {
    token = random_password.x_bridge_mcp_token.result
  }
}

# --- Media bucket ------------------------------------------------------------

resource "random_password" "x_bridge_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "x_bridge_s3_secret_key" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "x_bridge_s3" {

  metadata {
    name      = "x-bridge-s3"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
  }

  type = "Opaque"
  data = {
    "access-key" = random_password.x_bridge_s3_access_key.result
    "secret-key" = random_password.x_bridge_s3_secret_key.result
  }
}

# x-bridge authenticates to Delphi with a keyless kubelet-rotated projected
# ServiceAccount JWT (audience: delphi) mounted at /var/run/secrets/delphi/token.

resource "terraform_data" "x_bridge_media_bucket" {
  triggers_replace = [local.x_bridge_s3_bucket]

  provisioner "local-exec" {
    command = <<-EOT
      aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
        aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = local.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = "us-east-1"
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.x_bridge_s3_endpoint
      S3_BUCKET                 = local.x_bridge_s3_bucket
    }
  }
}

# =============================================================================
# Postgres (CNPG)
# =============================================================================
# Fresh database: no import, no externalClusters. CNPG generates the owner
# credentials in Secret x-bridge-pg-app (keys include `uri`).

resource "kubectl_manifest" "x_bridge_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["x-bridge"],
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.x_bridge_cnpg
      namespace = local.x_bridge_ns
      labels    = local.x_bridge_labels
    }
    spec = merge({
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = lookup(local.aether_postgres_images, "x-bridge", "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5")
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "1Gi" }
      }
      storage = {
        size         = "5Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["x-bridge"]
      bootstrap = {
        initdb = {
          database = local.x_bridge_database
          owner    = "app"
        }
      }
      }, local.pg19_cluster_overrides["x-bridge"], contains(keys(local.aether_postgres_images), "x-bridge") ? {
      imagePullSecrets = [{ name = kubernetes_secret_v1.x_bridge_gitlab_registry.metadata[0].name }]
    } : {})
  })

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# x-bridge app
# =============================================================================

resource "kubernetes_deployment_v1" "x_bridge" {
  depends_on = [
    kubectl_manifest.x_bridge_cnpg_cluster,
    kubernetes_secret_v1.x_bridge_gitlab_registry,
    kubernetes_secret_v1.x_bridge_deskplane_token,
    terraform_data.x_bridge_media_bucket,
    helm_release.deskplane,
  ]

  metadata {
    name      = "x-bridge"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.x_bridge_labels
    }

    template {
      metadata {
        labels = local.x_bridge_labels
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        node_selector = {
          "kubernetes.io/arch" = "amd64"
        }

        security_context {
          run_as_user     = 10001
          run_as_group    = 10001
          run_as_non_root = true
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.x_bridge_gitlab_registry.metadata[0].name
        }

        container {
          name              = "x-bridge"
          image             = local.x_bridge_image
          image_pull_policy = "Always"
          args              = ["serve"]

          port {
            container_port = local.x_bridge_port
            name           = "http"
          }

          env {
            name = "XB_DATABASE_URL"
            value_from {
              secret_key_ref {
                name = local.x_bridge_cnpg_app_secret
                key  = "uri"
              }
            }
          }
          env {
            name  = "XB_DESKPLANE_URL"
            value = local.x_bridge_deskplane_url
          }
          env {
            name = "XB_DESKPLANE_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.x_bridge_deskplane_token.metadata[0].name
                key  = "token"
              }
            }
          }
          env {
            name = "XB_MCP_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.x_bridge_mcp_token.metadata[0].name
                key  = "token"
              }
            }
          }
          env {
            name  = "XB_DESKPLANE_SESSION"
            value = local.x_bridge_deskplane_session
          }
          env {
            name  = "XB_OIDC_ISSUER"
            value = local.x_bridge_oidc_issuer
          }
          env {
            name  = "XB_OIDC_AUDIENCE"
            value = local.x_bridge_oidc_audience
          }
          env {
            name  = "XB_OPERATOR_SUBJECTS"
            value = local.operator_oidc_subject
          }
          env {
            name  = "XB_S3_ENDPOINT"
            value = local.x_bridge_s3_endpoint
          }
          env {
            name  = "XB_S3_BUCKET"
            value = local.x_bridge_s3_bucket
          }
          env {
            name = "XB_S3_ACCESS_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.x_bridge_s3.metadata[0].name
                key  = "access-key"
              }
            }
          }
          env {
            name = "XB_S3_SECRET_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.x_bridge_s3.metadata[0].name
                key  = "secret-key"
              }
            }
          }
          env {
            name  = "XB_DELPHI_URL"
            value = local.x_bridge_delphi_url
          }
          env {
            name  = "XB_DELPHI_COLLECTION"
            value = local.x_bridge_delphi_collection
          }
          env {
            name  = "XB_DELPHI_TOKEN_FILE"
            value = "/var/run/secrets/delphi/token"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = local.x_bridge_otlp_endpoint
          }
          env {
            name  = "OTEL_SERVICE_NAME"
            value = "x-bridge"
          }
          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "service.namespace=x-bridge,deployment.environment.name=home"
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
          volume_mount {
            name       = "delphi-token"
            mount_path = "/var/run/secrets/delphi"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = local.x_bridge_port
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.x_bridge_port
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }
        }

        volume {
          name = "tmp"
          # Videos land here before upload: up to XB_VIDEO_MAX_BYTES (6 GB),
          # twice over while ffmpeg repackages a livestream replay.
          empty_dir {
            size_limit = "14Gi"
          }
        }
        volume {
          name = "delphi-token"
          projected {
            sources {
              service_account_token {
                audience           = "delphi"
                expiration_seconds = 3600
                path               = "token"
              }
            }
          }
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

resource "kubernetes_service_v1" "x_bridge" {
  metadata {
    name      = "x-bridge"
    namespace = local.x_bridge_ns
    labels    = local.x_bridge_labels
  }

  spec {
    selector = local.x_bridge_labels

    port {
      port        = 80
      target_port = local.x_bridge_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "x_bridge_route" {
  depends_on = [kubernetes_service_v1.x_bridge]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "x-bridge", namespace = local.x_bridge_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.x_bridge_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "x-bridge", port = 80 }]
      }]
    }
  }
}

# =============================================================================
# CiliumNetworkPolicy — default-deny for the app pod only
# =============================================================================
# Scoped to the x-bridge pod (not the namespace) so the CNPG instance keeps the
# egress it needs for WAL archiving to SeaweedFS S3. Ports are the post-DNAT
# backend ports (deskplane-serve listens on 8080 behind Service port 80).
# DNS and kube-apiserver rules come from aether-cluster-baseline as well; the
# explicit DNS rule is here because toFQDNs requires the proxy-visible lookup.

resource "kubernetes_manifest" "x_bridge_network" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "x-bridge"
      namespace = local.x_bridge_ns
    }
    spec = {
      endpointSelector = { matchLabels = local.x_bridge_labels }
      ingress = [
        # API via the gateway.
        {
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.x_bridge_port), protocol = "TCP" }] }]
        },
        # MCP from the LiteLLM gateway (litellm_config.yaml.tftpl `x_bridge`)
        # and from Meridian (meridian.tf `x-bridge` source).
        {
          fromEndpoints = [
            {
              matchLabels = {
                "k8s:io.kubernetes.pod.namespace" = "litellm"
                app                               = "litellm"
              }
            },
            {
              matchLabels = {
                "k8s:io.kubernetes.pod.namespace" = "meridian"
                "app.kubernetes.io/name"          = "meridian"
              }
            },
          ]
          toPorts = [{ ports = [{ port = tostring(local.x_bridge_port), protocol = "TCP" }] }]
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
        # deskplane-serve: session control API and CDP proxy.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.deskplane_namespace
              "app.kubernetes.io/name"      = "deskplane"
              "app.kubernetes.io/component" = "serve"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        # Delphi: hybrid search and tweet indexing.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.delphi_namespace
              "app.kubernetes.io/name"      = "delphi"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        # Keycloak: OIDC discovery and JWKS.
        {
          toFQDNs = [{ matchName = "auth.shdr.ch" }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        # Media: X's guest API, its photo/video CDN and livestream replays, then
        # the SeaweedFS bucket. The browser itself runs in Deskplane, not here.
        {
          toFQDNs = [
            { matchName = "x.com" },
            { matchName = "api.x.com" },
            { matchName = "pbs.twimg.com" },
            { matchName = "video.twimg.com" },
            { matchPattern = "*.video.pscp.tv" },
            { matchName = "s3.seaweed.home.shdr.ch" },
          ]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        # The namespace's CNPG cluster.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.x_bridge_ns
              "cnpg.io/cluster"             = local.x_bridge_cnpg
            }
          }]
          toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
        # OTLP/HTTP to the node-local collector.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["observability"]
              "app.kubernetes.io/instance"  = "otel-daemonset"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
