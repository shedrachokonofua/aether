# =============================================================================
# Seshi OIDC Client
# =============================================================================
# `seshi login` signs in with the device flow against the aether realm; the
# server (tofu/home/kubernetes/seshi.tf) verifies the ID token. Public client:
# seshi hands its client config to the CLI. Realm roles ride the ID token as
# `groups` so the realm `admin` role makes a seshi admin (auth.oidc.admin_group).

resource "keycloak_openid_client" "seshi" {
  realm_id  = keycloak_realm.aether.id
  client_id = "seshi"
  name      = "Seshi"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  consent_required             = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "seshi_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seshi.id

  # `basic` carries sub; `email` carries email + email_verified (owner_claim).
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "seshi_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seshi.id
  name      = "realm-roles"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}
