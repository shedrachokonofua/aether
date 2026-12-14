# =============================================================================
# Delphi OIDC Client (aether realm — unified Search, RAG, Graph & Recommend)
# =============================================================================
# Confidential client for delphi.home.shdr.ch (tofu/k8s-apps/delphi.tf) with
# audience mapper `aud: delphi` and RFC 8693 token-exchange audience on
# `meridian-exchange` so Meridian calls Delphi's read-only /mcp as the caller.

resource "keycloak_openid_client" "delphi" {
  realm_id  = keycloak_realm.aether.id
  client_id = "delphi"
  name      = "Delphi"
  enabled   = true

  access_type                               = "CONFIDENTIAL"
  standard_flow_enabled                     = true
  implicit_flow_enabled                     = false
  direct_access_grants_enabled              = false
  service_accounts_enabled                  = true
  oauth2_device_authorization_grant_enabled = true
  full_scope_allowed                        = false

  root_url  = "https://delphi.home.shdr.ch"
  base_url  = "https://delphi.home.shdr.ch"
  admin_url = "https://delphi.home.shdr.ch"

  valid_redirect_uris = [
    "https://delphi.home.shdr.ch/*",
  ]

  valid_post_logout_redirect_uris = [
    "https://delphi.home.shdr.ch/",
  ]

  web_origins = [
    "https://delphi.home.shdr.ch",
    "https://orion.home.shdr.ch",
    "https://mnemo.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "delphi_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.delphi.id

  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_client_optional_scopes" "delphi_optional_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.delphi.id

  optional_scopes = [
    "offline_access",
  ]
}

# Access tokens issued to this client carry `aud: delphi`.
resource "keycloak_openid_audience_protocol_mapper" "delphi_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.delphi.id
  name      = "delphi-audience"

  included_client_audience = keycloak_openid_client.delphi.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# Allow Meridian (`meridian-exchange`) to request `aud: delphi` via RFC 8693
# token exchange (human operator calls) and client-credentials discovery.
resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_delphi_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "delphi-audience"

  included_client_audience = keycloak_openid_client.delphi.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# In-cluster workloads (x-bridge, orion, pharos, mnemo) authenticate to Delphi
# keylessly with projected Kubernetes ServiceAccount JWTs (audience: delphi)
# verified against https://oidc.k8s.home.shdr.ch (configured in delphi.tf).
