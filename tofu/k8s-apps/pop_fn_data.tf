# =============================================================================
# pop function data: per-app Postgres databases and NATS streams
# =============================================================================
# so/pop decisions §42–§45. Functions run untrusted code on shared host pods, so
# isolation lives in Postgres and NATS, not in the host:
#
#   pop_fn_bootstrap  CNPG-managed LOGIN CREATEROLE CREATEDB; only creates
#                     pop_fn_admin (job below), then is unused
#   pop_fn_admin      unmanaged LOGIN CREATEROLE CREATEDB (not superuser);
#                     pop-api creates `fn_<project>` and `fn_<project>__<deploy>`
#                     roles + databases with it. Unmanaged on purpose: CNPG
#                     revokes every membership a managed role does not declare,
#                     and on Postgres 16+ a CREATEROLE role administers only the
#                     roles it holds ADMIN membership in.
#   fn_*              one LOGIN role per app/preview, password HMAC-derived
#                     from pop-fn-db-key (k8s-platform wasmcloud.tf); pg_hba
#                     (pop.tf) admits each only to its own database
#
# The wasmCloud pop host group (k8s-platform wasmcloud.tf) carries the key, the
# pop host image and the NATS ceilings; this file holds the Postgres admin and
# the two shared JetStream streams.
#
# Rollout: set local.pop_host_image (k8s-platform) to the CI-built pop-host
# image, apply k8s-platform, then flip pop_fn_data_enabled here with a pop-api
# image that has fn_data.

locals {
  pop_fn_data_enabled = false
}

resource "random_password" "pop_fn_bootstrap" {
  length  = 32
  special = false
}

resource "random_password" "pop_fn_admin" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "pop_fn_bootstrap_cnpg" {
  metadata {
    name      = "pop-fn-bootstrap-cnpg"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { username = "pop_fn_bootstrap", password = random_password.pop_fn_bootstrap.result }
}

# pop-api: chart fnData.admin -> POP_FN_DB_ADMIN_URL (maintenance db `postgres`).
resource "kubernetes_secret_v1" "pop_fn_db_admin" {
  metadata {
    name      = "pop-fn-db-admin"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = {
    uri = "postgresql://pop_fn_admin:${random_password.pop_fn_admin.result}@${local.pop_database_host}:5432/postgres?sslmode=disable"
  }
}

# Creates pop_fn_admin if it does not exist (idempotent; a rerun is a no-op).
resource "kubernetes_job_v1" "pop_fn_admin" {
  # Held until function data is switched on (see pop_fn_data_enabled).
  count = local.pop_fn_data_enabled ? 1 : 0

  depends_on = [kubectl_manifest.pop_cnpg_cluster]

  metadata {
    name      = "pop-fn-admin"
    namespace = local.pop_namespace
  }

  spec {
    backoff_limit = 6
    template {
      metadata { labels = { app = "pop-fn-admin" } }
      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        node_selector        = { "kubernetes.io/arch" = "amd64" }
        image_pull_secrets { name = kubernetes_secret_v1.pop_gitlab_registry.metadata[0].name }
        container {
          name  = "create"
          image = local.pop_cnpg_image
          command = ["/bin/sh", "-ec", <<-EOT
            psql -v ON_ERROR_STOP=1 -v pw="$ADMIN_PASSWORD" <<'SQL'
            SELECT format('CREATE ROLE pop_fn_admin LOGIN CREATEROLE CREATEDB PASSWORD %L', :'pw')
            WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pop_fn_admin') \gexec
            SQL
          EOT
          ]
          env {
            name  = "PGHOST"
            value = local.pop_database_host
          }
          env {
            name  = "PGDATABASE"
            value = "postgres"
          }
          env {
            name  = "PGUSER"
            value = "pop_fn_bootstrap"
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.pop_fn_bootstrap_cnpg.metadata[0].name
                key  = "password"
              }
            }
          }
          env {
            name = "ADMIN_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.pop_fn_admin_password.metadata[0].name
                key  = "password"
              }
            }
          }
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
    update = "10m"
  }
}

resource "kubernetes_secret_v1" "pop_fn_admin_password" {
  metadata {
    name      = "pop-fn-admin-password"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { password = random_password.pop_fn_admin.result }
}

# Shared JetStream streams in the POP_DATA account, created with the pop host
# group's own data-plane identity (wasmcloud-data-tls; the account has no
# per-user restrictions, the host plugin enforces per-app subjects). The
# wasmcloud:nats interface cannot create streams, so pop does not either.
# Sizes stay inside POP_DATA's 128 MiB file budget (events_nats.tf).
resource "kubernetes_job_v1" "pop_fn_streams" {
  # Held until function data is switched on (see pop_fn_data_enabled).
  count = local.pop_fn_data_enabled ? 1 : 0

  metadata {
    name      = "pop-fn-streams"
    namespace = local.pop_namespace
  }

  spec {
    backoff_limit = 6
    template {
      metadata { labels = { app = "pop-fn-streams" } }
      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        container {
          name  = "streams"
          image = "natsio/nats-box:0.18.0"
          command = ["/bin/sh", "-ec", <<-EOT
            ensure() {
              nats stream info "$1" >/dev/null 2>&1 && return 0
              nats stream add "$1" --subjects "$2" --storage file --retention limits \
                --discard old --replicas 1 --max-bytes "$3" --max-age "$4" \
                --max-msg-size 1048576 --dupe-window 2m --defaults
            }
            ensure POP 'pop.>' 100663296 7d
            ensure POP_PREVIEW 'pop-preview.>' 25165824 1d
          EOT
          ]
          env {
            name  = "NATS_URL"
            value = "tls://aether-nats.events.svc.cluster.local:4222"
          }
          env {
            name  = "NATS_CA"
            value = "/data-cert/ca.crt"
          }
          env {
            name  = "NATS_CERT"
            value = "/data-cert/tls.crt"
          }
          env {
            name  = "NATS_KEY"
            value = "/data-cert/tls.key"
          }
          volume_mount {
            name       = "data-cert"
            mount_path = "/data-cert"
            read_only  = true
          }
        }
        volume {
          name = "data-cert"
          secret { secret_name = "wasmcloud-data-tls" }
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
    update = "10m"
  }
}
