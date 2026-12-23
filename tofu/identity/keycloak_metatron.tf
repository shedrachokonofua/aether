# =============================================================================
# Metatron OIDC Clients (aether realm)
# =============================================================================
# Mirrors the Cicada client split in tofu/home/keycloak.tf:
#   1. `metatron` (confidential, service account): Metatron backend -> Daimyo
#      and Cicada APIs (client credentials, aud=daimyo + aud=cicada).
#   2. `metatron-operator` (public, PKCE + device grant): embedded React 19 UI
#      at https://metatron.home.shdr.ch/ui/* and CLI login (aud=metatron +
#      aud=daimyo + realm roles in `groups`).

resource "keycloak_openid_client" "metatron" {
  realm_id  = keycloak_realm.aether.id
  client_id = "metatron"
  name      = "Metatron"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "metatron_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Metatron calls Cicada v2 via `[[service_auth]]` (`aud=cicada-services`,
# disjoint from OperatorAuth `aud=cicada` per §5.4).
resource "keycloak_openid_audience_protocol_mapper" "metatron_cicada_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron.id
  # Keycloak ignores a new name for an existing mapper, so a rename here comes
  # back in every plan. The name is only a label.
  name = "cicada-audience"

  included_client_audience = keycloak_openid_client.cicada_services.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_client" "metatron_operator" {
  realm_id  = keycloak_realm.aether.id
  client_id = "metatron-operator"
  name      = "Metatron (operator)"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true

  root_url = "https://metatron.home.shdr.ch"
  base_url = "https://metatron.home.shdr.ch/ui/"

  valid_redirect_uris = [
    "https://metatron.home.shdr.ch/ui/*",
    "http://127.0.0.1:8080/ui/*",
  ]

  valid_post_logout_redirect_uris = [
    "https://metatron.home.shdr.ch/ui/",
    "http://127.0.0.1:8080/ui/",
  ]

  web_origins = [
    "https://metatron.home.shdr.ch",
    "http://127.0.0.1:8080",
  ]
}

resource "keycloak_openid_client_default_scopes" "metatron_operator_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_operator.id

  default_scopes = [
    "profile",
    "email",
  ]
}

resource "keycloak_openid_audience_protocol_mapper" "metatron_operator_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_operator.id
  name      = "metatron-audience"

  included_client_audience = keycloak_openid_client.metatron.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "metatron_operator_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_operator.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "metatron_operator_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_operator.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# Meridian's token exchange (keycloak.tf) addresses a person's token to
# Metatron.
resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_metatron_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "metatron-audience"

  included_client_audience = keycloak_openid_client.metatron.client_id
  add_to_access_token      = true
}

# =============================================================================
# Metatron Recording Proxy — Synthetic Low-Priv Test Accounts (user-a, user-b)
# =============================================================================
# Credentials stay strictly inside `metatron-recording-proxy` (mounted read-only
# from a Kubernetes Secret); Kata Kali sandboxes select `X-Metatron-Auth-Profile`
# (`user-a` / `user-b` / `anon`) and NEVER see passwords or JWTs. Both accounts
# carry ZERO admin/operator roles to test authenticated IDOR/BOLA/AuthZ safely.

resource "random_password" "metatron_pentest_user_a" {
  length  = 32
  special = false
}

resource "random_password" "metatron_pentest_user_b" {
  length  = 32
  special = false
}

resource "keycloak_user" "metatron_pentest_a" {
  realm_id       = keycloak_realm.aether.id
  username       = "metatron-pentest-a"
  enabled        = true
  email          = "metatron-pentest-a@home.shdr.ch"
  email_verified = true
  first_name     = "Metatron"
  last_name      = "Pentest User A"

  initial_password {
    value     = random_password.metatron_pentest_user_a.result
    temporary = false
  }
}

resource "keycloak_user" "metatron_pentest_b" {
  realm_id       = keycloak_realm.aether.id
  username       = "metatron-pentest-b"
  enabled        = true
  email          = "metatron-pentest-b@home.shdr.ch"
  email_verified = true
  first_name     = "Metatron"
  last_name      = "Pentest User B"

  initial_password {
    value     = random_password.metatron_pentest_user_b.result
    temporary = false
  }
}

resource "keycloak_openid_client" "metatron_proxy_auth" {
  realm_id  = keycloak_realm.aether.id
  client_id = "metatron-proxy-auth"
  name      = "Metatron Recording Proxy (synthetic test auth)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = true
  service_accounts_enabled     = false
  full_scope_allowed           = false
}

resource "keycloak_openid_client_default_scopes" "metatron_proxy_auth_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_proxy_auth.id

  # `basic` puts `sub` in the access token (Keycloak 25+ moved it out of the
  # implicit claims), matching orion_default_scopes.
  default_scopes = [
    "basic",
    "profile",
    "email",
  ]
}

resource "keycloak_openid_audience_protocol_mapper" "metatron_proxy_auth_metatron_aud" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_proxy_auth.id
  name      = "metatron-audience"

  included_client_audience = keycloak_openid_client.metatron.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "metatron_proxy_auth_daimyo_aud" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_proxy_auth.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Adds `orion` audience so synthetic zero-privilege test users (user-a / user-b)
# carry the audience Orion's token-login expects (note: so/orion's POST /auth/token
# also currently checks `azp === 'toolbox'` and uses `orion_session` cookies rather
# than Bearer JWTs on /api/*; zero admin/operator roles are granted here).
resource "keycloak_openid_audience_protocol_mapper" "metatron_proxy_auth_orion_aud" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_proxy_auth.id
  name      = "orion-audience"

  included_client_audience = keycloak_openid_client.orion.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "metatron_proxy_auth_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.metatron_proxy_auth.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}
# Note: `vault_kv_secret_v2.metatron_tailscale_guest_probe` lives in
# `tofu/home/openbao_cloud_secrets.tf` (`core` stack) because it writes a
# Tailscale OAuth secret minted by `core`'s Tailscale provider.
