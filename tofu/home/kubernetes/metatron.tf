# =============================================================================
# Metatron — Unified Post-Quantum Security, CBOM, NDR & Patching Control Plane
# =============================================================================
# Mirrors tofu/home/kubernetes/daimyo.tf:
#   - `so/metatron` owns its container image (`registry.gitlab.home.shdr.ch/so/metatron`,
#     pinned by digest from CI) AND its Helm chart (`../metatron/deploy/helm/metatron`).
#   - `aether` owns every cluster boundary object: namespace contract, registry pull
#     secret, CNPG `metatron` DB on `daimyo-pg`, SeaweedFS `metatron-artifacts` bucket,
#     Keycloak OIDC clients, mounted secret files, `C1` read-only ClusterRole (ZERO Secret
#     reads), CiliumNetworkPolicy, HTTPRoute (`metatron.home.shdr.ch`), and `helm_release.metatron`.
#   - After first apply, push SeaweedFS identities with:
#       task seaweedfs:s3-identities:deploy

locals {
  # Resolves sibling ~/projects/metatron/deploy/helm/metatron from both the main
  # aether checkout (4 levels up) and any aether-wt/<branch> worktree (5 levels up).
  metatron_chart_path = (
    fileexists("${path.module}/../../../../metatron/deploy/helm/metatron/Chart.yaml")
    ? "${path.module}/../../../../metatron/deploy/helm/metatron"
    : "${path.module}/../../../../../metatron/deploy/helm/metatron"
  )
  # Pinned to verified green so/metatron main job #75354 (commit d7b338a).
  metatron_image_repo    = "registry.gitlab.home.shdr.ch/so/metatron"
  metatron_image_digest  = "sha256:6dcb063f56aaafe9a30a49245c175d7b99efe5bd899cd748c96021dd8482a7a7"
  metatron_ns            = module.namespace["metatron"].name
  metatron_host          = "metatron.home.shdr.ch"
  metatron_port          = 8080
  metatron_db_host       = "daimyo-pg-rw.daimyo-system.svc.cluster.local"
  metatron_registry_host = "registry.gitlab.home.shdr.ch"
  metatron_s3_endpoint   = "https://s3.seaweed.home.shdr.ch"
  metatron_s3_region     = "us-east-1"
  metatron_s3_bucket     = "metatron-artifacts"

  metatron_labels = {
    "app.kubernetes.io/name"       = "metatron"
    "app.kubernetes.io/part-of"    = "metatron"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

resource "terraform_data" "metatron_chart_present" {
  lifecycle {
    precondition {
      condition     = fileexists("${local.metatron_chart_path}/Chart.yaml")
      error_message = "Missing sibling metatron Helm chart at ${local.metatron_chart_path}/Chart.yaml (clone so/metatron beside aether)."
    }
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
        (local.metatron_registry_host) = {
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

# Same bootstrap pattern as cicada-db (daimyo-pg's chart owns managed.roles):
# Create/rotate the `metatron` Postgres login once on the primary over the local
# socket from Secret daimyo-system/metatron-db-credentials:
#   P=$(kubectl get pods -n daimyo-system -l cnpg.io/cluster=daimyo-pg,cnpg.io/instanceRole=primary -o name)
#   PW=$(kubectl get secret -n daimyo-system metatron-db-credentials -o jsonpath='{.data.password}' | base64 -d)
#   kubectl exec -i -n daimyo-system "$P" -c postgres -- psql -U postgres -v ON_ERROR_STOP=1 -v pw="$PW" <<'SQL'
#   SELECT format('CREATE ROLE metatron LOGIN PASSWORD %L', :'pw') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'metatron') \gexec
#   SELECT format('ALTER ROLE metatron LOGIN PASSWORD %L', :'pw') \gexec
#   SQL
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

# --- Runtime config & mounted secret files ------------------------------------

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
    "oidc_client_secret" = var.metatron_oauth_client_secret
    "s3_access_key"      = random_password.metatron_s3_access_key.result
    "s3_secret_key"      = random_password.metatron_s3_secret_key.result
    "session_secret"     = random_password.metatron_session_secret.result
  }
}

# --- Read-only workload-label Kubernetes RBAC — ZERO Secret reads (C1) --------

resource "kubernetes_cluster_role_v1" "metatron_readonly" {
  metadata {
    name   = "metatron-readonly"
    labels = local.metatron_labels
    annotations = {
      "aether.shdr.ch/guardrail" = "C1: read-only workload-label & posture observation with ZERO Secret reads"
    }
  }

  # Core objects: explicitly OMITS "secrets" (C1). Chart versions and images
  # are read strictly from workload labels/specs.
  rule {
    api_groups = [""]
    resources  = ["namespaces", "nodes", "pods", "services", "serviceaccounts", "configmaps"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "daemonsets", "statefulsets", "replicasets"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs", "cronjobs"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["networkpolicies", "ingresses"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["gateway.networking.k8s.io"]
    resources  = ["gateways", "httproutes"]
    verbs      = ["get", "list", "watch"]
  }

  # Read-only RBAC metadata for bloodhound-kube OpenGraph ingestion.
  rule {
    api_groups = ["rbac.authorization.k8s.io"]
    resources  = ["roles", "rolebindings", "clusterroles", "clusterrolebindings"]
    verbs      = ["get", "list", "watch"]
  }

  # Read-only Cilium policies for CiliumHound & Estate Flight Simulator.
  rule {
    api_groups = ["cilium.io"]
    resources  = ["ciliumnetworkpolicies", "ciliumclusterwidenetworkpolicies", "tracingpolicies"]
    verbs      = ["get", "list", "watch"]
  }

  # Read-only Trivy Operator, Kubescape OpenVEX, and Kyverno posture objects.
  rule {
    api_groups = ["aquasecurity.github.io"]
    resources  = ["vulnerabilityreports", "configauditreports", "sbomreports"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["spdx.softwarecomposition.kubescape.io"]
    resources  = ["applicationprofiles", "openvexes", "sbomsyft", "vulnerabilitymanifests"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["kyverno.io"]
    resources  = ["clusterpolicies", "policies"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["policies.kyverno.io"]
    resources  = ["validatingpolicies"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "metatron_readonly" {
  depends_on = [
    helm_release.metatron,
    kubernetes_cluster_role_v1.metatron_readonly,
  ]

  metadata {
    name   = "metatron-readonly"
    labels = local.metatron_labels
  }

  subject {
    kind      = "ServiceAccount"
    name      = "metatron"
    namespace = local.metatron_ns
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.metatron_readonly.metadata[0].name
  }
}

# --- Helm Release (sibling chart ../metatron/deploy/helm/metatron) ------------

resource "helm_release" "metatron" {
  depends_on = [
    terraform_data.metatron_chart_present,
    module.namespace["metatron"],
    kubernetes_secret_v1.metatron_secrets,
    kubernetes_secret_v1.metatron_registry,
    kubectl_manifest.metatron_db,
    terraform_data.metatron_bucket,
    kubernetes_cluster_role_v1.metatron_readonly,
  ]

  name             = "metatron"
  namespace        = local.metatron_ns
  chart            = local.metatron_chart_path
  create_namespace = false
  atomic           = false
  wait             = false
  timeout          = 300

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
  })]
}

# --- HTTPRoute (https://metatron.home.shdr.ch) --------------------------------

# Allow Metatron's HTTPRoute in namespace `metatron` to route frontend traffic
# to Pop's `pop-origin` Service in namespace `pop` (Option A: same-origin UI
# at https://metatron.home.shdr.ch/ backed by https://metatron.pop.home.shdr.ch/).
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

# --- CiliumNetworkPolicy (least-privilege ingress & explicit egress allowlist)

resource "kubernetes_manifest" "metatron_network_policy" {
  depends_on = [helm_release.cilium, helm_release.metatron]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "metatron-policy"
      namespace = local.metatron_ns
      labels    = local.metatron_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = { "app.kubernetes.io/name" = "metatron" }
      }
      ingress = [
        {
          # Cilium Gateway API for https://metatron.home.shdr.ch
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }] }]
        },
        {
          # Meridian MCP gateway proxying Metatron's 20-tool /mcp endpoint
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"      = "meridian"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }] }]
        },
        {
          # Daimyo task namespaces reaching Metatron's narrow MCP endpoint
          fromEndpoints = [for org in local.daimyo_cicada_orgs : {
            matchLabels = { "io.kubernetes.pod.namespace" = "${org}-tasks" }
          }]
          toPorts = [{ ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }] }]
        },
        {
          # Cluster OTel collector scraping /metrics
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }] }]
        },
      ]
      egress = [
        {
          # Cluster DNS
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        {
          # Read-only Kubernetes API access (workload labels / posture CRDs only, C1)
          toEntities = ["kube-apiserver"]
          toPorts    = [{ ports = [{ port = "6443", protocol = "TCP" }] }]
        },
        {
          # Shared CNPG Postgres (`daimyo-pg`) & Daimyo Control Plane API
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{
            ports = [
              { port = "5432", protocol = "TCP" },
              { port = "80", protocol = "TCP" },
              { port = "8080", protocol = "TCP" },
            ]
          }]
        },
        {
          # Cicada automated MR remediation loop
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.cicada_ns
              "app.kubernetes.io/name"      = "cicada"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Cluster OTel collector traces/metrics
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        {
          # ClickHouse on monitoring-stack (10.0.2.3:8123)
          toCIDR  = ["10.0.2.3/32"]
          toPorts = [{ ports = [{ port = "8123", protocol = "TCP" }] }]
        },
        {
          # Home gateway Caddy (auth.shdr.ch, gitlab.home.shdr.ch, s3.seaweed.home.shdr.ch)
          toCIDR  = ["10.0.2.2/32"]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        {
          # SeaweedFS S3 direct (10.0.2.11:8333)
          toCIDR  = ["10.0.2.11/32"]
          toPorts = [{ ports = [{ port = "8333", protocol = "TCP" }] }]
        },
        {
          # ntfy lock-screen notifications & 3s HITL approvals (10.0.2.6:8082)
          toCIDR  = ["10.0.2.6/32"]
          toPorts = [{ ports = [{ port = "8082", protocol = "TCP" }] }]
        },
        {
          # Self-hosted Interactsh OAST probe readiness check in metatron-probes
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "metatron-probes"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
