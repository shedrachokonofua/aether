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
  seshi_namespace     = module.namespace["seshi"].name
  seshi_host          = "seshi.home.shdr.ch"
  seshi_s3_endpoint   = "https://s3.seaweed.home.shdr.ch"
  seshi_bucket        = "seshi"
  seshi_chart_version = "0.11.0"
  # The fork's build (so/seshi, mirrored from github.com/shedrachokonofua/seshi, branch aether):
  # upstream 0.58.0 plus omp capture (dosu-ai/seshi#196) and the piped-output fix (#216).
  # amd64 only: aether-k8s-arch-labeler leaves it without arm-ok, so Kyverno keeps it off the
  # ARM pool. Back to ghcr.io/dosu-ai/seshi once a release carries both.
  seshi_image_repository = "registry.gitlab.home.shdr.ch/so/seshi"
  seshi_image_tag        = "42f2a167"
  seshi_image_digest     = "sha256:c99f0042ab483612eeb5189d77cc50632e9e53c652630eb49e3b3baa6c95a70a"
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
  depends_on = [module.namespace["seshi"]]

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
  depends_on = [module.namespace["seshi"]]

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
      AWS_ACCESS_KEY_ID         = var.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = var.secrets["seaweedfs.s3_admin_secret_key"]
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
    kubernetes_storage_class_v1.ceph_rbd,
  ]

  name       = "seshi"
  repository = "oci://ghcr.io/dosu-ai/charts"
  chart      = "seshi"
  version    = local.seshi_chart_version
  namespace  = local.seshi_namespace
  wait       = true
  timeout    = 600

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
      storageClass = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name
      size         = "10Gi"
    }
    extraEnv = [{
      name      = "SESHI_SESSION_KEY"
      valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.seshi_auth.metadata[0].name, key = "session-key" } }
    }]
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
    }
    resources = {
      requests = { cpu = "100m", memory = "256Mi" }
      limits   = { cpu = "2", memory = "2Gi" }
    }
  })]
}

resource "kubernetes_manifest" "seshi_route" {
  depends_on = [kubernetes_manifest.main_gateway, helm_release.seshi]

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
  depends_on = [helm_release.cilium]

  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seshi-egress"
      namespace = local.seshi_namespace
    }
    spec = {
      endpointSelector = {}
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
      ]
    }
  }
}

# The chart's bootstrap Job (post-install only) writes the initial admin token to a
# Secret through the API server.
resource "kubernetes_manifest" "seshi_bootstrap_egress" {
  depends_on = [helm_release.cilium]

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
