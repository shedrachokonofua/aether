# =============================================================================
# Seshi — coding agent session store
# =============================================================================
# Upstream Helm chart (github.com/dosu-ai/seshi, deploy/helm/seshi), one pod
# running both roles (api + worker). Sessions live in the SeaweedFS bucket
# `seshi` (it supports the If-Match / If-None-Match writes seshi requires);
# the scoped identity is registered in db_backups.tf (`seaweedfs-s3.json`),
# pushed with `task seaweedfs:s3-identities:deploy`. Sign-in is Keycloak
# (keycloak_seshi.tf, device flow); the org key is off, so every machine
# holds its own revocable device token.
#
# Bootstrap: the chart's post-install Job leaves the first admin token in the
# Secret `seshi-initial-admin` (key admin-token).
#
# Clients: `seshi login --server https://seshi.home.shdr.ch`, then
# `seshi capture install`.

locals {
  seshi_namespace     = local.namespaces["seshi"]
  seshi_host          = "seshi.home.shdr.ch"
  seshi_s3_endpoint   = "https://s3.seaweed.home.shdr.ch"
  seshi_bucket        = "seshi"
  seshi_chart_version = "0.11.0"
  # The fork's build (GitLab so/seshi, branch aether): upstream 0.58.0 plus omp capture
  # (dosu-ai/seshi#196), the piped-output fix (#216), file-index reads off the server thread,
  # content-free stall records (no stall fix yet; CI workloads stayed under 5 s), and timing
  # steps for all loop-thread SQLite index calls (sqlite_feed, sqlite_meta, sqlite_pass,
  # sqlite_close, sqlite_reset, sqlite_session, and a wider sqlite_open; so/seshi!378 / !379).
  # Also includes re2js 2.13.1 in redact (plus site/compose Renovate bumps), .bun-version 1.4.4
  # (image compiled with Bun 1.5.0), and an alpine/git CI digest.
  # amd64 only: aether-k8s-arch-labeler leaves it without arm-ok, so Kyverno keeps it off the
  # ARM pool. Back to ghcr.io/dosu-ai/seshi once a release carries the fork changes.
  seshi_image_repository = "registry.gitlab.home.shdr.ch/so/seshi"
  seshi_image_tag        = "7c6a4656560a751aa74b24bd7333b448a31953c8"
  seshi_image_digest     = "sha256:4e2aa17c244267331fda0f4d9c34711295daf1e2fc5ee1f80d3660c6f87e62ef"
  # Pre-built Debian mcp-proxy image (zero runtime pip install / zero internet egress)
  # bridging `seshi mcp` (stdio-only) onto Streamable HTTP for Meridian.
  seshi_mcp_image = "ghcr.io/sparfenyuk/mcp-proxy:v0.15.2-debian@sha256:d2cc471eebc274390851b8d461d3716e72968d78f55bc4661087cc7201f2c33e"
  seshi_mcp_port  = 7201
}

resource "random_password" "seshi_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "seshi_s3_secret_key" {
  length  = 40
  special = false
}

# Signs seshi session tokens (auth.session_keys.k1, 32+ chars).
resource "random_password" "seshi_session_key" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "seshi_store" {

  metadata {
    name      = "seshi-store"
    namespace = local.seshi_namespace
  }

  type = "Opaque"
  data = {
    access-key-id     = random_password.seshi_s3_access_key.result
    secret-access-key = random_password.seshi_s3_secret_key.result
  }
}

resource "kubernetes_secret_v1" "seshi_auth" {

  metadata {
    name      = "seshi-auth"
    namespace = local.seshi_namespace
  }

  type = "Opaque"
  data = {
    session-key = random_password.seshi_session_key.result
  }
}

resource "terraform_data" "seshi_bucket" {
  triggers_replace = [local.seshi_bucket]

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
      S3_ENDPOINT               = local.seshi_s3_endpoint
      S3_BUCKET                 = local.seshi_bucket
    }
  }
}

resource "helm_release" "seshi" {
  depends_on = [
    terraform_data.seshi_bucket,
    kubernetes_secret_v1.seshi_store,
    kubernetes_secret_v1.seshi_auth,
  ]

  name        = "seshi"
  repository  = "oci://ghcr.io/dosu-ai/charts"
  chart       = "seshi"
  version     = local.seshi_chart_version
  namespace   = local.seshi_namespace
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    image = {
      repository = local.seshi_image_repository
      tag        = local.seshi_image_tag
      digest     = local.seshi_image_digest
    }
    store = {
      url      = "s3://${local.seshi_bucket}/sessions"
      region   = "us-east-1"
      endpoint = local.seshi_s3_endpoint
      credentials = {
        existingSecret = kubernetes_secret_v1.seshi_store.metadata[0].name
      }
    }
    # Keeps the SQLite search index across restarts (rebuilt from the bucket
    # if lost).
    persistence = {
      enabled      = true
      storageClass = local.platform_cfg.storage_class_ceph_rbd
      size         = "10Gi"
    }
    extraEnv = [
      {
        name      = "SESHI_SESSION_KEY"
        valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.seshi_auth.metadata[0].name, key = "session-key" } }
      },
      {
        name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
        value = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4318"
      },
      {
        name  = "OTEL_SERVICE_NAME"
        value = "seshi"
      },
      {
        name  = "OTEL_RESOURCE_ATTRIBUTES"
        value = "service.namespace=seshi,deployment.environment.name=home"
      },
    ]
    config = {
      auth = {
        oidc = {
          issuer      = "https://auth.shdr.ch/realms/aether"
          client_id   = "seshi"
          owner_claim = "email"
          admin_group = "admin"
        }
        session_keys = { k1 = { env = "SESHI_SESSION_KEY" } }
        org_key      = { enabled = false }
      }
      # The server holds a whole upload in memory. These caps keep uploads below the 2Gi limit.
      limits = { max_upload_bytes = "64MiB", max_ingest_bytes = "64MiB" }
    }
    resources = {
      requests = { cpu = "100m", memory = "256Mi" }
      limits   = { cpu = "2", memory = "2Gi" }
    }
  })]
}

resource "kubernetes_manifest" "seshi_route" {
  depends_on = [helm_release.seshi]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "seshi", namespace = local.seshi_namespace }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.seshi_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "seshi", port = 7200 }]
      }]
    }
  }
}

# --- Cilium egress pin --------------------------------------------------------
# seshi reaches only the store and Keycloak: no internet. The server sends nothing
# else (no telemetry, update checks or LLM calls unless a review policy is configured,
# and none is). Both hosts resolve to the edge proxy, as vigil's do.

resource "kubernetes_manifest" "seshi_egress_pin" {

  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seshi-egress"
      namespace = local.seshi_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = { "app.kubernetes.io/name" = "seshi" }
      }
      enableDefaultDeny = {
        egress  = true
        ingress = false
      }
      egress = [
        # kube-dns (required for FQDN policies)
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
            rules = {
              dns = [{ matchPattern = "*" }]
            }
          }]
        },
        # the store and the OIDC issuer
        {
          toFQDNs = [
            { matchName = trimprefix(local.seshi_s3_endpoint, "https://") },
            { matchName = "auth.shdr.ch" },
          ]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        # local node OTel collector (opt-in hosted server traces)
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

# The chart's bootstrap Job (post-install only) writes the initial admin token to a
# Secret through the API server.
resource "kubernetes_manifest" "seshi_bootstrap_egress" {

  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seshi-bootstrap-egress"
      namespace = local.seshi_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = { "app.kubernetes.io/component" = "bootstrap" }
      }
      egress = [{ toEntities = ["kube-apiserver"] }]
    }
  }
}

# --- Seshi MCP stdio-to-HTTP bridge (for Meridian) ---------------------------
# `seshi mcp` speaks stdio only. An initContainer copies the pinned fork binary
# out of `so/seshi` into an emptyDir and `mcp-proxy` serves it over Streamable
# HTTP (`/mcp`) with zero internet egress. Uses the read-only `svc:meridian`
# token (scopes `sessions:read` + `search`) from OpenBao `kv/seshi/mcp`.

data "vault_kv_secret_v2" "seshi_mcp" {
  mount = "kv"
  name  = "seshi/mcp"
}

resource "kubernetes_secret_v1" "seshi_mcp" {

  metadata {
    name      = "seshi-mcp"
    namespace = local.seshi_namespace
  }

  type = "Opaque"
  data = {
    SESHI_TOKEN = data.vault_kv_secret_v2.seshi_mcp.data["token"]
  }
}

resource "kubernetes_deployment_v1" "seshi_mcp" {
  depends_on = [
    helm_release.seshi,
    kubernetes_secret_v1.seshi_mcp,
  ]

  metadata {
    name      = "seshi-mcp"
    namespace = local.seshi_namespace
    labels    = { app = "seshi-mcp" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "seshi-mcp" }
    }

    template {
      metadata {
        labels = { app = "seshi-mcp" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.seshi_mcp.data)))
        }
      }

      spec {
        # CRITICAL: seshi strictly rejects unknown SESHI_* env vars injected by
        # Kubernetes service links (e.g. SESHI_SERVICE_HOST / SESHI_PORT_*).
        enable_service_links            = false
        automount_service_account_token = false

        # The fork binary copied from so/seshi is amd64-only.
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

        init_container {
          name    = "copy-seshi"
          image   = "${local.seshi_image_repository}:${local.seshi_image_tag}@${local.seshi_image_digest}"
          command = ["sh", "-c", "cp /opt/seshi/seshi /shared/seshi && chmod 0755 /shared/seshi"]

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "seshi-bin"
            mount_path = "/shared"
          }
        }

        container {
          name  = "mcp-proxy"
          image = local.seshi_mcp_image
          args = [
            "--host", "0.0.0.0",
            "--port", tostring(local.seshi_mcp_port),
            "--pass-environment",
            "--allowed-host", "seshi-mcp.${local.seshi_namespace}.svc.cluster.local:${local.seshi_mcp_port}",
            "--allowed-host", "seshi-mcp.${local.seshi_namespace}.svc.cluster.local",
            "--allowed-host", "seshi-mcp:${local.seshi_mcp_port}",
            "--allowed-host", "seshi-mcp",
            "--",
            "/shared/seshi", "mcp",
            "--server", "http://seshi.${local.seshi_namespace}.svc.cluster.local:7200",
            "--tools", "list_sessions,read_session,search",
          ]

          port {
            container_port = local.seshi_mcp_port
            name           = "http"
          }

          env {
            name = "SESHI_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.seshi_mcp.metadata[0].name
                key  = "SESHI_TOKEN"
              }
            }
          }

          env {
            name  = "HOME"
            value = "/tmp"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "seshi-bin"
            mount_path = "/shared"
            read_only  = true
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/status"
              port = local.seshi_mcp_port
              http_header {
                name  = "Host"
                value = "localhost:${local.seshi_mcp_port}"
              }
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            timeout_seconds       = 5
          }

          liveness_probe {
            http_get {
              path = "/status"
              port = local.seshi_mcp_port
              http_header {
                name  = "Host"
                value = "localhost:${local.seshi_mcp_port}"
              }
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            timeout_seconds       = 5
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }

        volume {
          name = "seshi-bin"
          empty_dir {}
        }

        volume {
          name = "tmp"
          empty_dir {}
        }
      }
    }
  }

  # Kyverno sets priorityClassName from the namespace tier.
  lifecycle {
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "seshi_mcp" {

  metadata {
    name      = "seshi-mcp"
    namespace = local.seshi_namespace
    labels    = { app = "seshi-mcp" }
  }

  spec {
    selector = { app = "seshi-mcp" }

    port {
      name        = "http"
      port        = local.seshi_mcp_port
      target_port = local.seshi_mcp_port
    }
  }
}

resource "kubernetes_manifest" "seshi_mcp_network" {

  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seshi-mcp-network"
      namespace = local.seshi_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = { app = "seshi-mcp" }
      }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"      = "meridian"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.seshi_mcp_port), protocol = "TCP" }]
          }]
        }
      ]
      egress = [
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
            rules = {
              dns = [{ matchPattern = "*" }]
            }
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.seshi_namespace
              "app.kubernetes.io/name"      = "seshi"
            }
          }]
          toPorts = [{
            ports = [{ port = "7200", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}
