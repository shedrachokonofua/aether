# =============================================================================
# Sourcegull — self-hosted code search (github.com/sourcegull/sourcegull)
# =============================================================================
# Upstream image + Helm chart, both published to ghcr.io/sourcegull (amd64
# only — pin nodeSelector on every component). Aether owns the namespace,
# CNPG cluster, encryption keys, OIDC wiring and the GitLab code host
# connection; the chart owns the workloads.
#
# GitLab: a read-only group access token (`sourcegull-reader`, read_api,
# Reporter on group `so`, expires 2027-11-15) was minted via the GitLab API
# and stored directly in OpenBao:
#   bao kv put kv/sourcegull/gitlab token=<new token>
# Rotate before expiry the same way (Site admin → Code host connections also
# emails codeHosts.tokenExpiryAlerts before it lapses).
#
# Repository permissions: both GitLab connections enable `authorization` with
# `identityProvider.type = "username"`, paired with repo-centric sync only
# (`permissions.syncOldestUsers = 0`). Each connection uses its existing
# least-privilege read-only Reporter group token to list project members via
# `GET /projects/:id/members/all` (no GitLab admin/`sudo` token). Public repos
# remain readable by all authenticated Sourcegull users; private and internal
# repos fail closed to GitLab members (Reporter+) whose username matches a
# Sourcegull user (`litellm-mcp` on `so` + `seven30`; `seven30-meridian-mcp`
# on `seven30` only). Site admins (`shdrch`) retain full visibility.

locals {
  sourcegull_namespace     = local.namespaces["sourcegull"]
  sourcegull_host          = "sourcegull.home.shdr.ch"
  sourcegull_chart_version = "0.2.21" # Sourcegull 0.16.0
  sourcegull_cnpg          = "sourcegull-cnpg"
  sourcegull_database      = "sourcegull"
  sourcegull_db_user       = "sourcegull"
  sourcegull_db_service    = "${local.sourcegull_cnpg}-rw.${local.sourcegull_namespace}.svc.cluster.local"
  sourcegull_arch_amd64    = { "kubernetes.io/arch" = "amd64" }
  sourcegull_labels        = { app = "sourcegull" }
  # Bootstrapped the litellm-mcp service account (one-time, 2026-11-15);
  # builtin signup stays closed. Flip to true again only to mint another
  # service account.
  sourcegull_bootstrap_signup = false
}

resource "random_password" "sourcegull_database_password" {
  length  = 32
  special = false
}

resource "random_bytes" "sourcegull_encryption_key" {
  length = 32
}

# GitLab reader tokens (bao kv put kv/sourcegull/<key> token=... — see header).
# `so` and `seven30` are separate GitLab groups/tenants (config/tenants.yml);
# a group access token only reads its own group's private repos, so each
# gets its own connection and token rather than widening one projectQuery.
data "vault_kv_secret_v2" "sourcegull_gitlab" {
  mount = "kv"
  name  = "sourcegull/gitlab"
}

data "vault_kv_secret_v2" "sourcegull_seven30_gitlab" {
  mount = "kv"
  name  = "sourcegull/seven30-gitlab"
}

resource "kubernetes_secret_v1" "sourcegull_cnpg_app" {

  metadata {
    name      = "sourcegull-cnpg-app"
    namespace = local.sourcegull_namespace
    labels    = local.sourcegull_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.sourcegull_db_user
    password = random_password.sourcegull_database_password.result
  }
}

# Consumed by the chart via the top-level `existingSecret` (postgresql.mode=external
# reads `database-url`; encryptionKeys.source=file reads `encryption-keys`).
resource "kubernetes_secret_v1" "sourcegull_secrets" {

  metadata {
    name      = "sourcegull-secrets"
    namespace = local.sourcegull_namespace
    labels    = local.sourcegull_labels
  }

  type = "Opaque"
  data = {
    "database-url"    = "postgres://${local.sourcegull_db_user}:${random_password.sourcegull_database_password.result}@${local.sourcegull_db_service}:5432/${local.sourcegull_database}?sslmode=disable"
    "encryption-keys" = "k1:${random_bytes.sourcegull_encryption_key.base64}"
  }
}

resource "kubernetes_secret_v1" "sourcegull_gitlab" {

  metadata {
    name      = "sourcegull-gitlab"
    namespace = local.sourcegull_namespace
    labels    = local.sourcegull_labels
  }

  type = "Opaque"
  data = {
    token = data.vault_kv_secret_v2.sourcegull_gitlab.data["token"]
  }
}

resource "kubernetes_secret_v1" "sourcegull_seven30_gitlab" {

  metadata {
    name      = "sourcegull-seven30-gitlab"
    namespace = local.sourcegull_namespace
    labels    = local.sourcegull_labels
  }

  type = "Opaque"
  data = {
    token = data.vault_kv_secret_v2.sourcegull_seven30_gitlab.data["token"]
  }
}

resource "kubernetes_secret_v1" "sourcegull_oidc" {

  metadata {
    name      = "sourcegull-oidc"
    namespace = local.sourcegull_namespace
    labels    = local.sourcegull_labels
  }

  type = "Opaque"
  data = {
    "client-secret" = local.sourcegull_oauth_client_secret
  }
}

# =============================================================================
# Postgres (CNPG)
# =============================================================================

resource "kubectl_manifest" "sourcegull_cnpg_cluster" {
  depends_on = [
    kubernetes_secret_v1.sourcegull_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.sourcegull_cnpg
      namespace = local.sourcegull_namespace
      labels    = merge(local.sourcegull_labels, { "aether.sh/arm-ok" = "true" })
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5"
      # No arch pin: ghcr.io/cloudnative-pg/postgresql:16.14 and the CNPG
      # sidecars publish linux/arm64. Placement is decided by
      # aether-k8s-arch-labeler + Kyverno arm-pool-guardrails.
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { memory = "2Gi" }
      }
      storage = {
        size         = "20Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["sourcegull"]
      bootstrap = {
        initdb = {
          database = local.sourcegull_database
          owner    = local.sourcegull_db_user
          secret   = { name = kubernetes_secret_v1.sourcegull_cnpg_app.metadata[0].name }
        }
      }
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Sourcegull (Helm) — sized for the "small" preset (<1,000 repos; the `so`
# group has ~50): one repo node, builtin PVC-backed blob store, external CNPG.
# =============================================================================

resource "helm_release" "sourcegull" {
  depends_on = [
    kubectl_manifest.sourcegull_cnpg_cluster,
    kubernetes_secret_v1.sourcegull_secrets,
    kubernetes_secret_v1.sourcegull_gitlab,
    kubernetes_secret_v1.sourcegull_seven30_gitlab,
    kubernetes_secret_v1.sourcegull_oidc,
  ]

  name        = "sourcegull"
  repository  = "oci://ghcr.io/sourcegull/charts"
  chart       = "sourcegull"
  namespace   = local.sourcegull_namespace
  version     = local.sourcegull_chart_version
  wait        = true
  atomic      = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    fullnameOverride = "sourcegull"
    externalURL      = "https://${local.sourcegull_host}"
    existingSecret   = kubernetes_secret_v1.sourcegull_secrets.metadata[0].name

    global = {
      defaultStorageClass = local.cnpg_storage_class
    }

    extraEnvVars = [
      {
        name = "GITLAB_TOKEN"
        valueFrom = {
          secretKeyRef = {
            name = kubernetes_secret_v1.sourcegull_gitlab.metadata[0].name
            key  = "token"
          }
        }
      },
      {
        name = "GITLAB_SEVEN30_TOKEN"
        valueFrom = {
          secretKeyRef = {
            name = kubernetes_secret_v1.sourcegull_seven30_gitlab.metadata[0].name
            key  = "token"
          }
        }
      },
      {
        name = "OIDC_CLIENT_SECRET"
        valueFrom = {
          secretKeyRef = {
            name = kubernetes_secret_v1.sourcegull_oidc.metadata[0].name
            key  = "client-secret"
          }
        }
      },
    ]

    config = {
      siteConfig = {
        "auth.providers" = [
          {
            type         = "openidconnect"
            issuer       = local.oidc_issuer_url
            clientID     = "sourcegull"
            clientSecret = "$${env:OIDC_CLIENT_SECRET}"
            displayName  = "Aether SSO"
            allowSignup  = true
          },
          {
            # Non-admin builtin service accounts (`litellm-mcp`,
            # `seven30-meridian-mcp`) hold MCP access tokens and receive
            # private/internal repo grants via repo-centric GitLab sync.
            # Keep signup closed; create service accounts via admin API.
            type        = "builtin"
            allowSignup = local.sourcegull_bootstrap_signup
          },
        ]
        # Repo-centric permissions sync only: avoids needing a GitLab admin
        # (`sudo`) token while keeping private/internal repo membership
        # converged within 5 minutes (new private repos sync immediately).
        "permissions.syncOldestUsers"         = 0
        "permissions.syncReposBackoffSeconds" = 300
      }
      resources = {
        siteAdmins = [local.secrets["gitlab.root_email"]]
        connections = [
          {
            key         = "gitlab-home"
            kind        = "gitlab"
            displayName = "GitLab"
            config = {
              url          = "https://gitlab.home.shdr.ch"
              token        = "$${env:GITLAB_TOKEN}"
              projectQuery = ["groups/so/projects?include_subgroups=true&with_shared=false"]
              authorization = {
                identityProvider = {
                  type = "username"
                }
              }
            }
          },
          {
            key         = "gitlab-seven30"
            kind        = "gitlab"
            displayName = "GitLab (seven30)"
            config = {
              url          = "https://gitlab.home.shdr.ch"
              token        = "$${env:GITLAB_SEVEN30_TOKEN}"
              projectQuery = ["groups/seven30/projects?include_subgroups=true&with_shared=false"]
              authorization = {
                identityProvider = {
                  type = "username"
                }
              }
            }
          },
        ]
      }
    }

    postgresql = {
      mode = "external"
    }

    web = {
      nodeSelector = local.sourcegull_arch_amd64
      # Two pods let a node drain evict one while the other stays available,
      # because the chart's disruption budget is minAvailable 1.
      autoscaling = { hpa = { enabled = true, minReplicas = 2, maxReplicas = 3 } }
      resources = {
        requests = { cpu = "500m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
    }

    worker = {
      nodeSelector = local.sourcegull_arch_amd64
      replicaCount = 1
      resources = {
        requests = { cpu = "250m", memory = "256Mi" }
        limits   = { memory = "1Gi" }
      }
    }

    repo = {
      nodeSelector = local.sourcegull_arch_amd64
      replicaCount = 1
      persistence  = { size = "50Gi" }
      # 2026-11-24: peak working set 718Mi in the first 10 days, indexing both
      # GitLab groups (~50 repos); the chart's "small" preset reserved 3Gi.
      resources = {
        requests = { cpu = "1", memory = "1Gi" }
        limits   = { memory = "4Gi" }
      }
    }

    blobstore = {
      nodeSelector = local.sourcegull_arch_amd64
      persistence  = { size = "20Gi" }
    }

    migrate = {
      nodeSelector = local.sourcegull_arch_amd64
    }
  })]
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "sourcegull_route" {
  depends_on = [helm_release.sourcegull]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "sourcegull"
      namespace = local.sourcegull_namespace
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.sourcegull_host]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/"
          }
        }]
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [
              { name = "X-Forwarded-Proto", value = "https" }
            ]
          }
        }]
        backendRefs = [{
          kind = "Service"
          name = "sourcegull-web"
          port = 7080
        }]
      }]
    }
  }
}
