# =============================================================================
# Cicada v2 — software factory server (sibling repo so/cicada)
# =============================================================================
# One distroless image (registry.gitlab.home.shdr.ch/so/cicada, built by CI on
# main): `/cicada serve` is the v2 operator & service REST API, embedded UI,
# role-bound `/mcp`, Pop & Grafana webhook intake, and leader-elected
# reconciler. aether owns every cluster object. Keel / roller stay off; roll
# out a verified digest through cicada_image.
#
# Storage: dedicated single-instance CNPG cluster (`cicada-cnpg` in namespace
# `cicada`, continuous Barman S3 WAL archiving + daily backups via
# `cnpg_backups.tf`). The retired v1 `cicada` database on `daimyo-pg`
# (`kubectl_manifest.cicada_db`) is retained untouched as a read-only archive.
#
# Cutover safety (§7.1): `var.cicada_dispatch_enabled` defaults to `false` so
# the first v2 boot runs in read-only validation mode (initialising the v2
# baseline and installation UUID while refusing mutating routes with 503).
# Flip `cicada_dispatch_enabled = true` once validation passes.

variable "cicada_dispatch_enabled" {
  type        = bool
  description = "Enable mutating /v1 routes and reconciler dispatch on Cicada v2 (spec §7.1: default false for cutover validation boot, flip true once)."
  default     = false
}

locals {
  # Cicada v2: so/cicada main b711e24e (MR !101).
  cicada_image = "registry.gitlab.home.shdr.ch/so/cicada@sha256:9a5a5218f1b6419115287b626a8239de0a5ed5ab1e610c4d1af997ca317a3c4c"

  cicada_ns            = local.namespaces["cicada"]
  cicada_host          = "cicada.home.shdr.ch"
  cicada_port          = 8080
  cicada_cnpg          = "cicada-cnpg"
  cicada_database      = "cicada"
  cicada_database_user = "cicada"
  cicada_db_host       = "${local.cicada_cnpg}-rw.${local.cicada_ns}.svc.cluster.local"
  cicada_registry_host = "registry.gitlab.home.shdr.ch"

  cicada_pop_token = try(data.vault_kv_secret_v2.cicada_gitlab.data["pop_token"], "")

  cicada_labels = {
    "app.kubernetes.io/name"       = "cicada"
    "app.kubernetes.io/part-of"    = "cicada"
    "app.kubernetes.io/managed-by" = "opentofu"
  }

  # Cicada v2 `cicada.toml` (matches `bins/cicada/src/config.rs`, which enforces
  # `#[serde(deny_unknown_fields)]`). Contains `database_url`, so it lives in
  # `cicada-secrets`, not a ConfigMap. Every `*_file` path is read from disk.
  # v1 GitLab project webhook config (`webhook_token_file`, `webhook_url`) is
  # removed (§7.3, §8.8).
  cicada_config = <<-TOML
    database_url = "postgres://${local.cicada_database_user}:${random_password.cicada_cnpg_password.result}@${local.cicada_db_host}:5432/${local.cicada_database}?sslmode=disable"
    listen = "0.0.0.0:${local.cicada_port}"
    registry_path = "/etc/cicada/config/registry.toml"
    dispatch_enabled = ${var.cicada_dispatch_enabled}
    default_org = "personal"

    [daimyo]
    url = "https://daimyo.home.shdr.ch"
    # In-cluster HTTP for Cicada's outbound calls to Daimyo, avoiding external
    # hairpin TLS/Caddy/Gateway hops while keeping `url` as the logical origin.
    http_url = "http://daimyo-api.daimyo-system.svc.cluster.local"
    token_url = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
    client_id = "cicada"
    client_secret_file = "/etc/cicada/secrets/daimyo-client-secret"

    [gitlab]
    url = "https://gitlab.home.shdr.ch"
    token_file = "/etc/cicada/secrets/gitlab-token"

    [nats]
    url = "${local.events_nats_url}"
    durable = "cicada-v2-reconciler"

    [mcp]
    # As pods in the Cicada orgs' task namespaces reach this Service.
    url = "http://cicada.${local.cicada_ns}.svc.cluster.local:${local.cicada_port}/mcp"
    issuers = [${join(", ", [for org in local.daimyo_cicada_orgs : jsonencode("https://daimyo.home.shdr.ch/orgs/${org}")])}]
    audience = "cicada"

    [reconciler]
    resync_interval_secs = 30
    min_pass_interval_ms = 250
    max_dispatches = 32
    max_gitlab_batch = 64

    [auth]
    issuer = "https://auth.shdr.ch/realms/aether"
    audience = "cicada"
    ui_client_id = "cicada-operator"
    daimyo_url = "http://daimyo-api.daimyo-system.svc.cluster.local"

    # Service callers (Foundry `foundry-cicada` and Metatron `metatron`) are all provisioned in `keycloak_realm.aether`
    # (`tofu/identity/keycloak.tf`, `keycloak_metatron.tf`) and authenticate
    # with client-credentials JWTs carrying `aud=cicada-services` (disjoint from
    # OperatorAuth `aud=cicada`, §5.4). Permissions resolve via registry.toml.
    [[service_auth]]
    issuer = "https://auth.shdr.ch/realms/aether"
    audience = "cicada-services"
    %{if local.cicada_pop_token != ""}

    [pop]
    url = "https://pop.home.shdr.ch"
    token_file = "/etc/cicada/secrets/pop-token"
    %{endif}

    [[grafana_sources]]
    org = "personal"
    source_name = "grafana"
    webhook_secret_file = "/etc/cicada/secrets/grafana-webhook-secret"
    poll_interval_secs = 600
    allowed_lateness_secs = 120
    reopen_window_secs = 86400

    [otel]
    endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/traces"
  TOML

  # Cicada v2 server project registry (`crates/cicada-ledger/src/registry.rs`,
  # §5.2). Maps verified Keycloak `(issuer, sub)` principals to org/project
  # authority ceilings and service-caller scopes (Foundry, Metatron).
  # Add further `so/*` and `seven30/*` projects, numeric `repo_bindings`, and
  # `allowance` / `auto_admit_allowance` entries from the cutover inventory
  # before flipping `cicada_dispatch_enabled = true`.
  cicada_registry = <<-TOML
    [principal_aliases."operator:shdrch"]
    issuer = "https://auth.shdr.ch/realms/aether"
    subject = "${local.operator_oidc_subject}"

    [principal_aliases."service:foundry"]
    issuer = "https://auth.shdr.ch/realms/aether"
    subject = "${local.foundry_cicada_sa_sub}"

    [principal_aliases."service:metatron"]
    issuer = "https://auth.shdr.ch/realms/aether"
    subject = "${local.metatron_sa_sub}"

    [org_intake.personal.principals."operator:shdrch"]
    control = ["steer", "withdraw", "decide", "fund"]

    [org_intake.seven30.principals."operator:shdrch"]
    control = ["steer", "withdraw", "decide", "fund"]

    [projects."so/aether"]
    org = "personal"
    daimyo_project = "aether"
    policy_repo = "so/aether"
    repos = ["so/aether"]
    default_delegation = ["read", "produce"]
    reserved = ["merge", "deploy", "direction", "credentials", "permissions", "security_contract"]
    onboard = false

    [projects."so/aether".resources]
    "repo/so/aether" = ["read", "produce", "exercise", "review", "write_branch", "merge"]

    [projects."so/aether".principals."operator:shdrch"]
    allow = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    control = ["steer", "withdraw", "decide", "fund"]

    [projects."so/aether".principals."service:metatron"]
    allow = ["read", "produce", "write_branch"]
    control = ["steer"]
    default_delegation = ["read", "produce"]

    [projects."so/aether".policy_paths]
    "so/aether" = [".cicada/**", ".gitlab-ci.yml", "tofu/**"]

    [projects."so/cicada"]
    org = "personal"
    daimyo_project = "cicada"
    policy_repo = "so/cicada"
    repos = ["so/cicada"]
    default_delegation = ["read", "produce"]
    reserved = ["merge", "policy_change", "security_contract"]
    onboard = false

    [projects."so/cicada".resources]
    "repo/so/cicada" = ["read", "produce", "exercise", "review", "write_branch", "merge"]

    [projects."so/cicada".principals."operator:shdrch"]
    allow = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    control = ["steer", "withdraw", "decide", "fund"]

    [projects."so/cicada".policy_paths]
    "so/cicada" = [".cicada/**", ".gitlab-ci.yml", "crates/cicada-ledger/**", "crates/cicada-api/src/auth.rs", "crates/cicada-api/src/service_auth.rs"]

    [projects."seven30/foundry"]
    org = "seven30"
    daimyo_project = "foundry"
    policy_repo = "seven30/foundry"
    repos = ["seven30/foundry"]
    default_delegation = ["read", "produce"]
    reserved = ["merge", "deploy", "publish_private", "expose", "direction"]
    onboard = false

    [projects."seven30/foundry".resources]
    "repo/seven30/foundry" = ["read", "produce", "exercise", "review", "write_branch", "merge"]

    [projects."seven30/foundry".principals."operator:shdrch"]
    allow = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    control = ["steer", "withdraw", "decide", "fund"]

    [projects."seven30/foundry".principals."service:foundry"]
    allow = ["read", "produce"]
    control = ["steer"]
    default_delegation = ["read", "produce"]

    [projects."seven30/foundry".policy_paths]
    "seven30/foundry" = [".cicada/**", ".gitlab-ci.yml"]

    [projects."seven30/buyerfact"]
    org = "seven30"
    daimyo_project = "buyerfact"
    policy_repo = "seven30/buyerfact"
    repos = ["seven30/buyerfact"]
    default_delegation = ["read", "produce"]
    reserved = ["merge", "deploy", "publish_private", "expose", "direction"]
    onboard = false

    [projects."seven30/buyerfact".resources]
    "repo/seven30/buyerfact" = ["read", "produce", "exercise", "review", "write_branch", "merge"]

    [projects."seven30/buyerfact".principals."operator:shdrch"]
    allow = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    control = ["steer", "withdraw", "decide", "fund"]

    [projects."seven30/buyerfact".principals."service:foundry"]
    allow = ["read", "produce"]
    control = ["steer"]
    default_delegation = ["read", "produce"]

    [projects."seven30/buyerfact".policy_paths]
    "seven30/buyerfact" = [".cicada/**", ".gitlab-ci.yml"]
  TOML
}

# Operator-written runtime credentials in OpenBao, read at plan time.
# Required keys in `kv/cicada/gitlab`:
#   - `token`: personal access token `cicada-lander` of GitLab user `cicada`
#     (api scope; Maintainer of groups `so` and `seven30`).
#   - `client_secret`: Keycloak confidential client secret for `cicada`
#     (`tofu -chdir=tofu/identity output -raw keycloak_cicada_client_secret`).
# Optional v2 key (add via `bao kv patch kv/cicada/gitlab pop_token=...` to
# enable `[pop]` publication & recovery polling):
#   - `pop_token`: Pop API bearer token scoped to Cicada's projects.
# Retired v1 key `webhook_token` is no longer read or mounted (v1 GitLab
# project webhooks are removed at cutover; forge events arrive via NATS
# `GITLAB` stream).
data "vault_kv_secret_v2" "cicada_gitlab" {
  mount = "kv"
  name  = "cicada/gitlab"
}

# =============================================================================
# Dedicated Postgres (CNPG) — Cicada v2 ledger (`cicada-cnpg`)
# =============================================================================
# Single-instance PostgreSQL 17.9 in namespace `cicada` with continuous Barman
# S3 WAL archiving and daily backups (`cnpg_backups.tf`). Independent of
# `daimyo-pg` per §7.2 so a Daimyo outage never blocks Cicada ledger reads or
# intake.

resource "random_password" "cicada_cnpg_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "cicada_cnpg_app" {
  metadata {
    name      = "${local.cicada_cnpg}-app"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = local.cicada_database_user
    password = random_password.cicada_cnpg_password.result
  }
}

resource "kubectl_manifest" "cicada_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["cicada"],
    kubernetes_secret_v1.cicada_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.cicada_cnpg
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5"
      affinity             = local.off_arm_pool
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "1Gi" }
      }
      storage = {
        size         = "20Gi"
        storageClass = local.cnpg_storage_class
      }
      postgresql = {
        # Keepalives drop dead advisory-lock holders (ReconcilerLock) in ~90s
        # instead of 2h; idle-in-transaction bounds leaked transactions.
        parameters = {
          tcp_keepalives_idle                 = "60"
          tcp_keepalives_interval             = "10"
          tcp_keepalives_count                = "3"
          idle_in_transaction_session_timeout = "60000"
        }
      }
      plugins = local.cnpg_plugin_specs["cicada"]
      bootstrap = {
        initdb = {
          database = local.cicada_database
          owner    = local.cicada_database_user
          secret   = { name = kubernetes_secret_v1.cicada_cnpg_app.metadata[0].name }
        }
      }
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Retired v1 archive database on daimyo-pg (RETAINED — DO NOT DELETE)
# =============================================================================
# Kept in place as the read-only v1 archive per §7.3 #4. Cicada v2 never
# connects here; `cicada_db_credentials` and `cicada_db` remain untouched.

resource "random_password" "cicada_db_password" {
  length  = 32
  special = false
}

# basic-auth: CNPG managed.roles reads username/password (v1 archive role).
resource "kubernetes_secret_v1" "cicada_db_credentials" {

  metadata {
    name      = "cicada-db-credentials"
    namespace = local.daimyo_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = "cicada"
    password = random_password.cicada_db_password.result
  }
}

resource "kubectl_manifest" "cicada_db" {
  depends_on = [kubernetes_secret_v1.cicada_db_credentials]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "cicada-db"
      namespace = local.daimyo_ns
    }
    spec = {
      name    = "cicada"
      owner   = "cicada"
      cluster = { name = "daimyo-pg" }
    }
  })
}

# =============================================================================
# Registry pull secret & step-ca NATS mTLS certificates
# =============================================================================

resource "kubernetes_secret_v1" "cicada_registry" {

  metadata {
    name      = "cicada-registry"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.cicada_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

resource "kubernetes_config_map_v1" "cicada_step_ca_root" {
  metadata {
    name      = "step-ca-root"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "cicada_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "cicada_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.cicada_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.cicada_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.cicada_ns
        }
      }
    }
  })
}

# Dedicated 24h auto-rotated mTLS client cert for Cicada's durable pull
# consumer on the `EVENTS` account (`GITLAB` stream, §7.2, §8.8).
resource "kubectl_manifest" "cicada_nats_events_cert" {
  depends_on = [kubectl_manifest.cicada_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "cicada-nats-events-tls"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      secretName  = "cicada-nats-events-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "cicada-nats-events"
      uris       = [local.events_nats_cicada_events_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Per-org 24h auto-rotated mTLS client certs for Cicada's durable pull
# consumers on Daimyo's `TASKS-<org>` streams (§3.2).
resource "kubectl_manifest" "cicada_nats_org_cert" {
  for_each   = toset(local.daimyo_cicada_orgs)
  depends_on = [kubectl_manifest.cicada_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "cicada-nats-org-${each.key}-tls"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      secretName  = "cicada-nats-org-${each.key}-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "cicada-nats-org-${each.key}"
      uris       = [local.events_nats_cicada_org_uris[each.key]]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# =============================================================================
# Runtime configuration & secrets
# =============================================================================
# cicada.toml, registry.toml, and every secret file named by cicada.toml live
# in one Secret so a config or credential change rolls the pod together.

resource "kubernetes_secret_v1" "cicada_secrets" {

  metadata {
    name      = "cicada-secrets"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "Opaque"

  data = merge(
    {
      "cicada.toml"            = local.cicada_config
      "registry.toml"          = local.cicada_registry
      "daimyo-client-secret"   = data.vault_kv_secret_v2.cicada_gitlab.data["client_secret"]
      "gitlab-token"           = data.vault_kv_secret_v2.cicada_gitlab.data["token"]
      "grafana-webhook-secret" = local.cicada_grafana_webhook_secret
    },
    local.cicada_pop_token != "" ? { "pop-token" = local.cicada_pop_token } : {},
  )
}

# =============================================================================
# Deployment, Service, HTTPRoute, and CiliumNetworkPolicy
# =============================================================================

resource "kubernetes_deployment_v1" "cicada" {
  depends_on = [
    kubernetes_secret_v1.cicada_secrets,
    kubernetes_secret_v1.cicada_registry,
    kubectl_manifest.cicada_cnpg_cluster,
    kubernetes_config_map_v1.cicada_step_ca_root,
    kubectl_manifest.cicada_nats_events_cert,
    kubectl_manifest.cicada_nats_org_cert,
  ]

  wait_for_rollout = false

  metadata {
    name      = "cicada"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
    annotations = {
      # One replica, Recreate, and a digest pin (§7.3 #8): an unreviewed image
      # must never roll the controller automatically.
      "roller.aether.sh/enabled" = "false"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.cicada_labels
    }

    template {
      metadata {
        labels = local.cicada_labels
        annotations = {
          "aether.shdr.ch/config-sha" = sha256("${local.cicada_config}\n---\n${local.cicada_registry}")
          "aether.shdr.ch/env-sha"    = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.cicada_secrets.data)))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        security_context {
          # distroless nonroot (Dockerfile).
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.cicada_registry.metadata[0].name
        }

        container {
          name              = "cicada"
          image             = local.cicada_image
          image_pull_policy = "IfNotPresent"
          args              = ["serve", "--config", "/etc/cicada/config/cicada.toml"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          port {
            name           = "http"
            container_port = local.cicada_port
          }

          # /readyz verifies Postgres ledger connectivity and reports
          # installation UUID and dispatch_enabled (§7.1).
          readiness_probe {
            http_get {
              path = "/readyz"
              port = "http"
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            timeout_seconds       = 5
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            initial_delay_seconds = 15
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 6
          }

          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/cicada/config"
            read_only  = true
          }

          volume_mount {
            name       = "secrets"
            mount_path = "/etc/cicada/secrets"
            read_only  = true
          }

          volume_mount {
            name       = "nats-ca"
            mount_path = "/etc/cicada/nats/ca"
            read_only  = true
          }

          volume_mount {
            name       = "nats-events-tls"
            mount_path = "/etc/cicada/nats/events"
            read_only  = true
          }

          dynamic "volume_mount" {
            for_each = toset(local.daimyo_cicada_orgs)
            content {
              name       = "nats-org-${volume_mount.value}-tls"
              mount_path = "/etc/cicada/nats/org-${volume_mount.value}"
              read_only  = true
            }
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.cicada_secrets.metadata[0].name
            items {
              key  = "cicada.toml"
              path = "cicada.toml"
            }
            items {
              key  = "registry.toml"
              path = "registry.toml"
            }
          }
        }

        volume {
          name = "secrets"
          secret {
            secret_name  = kubernetes_secret_v1.cicada_secrets.metadata[0].name
            default_mode = "0444"
            items {
              key  = "daimyo-client-secret"
              path = "daimyo-client-secret"
            }
            items {
              key  = "gitlab-token"
              path = "gitlab-token"
            }
            items {
              key  = "grafana-webhook-secret"
              path = "grafana-webhook-secret"
            }
            dynamic "items" {
              for_each = local.cicada_pop_token != "" ? [1] : []
              content {
                key  = "pop-token"
                path = "pop-token"
              }
            }
          }
        }

        volume {
          name = "nats-ca"
          config_map {
            name = kubernetes_config_map_v1.cicada_step_ca_root.metadata[0].name
          }
        }

        volume {
          name = "nats-events-tls"
          secret {
            secret_name = "cicada-nats-events-tls"
          }
        }

        dynamic "volume" {
          for_each = toset(local.daimyo_cicada_orgs)
          content {
            name = "nats-org-${volume.value}-tls"
            secret {
              secret_name = "cicada-nats-org-${volume.value}-tls"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_service_v1" "cicada" {

  metadata {
    name      = "cicada"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  spec {
    selector = local.cicada_labels

    port {
      name        = "http"
      port        = local.cicada_port
      target_port = "http"
    }
  }
}

# Caddy already sends *.home.shdr.ch at the gateway VIP; this is the
# in-cluster route, same shape as daimyo_route.
resource "kubernetes_manifest" "cicada_route" {
  depends_on = [kubernetes_service_v1.cicada]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "cicada"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      parentRefs = [{
        name        = "main-gateway"
        namespace   = "default"
        sectionName = "http"
      }]
      hostnames = [local.cicada_host]
      rules = [
        # Gate Prometheus /metrics from external/LAN gateway routes without touching
        # authenticated /v1/metrics, /v1/metrics/series, /ui/*, or in-cluster scraping.
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/metrics"
            }
          }]
          filters = [
            {
              type = "RequestHeaderModifier"
              requestHeaderModifier = {
                set = [{ name = "X-Forwarded-Proto", value = "https" }]
              }
            },
            {
              type = "URLRewrite"
              urlRewrite = {
                path = {
                  type            = "ReplaceFullPath"
                  replaceFullPath = "/.well-known/aether-blocked"
                }
              }
            },
          ]
          backendRefs = [{
            name = kubernetes_service_v1.cicada.metadata[0].name
            port = local.cicada_port
          }]
        },
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/"
            }
          }]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          }]
          backendRefs = [{
            name = kubernetes_service_v1.cicada.metadata[0].name
            port = local.cicada_port
          }]
        },
      ]
    }
  }
}

# The cicada namespace is not default-deny (only task namespaces and the
# miniflux canary are). These ingress rules restrict who can reach Cicada on
# :8080: Gateway, agent task namespaces (/mcp), OTel collector, Metatron,
# Grafana alert intake, and Pop webhook intake. Daimyo workflow engine ingress
# (retired Inquest v3 `StepKind::Call`) is removed (§16.4).
resource "kubernetes_manifest" "cicada_ingress" {
  depends_on = [kubernetes_deployment_v1.cicada]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "cicada-ingress"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = { "app.kubernetes.io/name" = "cicada" }
      }
      ingress = [
        {
          # Gateway (Cilium entity) for https://cicada.home.shdr.ch.
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Agents in the task namespaces of the orgs Cicada works in
          # (daimyo.tf daimyo_cicada_orgs), /mcp.
          fromEndpoints = [for org in local.daimyo_cicada_orgs : {
            matchLabels = { "io.kubernetes.pod.namespace" = "${org}-tasks" }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Cluster collector scrape of /metrics (otel_collector.tf).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Metatron control plane dispatching human-approved remediation
          # requests via Cicada v2 service auth (`aud=cicada-services`).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.metatron_ns
              "app.kubernetes.io/name"      = "metatron"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Grafana alerting webhook intake (`POST /v1/sources/grafana/deliveries`).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["grafana"]
              "app.kubernetes.io/name"      = "grafana"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Pop API webhook delivery intake (`POST /v1/sources/{source}/deliveries`).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.pop_namespace
              "app.kubernetes.io/component" = "api"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
      ]
    }
  }
}
