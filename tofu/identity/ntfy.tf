# =============================================================================
# ntfy Declarative Auth Credentials (consumed by notifications-stack,
# monitoring-stack Fleet webhook, and Kubernetes Metatron Core)
# =============================================================================
# ntfy v2.38.3 enforces `auth-default-access = "deny-all"` with declarative
# `NTFY_AUTH_USERS`, `NTFY_AUTH_TOKENS`, and `NTFY_AUTH_ACCESS` rendered from
# OpenBao kv/aether/notifications-stack. Tokens match ntfy's `^tk_[a-z0-9]{29}$`
# format; bcrypt hashes come directly from `random_password.*.bcrypt_hash`.

resource "random_password" "ntfy_shdrch_password" {
  length  = 32
  special = false
}

resource "random_string" "ntfy_shdrch_token_suffix" {
  length  = 29
  upper   = false
  special = false
}

resource "random_password" "ntfy_apprise_password" {
  length  = 32
  special = false
}

resource "random_string" "ntfy_apprise_token_suffix" {
  length  = 29
  upper   = false
  special = false
}

resource "random_password" "ntfy_fleet_password" {
  length  = 32
  special = false
}

resource "random_string" "ntfy_fleet_token_suffix" {
  length  = 29
  upper   = false
  special = false
}

resource "random_password" "ntfy_metatron_password" {
  length  = 32
  special = false
}

resource "random_string" "ntfy_metatron_token_suffix" {
  length  = 29
  upper   = false
  special = false
}

# Dedicated least-privilege OpenBao KV secrets so neither host sees the other's
# credentials and `core` stack requires zero changes.
resource "vault_kv_secret_v2" "notifications_stack_ntfy" {
  mount = vault_mount.kv.path
  name  = "aether/notifications-stack-ntfy"

  data_json = jsonencode({
    ntfy_shdrch_password = random_password.ntfy_shdrch_password.result
    ntfy_shdrch_token    = "tk_${random_string.ntfy_shdrch_token_suffix.result}"
    ntfy_apprise_token   = "tk_${random_string.ntfy_apprise_token_suffix.result}"
    ntfy_auth_users = join(",", [
      "shdrch:${random_password.ntfy_shdrch_password.bcrypt_hash}:admin",
      "apprise:${random_password.ntfy_apprise_password.bcrypt_hash}:user",
      "fleet:${random_password.ntfy_fleet_password.bcrypt_hash}:user",
      "metatron:${random_password.ntfy_metatron_password.bcrypt_hash}:user",
    ])
    ntfy_auth_tokens = join(",", [
      "shdrch:tk_${random_string.ntfy_shdrch_token_suffix.result}:admin",
      "apprise:tk_${random_string.ntfy_apprise_token_suffix.result}:apprise",
      "fleet:tk_${random_string.ntfy_fleet_token_suffix.result}:fleet",
      "metatron:tk_${random_string.ntfy_metatron_token_suffix.result}:metatron",
    ])
    ntfy_auth_access = join(",", [
      "apprise:alerts:wo",
      "apprise:system:wo",
      "apprise:security:wo",
      "fleet:security:wo",
      "metatron:*:wo",
      "*:${random_password.orion_ntfy_topic.result}:wo",
    ])
  })
}

resource "vault_kv_secret_v2" "monitoring_stack_ntfy" {
  mount = vault_mount.kv.path
  name  = "aether/monitoring-stack-ntfy"

  data_json = jsonencode({
    ntfy_fleet_auth_b64 = base64encode("Bearer tk_${random_string.ntfy_fleet_token_suffix.result}")
  })
}
