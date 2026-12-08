# =============================================================================
# Metatron — Unified Post-Quantum Security, CBOM, NDR & Patching Control Plane
# =============================================================================
# Mirrors tofu/home/kubernetes/{inquest,meridian}.tf:
#   - `so/metatron` owns its container image (`registry.gitlab.home.shdr.ch/so/metatron`,
#     pinned by digest from CI) AND its OCI Helm chart
#     (`oci://registry.gitlab.home.shdr.ch/so/metatron/charts/metatron`), which
#     templates the core Deployment/Service/ConfigMap, C1 read-only RBAC,
#     CiliumNetworkPolicy, self-hosted Interactsh OAST, Recording Proxy, and
#     continuous verification probes.
#   - `aether` owns every cluster boundary object: namespace contracts, registry
#     pull secrets, CNPG `metatron` DB on `daimyo-pg`, SeaweedFS
#     `metatron-artifacts` bucket, mounted runtime secrets, HTTPRoutes
#     (`metatron.home.shdr.ch`, `oast.home.shdr.ch`), and `helm_release.metatron`.
#   - After first apply, push SeaweedFS identities with:
#       task seaweedfs:s3-identities:deploy

locals {
  # Pinned to so/metatron main CI chart:publish commit (OCI chart 0.1.0-g<sha>):
  metatron_release = "0dec19549e0f2355083c4c06ae94b635b0de0011"
  # Pinned to verified green so/metatron main job #75554 (commit e1f03b1).
  metatron_image_repo   = "${local.gitlab_registry_host}/so/metatron"
  metatron_image_digest = "sha256:af7f077e93efe325ba478bffd9d0daf50bee0e1ac70c752610dd1d931f0f202b"
  metatron_ns           = module.namespace["metatron"].name
  metatron_probes_ns    = module.namespace["metatron-probes"].name
  metatron_host         = "metatron.home.shdr.ch"
  metatron_port         = 8080
  metatron_db_host      = "daimyo-pg-rw.daimyo-system.svc.cluster.local"
  metatron_s3_endpoint  = "https://s3.seaweed.home.shdr.ch"
  metatron_s3_region    = "us-east-1"
  metatron_s3_bucket    = "metatron-artifacts"

  metatron_labels = {
    "app.kubernetes.io/name"       = "metatron"
    "app.kubernetes.io/part-of"    = "metatron"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

# --- Generated credentials ----------------------------------------------------

resource "random_id" "metatron_scan_mac_key" {
  byte_length = 32
}

resource "random_password" "metatron_db_password" {
  length  = 32
  special = false
}

resource "random_password" "metatron_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "metatron_s3_secret_key" {
  length  = 40
  special = false
}

resource "random_password" "metatron_session_secret" {
  length  = 64
  special = false
}

# Random ntfy topic acts as the bearer secret for https://ntfy.home.shdr.ch (matches orion.tf).
resource "random_password" "metatron_core_ntfy_topic" {
  length  = 32
  special = false
}

# Seed non-K8s operator retrieval path in OpenBao (matches pharos.tf).
resource "vault_kv_secret_v2" "metatron_runtime" {
  mount = "kv"
  name  = "metatron/runtime"
  data_json = jsonencode({
    url            = "https://${local.metatron_host}"
    s3_endpoint    = local.metatron_s3_endpoint
    s3_bucket      = local.metatron_s3_bucket
    s3_access_key  = random_password.metatron_s3_access_key.result
    s3_secret_key  = random_password.metatron_s3_secret_key.result
    oidc_client_id = "metatron"
    ntfy_url       = "https://ntfy.home.shdr.ch"
    ntfy_topic     = random_password.metatron_core_ntfy_topic.result
  })
}

# --- SeaweedFS S3 bucket (PoC traces, proxy receipts, CBOM exports) -----------

resource "terraform_data" "metatron_bucket" {
  triggers_replace = [local.metatron_s3_bucket]

  provisioner "local-exec" {
    command = <<-EOT
      aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
        aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = var.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = var.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = local.metatron_s3_region
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.metatron_s3_endpoint
      S3_BUCKET                 = local.metatron_s3_bucket
    }
  }
}

# --- GitLab Registry pull credential ------------------------------------------

resource "kubernetes_secret_v1" "metatron_registry" {
  depends_on = [module.namespace["metatron"]]

  metadata {
    name      = "metatron-registry"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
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

# --- CNPG `metatron` database on existing `daimyo-pg` cluster (D5) ------------

resource "kubernetes_secret_v1" "metatron_db_credentials" {
  depends_on = [module.namespace["daimyo-system"]]

  metadata {
    name      = "metatron-db-credentials"
    namespace = local.daimyo_ns
    labels    = local.metatron_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = "metatron"
    password = random_password.metatron_db_password.result
  }
}

resource "kubectl_manifest" "metatron_db" {
  depends_on = [kubernetes_secret_v1.metatron_db_credentials]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "metatron-db"
      namespace = local.daimyo_ns
    }
    spec = {
      name    = "metatron"
      owner   = "metatron"
      cluster = { name = "daimyo-pg" }
    }
  })
}

# --- Runtime mounted secret files ---------------------------------------------

resource "kubernetes_secret_v1" "metatron_secrets" {
  depends_on = [module.namespace["metatron"]]

  metadata {
    name      = "metatron-secrets"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }

  type = "Opaque"

  data = {
    "postgres_url"        = "postgres://metatron:${random_password.metatron_db_password.result}@${local.metatron_db_host}:5432/metatron?sslmode=disable"
    "clickhouse_password" = var.metatron_clickhouse_password
    "scan_mac_key"        = random_id.metatron_scan_mac_key.hex
    "oidc_client_secret"  = var.metatron_oauth_client_secret
    "s3_access_key"       = random_password.metatron_s3_access_key.result
    "s3_secret_key"       = random_password.metatron_s3_secret_key.result
    "session_secret"      = random_password.metatron_session_secret.result
  }
}

# --- OCI Helm Release (`so/metatron` charts/metatron) -------------------------

resource "helm_release" "metatron" {
  depends_on = [
    module.namespace["metatron"],
    module.namespace["metatron-probes"],
    helm_release.cilium,
    helm_release.kyverno,
    kubernetes_secret_v1.metatron_secrets,
    kubernetes_secret_v1.metatron_registry,
    kubernetes_secret_v1.metatron_interactsh_auth,
    kubernetes_secret_v1.metatron_assumed_breach_registry,
    kubectl_manifest.metatron_tailscale_guest_probe_secret,
    kubectl_manifest.metatron_db,
    kubectl_manifest.kyverno_kata_cve_2026_50540_guard,
    terraform_data.metatron_bucket,
  ]

  name                = "metatron"
  namespace           = local.metatron_ns
  repository          = "oci://${local.gitlab_registry_host}/so/metatron/charts"
  chart               = "metatron"
  version             = "0.1.0-g${local.metatron_release}"
  repository_username = var.secrets["gitlab.registry_pull_user"]
  repository_password = var.secrets["gitlab.registry_pull_token"]
  create_namespace    = false
  atomic              = true
  wait                = true
  timeout             = 300

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.metatron_release))
      error_message = "metatron_release must be the full commit sha so/metatron CI published an OCI chart for."
    }
  }

  values = [yamlencode({
    replicaCount = 1
    image = {
      repository = local.metatron_image_repo
      tag        = local.metatron_image_digest
      pullPolicy = "IfNotPresent"
    }
    imagePullSecrets = [
      { name = kubernetes_secret_v1.metatron_registry.metadata[0].name }
    ]
    serviceAccount = {
      create                       = true
      name                         = "metatron"
      automountServiceAccountToken = true
    }
    rbac = {
      create = true
    }
    podAnnotations = {
      "aether.shdr.ch/secrets-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.metatron_secrets.data)))
    }
    service = {
      type = "ClusterIP"
      port = local.metatron_port
    }
    listen           = "0.0.0.0:${local.metatron_port}"
    demoFallback     = false
    publicBaseUrl    = "https://${local.metatron_host}"
    secretVolumeName = kubernetes_secret_v1.metatron_secrets.metadata[0].name
    config = {
      postgres = {
        enabled        = true
        urlFile        = "/var/run/secrets/metatron/postgres_url"
        maxConnections = 10
      }
      clickhouse = {
        enabled      = true
        url          = "https://clickhouse.home.shdr.ch"
        database     = "metatron"
        username     = "metatron"
        passwordFile = "/var/run/secrets/metatron/clickhouse_password"
      }
      pqcAuth = {
        macKeyFile      = "/var/run/secrets/metatron/scan_mac_key"
        maxTokenTtlSecs = 600
      }
      ntfy = {
        enabled   = true
        baseUrl   = "https://ntfy.home.shdr.ch"
        topic     = nonsensitive(random_password.metatron_core_ntfy_topic.result)
        tokenFile = ""
      }
      cicada = {
        enabled          = true
        baseUrl          = "http://cicada.cicada.svc.cluster.local:8080"
        tokenUrl         = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
        clientId         = "metatron"
        clientSecretFile = "/var/run/secrets/metatron/oidc_client_secret"
        defaultHomeRepo  = "so/aether/aether"
      }
      otel = {
        enabled         = true
        endpoint        = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/traces"
        bearerTokenFile = ""
        tlsEnabled      = false
      }
    }
    resources = {
      requests = { cpu = "100m", memory = "256Mi" }
      limits   = { cpu = "2", memory = "2Gi" }
    }
    networkPolicy = {
      enabled                = true
      meridianNamespace      = local.meridian_namespace
      daimyoNamespace        = local.daimyo_ns
      cicadaNamespace        = local.cicada_ns
      cicadaPort             = local.cicada_port
      observabilityNamespace = "observability"
      allowedTaskNamespaces  = [for org in local.daimyo_cicada_orgs : "${org}-tasks"]
      interactshNamespace    = local.metatron_probes_ns
    }
    interactsh = {
      enabled        = true
      namespace      = local.metatron_probes_ns
      domain         = local.metatron_oast_host
      existingSecret = kubernetes_secret_v1.metatron_interactsh_auth.metadata[0].name
      networkPolicy  = { enabled = true }
    }
    recordingProxy = {
      enabled   = false
      namespace = local.metatron_probes_ns
    }
    probes = {
      namespace   = local.metatron_probes_ns
      otlpLogsUrl = local.metatron_otlp_logs_url
      kyvernoRegression = {
        enabled = true
      }
      assumedBreach = {
        enabled = local.metatron_enable_active_probes
      }
      tailscaleGuest = {
        enabled = local.metatron_enable_active_probes
      }
    }
  })]
}

# --- HTTPRoute (https://metatron.home.shdr.ch) --------------------------------

# Allow Metatron's HTTPRoute in namespace `metatron` to route frontend traffic
# to Pop's `pop-origin` Service in namespace `pop` (same-origin UI at
# https://metatron.home.shdr.ch/ backed by https://metatron.pop.home.shdr.ch/).
resource "kubernetes_manifest" "metatron_pop_reference_grant" {
  depends_on = [module.namespace["pop"], module.namespace["metatron"]]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1beta1"
    kind       = "ReferenceGrant"
    metadata = {
      name      = "metatron-to-pop-origin"
      namespace = local.pop_namespace
      labels    = local.metatron_labels
    }
    spec = {
      from = [{
        group     = "gateway.networking.k8s.io"
        kind      = "HTTPRoute"
        namespace = local.metatron_ns
      }]
      to = [{
        group = ""
        kind  = "Service"
        name  = "pop-origin"
      }]
    }
  }
}

resource "kubernetes_manifest" "metatron_route" {
  depends_on = [
    kubernetes_manifest.main_gateway,
    helm_release.metatron,
    kubernetes_manifest.metatron_pop_reference_grant,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "metatron"
      namespace = local.metatron_ns
      labels    = local.metatron_labels
    }
    spec = {
      parentRefs = [{
        name        = "main-gateway"
        namespace   = "default"
        sectionName = "http"
      }]
      hostnames = [local.metatron_host]
      rules = [
        {
          # Backend Rust API, MCP endpoint, health & metrics stay on the Metatron pod.
          matches = [
            { path = { type = "PathPrefix", value = "/api" } },
            { path = { type = "Exact", value = "/healthz" } },
            { path = { type = "PathPrefix", value = "/mcp" } },
            { path = { type = "Exact", value = "/metrics" } },
            { path = { type = "Exact", value = "/ui/config.json" } },
          ]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          }]
          backendRefs = [{
            name = "metatron"
            port = local.metatron_port
          }]
        },
        {
          # Static SPA frontend served from Pop (https://metatron.pop.home.shdr.ch/)
          # for instant UI deploys with zero Rust/container rebuilds.
          matches = [{ path = { type = "PathPrefix", value = "/" } }]
          filters = [
            {
              type       = "URLRewrite"
              urlRewrite = { hostname = "metatron.pop.home.shdr.ch" }
            },
            {
              type = "RequestHeaderModifier"
              requestHeaderModifier = {
                set = [{ name = "X-Forwarded-Proto", value = "https" }]
              }
            },
          ]
          backendRefs = [{
            name      = "pop-origin"
            namespace = local.pop_namespace
            port      = 8080
          }]
        },
      ]
    }
  }
}
