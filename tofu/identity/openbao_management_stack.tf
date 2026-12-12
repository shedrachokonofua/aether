# =============================================================================
# OpenBao Job-Scoped JWT Auth for Bell Apply Pipelines (R8, C11)
# =============================================================================
# Apply jobs on `management-stack` hold zero standing credentials. Each manual
# Play job on `so/aether` protected `main` exchanges its GitLab OIDC
# `id_token` for a 15-minute OpenBao token scoped strictly to apply paths.

resource "vault_policy" "aether_bell_apply" {
  name   = "aether-bell-apply"
  policy = <<-EOT
    # OpenTofu Vault provider creates limited child tokens per resource.
    path "auth/token/create" {
      capabilities = ["update"]
    }

    # SOPS Transit decryption for tofu/ansible runs (R8: aether path only).
    path "aether/decrypt/sops" {
      capabilities = ["update"]
    }
    path "aether/keys/sops" {
      capabilities = ["read"]
    }
    path "sops/decrypt/aether" {
      capabilities = ["update"]
    }
    path "sops/keys/aether" {
      capabilities = ["read"]
    }

    # Read aether-scoped runtime credentials needed by bootstrap apply stacks
    # (`home` and `kestra-flows` per C11).
    path "kv/data/aether/*" {
      capabilities = ["read"]
    }
    path "kv/metadata/aether/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

resource "vault_policy" "aether_bell_plan" {
  name   = "aether-bell-plan"
  policy = <<-EOT
    # OpenTofu Vault provider creates limited child tokens per resource.
    path "auth/token/create" {
      capabilities = ["update"]
    }

    # SOPS Transit decryption for read-only yuba drift plans.
    path "aether/decrypt/sops" {
      capabilities = ["update"]
    }
    path "aether/keys/sops" {
      capabilities = ["read"]
    }

    # Read-only refresh across OpenBao mounts, policies, auth backends, and KV metadata.
    path "sys/mounts" {
      capabilities = ["read"]
    }
    path "sys/mounts/*" {
      capabilities = ["read"]
    }
    path "sys/auth" {
      capabilities = ["read"]
    }
    path "sys/auth/*" {
      capabilities = ["read"]
    }
    path "sys/policies/acl/*" {
      capabilities = ["read", "list"]
    }
    path "auth/*" {
      capabilities = ["read", "list"]
    }
    path "kv/data/*" {
      capabilities = ["read"]
    }
    path "kv/metadata/*" {
      capabilities = ["read", "list"]
    }
    path "transit/keys/*" {
      capabilities = ["read"]
    }
    path "pki-journal-client/*" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "gitlab_aether_bell_plan" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "aether-bell-plan"
  role_type      = "jwt"
  token_policies = [vault_policy.aether_bell_plan.name]
  token_ttl      = 900  # 15 minutes
  token_max_ttl  = 1800 # 30 minutes max

  user_claim        = "user_login"
  bound_claims_type = "string"
  bound_claims = {
    "project_path"  = "so/aether"
    "ref_protected" = "true"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}

resource "vault_jwt_auth_backend_role" "gitlab_aether_bell_apply" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "aether-bell-apply"
  role_type      = "jwt"
  token_policies = [vault_policy.aether_bell_apply.name]
  token_ttl      = 900  # 15 minutes
  token_max_ttl  = 1800 # 30 minutes max

  user_claim        = "user_login"
  bound_claims_type = "string"
  bound_claims = {
    # R8: Exact project path binding — never broad `so/*` wildcard.
    "project_path"  = "so/aether"
    "ref_protected" = "true"
    "user_login"    = "shdrch"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}
