# =============================================================================
# Seven30 Keycloak Realm — isolated tenant for Seven30 studio runtime identity
# =============================================================================
# Seven30 gets its own runtime realm for studio applications, developer
# tooling, and machine identities. Identity is brokered from the aether realm —
# co-founders click "Login with Aether" and authenticate against their existing
# aether identity. No duplicate accounts, no local passwords in the seven30
# realm.
#
# Architecture:
#   aether realm (identity source)
#     ← OIDC broker ← seven30 realm (apps + tooling + agents)
#                        ↑ managed by Crossplane (scoped admin)

# =============================================================================
# Realm
# =============================================================================

resource "keycloak_realm" "seven30" {
  realm   = "seven30"
  enabled = true

  display_name = "Seven30"

  login_theme   = "keycloak.v2"
  account_theme = "keycloak.v3"
  admin_theme   = "keycloak.v2"
  email_theme   = "keycloak"

  sso_session_idle_timeout = "2h"
  sso_session_max_lifespan = "12h"
  access_token_lifespan    = "24h"
  refresh_token_max_reuse  = 0

  smtp_server {
    from = "no-reply@seven30.xyz"
    host = local.vm.notifications_stack.ip
    port = local.vm.notifications_stack.ports.smtp
  }

  security_defenses {
    brute_force_detection {
      permanent_lockout                = false
      max_login_failures               = 5
      wait_increment_seconds           = 60
      quick_login_check_milli_seconds  = 1000
      minimum_quick_login_wait_seconds = 60
      max_failure_wait_seconds         = 900
      failure_reset_time_seconds       = 43200
    }
  }
}

# =============================================================================
# Auto-redirect to aether IdP (no local login form)
# =============================================================================
# Configure the built-in browser flow's Identity Provider Redirector to
# default to the aether IdP. Users are sent straight to aether — no
# username/password form, no "Login with Aether" button to click.

data "keycloak_authentication_execution" "seven30_browser_idp_redirector" {
  realm_id          = keycloak_realm.seven30.id
  parent_flow_alias = "browser"
  provider_id       = "identity-provider-redirector"
}

resource "keycloak_authentication_execution_config" "seven30_idp_redirector_config" {
  realm_id     = keycloak_realm.seven30.id
  execution_id = data.keycloak_authentication_execution.seven30_browser_idp_redirector.id
  alias        = "aether-redirect"
  config = {
    defaultProvider = "aether"
  }

  depends_on = [keycloak_oidc_identity_provider.aether]
}

# =============================================================================
# Identity Provider — broker to aether realm
# =============================================================================
# Co-founders authenticate against the aether realm. The seven30 realm trusts
# aether's identity and creates linked local users on first login.

# Client in the aether realm that the seven30 IdP uses to authenticate
resource "keycloak_openid_client" "seven30_broker" {
  realm_id  = keycloak_realm.aether.id
  client_id = "seven30-broker"
  name      = "Seven30 Identity Broker"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  valid_redirect_uris = [
    "https://auth.shdr.ch/realms/seven30/broker/aether/endpoint",
  ]

  web_origins = [
    "https://auth.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "seven30_broker_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seven30_broker.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Map aether realm roles → "groups" claim in broker tokens
resource "keycloak_openid_user_realm_role_protocol_mapper" "seven30_broker_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seven30_broker.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# Identity provider in the seven30 realm pointing to aether
resource "keycloak_oidc_identity_provider" "aether" {
  realm        = keycloak_realm.seven30.id
  alias        = "aether"
  display_name = "Login with Aether"
  enabled      = true

  authorization_url = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/auth"
  token_url         = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
  user_info_url     = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/userinfo"
  jwks_url          = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/certs"
  issuer            = "https://auth.shdr.ch/realms/aether"
  logout_url        = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/logout"

  client_id     = keycloak_openid_client.seven30_broker.client_id
  client_secret = keycloak_openid_client.seven30_broker.client_secret

  default_scopes = "openid profile email"
  sync_mode      = "FORCE"
  trust_email    = true
  store_token    = false

  validate_signature = true

  extra_config = {
    "clientAuthMethod" = "client_secret_post"
  }
}

# =============================================================================
# Role Mapping — aether roles → seven30 realm roles
# =============================================================================
# Apps check seven30 realm roles (admin/developer/member) for authorization.
# The roles themselves are Crossplane-managed in the infra repo. These mappers
# assign them based on the aether groups claim on every login (FORCE sync).
#
# No broker-level access gate — if an aether user without a seven30 role
# brokers in, they get no realm role and apps deny access.

resource "keycloak_custom_identity_provider_mapper" "seven30_role_admin" {
  realm                    = keycloak_realm.seven30.id
  name                     = "aether-admin-to-seven30-admin"
  identity_provider_alias  = keycloak_oidc_identity_provider.aether.alias
  identity_provider_mapper = "oidc-role-idp-mapper"

  extra_config = {
    syncMode      = "FORCE"
    claim         = "groups"
    "claim.value" = "admin"
    role          = "admin"
  }
}

resource "keycloak_custom_identity_provider_mapper" "seven30_role_developer" {
  realm                    = keycloak_realm.seven30.id
  name                     = "aether-developer-to-seven30-developer"
  identity_provider_alias  = keycloak_oidc_identity_provider.aether.alias
  identity_provider_mapper = "oidc-role-idp-mapper"

  extra_config = {
    syncMode      = "FORCE"
    claim         = "groups"
    "claim.value" = "seven30-developer"
    role          = "developer"
  }
}

resource "keycloak_custom_identity_provider_mapper" "seven30_role_member" {
  realm                    = keycloak_realm.seven30.id
  name                     = "aether-member-to-seven30-member"
  identity_provider_alias  = keycloak_oidc_identity_provider.aether.alias
  identity_provider_mapper = "oidc-role-idp-mapper"

  extra_config = {
    syncMode      = "FORCE"
    claim         = "groups"
    "claim.value" = "seven30-member"
    role          = "member"
  }
}

# =============================================================================
# s30 CLI — primary runtime client
# =============================================================================
# `s30 login` authenticates directly against the seven30 realm. Audience-scoped
# service tokens are still obtained via token exchange when needed.

resource "keycloak_openid_client" "seven30_cli" {
  realm_id  = keycloak_realm.seven30.id
  client_id = "seven30-cli"
  name      = "s30 CLI"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  consent_required             = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "seven30_cli_default_scopes" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_cli.id

  # `basic` carries the sub claim (Keycloak 25+ moved sub out of the token
  # defaults). Without it, s30 tokens have no sub and Palisade rejects them.
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "seven30_cli_roles" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_cli.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_audience_protocol_mapper" "seven30_cli_self_audience" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_cli.id
  name      = "seven30-cli-audience"

  included_client_audience = keycloak_openid_client.seven30_cli.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

resource "keycloak_identity_provider_token_exchange_scope_permission" "aether_token_exchange" {
  realm_id       = keycloak_realm.seven30.id
  provider_alias = keycloak_oidc_identity_provider.aether.alias

  policy_type = "client"
  clients     = [keycloak_openid_client.seven30_cli.id]
}

# =============================================================================
# Seven30 vcluster kubectl client
# =============================================================================
# Public client for kubectl authentication to the Seven30 vcluster. Tokens come
# from the seven30 realm even though the cluster itself is hosted by Aether.

resource "keycloak_openid_client" "seven30_kubernetes_runtime" {
  realm_id  = keycloak_realm.seven30.id
  client_id = "seven30-kubernetes"
  name      = "Seven30 Kubernetes"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true

  valid_redirect_uris = [
    "http://localhost:8000/*",
    "http://localhost:18000/*",
    "http://127.0.0.1:8000/*",
    "http://127.0.0.1:18000/*",
  ]
}

resource "keycloak_openid_client_default_scopes" "seven30_kubernetes_runtime_default_scopes" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_kubernetes_runtime.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "seven30_kubernetes_runtime_groups" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_kubernetes_runtime.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# Daimyo CLI for the seven30 org (spec §18.3): public device-flow client with
# the daimyo audience so org-seven30 principals authenticate.
resource "keycloak_openid_client" "seven30_daimyo" {
  realm_id  = keycloak_realm.seven30.id
  client_id = "daimyo"
  name      = "Daimyo"
  enabled   = true

  access_type                               = "PUBLIC"
  standard_flow_enabled                     = false
  direct_access_grants_enabled              = false
  implicit_flow_enabled                     = false
  consent_required                          = false
  full_scope_allowed                        = false
  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "seven30_daimyo_default_scopes" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_daimyo.id

  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "seven30_daimyo_roles" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_daimyo.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_audience_protocol_mapper" "seven30_daimyo_audience" {
  realm_id  = keycloak_realm.seven30.id
  client_id = keycloak_openid_client.seven30_daimyo.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.seven30_daimyo.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# =============================================================================
# Crossplane Service Account — master realm for provider init compatibility
# =============================================================================
# The client lives in master (Keycloak provider requires master realm auth for
# initialization). Actual permissions are scoped to the seven30 realm only via
# realm-management client roles — no master admin access.

resource "keycloak_openid_client" "seven30_crossplane" {
  realm_id  = "master"
  client_id = "seven30-crossplane"
  name      = "Seven30 Crossplane Service Account"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
}

# In master realm, Keycloak auto-creates a client named after each child realm
# with admin roles for that realm.
data "keycloak_openid_client" "seven30_realm_client" {
  realm_id  = "master"
  client_id = "seven30-realm"
}

locals {
  # Minimum roles for Crossplane to manage OIDC clients, scopes, permissions,
  # and token exchange in the seven30 realm.
  crossplane_roles = [
    "manage-clients",
    "manage-users",
    "manage-realm",
    "manage-identity-providers",
    "manage-authorization",
  ]
}

resource "keycloak_openid_client_service_account_role" "seven30_crossplane" {
  for_each = toset(local.crossplane_roles)

  realm_id                = "master"
  service_account_user_id = keycloak_openid_client.seven30_crossplane.service_account_user_id
  client_id               = data.keycloak_openid_client.seven30_realm_client.id
  role                    = each.value
}
