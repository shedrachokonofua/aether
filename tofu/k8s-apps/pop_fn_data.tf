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
# pop host image and the NATS ceilings; this file holds the Postgres admin.
# pop_messaging.tf creates the two shared JetStream streams.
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
          image = lookup(local.aether_postgres_images, "pop", local.pop_cnpg_image)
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

  lifecycle {
    ignore_changes = [
      # Same reasons as pop_data_role (pop_data.tf): Kyverno sets the priority
      # class, and the role exists after one run.
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].spec[0].container[0].image,
    ]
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
