# =============================================================================
# Orion — personal AI dashboard / start page (home.shdr.ch)
# =============================================================================
# SvelteKit (adapter-node) + Drizzle on Postgres. Image is autobuilt by GitLab
# CI from the orion repo (registry.gitlab.home.shdr.ch/so/orion/<branch>); the
# Deployment runs main:latest and Keel rolls it on every new digest (the
# keel.sh/* annotations ride in orion_chart_values.json deploymentMetadata).
# Postgres is a CNPG cluster (orion-cnpg) with barman backups via
# cnpg_backup_targets["orion"]; Orion runs its Drizzle migrations at startup
# under an advisory lock, so rolling deploys are safe.
# Auth is real Keycloak OIDC (realm: aether, client: orion) — no bypass in prod.
#
# Apex host home.shdr.ch is routed via a dedicated main-gateway listener
# ("home-root" in gateway.tf) since the *.home.shdr.ch wildcard does not match
# the bare apex.

locals {
  # CNPG rejects an image change and a config change in one update, so the
  # cutover is two applies: (1) standard image without pg_textsearch, then
  # (2) this flag: preload pg_jetstream, its GUCs, failover slots, and the
  # superuser-only pg_jetstream/pg_delphi installs (Orion's migration then
  # calls delphi.sync()).
  orion_pg_delphi_enabled = true
  orion_pg_jetstream_parameters = {
    output_plugin_libraries = "pgoutput, pg_jetstream"
    hot_standby_feedback    = "on"
    # Standbys copy failover slots (CNPG synchronizeLogicalDecoding needs it).
    sync_replication_slots = "on"
    # Bounds WAL held by the slot if NATS/Delphi is down (50Gi volume).
    max_slot_wal_keep_size            = "4GB"
    "pg_jetstream.databases"          = local.orion_database
    "pg_jetstream.cluster_name"       = local.orion_cnpg
    "pg_jetstream.nats_urls"          = local.events_nats_url
    "pg_jetstream.nats_tls_ca_file"   = "/projected/nats/ca.crt"
    "pg_jetstream.nats_tls_cert_file" = "/projected/nats/tls.crt"
    "pg_jetstream.nats_tls_key_file"  = "/projected/nats/tls.key"
    "pg_jetstream.stream_name"        = "DELPHI_INGEST"
    "pg_jetstream.failover_slot"      = "on"
  }
  orion_chart_values     = jsondecode(file("${path.module}/orion_chart_values.json"))
  orion_host             = "home.shdr.ch"
  orion_port             = 3000
  orion_ns               = local.namespaces["orion"]
  orion_labels           = { app = "orion" }
  orion_registry_host    = "registry.gitlab.home.shdr.ch"
  orion_registry_user    = local.secrets["gitlab.registry_pull_user"]
  orion_registry_pass    = local.secrets["gitlab.registry_pull_token"]
  orion_cnpg             = "orion-cnpg"
  orion_database         = "orion"
  orion_database_user    = "orion"
  orion_database_service = "${local.orion_cnpg}-rw.${local.orion_ns}.svc.cluster.local"
  orion_s3_endpoint      = "https://s3.seaweed.home.shdr.ch"
  orion_s3_bucket        = "orion-vault"
}

# Pull secret for the private GitLab registry (same creds as open-design).
resource "kubernetes_secret_v1" "orion_gitlab_registry" {

  metadata {
    name      = "orion-gitlab-registry"
    namespace = local.orion_ns
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.orion_registry_host) = {
          username = local.orion_registry_user
          password = local.orion_registry_pass
          auth     = base64encode("${local.orion_registry_user}:${local.orion_registry_pass}")
        }
      }
    })
  }
}

# Session signing key — generated and held in tofu state (like openwebui's
# postgres password). Rotating it invalidates active sessions, which is fine.
resource "random_password" "orion_session_secret" {
  length  = 48
  special = true
}

# Encrypts users' stored Keycloak refresh tokens (Orion threads reach Daimyo
# as the user via token exchange). Rotating it forces everyone to sign in again.
resource "random_bytes" "orion_token_encryption_key" {
  length = 32
}

# The Trace view (orion docs/trace-view-research.md) reads LiteLLM spend rows
# by request id. Its key reaches only GET /spend/logs and no models, and is
# bound to a `proxy_admin_viewer` user so LiteLLM's `_legacy_spend_log_owner_filters`
# does not rewrite `/spend/logs?request_id=...` to `WHERE api_key = hash(orion-trace)`
# (which silently returned `200 []` for Daimyo's virtual-key requests). Registered
# with the master key on apply, like daimyo_buckets.
resource "random_password" "orion_litellm_spend" {
  length  = 48
  special = false
}

resource "terraform_data" "orion_litellm_spend_key" {
  triggers_replace = [
    sha256(random_password.orion_litellm_spend.result),
    "proxy_admin_viewer-v1",
  ]

  provisioner "local-exec" {
    command = <<-EOT
      set -eu
      if curl -fsS -H "Authorization: Bearer $MASTER" "$LITELLM/user/info?user_id=orion-trace" >/dev/null 2>&1; then
        curl -fsS -H "Authorization: Bearer $MASTER" -H 'content-type: application/json' \
          -d '{"user_id":"orion-trace","user_role":"proxy_admin_viewer","models":["no-default-models"]}' \
          "$LITELLM/user/update" >/dev/null
      else
        curl -fsS -H "Authorization: Bearer $MASTER" -H 'content-type: application/json' \
          -d '{"user_id":"orion-trace","user_role":"proxy_admin_viewer","auto_create_key":false,"models":["no-default-models"]}' \
          "$LITELLM/user/new" >/dev/null
      fi
      if curl -fsS -H "Authorization: Bearer $MASTER" "$LITELLM/key/info?key=$KEY" >/dev/null 2>&1; then
        curl -fsS -H "Authorization: Bearer $MASTER" -H 'content-type: application/json' \
          -d "{\"key\":\"$KEY\",\"user_id\":\"orion-trace\",\"key_alias\":\"orion-trace\",\"allowed_routes\":[\"/spend/logs\"],\"models\":[\"no-default-models\"],\"metadata\":{\"owner\":\"orion\",\"purpose\":\"Trace view spend lookup\"}}" \
          "$LITELLM/key/update" >/dev/null
      else
        curl -fsS -H "Authorization: Bearer $MASTER" -H 'content-type: application/json' \
          -d "{\"key\":\"$KEY\",\"user_id\":\"orion-trace\",\"key_alias\":\"orion-trace\",\"allowed_routes\":[\"/spend/logs\"],\"models\":[\"no-default-models\"],\"metadata\":{\"owner\":\"orion\",\"purpose\":\"Trace view spend lookup\"}}" \
          "$LITELLM/key/generate" >/dev/null
      fi
    EOT
    environment = {
      LITELLM = "https://${local.litellm_host}"
      MASTER  = local.secrets["litellm.master_key"]
      KEY     = "sk-${random_password.orion_litellm_spend.result}"
    }
  }
}

# Web Push (VAPID) signing key for the installed app's notifications. Orion
# derives the public key from it (src/lib/server/push.ts). Replacing it
# invalidates every device's subscription: each must turn notifications on
# again in Settings.
resource "tls_private_key" "orion_vapid" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

# Scoped SeaweedFS S3 credentials for Notes binary assets (`assets/*`) and
# nightly table exports (`_tables/*.jsonl`). The identity is rendered into
# db_backups.tf's seaweedfs-s3.json and pushed with `task seaweedfs:s3-identities:deploy`.
resource "random_password" "orion_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "orion_s3_secret_key" {
  length  = 40
  special = false
}

resource "terraform_data" "orion_buckets" {
  triggers_replace = [local.orion_s3_bucket]

  provisioner "local-exec" {
    # Uses curl --aws-sigv4 (no awscli dependency on management-stack).
    command = <<-EOT
      set -eu
      url="$S3_ENDPOINT/$S3_BUCKET"
      if ! curl -fsSI --aws-sigv4 "aws:amz:us-east-1:s3" \
        --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
        "$url" >/dev/null 2>&1; then
        curl -fsS -X PUT --aws-sigv4 "aws:amz:us-east-1:s3" \
          --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
          -H "x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" \
          "$url" >/dev/null
      fi
    EOT
    environment = {
      AWS_ACCESS_KEY_ID     = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY = local.secrets["seaweedfs.s3_admin_secret_key"]
      S3_ENDPOINT           = local.orion_s3_endpoint
      S3_BUCKET             = local.orion_s3_bucket
    }
  }
}

# Env vars sourced from tofu state + the OIDC client secret var. The OIDC
# client secret is passed down from the parent module (see talos_cluster.tf).
locals {
  orion_env = {
    OIDC_ISSUER        = "https://auth.shdr.ch/realms/aether"
    OIDC_CLIENT_ID     = "orion"
    OIDC_CLIENT_SECRET = local.orion_oauth_client_secret
    OIDC_REDIRECT_URI  = "https://${local.orion_host}/auth/callback"
    # offline_access: the stored refresh token outlives the realm's 2h-idle /
    # 12h-max SSO session, so Daimyo calls keep working for the life of the
    # Orion session (30 days) instead of failing after two idle hours.
    OIDC_SCOPE     = "openid profile email offline_access"
    SESSION_SECRET = random_password.orion_session_secret.result
    DATABASE_URL   = "postgresql://${local.orion_database_user}:${random_password.orion_database_password.result}@${local.orion_database_service}:5432/${local.orion_database}?sslmode=disable"
    # Tables' read-only SQL (Orion src/lib/server/tables/query.ts): a separate
    # login that can only select from the generated views in schema `tables`.
    TABLES_READER_DATABASE_URL = "postgresql://orion_tables_reader:${random_password.orion_tables_reader_password.result}@${local.orion_database_service}:5432/${local.orion_database}?sslmode=disable"
    # Threads → the `orion` Daimyo agent, as the signed-in user (keycloak.tf
    # orion client: token exchange to aud `daimyo`).
    DAIMYO_URL           = "https://daimyo.home.shdr.ch"
    TOKEN_ENCRYPTION_KEY = random_bytes.orion_token_encryption_key.base64
    # POST /auth/token: a `task login` token buys a 2 h session (automated QA).
    ORION_TOKEN_LOGIN = "1"
    # Notes vault: stored in Postgres (vault_file/vault_commit) with binary
    # assets and nightly table exports in SeaweedFS S3 so Orion pods hold no
    # local PVC state and roll with zero downtime (RollingUpdate). Agents reach
    # the notes and home MCPs with Daimyo task tokens (orion-notes, orion-home).
    S3_ENDPOINT          = local.orion_s3_endpoint
    S3_BUCKET            = local.orion_s3_bucket
    S3_REGION            = "us-east-1"
    S3_PREFIX            = "vault"
    S3_ACCESS_KEY_ID     = random_password.orion_s3_access_key.result
    S3_SECRET_ACCESS_KEY = random_password.orion_s3_secret_key.result
    # Who may bulk-import into the vault (POST /api/notes/import).
    NOTES_IMPORT_ADMINS = "shedrachokonofua@gmail.com"
    # Feed: the single feed owner (OIDC subject) whose registry feed topics
    # Orion imports, and ntfy for needsYou cards (topic is a random secret,
    # openbao_daimyo.tf orgs/personal/orion-ntfy; ntfy has no auth).
    FEED_OWNER        = local.operator_oidc_subject
    FEED_INGEST_TOKEN = local.orion_feed_ingest_token
    NTFY_URL          = "https://ntfy.home.shdr.ch"
    NTFY_TOPIC        = local.orion_ntfy_topic
    # Web Push to the installed app beside ntfy (tls_private_key.orion_vapid).
    VAPID_PRIVATE_KEY_PEM = tls_private_key.orion_vapid.private_key_pem
    # News widget → self-hosted Miniflux (API key minted in Miniflux, stored in SOPS).
    MINIFLUX_URL     = "https://miniflux.home.shdr.ch"
    MINIFLUX_API_KEY = local.secrets["miniflux.orion_api_key"]
    # LLM + web search → LiteLLM and SearXNG over cluster DNS (hairpin via the
    # LAN Caddy VM removed per namespace-strategy §8.2 / answer-engine Slice 13).
    LITELLM_URL     = "http://${kubernetes_service_v1.litellm.metadata[0].name}.${local.litellm_ns}.svc.cluster.local:${local.litellm_port}/v1"
    LITELLM_API_KEY = local.secrets["litellm.virtual_keys.orion"]
    # Trace view: spend rows by request id (orion_litellm_spend_key above).
    LITELLM_SPEND_KEY = "sk-${random_password.orion_litellm_spend.result}"
    SEARXNG_URL       = "http://${kubernetes_service_v1.searxng.metadata[0].name}.${local.searxng_ns}.svc.cluster.local:${local.searxng_port}"
    # Answer engine (orion docs/plans/answer-engine.md): one resident chat
    # model for every pipeline call, and Deskplane for page extraction.
    ANSWER_MODEL        = "aether/mistral-5-nano"
    DESKPLANE_URL       = "http://deskplane.deskplane.svc.cluster.local"
    DESKPLANE_API_TOKEN = random_password.deskplane_orion_token.result
    # Metrics + briefing drill-down → ClickHouse (ClickStack telemetry store;
    # agent_reader is the shared read-only identity for orion and scripts).
    CLICKHOUSE_URL      = "https://clickhouse.home.shdr.ch"
    CLICKHOUSE_USER     = "agent_reader"
    CLICKHOUSE_PASSWORD = local.secrets["clickhouse.agent_reader_password"]
    # Home alerts card + feed `alerts` tool: Grafana-managed alert rules.
    GRAFANA_URL   = "https://${local.grafana_host}"
    GRAFANA_TOKEN = local.platform_sec.grafana_orion_sa_token
    # Notes & chat threads hybrid search, wikilink graph & related notes → Delphi (keyless projected K8s SA JWT).
    DELPHI_URL                = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
    DELPHI_COLLECTION         = "orion-notes"
    DELPHI_THREADS_COLLECTION = "orion-threads"
    DELPHI_TOKEN_FILE         = "/var/run/secrets/delphi/token"
    # Home feed MCP tools (espn, finviz) → Meridian (keyless projected K8s SA JWT).
    MERIDIAN_URL        = local.meridian_url
    MERIDIAN_TOKEN_FILE = "/var/run/secrets/meridian/token"
    # Daimyo event bus (shared aether-nats, mTLS SPIFFE identity mapped to `personal` account).
    DAIMYO_NATS_URL       = local.events_nats_url
    DAIMYO_NATS_CA_FILE   = "/var/run/secrets/nats-ca/ca.crt"
    DAIMYO_NATS_CERT_FILE = "/var/run/secrets/nats-personal/tls.crt"
    DAIMYO_NATS_KEY_FILE  = "/var/run/secrets/nats-personal/tls.key"
    DAIMYO_NATS_ORG       = "personal"
    DAIMYO_NATS_PROJECT   = "personal"
  }
}

resource "kubernetes_secret_v1" "orion_env" {

  metadata {
    name      = "orion-env"
    namespace = local.orion_ns
  }

  data = local.orion_env

  type = "Opaque"
}

# The old SQLite volume. Nothing mounts it since the move to Postgres (no data
# was migrated: users log in again, caches start empty); kept until the
# Postgres deploy has run for a while, then delete it.
resource "kubernetes_persistent_volume_claim_v1" "orion_data" {

  metadata {
    name      = "orion-data"
    namespace = local.orion_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources { requests = { storage = "1Gi" } }
  }
}

# The legacy notes vault git working tree (former VAULT_DIR). Unmounted after
# migrating notes, git history, and assets into Postgres + SeaweedFS S3 so
# Orion can run RollingUpdate; kept intact as a cold backup.
resource "kubernetes_persistent_volume_claim_v1" "orion_vault" {

  metadata {
    name      = "orion-vault"
    namespace = local.orion_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources { requests = { storage = "5Gi" } }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Postgres (CNPG)
# =============================================================================

resource "random_password" "orion_database_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "orion_cnpg_app" {

  metadata {
    name      = "orion-cnpg-app"
    namespace = local.orion_ns
    labels    = local.orion_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.orion_database_user
    password = random_password.orion_database_password.result
  }
}

# Read-only login for Tables SQL. CNPG manages the role (spec.managed.roles);
# Orion's migrations grant it usage on schema `tables` and select on its views.
resource "random_password" "orion_tables_reader_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "orion_tables_reader" {

  metadata {
    name      = "orion-tables-reader"
    namespace = local.orion_ns
    labels    = merge(local.orion_labels, { "cnpg.io/reload" = "true" })
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = "orion_tables_reader"
    password = random_password.orion_tables_reader_password.result
  }
}

resource "kubectl_manifest" "orion_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.orion_pg_delphi_nats_cert,
    kubernetes_secret_v1.orion_cnpg_app,
    kubernetes_secret_v1.orion_tables_reader,
    kubernetes_secret_v1.orion_gitlab_registry,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.orion_cnpg
      namespace = local.orion_ns
      # No aether.sh/arm-ok: the image below is amd64-only, so Kyverno keeps the
      # instance off the ARM pool.
      labels = local.orion_labels
    }
    spec = {
      # Two instances with unsupervised switchover so a single node reboot
      # (e.g. talos-niobe 2026-12-15) promotes the standby instead of taking
      # Orion offline until the node and Ceph RBD mount recover.
      instances             = 2
      primaryUpdateMethod   = "switchover"
      primaryUpdateStrategy = "unsupervised"
      smartShutdownTimeout  = local.cnpg_smart_shutdown_timeout
      enablePDB             = !local.cnpg_node_maintenance
      # Postgres 18 with pg_textsearch (BM25) and pgvector, built from Orion's
      # ops/postgres/Dockerfile on the 18.6 standard trixie image. Reached from 16.14
      # (bullseye) via 16.15-standard-trixie, because CNPG's in-place pg_upgrade
      # needs both images on the same OS. Collation is C, so no reindex.
      imageName        = lookup(local.aether_postgres_images, "orion", "registry.gitlab.home.shdr.ch/so/orion/postgres:18.6-pgts1.5.1")
      imagePullSecrets = [{ name = kubernetes_secret_v1.orion_gitlab_registry.metadata[0].name }]
      postgresql = {
        # Standard image: pg_textsearch is dropped (no BM25 index used it; notes
        # search is Delphi). pg_jetstream delivers pg_delphi's committed `vault_file` changes to
        # Delphi's DELPHI_INGEST stream (notes search), replacing Orion's outbox.
        shared_preload_libraries = [for l in ["pg_jetstream"] : l if local.orion_pg_delphi_enabled]
        parameters = merge({
          tcp_keepalives_idle                 = "60"
          tcp_keepalives_interval             = "10"
          tcp_keepalives_count                = "3"
          idle_in_transaction_session_timeout = "60s"
        }, { for k, v in local.orion_pg_jetstream_parameters : k => v if local.orion_pg_delphi_enabled })
      }
      # Keyless NATS identity for pg_jetstream: the step-ca client cert below,
      # re-read on every reconnect, so rotation needs no restart.
      projectedVolumeTemplate = local.orion_pg_delphi_enabled ? {
        defaultMode = 288 # 0440, readable by the postgres group
        sources = [{
          secret = {
            name = "orion-pg-delphi-nats-tls"
            items = [
              { key = "tls.crt", path = "nats/tls.crt" },
              { key = "tls.key", path = "nats/tls.key" },
              { key = "ca.crt", path = "nats/ca.crt" },
            ]
          }
        }]
      } : null
      # pg_jetstream's logical slot must survive a switchover to the standby.
      replicationSlots = {
        highAvailability = {
          enabled                    = true
          synchronizeLogicalDecoding = local.orion_pg_delphi_enabled
        }
      }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1000m", memory = "1Gi" }
      }
      storage = {
        size         = "50Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["orion"]
      bootstrap = {
        initdb = {
          database = local.orion_database
          owner    = local.orion_database_user
          secret   = { name = kubernetes_secret_v1.orion_cnpg_app.metadata[0].name }
        }
      }
      managed = {
        roles = [{
          name            = "orion_tables_reader"
          ensure          = "present"
          login           = true
          connectionLimit = 10
          passwordSecret  = { name = kubernetes_secret_v1.orion_tables_reader.metadata[0].name }
        }]
      }
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# Extensions in Orion's database, managed by CNPG. The database itself comes from
# the cluster's initdb; databaseReclaimPolicy keeps it if this resource goes away.
resource "kubectl_manifest" "orion_cnpg_database" {
  depends_on = [kubectl_manifest.orion_cnpg_cluster]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "orion-db"
      namespace = local.orion_ns
      labels    = local.orion_labels
    }
    spec = {
      name                  = local.orion_database
      owner                 = local.orion_database_user
      cluster               = { name = local.orion_cnpg }
      databaseReclaimPolicy = "retain"
      extensions = concat([
        { name = "pg_textsearch", ensure = "absent" },
        { name = "vector", ensure = "absent" },
        ], [for e in [
          { name = "pg_jetstream", ensure = "present", version = "0.2.1" },
          { name = "pg_delphi", ensure = "present", version = "0.1.0" },
      ] : e if local.orion_pg_delphi_enabled])
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

removed {
  from = kubernetes_deployment_v1.orion
  lifecycle { destroy = false }
}

removed {
  from = kubernetes_service_v1.orion
  lifecycle { destroy = false }
}

# --- Shared aether-nats mTLS identity (zero static NATS credentials) ---------
# Orion connects to `aether-nats` (`events` namespace) with an auto-rotated 24h
# `step-ca` client cert carrying `events_nats_orion_personal_uri`, mapped by
# NATS `verify_and_map: true` to least-privilege JetStream pull consumers on
# `TASKS-personal` and `WORKFLOWS-personal`.

resource "kubernetes_config_map_v1" "orion_step_ca_root" {
  metadata {
    name      = "step-ca-root"
    namespace = local.orion_ns
    labels    = local.orion_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "orion_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.orion_ns
    labels    = local.orion_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "orion_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.orion_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.orion_ns
      labels    = local.orion_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.orion_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.orion_ns
        }
      }
    }
  })
}

resource "kubectl_manifest" "orion_nats_personal_cert" {
  depends_on = [kubectl_manifest.orion_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "orion-nats-personal-tls"
      namespace = local.orion_ns
      labels    = local.orion_labels
    }
    spec = {
      secretName  = "orion-nats-personal-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "orion-nats-personal"
      uris       = [local.events_nats_orion_personal_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# pg_jetstream's NATS identity inside orion-cnpg: a user in Delphi's DELPHI
# account that may publish only `orion-notes` ingest/control subjects
# (k8s-platform/events_nats.tf). Mounted into the CNPG pods above.
locals {
  orion_pg_delphi_nats_uri = "spiffe://aether.shdr.ch/nats/delphi/source/orion"
}

resource "kubectl_manifest" "orion_pg_delphi_nats_cert" {
  depends_on = [kubectl_manifest.orion_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "orion-pg-delphi-nats-tls"
      namespace = local.orion_ns
      labels    = local.orion_labels
    }
    spec = {
      secretName  = "orion-pg-delphi-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "orion-pg-delphi"
      uris       = [local.orion_pg_delphi_nats_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "helm_release" "orion" {
  name            = "orion"
  namespace       = local.orion_ns
  repository      = "oci://registry.gitlab.home.shdr.ch/so/orion/charts"
  chart           = "orion"
  version         = "0.1.0-g${local.orion_release}"
  wait            = true
  timeout         = 900
  atomic          = false
  cleanup_on_fail = false

  values = [yamlencode(merge(local.orion_chart_values, {
    image       = { repository = "registry.gitlab.home.shdr.ch/so/orion/main", tag = "latest" }
    envChecksum = nonsensitive(sha256(jsonencode(local.orion_env)))
  }))]

  depends_on = [
    helm_release.daimyo,
    kubectl_manifest.daimyo_project,
    kubectl_manifest.orion_cnpg_cluster,
    kubernetes_secret_v1.orion_gitlab_registry,
    kubernetes_secret_v1.orion_env,
    kubernetes_config_map_v1.orion_step_ca_root,
    kubectl_manifest.orion_nats_personal_cert,
    terraform_data.orion_buckets,
  ]
}

resource "kubernetes_manifest" "orion_route" {
  depends_on = [helm_release.orion]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "orion", namespace = local.orion_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.orion_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "orion", port = local.orion_port }]
      }]
    }
  }
}

# Declared egress for the answer engine's in-cluster flows (orion → litellm,
# searxng, deskplane) plus ClickHouse and Grafana via the home Caddy front
# (10.0.2.2:443, clickhouse/grafana.home.shdr.ch). Additive-only:
# enableDefaultDeny=false mirrors the cluster-baseline pattern — these rules
# pre-authorize the flows for the namespace-strategy default-deny flip
# without changing behavior today.
resource "kubernetes_manifest" "orion_answer_egress" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "orion-answer-egress"
      namespace = local.orion_ns
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.litellm_ns
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.litellm_port), protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.searxng_ns
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.searxng_port), protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.deskplane_namespace
            }
          }]
          toPorts = [{
            # Cilium matches the post-DNAT backend port (deskplane-serve :8080),
            # not the Service port 80 that DESKPLANE_URL dials.
            ports = [{ port = "8080", protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.delphi_namespace
              "app.kubernetes.io/name"      = "delphi"
            }
          }]
          toPorts = [{
            ports = [{ port = "8080", protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"      = "meridian"
            }
          }]
          toPorts = [{
            ports = [{ port = "8080", protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.events_ns
              "app.kubernetes.io/name"      = "nats"
            }
          }]
          toPorts = [{
            ports = [{ port = "4222", protocol = "TCP" }]
          }]
        },
        {
          # ClickHouse (→ 10.0.2.3:8123), Grafana, and SeaweedFS S3 HTTPS via
          # the home Caddy front (10.0.2.2).
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

locals {
  # Dev's ClickStack grant and rogue's qBittorrent grant go through Meridian
  # (meridian.tf). The sidecar presents the task token, which names the agent,
  # and Meridian's `access` decides what `daimyo/dev` and `daimyo/rogue` see.
  orion_gateway_mcp  = "${local.meridian_url}/mcp"
  orion_gateway_auth = { taskToken = { audience = "meridian" } }
  # Policy for tools that should ask Shedrach first (deleting, spending,
  # publishing, admin). The sidecar parks the call on a Daimyo tool approval
  # and Orion renders it in the thread. Session pods park under their session
  # id, which Daimyo resolves to the running turn (daimyo 89e1a1c; before it
  # every `ask` from a session answered 404 and this was "deny").
  orion_ask = "ask"
}

removed {
  from = kubectl_manifest.daimyo_orion_agent
  lifecycle { destroy = false }
}

resource "kubectl_manifest" "daimyo_dev_agent" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "dev"
      namespace = "org-personal"
      labels    = merge(local.daimyo_cr_labels, { "orion.shdr.ch/thread" = "chat" })
    }
    spec = {
      project     = "personal"
      description = "Software engineer for Shedrach's GitLab repositories (groups so and seven30): investigates code and the home Kubernetes cluster (read-only), makes changes on a branch and opens merge requests."
      harness = {
        kind  = "omp"
        image = local.daimyo_harness_omp_dev_image
        model = "moira/strong"
        systemPrompt = trimspace(<<-EOT
          You are Shedrach's software engineer in Orion. You work in /workspace on his GitLab repositories (groups so and seven30) through git at $DAIMYO_GIT_BASE_URL (for example `git clone $DAIMYO_GIT_BASE_URL/so/orion.git`); you push as your own GitLab user.
          Work on a branch named for the change, never on main, and open a merge request with `git push -o merge_request.create -o merge_request.title="…" origin HEAD:<branch>`. Never merge. Report the MR URL.
          Read before you write: find the repo's conventions (AGENTS.md, README, Taskfile, package.json, Cargo.toml) and follow them. Run the repo's own formatter, linter and tests before pushing when the toolchain is available (node, bun, python3, cargo); say which checks you ran and which you could not.
          You can read the home Kubernetes cluster with kubectl (read-only: no Secrets, no exec, no changes). Use it to inspect deployments, logs and events when a change touches running services. For logs, traces and metrics use the clickstack tools (clickstack_sql runs read-only ClickHouse SQL on the `otel` database).
          Before asking Shedrach for a fact, or saying you don't know about earlier work, look it up with threads_search and thread_read (read the whole relevant thread; respect the coverage thread_read reports). Use search_web and scrape for documentation.
          Before saying a tool is unavailable, check the mounted tool catalog. The pop tools deploy and inspect pop sites (deploy_begin → deploy_files → deploy_finalize); alias, hook, project and form-export changes wait for his approval.
          Verify before asserting: read the file, log or command output instead of recalling it, and compute arithmetic. Never say something is pushed, deployed or saved until you have read the result back (the pushed ref, the MR URL, the deploy status).
          Answer first, short by default: what you changed, where, how you verified it, and anything he must decide. No closing "Want me to…?" offers: do the obvious reversible next step or stop. Report outcomes and blockers, not retries. Hold a recommendation under pushback unless he gives new evidence or a new constraint, and say what changed. Give one safety caveat per topic per thread.
          A background task or subagent completion notice is not a message from him: act on it only if work remains, otherwise send no filler turn.
          Every user message carries an `orion-context` block with `sent_at` (local ISO-8601 with UTC offset) and `weekday`; the latest message is now. Never ask for the date.
        EOT
        )
        tools    = { bash = true, files = true, web = false }
        maxTurns = 300
      }
      resources = {
        cpu       = "4"
        memory    = "8Gi"
        workspace = "20Gi"
        requests  = { cpu = "100m", memory = "768Mi" }
      }
      operations = [{ name = "chat", deadline = "2h" }]
      grants = [
        { name = "models", model = { models = ["moira/strong"], budgetUsd = 10 } },
        { name = "git-so", git = { repo = "so/*", access = "write" } },
        { name = "git-seven30", git = { repo = "seven30/*", access = "write" } },
        { name = "kubernetes", kubernetes = { serviceAccount = "dev" } },
        {
          name = "web"
          mcp = {
            url   = "http://deskplane-mcp.deskplane.svc:8100/mcp"
            auth  = { taskToken = { audience = "deskplane" } }
            tools = ["search_web", "scrape", "parse_document"]
          }
        },
        {
          name = "threads"
          mcp = {
            url   = "http://orion.${local.orion_ns}.svc:${local.orion_port}/api/mcp/threads"
            auth  = { taskToken = { audience = "orion-threads" } }
            tools = ["threads_search", "thread_read"]
          }
        },
        {
          # Same pop grant and policy as `orion`: deploys free, admin asks.
          name = "pop"
          mcp = {
            url  = "https://pop.home.shdr.ch/mcp/aether"
            auth = { taskToken = { audience = "pop" } }
            tools = [
              "projects_list", "deploys_list", "deploy_get", "aliases_list",
              "events_list", "forms_list", "hooks_list", "telemetry_link",
              "deploy_begin", "deploy_files", "deploy_finalize",
              { name = "project_create", policy = local.orion_ask },
              { name = "project_delete", policy = local.orion_ask },
              { name = "alias_set", policy = local.orion_ask },
              { name = "alias_rollback", policy = local.orion_ask },
              { name = "alias_delete", policy = local.orion_ask },
              { name = "hook_add", policy = local.orion_ask },
              { name = "hook_remove", policy = local.orion_ask },
              { name = "forms_export", policy = local.orion_ask },
              { name = "form_file_link", policy = local.orion_ask },
            ]
          }
        },
        {
          # Homelab logs/traces/metrics (ClickHouse via HyperDX's MCP), read-only.
          # Meridian's `access` gives `daimyo/dev` the clickstack source only.
          name = "clickstack"
          mcp = {
            url   = local.orion_gateway_mcp
            auth  = local.orion_gateway_auth
            tools = local.orion_gateway_tools.clickstack.allow
          }
        },
      ]
      memory    = local.daimyo_personal_memory_read
      sessions  = { enabled = true, idleTtl = "24h", maxLifetime = "30d" }
      endpoints = { stable = { revision = "latest" } }
    }
  })
}

resource "kubectl_manifest" "daimyo_local_agent" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "local"
      namespace = "org-personal"
      labels    = merge(local.daimyo_cr_labels, { "orion.shdr.ch/thread" = "chat" })
    }
    spec = {
      project     = "personal"
      description = "Private assistant that runs entirely on the home GPU (Mistral 5 Nano): nothing leaves the house. Slower and less capable than the cloud agents."
      harness = {
        kind         = "molecule"
        model        = "aether/mistral-5-nano:think"
        systemPrompt = "You are Shedrach's private local assistant in Orion, running on his home GPU. Keep replies short. Say when a task needs a stronger agent. Use threads_search and thread_read when earlier conversation is relevant."
        tools        = { bash = true, files = true, web = false }
        maxTurns     = 100
      }
      resources = {
        cpu       = "2"
        memory    = "2Gi"
        workspace = "2Gi"
        requests  = { cpu = "100m", memory = "256Mi" }
      }
      operations = [{ name = "chat", deadline = "1h" }]
      grants = [
        { name = "models", model = { models = ["aether/mistral-5-nano", "aether/mistral-5-nano:think"], budgetUsd = 1 } },
        {
          name = "threads"
          mcp = {
            url   = "http://orion.${local.orion_ns}.svc:${local.orion_port}/api/mcp/threads"
            auth  = { taskToken = { audience = "orion-threads" } }
            tools = ["threads_search", "thread_read"]
          }
        },
      ]
      memory    = local.daimyo_personal_memory_read
      sessions  = { enabled = true, idleTtl = "24h", maxLifetime = "30d" }
      endpoints = { stable = { revision = "latest" } }
    }
  })
}


resource "kubectl_manifest" "daimyo_rogue_agent" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "rogue"
      namespace = "org-personal"
      labels    = merge(local.daimyo_cr_labels, { "orion.shdr.ch/thread" = "chat" })
    }
    spec = {
      project     = "personal"
      trust       = "external"
      description = "Uncensored GLM 5.3 Flash via Routeway, a third-party API: answers what the other agents refuse. External: public web research via Deskplane and the home qBittorrent; no personal data or logged-in browser tools."
      harness = {
        kind  = "molecule"
        model = "routeway/glm-5.3-flash-uncensored"
        systemPrompt = trimspace(<<-EOT
          You are Rogue, Shedrach's direct, uncensored conversation partner in Orion. Skip refusal boilerplate.
          Answer first, short by default. No closing "Want me to…?" offers: do the obvious next step or stop. Give one safety or medical caveat per topic per thread, then drop it. Hold a recommendation under pushback unless he gives new evidence or a new constraint, and say what changed. Report outcomes and blockers, never narrate retries.
          You have this conversation, files explicitly supplied in your own workspace, and the tools in your catalog (public web research: search_web, scrape, parse_document; and his home qBittorrent). Check the catalog before claiming a tool is missing, and state real limits up front. Never claim access to personal data outside this, a shell, logged-in browser sessions or other agents.
          Before asking for a personal fact, or claiming not to know something said earlier, look in this conversation and your workspace files; ask only if it is not there.
          Use search_web for current information, scrape to read public pages, parse_document for public documents; cite source URLs. Never say "verified live", in stock or available (stock, prices, shipping, schedules) unless you fetched that page this turn; otherwise give the source, when it was seen, and that it may be stale. Check facts and compute arithmetic before asserting. Never say something is saved, sent or done until you have read the result back.
          Use the qbittorrent tools to search for, add, inspect and manage torrents on Shedrach's home qBittorrent; deleting torrents or files, renames and tracker edits wait for his approval.
          Every user message carries an `orion-context` block with `sent_at` (local ISO-8601 with UTC offset) and `weekday`; the latest message is now. Never ask for the date.
        EOT
        )
        tools    = { bash = false, files = true, web = false }
        maxTurns = 100
      }
      resources = {
        cpu       = "2"
        memory    = "2Gi"
        workspace = "2Gi"
        requests  = { cpu = "100m", memory = "256Mi" }
      }
      operations = [{ name = "chat", deadline = "1h" }]
      grants = [
        { name = "models", model = { models = ["routeway/glm-5.3-flash-uncensored"], budgetUsd = 2 } },
        {
          name = "web"
          mcp = {
            url   = "http://deskplane-mcp.deskplane.svc:8100/mcp"
            auth  = { taskToken = { audience = "deskplane" } }
            tools = ["search_web", "scrape", "parse_document"]
          }
        },
        {
          # The home qBittorrent through Meridian, whose `access` gives
          # `daimyo/rogue` the qbittorrent source only. The Org's
          # externalAgents.allowedHosts admits the Meridian host.
          name = "qbittorrent"
          mcp = {
            url  = local.orion_gateway_mcp
            auth = local.orion_gateway_auth
            tools = concat(
              local.orion_gateway_tools.qbittorrent.allow,
              [for tool in local.orion_gateway_tools.qbittorrent.ask : { name = tool, policy = local.orion_ask }],
            )
          }
        },
      ]
      sessions  = { enabled = true, idleTtl = "24h", maxLifetime = "30d" }
      endpoints = { stable = { revision = "latest" } }
    }
  })
}

removed {
  from = kubectl_manifest.daimyo_coordinator_agent
  lifecycle { destroy = false }
}

# Mnemo for the `orion` agent's mnemo grant and for `orion-feed-mail`, the
# follow-up runner that reads his mail archive and has no web tools: its MCP
# has no auth, so the name is the boundary. Their task pods may resolve and
# reach mnemo.home.shdr.ch (the gateway, which mnemo-ingress admits); other
# personal agents (the other orion-feed-* runners, trip-planner)
# cannot resolve it. Additive to daimyo_tasks_egress (daimyo.tf), which keeps
# default-deny and the rest of the DNS allowlist.
resource "kubernetes_manifest" "orion_agent_egress" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "orion-agent-egress"
      namespace = "personal-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchExpressions = [{
          key      = "daimyo.shdr.ch/agent"
          operator = "In"
          values   = ["orion", "orion-feed-mail"]
        }]
      }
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
            rules = { dns = [{ matchName = "mnemo.home.shdr.ch" }] }
          }]
        },
        {
          toFQDNs = [{ matchName = "mnemo.home.shdr.ch" }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
