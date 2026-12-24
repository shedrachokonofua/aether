# =============================================================================
# OpenBao Job-Scoped JWT Auth for Management-Stack yuba Apply Pipelines (R8)
# =============================================================================
# Apply jobs on `management-stack` hold zero standing credentials. Each job on
# `so/aether` protected `main` exchanges its GitLab OIDC `id_token` for a
# 15-minute OpenBao token. Only the deployment job of protected `main` gets one,
# and only when shdrch or Cicada started it.

resource "vault_policy" "aether_yuba_apply" {
  name   = "aether-yuba-apply"
  policy = <<-EOT
    # OpenTofu Vault provider creates limited child tokens per run.
    path "auth/token/create" {
      capabilities = ["create", "update"]
    }
    path "auth/token/lookup-self" {
      capabilities = ["read"]
    }
    path "auth/token/revoke-self" {
      capabilities = ["update"]
    }

    # SOPS Transit decryption & key management (identity, k8s-platform, k8s-apps, kestra-flows).
    path "aether/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "sops/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "transit/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "osemu-ehis-farms/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "pki-journal-client/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }

    # OpenBao mounts, auth backends, policies, and KV secrets managed by identity/k8s stacks.
    path "sys/mounts" {
      capabilities = ["read", "list"]
    }
    path "sys/mounts/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "sys/auth" {
      capabilities = ["read", "list"]
    }
    path "sys/auth/*" {
      capabilities = ["create", "read", "update", "delete", "list", "sudo"]
    }
    path "sys/policies/acl" {
      capabilities = ["list"]
    }
    path "sys/policies/acl/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "auth/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "kv/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
  EOT
}

resource "vault_jwt_auth_backend_role" "gitlab_aether_yuba_apply" {
  backend        = vault_jwt_auth_backend.gitlab.path
  role_name      = "aether-yuba-apply"
  role_type      = "jwt"
  token_policies = [vault_policy.aether_yuba_apply.name]
  token_ttl      = 900  # 15 minutes
  token_max_ttl  = 1800 # 30 minutes max

  user_claim        = "user_login"
  bound_claims_type = "string"
  bound_claims = {
    # R8: Exact project path binding — never broad `so/*` wildcard.
    "project_path"  = "so/aether"
    "ref_type"      = "branch"
    "ref"           = "main"
    "ref_protected" = "true"
    # Of the jobs on main, only yuba-apply names this environment.
    "environment" = "aether-prod"
    "user_login"  = "shdrch,cicada"
  }
  bound_audiences = ["https://bao.home.shdr.ch"]
}
