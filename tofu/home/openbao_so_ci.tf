# =============================================================================
# OpenBao — Per-Project `so/*` GitLab CI JWT Roles (R8 Hardening)
# =============================================================================
# Replaces the retired overbroad `so-ci` role (`bound_claims_type = "glob"`,
# `project_path = "so/*"`), which allowed ANY repository under the `so/` group
# (including a new `so/metatron` pipeline) to read Kestra and Inquest secrets.
#
# Every role below uses exact string matching (`bound_claims_type = "string"`,
# zero globs) and strictly isolated KV paths:
#   - `inquest-ci`  -> project_path = "so/inquest"       -> kv/aether/{kestra,inquest} ONLY
#   - `aether-ci`   -> project_path = "so/aether/aether" -> kv/aether/ci/* ONLY
#   - `metatron-ci` -> project_path = "so/metatron"      -> kv/metatron/* ONLY
#
# Note: when applying this change, update `so/inquest`'s `.gitlab-ci.yml` role
# name from retired `so-ci` to `inquest-ci`.

# -----------------------------------------------------------------------------
# 1. `inquest-ci` — strictly bound to `so/inquest` (Kestra / Inquest flows)
# -----------------------------------------------------------------------------

resource "vault_policy" "inquest_ci" {
  name   = "inquest-ci"
  policy = <<-EOT
    path "auth/token/create" {
      capabilities = ["update"]
    }

    # Read Inquest / Kestra host credentials for flow apply ONLY
    path "kv/data/aether/kestra" {
      capabilities = ["read"]
    }
    path "kv/metadata/aether/kestra" {
      capabilities = ["read"]
    }
    path "kv/data/aether/inquest" {
      capabilities = ["read"]
    }
    path "kv/metadata/aether/inquest" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "gitlab_inquest_ci" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "inquest-ci"
  role_type      = "jwt"
  token_policies = [vault_policy.inquest_ci.name]
  token_ttl      = 900

  user_claim        = "user_email"
  bound_claims_type = "string"
  bound_claims = {
    "project_path" = "so/inquest"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}

# -----------------------------------------------------------------------------
# 2. `aether-ci` — strictly bound to `so/aether/aether` (exact path, R8)
# -----------------------------------------------------------------------------

resource "vault_policy" "aether_ci" {
  name   = "aether-ci"
  policy = <<-EOT
    path "auth/token/create" {
      capabilities = ["update"]
    }

    # Scoped strictly to aether CI metadata/config paths (no metatron/*, no
    # seven30/*, no attaining/*, no transit decrypt until management-stack CD).
    path "kv/data/aether/ci/*" {
      capabilities = ["read"]
    }
    path "kv/metadata/aether/ci/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "gitlab_aether_ci" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "aether-ci"
  role_type      = "jwt"
  token_policies = [vault_policy.aether_ci.name]
  token_ttl      = 900

  user_claim        = "user_email"
  bound_claims_type = "string"
  bound_claims = {
    "project_path" = "so/aether/aether"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}

# -----------------------------------------------------------------------------
# 3. `metatron-ci` — strictly bound to `so/metatron` (zero access to aether/*)
# -----------------------------------------------------------------------------

resource "vault_policy" "metatron_ci" {
  name   = "metatron-ci"
  policy = <<-EOT
    path "auth/token/create" {
      capabilities = ["update"]
    }

    # Isolated Metatron CI secret prefix ONLY — cannot read kv/data/aether/kestra,
    # kv/data/aether/inquest, or any other kv/data/aether/* path.
    path "kv/data/metatron/*" {
      capabilities = ["read"]
    }
    path "kv/metadata/metatron/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "gitlab_metatron_ci" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "metatron-ci"
  role_type      = "jwt"
  token_policies = [vault_policy.metatron_ci.name]
  token_ttl      = 900

  user_claim        = "user_email"
  bound_claims_type = "string"
  bound_claims = {
    "project_path" = "so/metatron"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}

# -----------------------------------------------------------------------------
# KV Secrets consumed by `inquest-ci` (unchanged)
# -----------------------------------------------------------------------------

resource "vault_kv_secret_v2" "kestra" {
  mount = vault_mount.kv.path
  name  = "aether/kestra"

  data_json = jsonencode({
    basic_auth_username = var.secrets["kestra.basic_auth_username"]
    basic_auth_password = var.secrets["kestra.basic_auth_password"]
    url                 = "https://kestra.home.shdr.ch"
  })
}

resource "vault_kv_secret_v2" "inquest" {
  mount = vault_mount.kv.path
  name  = "aether/inquest"

  data_json = jsonencode({
    webhook_key    = var.secrets["inquest.webhook_key"]
    gitlab_token   = var.secrets["inquest.gitlab_token"]
    gitlab_url     = "https://gitlab.home.shdr.ch"
    gitlab_project = "so/aether/incidents"
  })
}
