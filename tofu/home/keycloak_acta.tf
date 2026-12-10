# =============================================================================
# Acta OIDC Client (aether realm — personal browser & activity history archive)
# =============================================================================
# PUBLIC client using OAuth2 Device Authorization Grant for `acta login` on
# workstations (mac-mini, macbook, xps). acta-server validates the access
# token's issuer, `aud: acta`, and `sub` against ACTA_OPERATOR_SUBJECTS — see
# tofu/home/kubernetes/acta.tf.

resource "keycloak_openid_client" "acta" {
  realm_id  = keycloak_realm.aether.id
  client_id = "acta"
  name      = "Acta"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "acta_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.acta.id

  # `basic` carries the `sub` claim; acta authorizes strictly on it.
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_client_optional_scopes" "acta_optional_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.acta.id

  # `offline_access` lets scheduled workstation `acta sync` jobs refresh
  # tokens unattended across reboots without storing static secrets.
  optional_scopes = [
    "offline_access",
  ]
}

# Access tokens issued to this client carry `aud: acta`.
resource "keycloak_openid_audience_protocol_mapper" "acta_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.acta.id
  name      = "acta-audience"

  included_client_audience = keycloak_openid_client.acta.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# Allow Meridian (`meridian-exchange`) to request `aud: acta` via RFC 8693 token
# exchange (human operator calls) and client-credentials discovery (`tools/list`).
resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_acta_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "acta-audience"

  included_client_audience = keycloak_openid_client.acta.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}
