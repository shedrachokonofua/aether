# =============================================================================
# pop `[db]`: one Postgres database per app environment (so/pop docs/db.md)
# =============================================================================
# pop-api clones each placement from `pop_template`. The pop_platform extension
# (so/aether-postgres) carries the grants, so pop-api needs no superuser.
#
#   pop_fn_bootstrap  CNPG-managed (pop.tf). Creates pop_data once.
#   pop_data          unmanaged LOGIN CREATEDB CREATEROLE BYPASSRLS. CNPG would
#                     revoke the placement roles a managed role is granted.
#   po_*, pv_*        owner and visitor role per placement. Visitor passwords
#                     derive from the key below.
#
# Apply one step at a time and check it before the next:
#   1. aether_postgres_digests["pop"]: an image with pop_platform (restarts pop)
#   2. pop_data_stage = "template": role, then template database
#   3. pop_api_image_tag, pop_origin_image_tag, pop_chart_release: a build with per-app databases
#   4. pop_data_stage = "enabled": pop-api and pop-origin use it
# Projects opt in with `[db] enabled = true`. Jobs, KV and search: pop_messaging.tf.

locals {
  pop_data_stage   = "enabled" # off, template, enabled
  pop_data_created = local.pop_data_stage != "off"
}

resource "terraform_data" "pop_data_stage" {
  lifecycle {
    precondition {
      condition     = contains(["off", "template", "enabled"], local.pop_data_stage)
      error_message = "Use off, template or enabled."
    }
  }
}

resource "random_password" "pop_data" {
  length  = 32
  special = false
}

# pop-api and pop-origin derive the same visitor passwords from this key.
resource "random_password" "pop_data_key" {
  length  = 64
  special = false
}

resource "kubernetes_secret_v1" "pop_data_admin" {
  metadata {
    name      = "pop-data-admin"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = {
    password = random_password.pop_data.result
    url      = "postgresql://pop_data:${random_password.pop_data.result}@${local.pop_database_host}:5432/postgres?sslmode=disable"
    key      = random_password.pop_data_key.result
  }
}

# No credentials in this URL: origin logs in as one placement's visitor.
resource "kubernetes_secret_v1" "pop_data_visitor" {
  metadata {
    name      = "pop-data-visitor"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = {
    url = "postgresql://${local.pop_database_host}:5432/postgres?sslmode=disable"
    key = random_password.pop_data_key.result
  }
}

# Creates pop_data if it does not exist (idempotent; a rerun is a no-op).
resource "kubernetes_job_v1" "pop_data_role" {
  count      = local.pop_data_created ? 1 : 0
  depends_on = [kubectl_manifest.pop_cnpg_cluster]

  metadata {
    name      = "pop-data-role"
    namespace = local.pop_namespace
  }

  spec {
    backoff_limit = 6
    template {
      metadata { labels = { app = "pop-data-role" } }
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
            SELECT format('CREATE ROLE pop_data LOGIN CREATEDB CREATEROLE BYPASSRLS PASSWORD %L', :'pw')
            WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pop_data') \gexec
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
                name = kubernetes_secret_v1.pop_data_admin.metadata[0].name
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
      # Kyverno owns priorityClassName via namespace-tier defaulting. Without
      # this every plan replaces the immutable Job, which patch mode blocks.
      spec[0].template[0].spec[0].priority_class_name,
      # The role exists after one run. A Postgres image change must not replace it.
      spec[0].template[0].spec[0].container[0].image,
    ]
  }
}

# CNPG installs these as superuser. Clones inherit the extensions and grants.
resource "kubectl_manifest" "pop_data_template" {
  count      = local.pop_data_created ? 1 : 0
  depends_on = [kubernetes_job_v1.pop_data_role]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata   = { name = "pop-template", namespace = local.pop_namespace }
    spec = {
      name                  = "pop_template"
      owner                 = "postgres"
      template              = "template0"
      isTemplate            = true
      cluster               = { name = local.pop_database_cluster }
      databaseReclaimPolicy = "retain"
      extensions = [
        for name in ["pg_lattice", "pg_loro", "pg_ttl_index", "pg_jetstream", "pg_delphi", "pop_platform"] :
        { name = name, ensure = "present" }
      ]
    }
  })
}
