# =============================================================================
# Turmeric — self-hosted product analytics & session intelligence (so/turmeric)
# =============================================================================
# Sibling repo ../turmeric (ssh://git@ssh.gitlab.home.shdr.ch:2222/so/turmeric.git,
# mirrored to https://github.com/shedrachokonofua/turmeric). That repo owns the
# binary, browser SDK, embedded UI, Go Caddy module, container image (pinned by
# digest from CI), and Helm chart (deploy/helm/turmeric); aether owns every
# cluster object around it: namespace contract, CNPG cluster, SeaweedFS bucket
# and scoped identity, ClickHouse user, secrets, Helm release (with its 3-node
# NATS JetStream subchart), and HTTPRoute.
#
# Stages (targeted plans, smallest blast radius first):
#   1. namespace contract: module.namespace["turmeric"]
#   2. ClickHouse user + DBs: terraform_data.turmeric_clickhouse_user
#   3. backing stores: turmeric_cnpg_cluster, turmeric_buckets, SeaweedFS S3
#      identity (then `task seaweedfs:s3-identities:deploy`)
#   4. runtime secrets + helm_release.turmeric + HTTPRoute (turmeric.home.shdr.ch)
#   5. bootstrap org/projects + project-readers Secret (`turmeric bootstrap`)
#   6. Caddy edge module build + `turmeric { ... }` blocks for pilot UIs

locals {
  # Pinned so/turmeric main commit SHA whose CI published
  # oci://registry.gitlab.home.shdr.ch/so/turmeric/charts/turmeric:0.1.0-g<sha>.
  turmeric_chart_release = "822e8de673652ca2f5aa45bfd900ec0c5f44b2e2"

  turmeric_namespace = local.namespaces["turmeric"]
  turmeric_host      = "turmeric.home.shdr.ch"
  turmeric_labels = {
    "app.kubernetes.io/name"       = "turmeric"
    "app.kubernetes.io/part-of"    = "turmeric"
    "app.kubernetes.io/managed-by" = "opentofu"
  }

  turmeric_image_repo = "${local.gitlab_registry_host}/so/turmeric/turmeric"

  turmeric_cnpg          = "turmeric-cnpg"
  turmeric_database      = "turmeric"
  turmeric_database_user = "turmeric"

  turmeric_s3_endpoint = "https://s3.seaweed.home.shdr.ch"
  turmeric_s3_bucket   = "turmeric-replay"

  turmeric_clickhouse_url  = "https://clickhouse.home.shdr.ch"
  turmeric_clickhouse_user = "turmeric"

  turmeric_otel_endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"

  turmeric_nats_certs = {
    ingest = local.events_nats_turmeric_ingest_uri
    worker = local.events_nats_turmeric_worker_uri
    api    = local.events_nats_turmeric_api_uri
  }
}

resource "terraform_data" "turmeric_chart_present" {
  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.turmeric_chart_release))
      error_message = "turmeric_chart_release must be a 40-char commit SHA published by so/turmeric chart-publish CI."
    }
  }
}

# --- Generated credentials ----------------------------------------------------

resource "random_password" "turmeric_database_password" {
  length  = 32
  special = false
}

resource "random_password" "turmeric_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "turmeric_s3_secret_key" {
  length  = 40
  special = false
}

resource "random_password" "turmeric_clickhouse_password" {
  length  = 32
  special = false
}

# 32-byte AES-256-GCM key encryption key for per-session replay envelopes (spec §8.2).
resource "random_bytes" "turmeric_replay_kek_v1" {
  length = 32
}

# --- ClickHouse database & writer/admin identity ------------------------------
# ClickHouse runs on monitoring-stack (https://clickhouse.home.shdr.ch) with
# CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1. Provision a dedicated `turmeric` user
# scoped to the `turmeric` and `turmeric_internal` databases plus read-only
# `otel.otel_traces` (for click-to-root-cause joins) and access management so
# `turmeric-chaccess` can create per-project `turmeric_ro_*` reader users.

resource "terraform_data" "turmeric_clickhouse_user" {
  triggers_replace = [
    local.turmeric_clickhouse_user,
    sha256(random_password.turmeric_clickhouse_password.result),
  ]

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      run_ch() {
        curl -fsS --user "aether:$ADMIN_CH_PASS" --data-binary "$1" "${local.turmeric_clickhouse_url}/" >/dev/null
      }
      run_ch "CREATE DATABASE IF NOT EXISTS turmeric"
      run_ch "CREATE DATABASE IF NOT EXISTS turmeric_internal"
      run_ch "CREATE USER IF NOT EXISTS ${local.turmeric_clickhouse_user} IDENTIFIED WITH sha256_hash BY '$PW_HASH' HOST LOCAL, IP '10.0.2.2'"
      run_ch "ALTER USER ${local.turmeric_clickhouse_user} IDENTIFIED WITH sha256_hash BY '$PW_HASH' HOST LOCAL, IP '10.0.2.2'"
      run_ch "GRANT ALL ON turmeric.* TO ${local.turmeric_clickhouse_user} WITH GRANT OPTION"
      run_ch "GRANT ALL ON turmeric_internal.* TO ${local.turmeric_clickhouse_user} WITH GRANT OPTION"
      run_ch "GRANT SELECT ON otel.otel_traces TO ${local.turmeric_clickhouse_user}"
      run_ch "GRANT ACCESS MANAGEMENT ON *.* TO ${local.turmeric_clickhouse_user}"
      run_ch "GRANT SELECT ON system.* TO ${local.turmeric_clickhouse_user}"
      run_ch "GRANT SHOW ON *.* TO ${local.turmeric_clickhouse_user}"
      run_ch "GRANT dictGet ON turmeric.* TO ${local.turmeric_clickhouse_user} WITH GRANT OPTION"
    EOT
    environment = {
      ADMIN_CH_PASS = local.secrets["clickhouse.password"]
      PW_HASH       = sha256(random_password.turmeric_clickhouse_password.result)
    }
  }
}

# --- Secrets ------------------------------------------------------------------

# basic-auth: CNPG bootstrap reads username/password for the database owner.
resource "kubernetes_secret_v1" "turmeric_cnpg_app" {

  metadata {
    name      = "turmeric-cnpg-app"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.turmeric_database_user
    password = random_password.turmeric_database_password.result
  }
}

resource "kubernetes_secret_v1" "turmeric_control" {

  metadata {
    name      = "turmeric-control"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "Opaque"
  data = {
    TURMERIC_DATABASE_URL = "postgres://${local.turmeric_database_user}:${random_password.turmeric_database_password.result}@${local.turmeric_cnpg}-rw.${local.turmeric_namespace}.svc.cluster.local:5432/${local.turmeric_database}"
  }
}

resource "kubernetes_secret_v1" "turmeric_s3" {

  metadata {
    name      = "turmeric-object-storage"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "Opaque"
  data = {
    "access-key-id"     = random_password.turmeric_s3_access_key.result
    "secret-access-key" = random_password.turmeric_s3_secret_key.result
  }
}

resource "kubernetes_secret_v1" "turmeric_secrets" {

  metadata {
    name      = "turmeric-secrets"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "Opaque"
  data = {
    "clickhouse-password" = random_password.turmeric_clickhouse_password.result
    "replay-keks"         = "k1=${replace(replace(trimsuffix(trimsuffix(random_bytes.turmeric_replay_kek_v1.base64, "="), "="), "+", "-"), "/", "_")}"
    "replay-active-kid"   = "k1"
  }
}

# Shared `aether-nats` URLs per role (mTLS via `step-ca` Certificates below).
resource "kubernetes_secret_v1" "turmeric_nats" {

  metadata {
    name      = "turmeric-nats"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "Opaque"
  data = {
    "ingest-url" = local.events_nats_url
    "worker-url" = local.events_nats_url
    "api-url"    = local.events_nats_url
  }
}

# --- step-ca issuer & 24h auto-rotated per-role NATS mTLS certificates -------

resource "kubernetes_secret_v1" "turmeric_step_ca_provisioner" {

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "turmeric_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.turmeric_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.turmeric_namespace
      labels    = local.turmeric_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.turmeric_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.turmeric_namespace
        }
      }
    }
  })
}

resource "kubectl_manifest" "turmeric_nats_certs" {
  for_each   = local.turmeric_nats_certs
  depends_on = [kubectl_manifest.turmeric_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "turmeric-${each.key}-nats-tls"
      namespace = local.turmeric_namespace
      labels    = local.turmeric_labels
    }
    spec = {
      secretName  = "turmeric-${each.key}-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "turmeric-${each.key}-nats"
      uris       = [each.value]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Version-2 ClickHouse project-reader manifest (spec §10). Bootstrapped empty
# so the API starts cleanly; `turmeric bootstrap clickhouse-sync` updates it as
# projects and restricted access policies are provisioned.
resource "kubernetes_secret_v1" "turmeric_project_readers" {

  metadata {
    name      = "turmeric-project-readers"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  type = "Opaque"
  data = {
    "credentials.json" = jsonencode({
      version    = 2
      projects   = {}
      restricted = {}
    })
  }

  lifecycle {
    ignore_changes = [data]
  }
}

resource "kubernetes_secret_v1" "turmeric_registry" {

  metadata {
    name      = "turmeric-gitlab-registry"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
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

# --- Object storage bucket (SeaweedFS S3) -------------------------------------
# Scoped identity is registered in db_backups.tf (`seaweedfs-s3.json`).

resource "terraform_data" "turmeric_buckets" {
  triggers_replace = [local.turmeric_s3_bucket]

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
      S3_ENDPOINT               = local.turmeric_s3_endpoint
      S3_BUCKET                 = local.turmeric_s3_bucket
    }
  }
}

# --- Postgres (CNPG) ----------------------------------------------------------

resource "kubectl_manifest" "turmeric_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["turmeric"],
    kubernetes_secret_v1.turmeric_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.turmeric_cnpg
      namespace = local.turmeric_namespace
      labels    = merge(local.turmeric_labels, { "aether.sh/arm-ok" = "true" })
      annotations = {
        # An ObjectStore change does not restart pods. This fixed value rolls
        # both instances once so the backup helper gets its memory limit.
        "kubectl.kubernetes.io/restartedAt" = "2026-12-29T03:48:00Z"
      }
    }
    spec = merge({
      instances            = 2
      primaryUpdateMethod  = "switchover"
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = lookup(local.aether_postgres_images, "turmeric", "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5")
      affinity = {
        enablePodAntiAffinity = true
        podAntiAffinityType   = "required"
        topologyKey           = "kubernetes.io/hostname"
        nodeSelector          = { "kubernetes.io/arch" = "amd64" }
      }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1000m", memory = "1Gi" }
      }
      storage = {
        size         = "12Gi"
        storageClass = local.cnpg_storage_class
      }
      # Merge here instead of passing pg19_cluster_overrides["turmeric"] as a
      # later spec merge argument, which would drop max_slot_wal_keep_size.
      # Cap replication-slot WAL at 4GB on the 12Gi PVC, matching postgres_defaults.
      postgresql = merge(try(local.pg19_cluster_overrides["turmeric"].postgresql, {}), {
        parameters = merge(try(local.pg19_cluster_overrides["turmeric"].postgresql.parameters, {}), {
          max_slot_wal_keep_size = "4GB"
        })
      })
      plugins = local.cnpg_plugin_specs["turmeric"]
      bootstrap = {
        initdb = {
          database = local.turmeric_database
          owner    = local.turmeric_database_user
          secret   = { name = kubernetes_secret_v1.turmeric_cnpg_app.metadata[0].name }
        }
      }
      }, contains(keys(local.aether_postgres_images), "turmeric") ? {
      imagePullSecrets = [{ name = kubernetes_secret_v1.turmeric_registry.metadata[0].name }]
    } : {})
  })

  lifecycle {
    prevent_destroy = true
  }
}

# --- Helm release (local chart from sibling checkout) -------------------------


resource "kubernetes_secret_v1" "turmeric_oidc" {
  metadata {
    name      = "turmeric-oidc"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  data = {
    TURMERIC_OIDC_ISSUER        = "https://auth.shdr.ch/realms/aether"
    TURMERIC_OIDC_CLIENT_ID     = "turmeric"
    TURMERIC_OIDC_CLIENT_SECRET = local.turmeric_oauth_client_secret
    TURMERIC_OIDC_REDIRECT_URI  = "https://turmeric.home.shdr.ch/auth/callback"
  }
}

resource "helm_release" "turmeric" {
  depends_on = [
    terraform_data.turmeric_chart_present,
    terraform_data.turmeric_clickhouse_user,
    terraform_data.turmeric_buckets,
    kubectl_manifest.turmeric_cnpg_cluster,
    kubernetes_secret_v1.turmeric_control,
    kubernetes_secret_v1.turmeric_s3,
    kubernetes_secret_v1.turmeric_secrets,
    kubernetes_secret_v1.turmeric_nats,
    kubectl_manifest.turmeric_nats_certs,
    kubernetes_secret_v1.turmeric_project_readers,
    kubernetes_secret_v1.turmeric_registry,
    kubernetes_secret_v1.turmeric_oidc,
  ]

  name        = "turmeric"
  namespace   = local.turmeric_namespace
  repository  = "oci://${local.gitlab_registry_host}/so/turmeric/charts"
  chart       = "turmeric"
  version     = "0.1.0-g${local.turmeric_chart_release}"
  wait        = true
  max_history = 5
  timeout     = 300

  values = [yamlencode({
    image = {
      repository  = local.turmeric_image_repo
      tag         = "main"
      digest      = ""
      pullPolicy  = "Always"
      pullSecrets = [{ name = kubernetes_secret_v1.turmeric_registry.metadata[0].name }]
    }
    telemetry = {
      otlpEndpoint = local.turmeric_otel_endpoint
    }
    control = {
      existingSecret = kubernetes_secret_v1.turmeric_control.metadata[0].name
    }
    objectStorage = {
      endpoint       = local.turmeric_s3_endpoint
      bucket         = local.turmeric_s3_bucket
      region         = "us-east-1"
      pathStyle      = true
      existingSecret = kubernetes_secret_v1.turmeric_s3.metadata[0].name
    }
    secrets = {
      name = kubernetes_secret_v1.turmeric_secrets.metadata[0].name
    }
    oidc = {
      existingSecret = kubernetes_secret_v1.turmeric_oidc.metadata[0].name
    }
    projectReaders = {
      existingSecret = kubernetes_secret_v1.turmeric_project_readers.metadata[0].name
    }
    config = {
      clickhouse = {
        url  = local.turmeric_clickhouse_url
        user = local.turmeric_clickhouse_user
      }
      api = {
        enableEdgeSnapshot = local.edge_telemetry_enabled
        edgeSnapshotJwt = {
          issuer   = "https://oidc.k8s.home.shdr.ch"
          audience = "turmeric-edge-snapshot"
          subject  = "system:serviceaccount:${local.turmeric_namespace}:${local.edge_telemetry_name}"
        }
        agentRuntime = {
          kind = local.turmeric_investigator_enabled ? "daimyo" : "none"
          daimyo = {
            endpoint       = "http://daimyo-api.daimyo-system.svc:80"
            org            = "personal"
            project        = "personal"
            agent          = "turmeric-investigator"
            operation      = "investigate"
            timeoutSeconds = 180
            oauthUrl       = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
            existingSecret = local.turmeric_investigator_enabled ? kubernetes_secret_v1.turmeric_runtime[0].metadata[0].name : ""
          }
        }
        jwtIssuers = [
          {
            issuer                 = "https://auth.shdr.ch/realms/aether"
            audience               = "turmeric"
            kind                   = "oidc_user"
            clients                = ["meridian-exchange", "turmeric"]
            catalogServiceAccounts = ["service-account-meridian-exchange"]
          },
          {
            issuer      = "https://daimyo.home.shdr.ch/orgs/personal"
            audience    = "turmeric"
            kind        = "workload"
            orgs        = ["*"]
            defaultRole = "viewer"
            defaultScopes = [
              "projects:read", "events:read", "replay:read",
              "query:read", "definition:read", "sql:read", "metering:read",
            ]
            agentGrants = merge({
              for name in keys(local.turmeric_agents) : name => {
                role   = "viewer"
                scopes = ["events:read", "replay:read"]
              } if local.turmeric_investigator_enabled
              }, {
              orion = {
                role = "member"
                scopes = [
                  "projects:read", "events:read", "replay:read",
                  "query:read", "query:write",
                  "definition:read", "definition:write",
                  "sql:read", "metering:read",
                ]
              }
              "orion-molecule" = {
                role = "member"
                scopes = [
                  "projects:read", "events:read", "replay:read",
                  "query:read", "query:write",
                  "definition:read", "definition:write",
                  "sql:read", "metering:read",
                ]
              }
            })
          },
          {
            issuer        = "https://gitlab.home.shdr.ch"
            audience      = "turmeric"
            kind          = "workload"
            orgs          = ["seven30"]
            defaultRole   = "admin"
            defaultScopes = ["projects:read", "projects:write", "query:read", "query:write"]
            boundClaims = {
              namespace_path = ["seven30"]
              ref_protected  = ["true"]
              ref_type       = ["branch"]
              ref            = ["main"]
            }
          },
        ]
      }
      ingest = {
        trustEdgeReceivedAt = local.edge_telemetry_enabled
      }
    }
    turmeric = {
      nats = {
        existingSecret = kubernetes_secret_v1.turmeric_nats.metadata[0].name
        cutover        = "external"
        cutoverUrl     = local.events_nats_url
        streamReplicas = 3
        tls = {
          secrets = {
            ingest = "turmeric-ingest-nats-tls"
            worker = "turmeric-worker-nats-tls"
            api    = "turmeric-api-nats-tls"
          }
        }
      }
      ingest = {
        replicas = 1
        resources = {
          requests = { cpu = "50m", memory = "64Mi" }
          limits   = { cpu = "500m", memory = "256Mi" }
        }
      }
      worker = {
        replicas = 1
        resources = {
          requests = { cpu = "50m", memory = "64Mi" }
          limits   = { cpu = "500m", memory = "512Mi" }
        }
      }
      api = {
        replicas = 2
        # Explicitly opt out of the unused turmeric-waypoint so Helm overwrites
        # the stale istio.io/use-waypoint label from an interrupted upgrade.
        serviceLabels = {
          "istio.io/use-waypoint" = "none"
        }
        resources = {
          requests = { cpu = "50m", memory = "64Mi" }
          limits   = { cpu = "500m", memory = "256Mi" }
        }
      }
      migrate = {
        initContainer = true
        resources = {
          requests = { cpu = "50m", memory = "64Mi" }
          limits   = { cpu = "500m", memory = "256Mi" }
        }
      }
    }
    # Consolidated onto shared `aether-nats` in `events` (`TURMERIC` account).
    nats = {
      enabled = false
    }
  })]
}

# --- Gateway HTTPRoute (turmeric.home.shdr.ch) --------------------------------
# Paths are disjoint: `/_turmeric/*` goes to ingest (:8081), everything else
# (`/api/v1/*`, `/app/*`, `/`) goes to api (:8082).

resource "kubernetes_manifest" "turmeric_route" {
  depends_on = [helm_release.turmeric]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "turmeric"
      namespace = local.turmeric_namespace
      labels    = local.turmeric_labels
    }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.turmeric_host]
      rules = [
        {
          matches = [{ path = { type = "PathPrefix", value = "/_turmeric" } }]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          }]
          backendRefs = [{ name = "turmeric-turmeric-ingest", port = 8081 }]
        },
        # Never expose cluster-internal edge snapshot endpoints through the Gateway.
        {
          matches = [{ path = { type = "PathPrefix", value = "/api/v1/internal" } }]
          filters = [{
            type = "URLRewrite"
            urlRewrite = {
              path = {
                type            = "ReplaceFullPath"
                replaceFullPath = "/api/v1/not-found"
              }
            }
          }]
          backendRefs = [{ name = "turmeric-turmeric-api", port = 8082 }]
        },
        {
          matches = [{ path = { type = "PathPrefix", value = "/" } }]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          }]
          backendRefs = [{ name = "turmeric-turmeric-api", port = 8082 }]
        },
      ]
    }
  }
}

# Opt the chart-produced Deployments into aether-k8s-roller so pushes to
# so/turmeric/turmeric:main roll automatically without manual digest bumps.
# Each Deployment runs `turmeric migrate` as an initContainer (serialized via
# pg_advisory_lock) before serving traffic. Uses server-side apply on its own
# field manager so roller's rollout annotations never fight OpenTofu.
resource "kubernetes_annotations" "turmeric_roller" {
  for_each = toset([
    "turmeric-turmeric-api",
    "turmeric-turmeric-ingest",
    "turmeric-turmeric-worker",
  ])

  depends_on = [helm_release.turmeric]

  api_version = "apps/v1"
  kind        = "Deployment"

  metadata {
    name      = each.value
    namespace = local.turmeric_namespace
  }

  annotations = {
    "roller.aether.sh/enabled" = "true"
  }

  field_manager = "roller-optin"
  force         = true
}

# --- Automated ClickHouse project-reader sync ---------------------------------
# New projects created dynamically (for example by pop-api via REST) have no
# entry in `turmeric-project-readers` until `clickhouse-sync` runs. This
# CronJob runs `--missing-only` every 2 minutes: zero ClickHouse calls and zero
# Secret patches when every Postgres project already has a credential; ~3s per
# new project otherwise. Only `fetch`/`publish` mount the ServiceAccount token,
# scoped solely to get/patch `turmeric-project-readers`; only `sync` sees the
# ClickHouse and Postgres credentials.

resource "kubernetes_service_account_v1" "turmeric_reader_sync" {
  metadata {
    name      = "turmeric-reader-sync"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  automount_service_account_token = false
}

resource "kubernetes_role_v1" "turmeric_reader_sync" {
  metadata {
    name      = "turmeric-reader-sync"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = [kubernetes_secret_v1.turmeric_project_readers.metadata[0].name]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_role_binding_v1" "turmeric_reader_sync" {
  metadata {
    name      = "turmeric-reader-sync"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.turmeric_reader_sync.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.turmeric_reader_sync.metadata[0].name
    namespace = local.turmeric_namespace
  }
}

resource "kubernetes_cron_job_v1" "turmeric_reader_sync" {
  depends_on = [
    helm_release.turmeric,
    kubernetes_role_binding_v1.turmeric_reader_sync,
  ]

  metadata {
    name      = "turmeric-reader-sync"
    namespace = local.turmeric_namespace
    labels    = local.turmeric_labels
  }

  spec {
    schedule                      = "*/2 * * * *"
    timezone                      = "UTC"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.turmeric_labels, {
          "app.kubernetes.io/component" = "reader-sync"
        })
      }

      spec {
        backoff_limit           = 1
        active_deadline_seconds = 180

        template {
          metadata {
            labels = merge(local.turmeric_labels, {
              "app.kubernetes.io/component" = "reader-sync"
            })
          }

          spec {
            service_account_name            = kubernetes_service_account_v1.turmeric_reader_sync.metadata[0].name
            automount_service_account_token = false
            restart_policy                  = "Never"
            node_selector                   = { "kubernetes.io/arch" = "amd64" }

            image_pull_secrets {
              name = kubernetes_secret_v1.turmeric_registry.metadata[0].name
            }

            security_context {
              run_as_non_root = true
              run_as_user     = 65532
              run_as_group    = 65532
              fs_group        = 65532
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            init_container {
              name  = "fetch"
              image = "docker.io/alpine/k8s:1.37.3"
              command = [
                "sh", "-eu", "-c",
                <<-EOT
                  umask 077
                  kubectl -n "${local.turmeric_namespace}" get secret "${kubernetes_secret_v1.turmeric_project_readers.metadata[0].name}" -o json > /work/secret.json
                  jq -er '.metadata.resourceVersion' /work/secret.json > /work/rv.txt
                  jq -er '.data["credentials.json"]' /work/secret.json | base64 -d > /work/before.json
                  cp /work/before.json /work/credentials.json
                  chmod 600 /work/before.json /work/credentials.json /work/rv.txt
                  rm -f /work/secret.json
                EOT
              ]

              env {
                name  = "HOME"
                value = "/tmp"
              }
              env {
                name  = "KUBECACHEDIR"
                value = "/tmp/kube"
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { cpu = "100m", memory = "64Mi" }
              }

              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }
              volume_mount {
                name       = "k8s-sa-token"
                mount_path = "/var/run/secrets/kubernetes.io/serviceaccount"
                read_only  = true
              }
            }

            init_container {
              name              = "sync"
              image             = "${local.turmeric_image_repo}:main"
              image_pull_policy = "Always"
              args = [
                "--config",
                "/etc/turmeric/turmeric.toml",
                "bootstrap",
                "clickhouse-sync",
                "--missing-only",
                "--manifest",
                "/work/credentials.json",
              ]

              env {
                name = "TURMERIC_CLICKHOUSE_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_secrets.metadata[0].name
                    key  = "clickhouse-password"
                  }
                }
              }
              env {
                name = "TURMERIC_REPLAY_KEKS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_secrets.metadata[0].name
                    key  = "replay-keks"
                  }
                }
              }
              env {
                name = "TURMERIC_REPLAY_ACTIVE_KID"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_secrets.metadata[0].name
                    key  = "replay-active-kid"
                  }
                }
              }
              env {
                name = "TURMERIC_DATABASE_URL"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_control.metadata[0].name
                    key  = "TURMERIC_DATABASE_URL"
                  }
                }
              }
              env {
                name = "TURMERIC_S3_ACCESS_KEY_ID"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_s3.metadata[0].name
                    key  = "access-key-id"
                  }
                }
              }
              env {
                name = "TURMERIC_S3_SECRET_ACCESS_KEY"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.turmeric_s3.metadata[0].name
                    key  = "secret-access-key"
                  }
                }
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              resources {
                requests = { cpu = "25m", memory = "48Mi" }
                limits   = { cpu = "500m", memory = "256Mi" }
              }

              volume_mount {
                name       = "config"
                mount_path = "/etc/turmeric"
                read_only  = true
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }

            container {
              name  = "publish"
              image = "docker.io/alpine/k8s:1.37.3"
              command = [
                "sh", "-eu", "-c",
                <<-EOT
                  if cmp -s /work/before.json /work/credentials.json; then
                    echo "${kubernetes_secret_v1.turmeric_project_readers.metadata[0].name} unchanged"
                    exit 0
                  fi
                  jq -e '.version == 2 and (.projects | type == "object")' /work/credentials.json >/dev/null
                  BYTES="$(wc -c < /work/credentials.json | tr -d ' ')"
                  if [ "$BYTES" -ge 1048576 ]; then
                    echo "ERROR: manifest size $BYTES exceeds 1 MiB Secret limit" >&2
                    exit 1
                  fi
                  RV="$(cat /work/rv.txt)"
                  B64="$(base64 < /work/credentials.json | tr -d '\n')"
                  COUNT="$(jq '.projects | length' /work/credentials.json)"
                  printf '{"metadata":{"resourceVersion":"%s"},"data":{"credentials.json":"%s"}}\n' "$RV" "$B64" \
                    | kubectl -n "${local.turmeric_namespace}" patch secret "${kubernetes_secret_v1.turmeric_project_readers.metadata[0].name}" --type=merge --patch-file=/dev/stdin >/dev/null
                  echo "patched ${kubernetes_secret_v1.turmeric_project_readers.metadata[0].name}: $COUNT project reader(s), $BYTES bytes"
                EOT
              ]

              env {
                name  = "HOME"
                value = "/tmp"
              }
              env {
                name  = "KUBECACHEDIR"
                value = "/tmp/kube"
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { cpu = "100m", memory = "64Mi" }
              }

              volume_mount {
                name       = "work"
                mount_path = "/work"
                read_only  = true
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }
              volume_mount {
                name       = "k8s-sa-token"
                mount_path = "/var/run/secrets/kubernetes.io/serviceaccount"
                read_only  = true
              }
            }

            volume {
              name = "config"
              config_map {
                name = "turmeric-turmeric-config"
              }
            }
            volume {
              name = "work"
              empty_dir {}
            }
            volume {
              name = "tmp"
              empty_dir {}
            }
            volume {
              name = "k8s-sa-token"
              projected {
                default_mode = "0444"
                sources {
                  service_account_token {
                    path               = "token"
                    expiration_seconds = 600
                  }
                }
                sources {
                  config_map {
                    name = "kube-root-ca.crt"
                    items {
                      key  = "ca.crt"
                      path = "ca.crt"
                    }
                  }
                }
                sources {
                  downward_api {
                    items {
                      path = "namespace"
                      field_ref {
                        field_path = "metadata.namespace"
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    # Kyverno sets priorityClassName from the namespace's tier.
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].priority_class_name]
  }
}
