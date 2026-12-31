provider "keycloak" {
  client_id = "admin-cli"
  username  = local.keycloak.admin_username
  password  = local.keycloak.admin_password
  url       = var.keycloak_url
}

# =============================================================================
# Master Realm - Admin Users & Service Accounts
# =============================================================================

data "keycloak_role" "master_admin" {
  realm_id = "master"
  name     = "admin"
}

resource "keycloak_user" "shdrch_master" {
  realm_id       = "master"
  username       = "shdrch"
  enabled        = true
  email          = local.keycloak.shdrch_email
  email_verified = true
  first_name     = "Shedrach"
  last_name      = "Okonofua"

  # Prompt to configure MFA on next login
  required_actions = ["CONFIGURE_TOTP"]

  initial_password {
    value     = local.keycloak.shdrch_initial_password
    temporary = true
  }

  lifecycle {
    ignore_changes = [initial_password, required_actions]
  }
}

resource "keycloak_user_roles" "shdrch_master_admin" {
  realm_id = "master"
  user_id  = keycloak_user.shdrch_master.id
  role_ids = [data.keycloak_role.master_admin.id]
}

resource "keycloak_openid_client" "gitlab_ci" {
  realm_id  = "master"
  client_id = "gitlab-ci"
  name      = "GitLab CI Service Account"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
}

resource "keycloak_openid_client_service_account_realm_role" "gitlab_ci_admin" {
  realm_id                = "master"
  service_account_user_id = keycloak_openid_client.gitlab_ci.service_account_user_id
  role                    = "admin"
}

resource "keycloak_realm" "aether" {
  realm   = "aether"
  enabled = true

  display_name = "Aether"

  login_theme   = "keycloak.v2"
  account_theme = "keycloak.v3"
  admin_theme   = "keycloak.v2"
  email_theme   = "keycloak"

  sso_session_idle_timeout = "2h"
  sso_session_max_lifespan = "12h"
  access_token_lifespan    = "5m"
  refresh_token_max_reuse  = 0
  password_policy          = "length(12) and notUsername"

  # Client authentication flow with the federated-jwt execution added
  # (keycloak_cloud_audit.tf) — the built-in `clients` flow predates the
  # feature and cannot be extended in place.
  client_authentication_flow = keycloak_authentication_flow.clients_federated.alias

  web_authn_passwordless_policy {
    relying_party_entity_name = "keycloak"
    require_resident_key      = "Yes"
    # Keycloak 26.7 replaced require_resident_key with discoverable_credential
    # and migrated "Yes" to "required"; without this an apply resets it.
    discoverable_credential           = "required"
    user_verification_requirement     = "required"
    passwordless_passkeys_enabled     = true
    avoid_same_authenticator_register = false
  }

  smtp_server {
    from = "no-reply@shdr.ch"
    host = local.vm.notifications_stack.ip
    port = local.vm.notifications_stack.ports.smtp
  }

  # Brute force detection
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

# User Profile configuration - defines which attributes appear in user forms
resource "keycloak_realm_user_profile" "aether" {
  realm_id = keycloak_realm.aether.id

  attribute {
    name         = "username"
    display_name = "Username"

    permissions {
      view = ["admin", "user"]
      edit = ["admin"]
    }

    validator {
      name = "length"
      config = {
        min = 3
        max = 255
      }
    }

    validator {
      name = "username-prohibited-characters"
    }

    validator {
      name = "up-username-not-idn-homograph"
    }
  }

  attribute {
    name         = "email"
    display_name = "Email"

    required_for_roles = ["user"]

    permissions {
      view = ["admin", "user"]
      edit = ["admin", "user"]
    }

    validator {
      name = "email"
    }

    validator {
      name = "length"
      config = {
        max = 255
      }
    }
  }

  attribute {
    name         = "firstName"
    display_name = "First name"

    required_for_roles = ["user"]

    permissions {
      view = ["admin", "user"]
      edit = ["admin", "user"]
    }

    validator {
      name = "length"
      config = {
        max = 255
      }
    }

    validator {
      name = "person-name-prohibited-characters"
    }
  }

  attribute {
    name         = "lastName"
    display_name = "Last name"

    required_for_roles = ["user"]

    permissions {
      view = ["admin", "user"]
      edit = ["admin", "user"]
    }

    validator {
      name = "length"
      config = {
        max = 255
      }
    }

    validator {
      name = "person-name-prohibited-characters"
    }
  }
}

# =============================================================================
# Aether Realm - MFA Configuration
# =============================================================================

# Enable MFA options (available to all, required for admins)
resource "keycloak_required_action" "configure_otp" {
  realm_id       = keycloak_realm.aether.id
  alias          = "CONFIGURE_TOTP"
  enabled        = true
  default_action = false
}

resource "keycloak_required_action" "webauthn_register" {
  realm_id       = keycloak_realm.aether.id
  alias          = "webauthn-register"
  enabled        = true
  default_action = false
}

resource "keycloak_required_action" "webauthn_register_passwordless" {
  realm_id       = keycloak_realm.aether.id
  alias          = "webauthn-register-passwordless"
  enabled        = true
  default_action = false
}

resource "keycloak_authentication_bindings" "aether_browser" {
  realm_id     = keycloak_realm.aether.id
  browser_flow = "browser"
}

# =============================================================================
# Aether Realm - Roles
# =============================================================================

resource "keycloak_role" "admin" {
  realm_id    = keycloak_realm.aether.id
  name        = "admin"
  description = "Full administrator access to all services"
}

resource "keycloak_role" "grafana_editor" {
  realm_id    = keycloak_realm.aether.id
  name        = "grafana-editor"
  description = "Grafana Editor"
}

resource "keycloak_role" "grafana_viewer" {
  realm_id    = keycloak_realm.aether.id
  name        = "grafana-viewer"
  description = "Grafana Viewer"
}

resource "keycloak_role" "openwebui_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "openwebui-user"
  description = "Open WebUI User"
}

resource "keycloak_role" "immich_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "immich-user"
  description = "Immich User"
}

resource "keycloak_role" "nextcloud_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "nextcloud-user"
  description = "Nextcloud User"
}

# =============================================================================
# Aether Realm - Application Users
# =============================================================================

resource "keycloak_user" "shdrch_aether" {
  realm_id       = keycloak_realm.aether.id
  username       = "shdrch"
  enabled        = true
  email          = local.keycloak.shdrch_email
  email_verified = true
  first_name     = "Shedrach"
  last_name      = "Okonofua"

  # Prompt to configure MFA on next login
  required_actions = ["webauthn-register-passwordless", "CONFIGURE_TOTP"]

  initial_password {
    value     = local.keycloak.shdrch_initial_password
    temporary = true
  }

  lifecycle {
    ignore_changes = [initial_password, required_actions]
  }
}

# Realm built-in role; needed for refresh tokens that outlive the SSO session
# (Colony MCP clients and headless agents request offline_access). This
# resource is exhaustive, so default-roles-aether does not apply here.
data "keycloak_role" "aether_offline_access" {
  realm_id = keycloak_realm.aether.id
  name     = "offline_access"
}

resource "keycloak_user_roles" "shdrch_aether_roles" {
  realm_id = keycloak_realm.aether.id
  user_id  = keycloak_user.shdrch_aether.id
  role_ids = [
    keycloak_role.admin.id,
    keycloak_role.dns_admin.id,
    data.keycloak_role.aether_offline_access.id,
    keycloak_role.pop_admin["aether"].id,
    keycloak_role.pop_deploy["aether"].id,
    keycloak_role.pop_create["aether"].id,
  ]
}

# =============================================================================
# Aether Realm - OIDC Clients
# =============================================================================

resource "keycloak_openid_client" "grafana" {
  realm_id  = keycloak_realm.aether.id
  client_id = "grafana"
  name      = "Grafana"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = true
  full_scope_allowed           = false

  root_url  = "https://grafana.home.shdr.ch"
  base_url  = "https://grafana.home.shdr.ch"
  admin_url = "https://grafana.home.shdr.ch"

  valid_redirect_uris = [
    "https://grafana.home.shdr.ch/login/generic_oauth",
  ]

  web_origins = [
    "https://grafana.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "grafana_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.grafana.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_client" "assay_cockpit" {
  realm_id  = keycloak_realm.aether.id
  client_id = "assay-cockpit"
  name      = "Assay Cockpit"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://assay.home.shdr.ch"
  base_url  = "https://assay.home.shdr.ch"
  admin_url = "https://assay.home.shdr.ch"

  valid_redirect_uris = [
    "https://assay.home.shdr.ch/auth/callback",
  ]

  web_origins = [
    "https://assay.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "assay_cockpit_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.assay_cockpit.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_client" "openwebui" {
  realm_id  = keycloak_realm.aether.id
  client_id = "openwebui"
  name      = "Open WebUI"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://openwebui.home.shdr.ch"
  base_url  = "https://openwebui.home.shdr.ch"
  admin_url = "https://openwebui.home.shdr.ch"

  valid_redirect_uris = [
    "https://openwebui.home.shdr.ch/oauth/oidc/callback",
    "https://ai.shdr.ch/oauth/oidc/callback",
  ]

  web_origins = [
    "https://openwebui.home.shdr.ch",
    "https://ai.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "openwebui_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id

  # `basic` puts `sub` in the access token (Keycloak 25+ moved it out of the
  # implicit claims). pop rejects tokens without `sub`, and Open WebUI forwards
  # this access token to pop through LiteLLM (system_oauth).
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "openwebui_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_client" "immich" {
  realm_id  = keycloak_realm.aether.id
  client_id = "immich"
  name      = "Immich"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://immich.home.shdr.ch"
  base_url  = "https://immich.home.shdr.ch"
  admin_url = "https://immich.home.shdr.ch"

  valid_redirect_uris = [
    "https://immich.home.shdr.ch/auth/login",
    "https://immich.home.shdr.ch/user-settings",
    "app.immich:///oauth-callback",
  ]

  web_origins = [
    "https://immich.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "immich_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.immich.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "immich_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.immich.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Nextcloud OIDC Client (user_oidc app)
# =============================================================================
# Browser flow for the web UI + the official mobile/desktop apps.
# Mobile login uses Login Flow v2 which redirects through the same callback.

resource "keycloak_openid_client" "nextcloud" {
  realm_id  = keycloak_realm.aether.id
  client_id = "nextcloud"
  name      = "Nextcloud"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://nextcloud.shdr.ch"
  base_url  = "https://nextcloud.shdr.ch"
  admin_url = "https://nextcloud.shdr.ch"

  valid_redirect_uris = [
    "https://nextcloud.shdr.ch/apps/user_oidc/code",
    "https://nextcloud.shdr.ch/index.php/apps/user_oidc/code",
    # Keep the old internal hostname valid while clients migrate to the public name.
    "https://nextcloud.home.shdr.ch/apps/user_oidc/code",
    "https://nextcloud.home.shdr.ch/index.php/apps/user_oidc/code",
    # Login Flow v2 final redirect for the iOS/Android app
    "nc://login/server:https://nextcloud.shdr.ch",
    "nc://login/server:https://nextcloud.home.shdr.ch",
  ]

  web_origins = [
    "https://nextcloud.shdr.ch",
    "https://nextcloud.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "nextcloud_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.nextcloud.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "nextcloud_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.nextcloud.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_client" "step_ca" {
  realm_id  = keycloak_realm.aether.id
  client_id = "step-ca"
  name      = "step-ca Certificate Authority"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = true
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true

  valid_redirect_uris = [
    "http://127.0.0.1:10000/*",
  ]
}

resource "keycloak_openid_client_default_scopes" "step_ca_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.step_ca.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "step_ca_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.step_ca.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_client" "gitlab" {
  realm_id  = keycloak_realm.aether.id
  client_id = "gitlab"
  name      = "GitLab"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://gitlab.home.shdr.ch"
  base_url  = "https://gitlab.home.shdr.ch"
  admin_url = "https://gitlab.home.shdr.ch"

  valid_redirect_uris = [
    "https://gitlab.home.shdr.ch/users/auth/openid_connect/callback",
  ]

  web_origins = [
    "https://gitlab.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "gitlab_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.gitlab.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_role" "gitlab_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "gitlab-user"
  description = "Allowed to access GitLab"
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "gitlab_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.gitlab.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Jellyfin OIDC Client (jellyfin-plugin-sso)
# =============================================================================
resource "keycloak_role" "jellyfin_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "jellyfin-user"
  description = "Jellyfin User - allowed to access Jellyfin"
}

resource "keycloak_openid_client" "jellyfin" {
  realm_id  = keycloak_realm.aether.id
  client_id = "jellyfin"
  name      = "Jellyfin"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://tv.shdr.ch"
  base_url  = "https://tv.shdr.ch"
  admin_url = "https://tv.shdr.ch"

  valid_redirect_uris = [
    "https://tv.shdr.ch/sso/OID/redirect/aether",
  ]

  web_origins = [
    "https://tv.shdr.ch",
  ]

  extra_config = {
    "require.pushed.authorization.requests" = "false"
  }
}

resource "keycloak_openid_client_default_scopes" "jellyfin_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.jellyfin.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "jellyfin_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.jellyfin.id
  name      = "realm-roles"

  claim_name          = "realm_access.roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# OpenBao OIDC Client
# =============================================================================

resource "keycloak_openid_client" "openbao" {
  realm_id  = keycloak_realm.aether.id
  client_id = "openbao"
  name      = "OpenBao"
  enabled   = true

  access_type                               = "CONFIDENTIAL"
  standard_flow_enabled                     = true
  implicit_flow_enabled                     = false
  direct_access_grants_enabled              = true
  oauth2_device_authorization_grant_enabled = true
  full_scope_allowed                        = false

  root_url  = "https://bao.home.shdr.ch"
  base_url  = "https://bao.home.shdr.ch"
  admin_url = "https://bao.home.shdr.ch"

  valid_redirect_uris = [
    "https://bao.home.shdr.ch/ui/vault/auth/oidc/oidc/callback",
    "https://bao.home.shdr.ch/oidc/callback",
  ]

  web_origins = [
    "https://bao.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "openbao_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openbao.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "openbao_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openbao.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_audience_protocol_mapper" "openbao_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openbao.id
  name      = "openbao-audience"

  included_client_audience = keycloak_openid_client.openbao.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# =============================================================================
# Ceph RGW OIDC Client (STS)
# =============================================================================
# Public client for device authorization + STS AssumeRoleWithWebIdentity

resource "keycloak_openid_client" "ceph_rgw" {
  realm_id  = keycloak_realm.aether.id
  client_id = "ceph-rgw"
  name      = "Ceph RGW"
  enabled   = true

  # PUBLIC client - device auth doesn't support client secrets
  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "ceph_rgw_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.ceph_rgw.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "ceph_rgw_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.ceph_rgw.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_audience_protocol_mapper" "ceph_rgw_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.ceph_rgw.id
  name      = "ceph-rgw-audience"

  included_client_audience = keycloak_openid_client.ceph_rgw.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# =============================================================================
# Toolbox Client - Unified Developer Login
# =============================================================================
# Public client for device authorization grant (CLI login without browser redirect).
# Used by `task login` to authenticate developers and exchange tokens for:
#   - AWS (via STS AssumeRoleWithWebIdentity)
#   - OpenBao (via JWT auth backend)
#   - step-ca SSH certs (optional, via OIDC provisioner)

resource "keycloak_openid_client" "toolbox" {
  realm_id  = keycloak_realm.aether.id
  client_id = "toolbox"
  name      = "Aether Toolbox"
  enabled   = true

  # PUBLIC client - device auth doesn't support client secrets
  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false # Skip grant screen for trusted client
  full_scope_allowed           = false

  # Device authorization grant - the key feature for CLI auth
  oauth2_device_authorization_grant_enabled = true
}

# Note: Role check happens at downstream systems (OpenBao JWT auth, AWS could use sub claim)
# Keycloak client authorization requires CONFIDENTIAL client which breaks device auth flow

resource "keycloak_openid_client_default_scopes" "toolbox_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.toolbox.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Add realm roles to tokens (for AWS role mapping)
resource "keycloak_openid_user_realm_role_protocol_mapper" "toolbox_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.toolbox.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# Add audience claim for OpenBao JWT auth
resource "keycloak_openid_audience_protocol_mapper" "toolbox_openbao_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.toolbox.id
  name      = "openbao-audience"

  included_client_audience = keycloak_openid_client.openbao.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# Add audience claim for AWS (client ID in STS call)
resource "keycloak_openid_audience_protocol_mapper" "toolbox_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.toolbox.id
  name      = "toolbox-audience"

  included_client_audience = keycloak_openid_client.toolbox.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# Lets Orion exchange a `task login` token for an Orion session (Orion's
# POST /auth/token, ORION_TOKEN_LOGIN): automated QA signs in as you without
# a browser. The exchange requires `orion` in the subject token's audience.
resource "keycloak_openid_audience_protocol_mapper" "toolbox_orion_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.toolbox.id
  name      = "orion-audience"

  included_client_audience = keycloak_openid_client.orion.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# =============================================================================
# x-bridge OIDC client (read-only X/Twitter bridge API, device grant for CLI)
# =============================================================================
# Same shape as toolbox: PUBLIC, device authorization grant only. x-bridge
# validates the access token's issuer, `aud: x-bridge` and `sub` (checked
# against XB_OPERATOR_SUBJECTS) -- see tofu/home/kubernetes/x_bridge.tf.

resource "keycloak_openid_client" "x_bridge" {
  realm_id  = keycloak_realm.aether.id
  client_id = "x-bridge"
  name      = "x-bridge"
  enabled   = true

  # PUBLIC client - device auth doesn't support client secrets
  access_type                  = "PUBLIC"
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true
}

resource "keycloak_openid_client_default_scopes" "x_bridge_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.x_bridge.id

  # `basic` carries the `sub` claim; x-bridge authorizes on it.
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

# Access tokens issued to this client carry `aud: x-bridge`.
resource "keycloak_openid_audience_protocol_mapper" "x_bridge_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.x_bridge.id
  name      = "x-bridge-audience"

  included_client_audience = keycloak_openid_client.x_bridge.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# =============================================================================
# oauth2-proxy OIDC Client (forward_auth for apps without built-in auth)
# =============================================================================
# Used by Caddy forward_auth to protect: BentoPDF, Helios, and internal admin
# UIs without built-in auth (SeaweedFS Filer/Master, Jupyter, Temporal,
# ComfyUI, llama-swap). Restricted to realm `admin` via OAUTH2_PROXY_ALLOWED_ROLES.

resource "keycloak_openid_client" "oauth2_proxy" {
  realm_id  = keycloak_realm.aether.id
  client_id = "oauth2-proxy"
  name      = "OAuth2 Proxy"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  # Callback URLs for each protected domain
  valid_redirect_uris = [
    "https://pdf.shdr.ch/oauth2/callback",
    "https://helios.shdr.ch/oauth2/callback",
    "https://seaweed.home.shdr.ch/oauth2/callback",
    "https://master.seaweed.home.shdr.ch/oauth2/callback",
    "https://jupyter.home.shdr.ch/oauth2/callback",
    "https://temporal.home.shdr.ch/oauth2/callback",
    "https://comfyui.home.shdr.ch/oauth2/callback",
    "https://llama-swap.home.shdr.ch/oauth2/callback",
  ]

  web_origins = [
    "https://*.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "oauth2_proxy_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.oauth2_proxy.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Access tokens issued to oauth2-proxy must carry `aud: oauth2-proxy` so the
# keycloak-oidc provider can validate access tokens when OAUTH2_PROXY_ALLOWED_ROLES
# is enabled (realm_access.roles is already scoped to `admin` in
# keycloak_client_scopes_hardening.tf).
resource "keycloak_openid_audience_protocol_mapper" "oauth2_proxy_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.oauth2_proxy.id
  name      = "oauth2-proxy-audience"

  included_client_audience = keycloak_openid_client.oauth2_proxy.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# =============================================================================
# Technitium DNS OIDC Client (native console SSO, Technitium >= 15.0)
# =============================================================================
# Consumed by scripts/technitium-apply.sh (api/admin/sso/set) on the cluster
# primary; the SSO config then cluster-syncs to ns1 and rama. The client
# secret's single source of truth is sops (technitium.sso_client_secret) -
# read here for Keycloak and seeded once, root-only, at
# /var/lib/technitium-apply/sso_client.secret on the primary (same channel
# as primary.pass). Local Technitium accounts remain the break-glass path.

resource "keycloak_role" "dns_admin" {
  realm_id    = keycloak_realm.aether.id
  name        = "dns_admin"
  description = "Technitium DNS console Administrators via SSO group mapping"
}

resource "keycloak_openid_client" "technitium_dns" {
  realm_id  = keycloak_realm.aether.id
  client_id = "technitium-dns"
  name      = "Technitium DNS"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  client_secret = local.secrets["technitium.sso_client_secret"]

  valid_redirect_uris = [
    "https://dns.home.shdr.ch/sso/callback",
    "https://dns.oci.shdr.ch/sso/callback",
  ]

  web_origins = [
    "https://dns.home.shdr.ch",
    "https://dns.oci.shdr.ch",
  ]
}

# Technitium's ssoGroupMap matches against a "groups" claim; emit realm roles
# under that name (the realm models access as roles, not Keycloak groups).
resource "keycloak_openid_user_realm_role_protocol_mapper" "technitium_dns_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.technitium_dns.id
  name      = "realm-roles-as-groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Fleet SAML Client (osquery management)
# =============================================================================
# Fleet uses SAML (not OIDC) for SSO authentication.
# Used for: Admin access to Fleet osquery management UI

resource "keycloak_saml_client" "fleet" {
  realm_id  = keycloak_realm.aether.id
  client_id = "fleet"
  name      = "Fleet"
  enabled   = true

  sign_documents          = true
  sign_assertions         = true
  include_authn_statement = true

  signature_algorithm     = "RSA_SHA256"
  signature_key_name      = "KEY_ID"
  canonicalization_method = "EXCLUSIVE"

  name_id_format = "email"

  root_url                   = "https://fleet.home.shdr.ch"
  base_url                   = "https://fleet.home.shdr.ch"
  master_saml_processing_url = "https://fleet.home.shdr.ch/api/v1/fleet/sso"

  valid_redirect_uris = [
    "https://fleet.home.shdr.ch/api/v1/fleet/sso/callback",
  ]

  idp_initiated_sso_url_name = "fleet"
}

# =============================================================================
# Kubernetes OIDC Client
# =============================================================================
# Public client for kubectl authentication via kubelogin/oidc-login plugin.
# Supports device authorization grant for CLI login without browser redirect.
# Used for: kubectl access to Talos Kubernetes cluster

resource "keycloak_openid_client" "kubernetes" {
  realm_id  = keycloak_realm.aether.id
  client_id = "kubernetes"
  name      = "Kubernetes"
  enabled   = true

  # PUBLIC client - kubelogin doesn't require client secret
  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  full_scope_allowed           = false

  # Device authorization grant for CLI auth (kubelogin)
  oauth2_device_authorization_grant_enabled = true

  # kubelogin callback URLs + Headlamp
  valid_redirect_uris = [
    "http://localhost:8000/*",
    "http://localhost:18000/*",
    "http://127.0.0.1:8000/*",
    "http://127.0.0.1:18000/*",
    "https://headlamp.home.shdr.ch/oidc-callback",
  ]

  web_origins = [
    "https://headlamp.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "kubernetes_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.kubernetes.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Add groups claim for Kubernetes RBAC
resource "keycloak_openid_user_realm_role_protocol_mapper" "kubernetes_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.kubernetes.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Seven30 vcluster OIDC Client
# =============================================================================
# Public client for kubectl authentication to the Seven30 vcluster.
# Co-founders use kubelogin (kubectl oidc-login) with device authorization grant.

resource "keycloak_role" "seven30_developer" {
  realm_id    = keycloak_realm.aether.id
  name        = "seven30-developer"
  description = "Seven30 studio co-founder — full access to Seven30 vcluster"
}

resource "keycloak_role" "seven30_member" {
  realm_id    = keycloak_realm.aether.id
  name        = "seven30-member"
  description = "Seven30 studio member — broker access to the Seven30 realm"
}

# =============================================================================
# Coder OIDC Client
# =============================================================================

resource "keycloak_openid_client" "coder" {
  realm_id  = keycloak_realm.aether.id
  client_id = "coder"
  name      = "Coder"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://coder.home.shdr.ch"
  base_url  = "https://coder.home.shdr.ch"
  admin_url = "https://coder.home.shdr.ch"

  valid_redirect_uris = [
    "https://coder.home.shdr.ch/api/v2/users/oidc/callback",
  ]

  web_origins = [
    "https://coder.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "coder_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.coder.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "coder_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.coder.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Sourcegull OIDC Client
# =============================================================================

resource "keycloak_openid_client" "sourcegull" {
  realm_id  = keycloak_realm.aether.id
  client_id = "sourcegull"
  name      = "Sourcegull"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://sourcegull.home.shdr.ch"
  base_url  = "https://sourcegull.home.shdr.ch"
  admin_url = "https://sourcegull.home.shdr.ch"

  valid_redirect_uris = [
    "https://sourcegull.home.shdr.ch/.auth/openidconnect/callback",
  ]

  web_origins = [
    "https://sourcegull.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "sourcegull_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.sourcegull.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# =============================================================================
# Orion OIDC Client
# =============================================================================

resource "keycloak_openid_client" "orion" {
  realm_id  = keycloak_realm.aether.id
  client_id = "orion"
  name      = "Orion"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
  # Orion's own identity (client credentials, `service-account-orion`) keeps
  # its Daimyo schedules and runner tasks; Daimyo maps it to Service
  # `svc:orion` in org personal, confined by policy `orion-service`.
  service_accounts_enabled = true
  # Orion reaches Daimyo as the signed-in user: it exchanges the user's token
  # here (RFC 8693) for one whose audience is `daimyo` (Orion threads).
  standard_token_exchange_enabled = true
  # Orion's token login exchanges a toolbox token for its own refresh token,
  # bound to the same SSO session (Keycloak "Allow refresh token in Standard
  # Token Exchange": Same session).
  allow_refresh_token_in_standard_token_exchange = "SAME_SESSION"

  root_url  = "https://home.shdr.ch"
  base_url  = "https://home.shdr.ch"
  admin_url = "https://home.shdr.ch"

  valid_redirect_uris = [
    "http://localhost:5174/auth/callback",
    "https://home.shdr.ch/auth/callback",
  ]

  valid_post_logout_redirect_uris = [
    "http://localhost:5174/*",
    "https://home.shdr.ch/*",
  ]

  web_origins = [
    "https://home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "orion_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id

  # `basic` puts `sub` in the access token (Keycloak 25+ moved it out of the
  # implicit claims). Deskplane identifies the user by `sub` on the tokens
  # Orion exchanges for its view tickets; without it they are rejected.
  default_scopes = [
    "basic",
    "profile",
    "email",
    "roles",
  ]
}

# Orion's own tokens are addressed to Orion, so Orion may exchange them.
resource "keycloak_openid_audience_protocol_mapper" "orion_self_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "orion-audience"

  included_client_audience = keycloak_openid_client.orion.client_id
  add_to_access_token      = true
}

# Makes `daimyo` an audience Orion may request in an exchange.
resource "keycloak_openid_audience_protocol_mapper" "orion_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Makes `deskplane` an audience Orion may request in an exchange: the Screen
# tab mints Deskplane view tickets as the signed-in user.
resource "keycloak_openid_audience_protocol_mapper" "orion_deskplane_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "deskplane-audience"

  included_client_audience = keycloak_openid_client.deskplane.client_id
  add_to_access_token      = true
}

# Makes `pop` an audience Orion may request in an exchange: the Apps library
# manages Pop projects, deploys, and aliases as the signed-in user.
resource "keycloak_openid_audience_protocol_mapper" "orion_pop_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "pop-audience"

  included_client_audience = keycloak_openid_client.pop.client_id
  add_to_access_token      = true
}

# Realm roles as `roles`, the claim pop reads for pop:deploy / pop:admin.
resource "keycloak_openid_user_realm_role_protocol_mapper" "orion_pop_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "pop-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# Realm roles as `groups`, the claim Daimyo's org issuer reads (daimyo.tf).
resource "keycloak_openid_user_realm_role_protocol_mapper" "orion_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion.id
  name      = "realm-roles"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# =============================================================================
# Deskplane OIDC Client
# =============================================================================

resource "keycloak_openid_client" "deskplane" {
  realm_id  = keycloak_realm.aether.id
  client_id = "deskplane"
  name      = "Deskplane"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://desktop.home.shdr.ch"
  base_url  = "https://desktop.home.shdr.ch"
  admin_url = "https://desktop.home.shdr.ch"

  valid_redirect_uris = [
    "https://desktop.home.shdr.ch/auth/callback",
  ]

  web_origins = [
    "https://desktop.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "deskplane_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.deskplane.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# =============================================================================
# Karakeep OIDC Client
# =============================================================================

resource "keycloak_openid_client" "karakeep" {
  realm_id  = keycloak_realm.aether.id
  client_id = "karakeep"
  name      = "Karakeep"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://karakeep.home.shdr.ch"
  base_url  = "https://karakeep.home.shdr.ch"
  admin_url = "https://karakeep.home.shdr.ch"

  valid_redirect_uris = [
    "https://karakeep.home.shdr.ch/api/auth/callback/custom",
  ]

  web_origins = [
    "https://karakeep.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "karakeep_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.karakeep.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "karakeep_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.karakeep.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Memos OIDC Client
# =============================================================================
# Memos has no MEMOS_OIDC_* env vars (upstream issue #5004 closed wontfix).
# Identity provider lives in the SQLite DB and is bootstrapped via
# POST /api/v1/identity-providers after the deployment is up.
# This block provisions the Keycloak client; the secret is wired through
# kubernetes/main.tf for the bootstrap Job to consume.

resource "keycloak_role" "memos_user" {
  realm_id    = keycloak_realm.aether.id
  name        = "memos-user"
  description = "Memos User"
}

resource "keycloak_openid_client" "memos" {
  realm_id  = keycloak_realm.aether.id
  client_id = "memos"
  name      = "Memos"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://memos.home.shdr.ch"
  base_url  = "https://memos.home.shdr.ch"
  admin_url = "https://memos.home.shdr.ch"

  valid_redirect_uris = [
    "https://memos.home.shdr.ch/auth/callback",
  ]

  web_origins = [
    "https://memos.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "memos_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.memos.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "memos_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.memos.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# SnapOtter OIDC Client
# =============================================================================

resource "keycloak_openid_client" "snapotter" {
  realm_id  = keycloak_realm.aether.id
  client_id = "snapotter"
  name      = "SnapOtter"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://snapotter.home.shdr.ch"
  base_url  = "https://snapotter.home.shdr.ch"
  admin_url = "https://snapotter.home.shdr.ch"

  valid_redirect_uris = [
    "https://snapotter.home.shdr.ch/api/auth/oidc/callback",
  ]

  web_origins = [
    "https://snapotter.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "snapotter_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.snapotter.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# =============================================================================
# nextExplorer (file browser, replaces filestash on the media-stack VM)
# =============================================================================
# Login is restricted to users with the realm `admin` role at the Keycloak
# level via a custom browser flow override (deny-access fires for any
# non-admin), and at the app level via OIDC_AUTO_CREATE_USERS=false plus
# a bootstrapped admin local account in nextexplorer.tf.

resource "keycloak_authentication_flow" "nextexplorer_browser" {
  realm_id    = keycloak_realm.aether.id
  alias       = "nextexplorer-browser"
  description = "Browser flow for nextExplorer — only realm-admins may complete login"
}

resource "keycloak_authentication_execution" "nextexplorer_cookie" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_flow.nextexplorer_browser.alias
  authenticator     = "auth-cookie"
  requirement       = "ALTERNATIVE"
}

resource "keycloak_authentication_execution" "nextexplorer_idp_redirector" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_flow.nextexplorer_browser.alias
  authenticator     = "identity-provider-redirector"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.nextexplorer_cookie]
}

resource "keycloak_authentication_subflow" "nextexplorer_forms" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_flow.nextexplorer_browser.alias
  alias             = "nextexplorer-forms"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.nextexplorer_idp_redirector]
}

resource "keycloak_authentication_execution" "nextexplorer_username_password" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_subflow.nextexplorer_forms.alias
  authenticator     = "auth-username-password-form"
  requirement       = "REQUIRED"
}

# Conditional subflow: only executes its children if the user lacks the admin
# role. Inside, deny-access aborts the login.
resource "keycloak_authentication_subflow" "nextexplorer_role_gate" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_subflow.nextexplorer_forms.alias
  alias             = "nextexplorer-admin-only"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.nextexplorer_username_password]
}

resource "keycloak_authentication_execution" "nextexplorer_condition_not_admin" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_subflow.nextexplorer_role_gate.alias
  authenticator     = "conditional-user-role"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution_config" "nextexplorer_condition_not_admin" {
  realm_id     = keycloak_realm.aether.id
  execution_id = keycloak_authentication_execution.nextexplorer_condition_not_admin.id
  alias        = "nextexplorer-not-admin"
  config = {
    "condUserRole" = keycloak_role.admin.name
    "negate"       = "true"
  }
}

resource "keycloak_authentication_execution" "nextexplorer_deny_non_admin" {
  realm_id          = keycloak_realm.aether.id
  parent_flow_alias = keycloak_authentication_subflow.nextexplorer_role_gate.alias
  authenticator     = "deny-access-authenticator"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.nextexplorer_condition_not_admin]
}

resource "keycloak_openid_client" "nextexplorer" {
  realm_id  = keycloak_realm.aether.id
  client_id = "nextexplorer"
  name      = "nextExplorer"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://files.home.shdr.ch"
  base_url  = "https://files.home.shdr.ch"
  admin_url = "https://files.home.shdr.ch"

  valid_redirect_uris = [
    "https://files.home.shdr.ch/callback",
  ]

  web_origins = [
    "https://files.home.shdr.ch",
  ]

  authentication_flow_binding_overrides {
    browser_id = keycloak_authentication_flow.nextexplorer_browser.id
  }
}

resource "keycloak_openid_client" "seven30_kubernetes" {
  realm_id  = keycloak_realm.aether.id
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

resource "keycloak_openid_client_default_scopes" "seven30_kubernetes_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seven30_kubernetes.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "seven30_kubernetes_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.seven30_kubernetes.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# =============================================================================
# Miniflux OIDC Client
# =============================================================================

resource "keycloak_openid_client" "miniflux" {
  realm_id  = keycloak_realm.aether.id
  client_id = "miniflux"
  name      = "Miniflux"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://miniflux.home.shdr.ch"
  base_url  = "https://miniflux.home.shdr.ch"
  admin_url = "https://miniflux.home.shdr.ch"

  valid_redirect_uris = [
    "https://miniflux.home.shdr.ch/oauth2/oidc/callback",
  ]

  web_origins = [
    "https://miniflux.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "miniflux_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.miniflux.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# =============================================================================
# Matrix (Synapse) — SSO for matrix.home.shdr.ch / element.home.shdr.ch
# =============================================================================

resource "keycloak_openid_client" "matrix" {
  realm_id  = keycloak_realm.aether.id
  client_id = "matrix"
  name      = "Matrix (Synapse)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url = "https://matrix.home.shdr.ch"
  base_url = "https://matrix.home.shdr.ch"

  valid_redirect_uris = [
    "https://matrix.home.shdr.ch/_synapse/client/oidc/callback",
  ]

  web_origins = [
    "https://matrix.home.shdr.ch",
  ]
}

resource "keycloak_openid_client_default_scopes" "matrix_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.matrix.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# =============================================================================
# Colony OIDC Client
# =============================================================================
# Public PKCE client for the Colony operator console (sibling repo so/colony).
# The SPA runs the authorization-code+PKCE flow; colonyd validates bearer
# tokens against the realm JWKS and requires the `admin` realm role, so the
# `roles` default scope must stay on this client. No client secret exists.

resource "keycloak_openid_client" "colony" {
  realm_id  = keycloak_realm.aether.id
  client_id = "colony"
  name      = "Colony"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  root_url = "https://colony.home.shdr.ch"
  base_url = "https://colony.home.shdr.ch"

  valid_redirect_uris = [
    "https://colony.home.shdr.ch/",
    "http://localhost:4400/",
  ]

  valid_post_logout_redirect_uris = [
    "https://colony.home.shdr.ch/",
    "http://localhost:4400/",
  ]

  web_origins = [
    "https://colony.home.shdr.ch",
    "http://localhost:4400",
  ]
}

resource "keycloak_openid_client_default_scopes" "colony_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.colony.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Machine operator for the Colony control plane (agent:omp-operator and
# future automation). Client-credentials only — no browser flow. Its access
# tokens carry aud=colony (audience mapper) so colonyd's verifier accepts
# them, and the realm admin role colonyd requires.

resource "keycloak_openid_client" "colony_operator" {
  realm_id  = keycloak_realm.aether.id
  client_id = "colony-operator"
  name      = "Colony Operator Automation"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "colony_operator_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.colony_operator.id
  name      = "colony-audience"

  included_client_audience = "colony"
  add_to_access_token      = true
}

resource "keycloak_openid_client_service_account_realm_role" "colony_operator_admin" {
  realm_id                = keycloak_realm.aether.id
  service_account_user_id = keycloak_openid_client.colony_operator.service_account_user_id
  role                    = "admin"
}

# Colony agent access (MCP at https://colony.home.shdr.ch/mcp and the colony
# CLI). Keycloak 26.6 ignores the RFC 8707 `resource` parameter, so the `mcp`
# client scope stamps both audiences colonyd accepts. Clients are pre-registered
# rather than dynamically registered: DCR clients get full scope disabled by
# default and would lack the admin realm role colonyd requires.
locals {
  colony_mcp_resource = "https://colony.home.shdr.ch/mcp"
}

resource "keycloak_openid_client_scope" "colony_mcp" {
  realm_id               = keycloak_realm.aether.id
  name                   = "mcp"
  description            = "Access to the Colony MCP server"
  include_in_token_scope = true
}

resource "keycloak_openid_audience_protocol_mapper" "colony_mcp_resource_audience" {
  realm_id        = keycloak_realm.aether.id
  client_scope_id = keycloak_openid_client_scope.colony_mcp.id
  name            = "colony-mcp-resource-audience"

  included_custom_audience = local.colony_mcp_resource
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "colony_mcp_client_audience" {
  realm_id        = keycloak_realm.aether.id
  client_scope_id = keycloak_openid_client_scope.colony_mcp.id
  name            = "colony-mcp-client-audience"

  included_client_audience = keycloak_openid_client.colony.client_id
  add_to_access_token      = true
}

# Device login for the colony CLI and headless agents. offline_access
# is requested by the client (it is a realm optional scope) so the refresh
# token outlives the SSO session.
resource "keycloak_openid_client" "colony_cli" {
  realm_id  = keycloak_realm.aether.id
  client_id = "colony-cli"
  name      = "Colony CLI and agents"
  enabled   = true

  access_type                               = "PUBLIC"
  standard_flow_enabled                     = false
  direct_access_grants_enabled              = false
  implicit_flow_enabled                     = false
  consent_required                          = false
  oauth2_device_authorization_grant_enabled = true
  full_scope_allowed                        = false
}
resource "keycloak_openid_client_default_scopes" "colony_cli_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.colony_cli.id

  default_scopes = [
    "profile",
    "email",
    "roles",
    keycloak_openid_client_scope.colony_mcp.name,
  ]
}

# Daimyo CLI + humans (spec §18.3): public device-flow client. Tokens carry
# aud=daimyo (audience mapper) so daimyo-server accepts them; realm roles
# flow through the mapper for future Cedar group checks.
resource "keycloak_openid_client" "daimyo" {
  realm_id  = keycloak_realm.aether.id
  client_id = "daimyo"
  name      = "Daimyo"
  enabled   = true

  access_type                               = "PUBLIC"
  standard_flow_enabled                     = false
  direct_access_grants_enabled              = false
  implicit_flow_enabled                     = false
  consent_required                          = false
  oauth2_device_authorization_grant_enabled = true
  full_scope_allowed                        = false
}

resource "keycloak_openid_client_default_scopes" "daimyo_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.daimyo.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "daimyo_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.daimyo.id
  name      = "realm-roles"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_audience_protocol_mapper" "daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.daimyo.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

# Non-interactive smoke-test principal (spec §7.1 Service): client-credentials
# only, aud=daimyo. Lets the deploy verify end-to-end without a browser step.
resource "keycloak_openid_client" "daimyo_smoke" {
  realm_id  = keycloak_realm.aether.id
  client_id = "daimyo-smoke"
  name      = "Daimyo smoke test"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "daimyo_smoke_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.daimyo_smoke.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Cicada's machine principal (daimyo org `cicada`, issuer entry azp=cicada,
# prefix svc:): client-credentials only, aud=daimyo. The secret is a tofu
# output (home output keycloak_cicada_client_secret); read it with
# `tofu output -raw keycloak_cicada_client_secret` from tofu/home.
resource "keycloak_openid_client" "cicada" {
  realm_id  = keycloak_realm.aether.id
  client_id = "cicada"
  name      = "Cicada"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Lets Cicada's control-plane design-check open ephemeral Deskplane headless
# browser sessions and load private Pop previews with its own OIDC token (no
# static API keys).
resource "keycloak_openid_audience_protocol_mapper" "cicada_deskplane_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada.id
  name      = "deskplane-audience"

  included_client_audience = keycloak_openid_client.deskplane.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_pop_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada.id
  name      = "pop-audience"

  included_client_audience = keycloak_openid_client.pop.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "cicada_pop_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada.id
  name      = "pop-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# `cicada` has full_scope_allowed = false, so pop:admin must be mapped onto
# both the client scope and the service account to appear in `roles`.
# Keep pop:admin here for design-check's cross-org preview reader access (Pop
# gates creator-only previews and cross-org reads on aether pop:admin). Cicada
# preview publishing uses the separate least-privilege `cicada-pop-publisher`
# clients below (pop:deploy + pop:create only, never pop:admin).
resource "keycloak_generic_role_mapper" "cicada_pop_admin_scope" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada.id
  role_id   = keycloak_role.pop_admin["aether"].id
}

resource "keycloak_openid_client_service_account_realm_role" "cicada_pop_admin" {
  realm_id                = keycloak_realm.aether.id
  service_account_user_id = keycloak_openid_client.cicada.service_account_user_id
  role                    = keycloak_role.pop_admin["aether"].name
}

# The operator's sign-in to Cicada: the web UI (authorization code + PKCE)
# and the CLI (`cicada login`, device grant). Public client; its access
# tokens carry aud=cicada so Cicada's API verifier accepts them, and
# aud=daimyo plus realm roles in `groups`: Cicada forwards the token to
# daimyo's GET /v1/me/orgs, and the orgs it lists are what the person sees
# (a seven30-developer reaches org seven30, daimyo.tf).
resource "keycloak_openid_client" "cicada_operator" {
  realm_id  = keycloak_realm.aether.id
  client_id = "cicada-operator"
  name      = "Cicada (operator)"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  oauth2_device_authorization_grant_enabled = true

  root_url = "https://cicada.home.shdr.ch"
  base_url = "https://cicada.home.shdr.ch/ui/"

  valid_redirect_uris = [
    "https://cicada.home.shdr.ch/ui/*",
    "http://127.0.0.1:8080/ui/*",
  ]

  valid_post_logout_redirect_uris = [
    "https://cicada.home.shdr.ch/ui/",
    "http://127.0.0.1:8080/ui/",
  ]

  web_origins = [
    "https://cicada.home.shdr.ch",
    "http://127.0.0.1:8080",
  ]
}

resource "keycloak_openid_client_default_scopes" "cicada_operator_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_operator.id

  default_scopes = [
    "profile",
    "email",
  ]
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_operator_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_operator.id
  name      = "cicada-audience"

  included_client_audience = keycloak_openid_client.cicada.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_operator_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_operator.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "cicada_operator_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_operator.id
  name      = "groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# Automation operator for Cicada's API: client credentials, aud=cicada and
# aud=daimyo. Its Service principal `svc:cicada-automation` is admitted to the
# orgs Cicada works in (daimyo.tf), so scripts and agents acting for the
# operator can open goals and answer Questions there without a browser sign-in.
# The secret is home output keycloak_cicada_automation_client_secret.
resource "keycloak_openid_client" "cicada_automation" {
  realm_id  = keycloak_realm.aether.id
  client_id = "cicada-automation"
  name      = "Cicada (automation operator)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_automation_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_automation.id
  name      = "cicada-audience"

  included_client_audience = keycloak_openid_client.cicada.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_automation_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.cicada_automation.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Dedicated audience target for Cicada v2 `[[service_auth]]` (§5.4): kept
# strictly disjoint from the operator audience (`cicada`) so `ServiceAuth` and
# `OperatorAuth` never overlap on the same `(issuer, audience)` pair.
resource "keycloak_openid_client" "cicada_services" {
  realm_id  = keycloak_realm.aether.id
  client_id = "cicada-services"
  name      = "Cicada v2 (service callers audience)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = false
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

# Least-privilege Cicada v2 service caller for Seven30 Foundry (`foundry-web`):
# client credentials in realm aether with aud=cicada-services (disjoint from
# OperatorAuth aud=cicada). Resolved via Cicada v2 registry.toml
# `[principal_aliases]."service:foundry"` strictly to seven30/* projects.
resource "keycloak_openid_client" "foundry_cicada" {
  realm_id  = keycloak_realm.aether.id
  client_id = "foundry-cicada"
  name      = "Seven30 Foundry (Cicada handoff)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "foundry_cicada_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.foundry_cicada.id
  # Keycloak ignores a new name for an existing mapper, so a rename here comes
  # back in every plan. The name is only a label.
  name = "cicada-audience"

  included_client_audience = keycloak_openid_client.cicada_services.client_id
  add_to_access_token      = true
}

# aud=cicada: Cicada v4's OperatorAuth accepts only tokens minted for the
# `cicada` client. Foundry opens owner briefs at POST /api/v1/intents and reads
# the resulting intent's status there (seven30/foundry DESIGN-0014 handoff).
resource "keycloak_openid_audience_protocol_mapper" "foundry_cicada_operator_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.foundry_cicada.id
  # Distinct from foundry_cicada_audience's "cicada-audience" (aud
  # cicada-services): Keycloak mapper names are unique per client.
  name = "cicada-operator-audience"

  included_client_audience = keycloak_openid_client.cicada.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "foundry_cicada_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.foundry_cicada.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

resource "vault_kv_secret_v2" "seven30_foundry_cicada" {
  mount = vault_mount.kv.path
  name  = "seven30/foundry-cicada"
  data_json = jsonencode({
    client_id     = keycloak_openid_client.foundry_cicada.client_id
    client_secret = keycloak_openid_client.foundry_cicada.client_secret
  })
}

# Least-privilege Cicada v2 service caller for Seven30 Beacon feedback routing:
# client credentials in realm aether with aud=cicada-services ONLY (never
# OperatorAuth aud=cicada). Resolved via Cicada v2 registry.toml
# `[principal_aliases]."service:beacon"`.
resource "keycloak_openid_client" "beacon_cicada" {
  realm_id  = keycloak_realm.aether.id
  client_id = "beacon-cicada"
  name      = "Seven30 Beacon (Cicada feedback intake)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "beacon_cicada_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.beacon_cicada.id
  name      = "cicada-services-audience"

  included_client_audience = keycloak_openid_client.cicada_services.client_id
  add_to_access_token      = true
}

resource "vault_kv_secret_v2" "seven30_beacon_cicada" {
  mount = vault_mount.kv.path
  name  = "seven30/beacon-cicada"
  data_json = jsonencode({
    client_id     = keycloak_openid_client.beacon_cicada.client_id
    client_secret = keycloak_openid_client.beacon_cicada.client_secret
  })
}

# Least-privilege Daimyo API client for Inquest v3 `Workflow/inquest-triage`:
# client credentials in realm aether with aud=daimyo ONLY. Admitted to org
# `personal` as Service `svc:inquest-workflow` (daimyo.tf) and confined by
# policy `inquest-workflow` (inquest.tf) strictly to `approval::read` (open
# approvals assigned to user:shdrch) and `memory::write` on `inquest-kb`.
resource "keycloak_openid_client" "inquest_workflow" {
  realm_id  = keycloak_realm.aether.id
  client_id = "inquest-workflow"
  name      = "Inquest (workflow Daimyo client)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "inquest_workflow_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.inquest_workflow.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

# Open WebUI forwards the signed-in user's access token through LiteLLM's MCP
# gateway to pop (litellm_config.yaml.tftpl `pop`, auth_type oauth_delegate;
# kubernetes/openwebui.tf LiteLLM connection is system_oauth). pop's aether
# org requires audience `pop`; the realm-roles `roles` claim (openwebui_roles)
# already carries pop:deploy / pop:admin. Picked up on the next token refresh.
resource "keycloak_openid_audience_protocol_mapper" "openwebui_pop_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id
  name      = "pop-audience"

  included_custom_audience = "pop"
  add_to_access_token      = true
}

# Open WebUI sends the signed-in user's access token to Meridian
# (kubernetes/openwebui.tf Meridian connection, system_oauth). Meridian's
# `keycloak` issuer requires its own address as the audience
# (kubernetes/meridian.tf) and names the caller by `preferred_username`, so the
# user is the same `keycloak/<username>` there as from his own computers.
# Picked up on the next token refresh.
resource "keycloak_openid_audience_protocol_mapper" "openwebui_meridian_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id
  name      = "meridian-audience"

  included_custom_audience = "https://meridian.home.shdr.ch/mcp"
  add_to_access_token      = true
}

# LiteLLM's MCP gateway reaches Daimyo as the signed-in Open WebUI user without
# replaying that user's token: it exchanges it here (RFC 8693, standard token
# exchange) for one whose only audience is `daimyo` (litellm_config.yaml.tftpl
# `daimyo`, auth_type oauth2_token_exchange). The exchanged token keeps the
# user's `sub` and `preferred_username` (profile scope) and carries realm roles
# as `groups`, the claims Daimyo's org issuer reads (daimyo.tf issuers).
resource "keycloak_openid_client" "litellm_mcp_exchange" {
  realm_id  = keycloak_realm.aether.id
  client_id = "litellm-mcp-exchange"
  name      = "LiteLLM MCP gateway (token exchange)"
  enabled   = true

  access_type                     = "CONFIDENTIAL"
  service_accounts_enabled        = false
  standard_flow_enabled           = false
  direct_access_grants_enabled    = false
  implicit_flow_enabled           = false
  standard_token_exchange_enabled = true
  full_scope_allowed              = false
}

resource "keycloak_openid_client_default_scopes" "litellm_mcp_exchange_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.litellm_mcp_exchange.id

  default_scopes = [
    "profile",
    "email",
    "roles",
  ]
}

# Makes `daimyo` an audience this client may request in an exchange.
resource "keycloak_openid_audience_protocol_mapper" "litellm_mcp_exchange_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.litellm_mcp_exchange.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "litellm_mcp_exchange_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.litellm_mcp_exchange.id
  name      = "realm-roles"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

# A subject token may only be exchanged by a client it is addressed to.
resource "keycloak_openid_audience_protocol_mapper" "openwebui_litellm_mcp_exchange_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id
  name      = "litellm-mcp-exchange-audience"

  included_client_audience = keycloak_openid_client.litellm_mcp_exchange.client_id
  add_to_access_token      = true
}

# Local MCP clients (Claude Code: --client-id colony-mcp --callback-port 4401).
resource "keycloak_openid_client" "colony_mcp" {
  realm_id  = keycloak_realm.aether.id
  client_id = "colony-mcp"
  name      = "Colony MCP (local apps)"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  valid_redirect_uris = [
    "http://localhost:4401/callback",
    "http://127.0.0.1:4401/callback",
  ]
}

resource "keycloak_openid_client_default_scopes" "colony_mcp_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.colony_mcp.id

  default_scopes = [
    "profile",
    "email",
    "roles",
    keycloak_openid_client_scope.colony_mcp.name,
  ]
}

# Meridian (kubernetes/meridian.tf), the MCP and skills gateway, for MCP clients
# on his own computers (Claude Code: --client-id meridian-mcp --callback-port
# 4402; Antigravity: oauth.clientId = meridian-mcp with its hosted callback).
# Pre-registered like colony-mcp. A token carries the gateway's address as its
# audience, which is what Meridian's `keycloak` issuer requires, and
# `preferred_username` names the caller in Meridian's `access`.
resource "keycloak_openid_client_scope" "meridian_mcp" {
  realm_id               = keycloak_realm.aether.id
  name                   = "meridian"
  description            = "Access to the Meridian MCP and skills gateway"
  include_in_token_scope = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_mcp_resource_audience" {
  realm_id        = keycloak_realm.aether.id
  client_scope_id = keycloak_openid_client_scope.meridian_mcp.id
  name            = "meridian-mcp-resource-audience"

  included_custom_audience = "https://meridian.home.shdr.ch/mcp"
  add_to_access_token      = true
}

resource "keycloak_openid_client" "meridian_mcp" {
  realm_id  = keycloak_realm.aether.id
  client_id = "meridian-mcp"
  name      = "Meridian MCP (local apps)"
  enabled   = true

  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  consent_required             = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false

  valid_redirect_uris = [
    "http://localhost:4402/callback",
    "http://127.0.0.1:4402/callback",
    "https://antigravity.google/oauth-callback",
  ]
}

resource "keycloak_openid_client_default_scopes" "meridian_mcp_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_mcp.id

  default_scopes = [
    # `basic` is what puts `sub` in the access token. Meridian carries it on to
    # sources, so a person is the same subject there as when they sign in directly.
    "basic",
    "profile",
    "email",
    "roles",
    keycloak_openid_client_scope.meridian_mcp.name,
    # A default, not optional, scope: MCP clients do not ask for it. Without it
    # the refresh token dies with the SSO session (2h idle, 12h at most) and the
    # client must sign in again; with it the refresh token is an offline one,
    # kept alive by use.
    "offline_access",
  ]

  depends_on = [keycloak_openid_client_optional_scopes.meridian_mcp_optional_scopes]
}

# Keycloak attaches offline_access to every new client as an optional scope and
# refuses to make it a default while it is one, so the optional list is stated
# here without it.
resource "keycloak_openid_client_optional_scopes" "meridian_mcp_optional_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_mcp.id

  optional_scopes = ["address", "phone", "microprofile-jwt"]
}

# Orion Next's worker runs on his computer with the Daimyo CLI's sign-in. It
# exchanges that token here (RFC 8693) for one addressed to Meridian, as Orion
# does for `daimyo`, `deskplane` and `pop`. Keycloak lets only a confidential
# client exchange, and only a token addressed to it. The secret alone opens
# nothing: this client has no sign-in and no identity of its own.
resource "keycloak_openid_client" "orion_next" {
  realm_id  = keycloak_realm.aether.id
  client_id = "orion-next"
  name      = "Orion Next (token exchange)"
  enabled   = true

  access_type                     = "CONFIDENTIAL"
  service_accounts_enabled        = false
  standard_flow_enabled           = false
  direct_access_grants_enabled    = false
  implicit_flow_enabled           = false
  standard_token_exchange_enabled = true
  full_scope_allowed              = false
}

# `profile` carries `preferred_username`, by which Meridian names the caller.
resource "keycloak_openid_client_default_scopes" "orion_next_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion_next.id

  default_scopes = ["basic", "profile"]
}

# The audiences its tokens may get. For Meridian it asks for none in particular;
# for Deskplane it asks for `deskplane` and the token is good there alone.
resource "keycloak_openid_audience_protocol_mapper" "orion_next_meridian_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion_next.id
  name      = "meridian-audience"

  included_custom_audience = "https://meridian.home.shdr.ch/mcp"
  add_to_access_token      = true
}

# Lets Meridian exchange an Orion Next token in turn, for the sources that need
# to know who is calling (Deskplane's lists and screenshots).
resource "keycloak_openid_audience_protocol_mapper" "orion_next_meridian_exchange_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion_next.id
  name      = "meridian-exchange-audience"

  included_client_audience = keycloak_openid_client.meridian_exchange.client_id
  add_to_access_token      = true
}

# Live screens: status, view tickets and pausing, as Orion does
# (kubernetes/deskplane.tf `accessTokens`).
resource "keycloak_openid_audience_protocol_mapper" "orion_next_deskplane_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.orion_next.id
  name      = "deskplane-audience"

  included_client_audience = keycloak_openid_client.deskplane.client_id
  add_to_access_token      = true
}

# Lets Orion Next exchange a Daimyo CLI token.
resource "keycloak_openid_audience_protocol_mapper" "daimyo_orion_next_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.daimyo.id
  name      = "orion-next-audience"

  included_client_audience = keycloak_openid_client.orion_next.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# Meridian tells a source that needs it who is calling by token exchange
# (RFC 8693, kubernetes/meridian.tf `exchange`): it brings the person's token
# here as this client and asks for one addressed to the source, so Deskplane and
# pop trust this realm for people and nothing of Meridian's. The exchanged token
# keeps the person's `sub` and `preferred_username`. The client's own token
# (client credentials) is what Meridian reads a source's tool list with.
resource "keycloak_openid_client" "meridian_exchange" {
  realm_id  = keycloak_realm.aether.id
  client_id = "meridian-exchange"
  name      = "Meridian (token exchange)"
  enabled   = true

  access_type                     = "CONFIDENTIAL"
  service_accounts_enabled        = true
  standard_flow_enabled           = false
  direct_access_grants_enabled    = false
  implicit_flow_enabled           = false
  standard_token_exchange_enabled = true
  # Only the roles mapped below reach a token it is issued: a person is a pop
  # deployer through Meridian, never a pop admin.
  full_scope_allowed = false
}

resource "keycloak_openid_client_default_scopes" "meridian_exchange_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id

  default_scopes = [
    "basic",
    "profile",
    "email",
  ]
}

# pop as an audience Keycloak can name: an exchange asks for an audience by
# client id. Nothing signs in with it.
resource "keycloak_openid_client" "pop" {
  realm_id           = keycloak_realm.aether.id
  client_id          = "pop"
  name               = "Pop (audience)"
  enabled            = true
  access_type        = "BEARER-ONLY"
  full_scope_allowed = false
}

# Audience-only client for Augur MCP (`POST /mcp`, keyless RFC 8693 exchange).
resource "keycloak_openid_client" "augur" {
  realm_id           = keycloak_realm.aether.id
  client_id          = "augur"
  name               = "Augur (audience)"
  enabled            = true
  access_type        = "BEARER-ONLY"
  full_scope_allowed = false
}

# The audiences Meridian may request in an exchange.
resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_deskplane_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "deskplane-audience"

  included_client_audience = keycloak_openid_client.deskplane.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_pop_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "pop-audience"

  included_client_audience = keycloak_openid_client.pop.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_turmeric_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "turmeric-audience"

  included_client_audience = keycloak_openid_client.turmeric.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_augur_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "augur-audience"

  included_client_audience = keycloak_openid_client.augur.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "meridian_exchange_cicada_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "cicada-audience"

  included_client_audience = keycloak_openid_client.cicada.client_id
  add_to_access_token      = true
}

# Realm roles as `roles`, the claim pop's org reads (kubernetes/pop.tf).
resource "keycloak_openid_user_realm_role_protocol_mapper" "meridian_exchange_roles" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  name      = "realm-roles"

  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

resource "keycloak_generic_role_mapper" "meridian_exchange_pop_roles" {
  for_each = {
    deploy = keycloak_role.pop_deploy["aether"].id
    create = keycloak_role.pop_create["aether"].id
  }
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.meridian_exchange.id
  role_id   = each.value
}

# Meridian reads pop's tool list and resources (its skill) with the client's
# own token, which pop serves to a deployer.
resource "keycloak_openid_client_service_account_realm_role" "meridian_exchange_pop_deploy" {
  realm_id                = keycloak_realm.aether.id
  service_account_user_id = keycloak_openid_client.meridian_exchange.service_account_user_id
  role                    = keycloak_role.pop_deploy["aether"].name
}

# A subject token may only be exchanged by a client it is addressed to: the
# tokens of a local MCP client (the `meridian` scope) and of Open WebUI.
resource "keycloak_openid_audience_protocol_mapper" "meridian_mcp_exchange_audience" {
  realm_id        = keycloak_realm.aether.id
  client_scope_id = keycloak_openid_client_scope.meridian_mcp.id
  name            = "meridian-exchange-audience"

  included_client_audience = keycloak_openid_client.meridian_exchange.client_id
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "openwebui_meridian_exchange_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.openwebui.id
  name      = "meridian-exchange-audience"

  included_client_audience = keycloak_openid_client.meridian_exchange.client_id
  add_to_access_token      = true
}

# LiteLLM's MCP gateway (which OpenWebUI reads tools from) reaches Colony as
# a machine client: LiteLLM mints, caches, and refreshes client-credentials
# tokens itself (auth_type oauth2, oauth2_flow client_credentials). Colony
# ledgers these calls as svc:colony-litellm.
resource "keycloak_openid_client" "colony_litellm" {
  realm_id  = keycloak_realm.aether.id
  client_id = "colony-litellm"
  name      = "Colony MCP (LiteLLM gateway)"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  full_scope_allowed           = false
}

resource "keycloak_openid_client_default_scopes" "colony_litellm_default_scopes" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.colony_litellm.id

  default_scopes = [
    "profile",
    "email",
    "roles",
    keycloak_openid_client_scope.colony_mcp.name,
  ]
}

resource "keycloak_openid_client_service_account_realm_role" "colony_litellm_admin" {
  realm_id                = keycloak_realm.aether.id
  service_account_user_id = keycloak_openid_client.colony_litellm.service_account_user_id
  role                    = "admin"
}
locals {
  pop_keycloak_realms = {
    aether  = keycloak_realm.aether.id
    seven30 = keycloak_realm.seven30.id
  }
}

resource "keycloak_role" "pop_deploy" {
  for_each = local.pop_keycloak_realms
  realm_id = each.value
  name     = "pop:deploy"
}

resource "keycloak_role" "pop_admin" {
  for_each = local.pop_keycloak_realms
  realm_id = each.value
  name     = "pop:admin"
}

# Creating a project without being a pop admin: what a person holds at pop
# through Meridian (meridian_exchange, above).
resource "keycloak_role" "pop_create" {
  for_each = local.pop_keycloak_realms
  realm_id = each.value
  name     = "pop:create"
}

resource "keycloak_openid_client" "pop_cli" {
  for_each                                  = local.pop_keycloak_realms
  realm_id                                  = each.value
  client_id                                 = "pop-cli"
  name                                      = "Pop CLI (${each.key})"
  enabled                                   = true
  access_type                               = "PUBLIC"
  standard_flow_enabled                     = false
  direct_access_grants_enabled              = false
  implicit_flow_enabled                     = false
  oauth2_device_authorization_grant_enabled = true
  full_scope_allowed                        = false
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "pop_cli_roles" {
  for_each            = local.pop_keycloak_realms
  realm_id            = each.value
  client_id           = keycloak_openid_client.pop_cli[each.key].id
  name                = "realm-roles"
  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_client" "pop_visitor" {
  for_each                     = local.pop_keycloak_realms
  realm_id                     = each.value
  client_id                    = "pop-visitor"
  name                         = "Pop Visitor (${each.key})"
  enabled                      = true
  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false
  # pop decisions §41: pop-api exchanges the visitor's own token here
  # (RFC 8693 standard token exchange) for one addressed to an audience a Pop
  # project is granted (pop.tf `project_grants`), and passes it to that
  # project's functions. The audiences it can ever get are the
  # pop_visitor_*_audience mappers below (aether realm only).
  standard_token_exchange_enabled = each.key == "aether"
  valid_redirect_uris = each.key == "aether" ? [
    "https://pop.home.shdr.ch/auth/aether/callback",
    "https://shdr.ch/_pop/callback",
    ] : [
    "https://pop.home.shdr.ch/auth/seven30/callback",
    "https://attain.ing/_pop/callback",
  ]
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "pop_visitor_roles" {
  for_each            = local.pop_keycloak_realms
  realm_id            = each.value
  client_id           = keycloak_openid_client.pop_visitor[each.key].id
  name                = "realm-roles"
  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# Token exchange ceiling for Pop visitor logins (aether realm, pop
# decisions §41). The visitor's own access token is addressed to pop-visitor
# so pop-visitor may exchange it; `daimyo` is the only audience Pop projects
# can be granted. Access tokens only: ID tokens and userinfo are unchanged.
resource "keycloak_openid_audience_protocol_mapper" "pop_visitor_self_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.pop_visitor["aether"].id
  name      = "pop-visitor-audience"

  included_client_audience = keycloak_openid_client.pop_visitor["aether"].client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "pop_visitor_daimyo_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.pop_visitor["aether"].id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_id_token          = false
  add_to_access_token      = true
}

# Realm roles as `groups`, the claim Daimyo's org issuers read (daimyo.tf),
# on the exchanged tokens Pop functions present to Daimyo.
resource "keycloak_openid_user_realm_role_protocol_mapper" "pop_visitor_groups" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.pop_visitor["aether"].id
  name      = "realm-roles-groups"

  claim_name          = "groups"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

resource "keycloak_openid_client" "pop_mcp" {
  for_each                     = local.pop_keycloak_realms
  realm_id                     = each.value
  client_id                    = "pop-mcp"
  name                         = "Pop MCP (${each.key})"
  enabled                      = true
  access_type                  = "PUBLIC"
  standard_flow_enabled        = true
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  pkce_code_challenge_method   = "S256"
  full_scope_allowed           = false
  valid_redirect_uris          = ["http://127.0.0.1/*", "http://localhost/*"]
}

resource "keycloak_openid_client" "pop_agent" {
  for_each                     = local.pop_keycloak_realms
  realm_id                     = each.value
  client_id                    = "pop-agent"
  name                         = "Pop Agent (${each.key})"
  enabled                      = true
  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  full_scope_allowed           = false
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "pop_agent_roles" {
  for_each            = local.pop_keycloak_realms
  realm_id            = each.value
  client_id           = keycloak_openid_client.pop_agent[each.key].id
  name                = "realm-roles"
  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

resource "keycloak_openid_client_service_account_realm_role" "pop_agent_deploy" {
  for_each                = local.pop_keycloak_realms
  realm_id                = each.value
  service_account_user_id = keycloak_openid_client.pop_agent[each.key].service_account_user_id
  role                    = keycloak_role.pop_deploy[each.key].name
}

resource "vault_kv_secret_v2" "pop_aether_visitor" {
  mount = vault_mount.kv.path
  name  = "pop/aether/visitor"
  data_json = jsonencode({
    client_secret = keycloak_openid_client.pop_visitor["aether"].client_secret
  })
}

resource "vault_kv_secret_v2" "pop_seven30_visitor" {
  mount = vault_mount.kv.path
  name  = "pop/seven30/visitor"
  data_json = jsonencode({
    client_secret = keycloak_openid_client.pop_visitor["seven30"].client_secret
  })
}

resource "keycloak_openid_audience_protocol_mapper" "pop_cli_audience" {
  for_each                 = local.pop_keycloak_realms
  realm_id                 = each.value
  client_id                = keycloak_openid_client.pop_cli[each.key].id
  name                     = "pop-cli-audience"
  included_custom_audience = "pop"
  add_to_id_token          = true
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "pop_mcp_audience" {
  for_each                 = local.pop_keycloak_realms
  realm_id                 = each.value
  client_id                = keycloak_openid_client.pop_mcp[each.key].id
  name                     = "pop-mcp-audience"
  included_custom_audience = "pop"
  add_to_id_token          = true
  add_to_access_token      = true
}

resource "keycloak_openid_audience_protocol_mapper" "pop_agent_audience" {
  for_each                 = local.pop_keycloak_realms
  realm_id                 = each.value
  client_id                = keycloak_openid_client.pop_agent[each.key].id
  name                     = "pop-agent-audience"
  included_custom_audience = "pop"
  add_to_id_token          = true
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "pop_mcp_roles" {
  for_each            = local.pop_keycloak_realms
  realm_id            = each.value
  client_id           = keycloak_openid_client.pop_mcp[each.key].id
  name                = "realm-roles"
  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = true
  add_to_access_token = true
  add_to_userinfo     = true
}

# Least-privilege per-org Pop publisher identities for Cicada's control plane.
# Kept separate from `cicada` (aether realm), which retains `pop:admin` only
# for design-check cross-org preview reading alongside aud=daimyo/deskplane.
# Uses `included_custom_audience = "pop"` (not `keycloak_openid_client.pop`)
# because the bearer-only `pop` client exists only in the aether realm.
# Role scope and service account grants stay strictly `pop:deploy` +
# `pop:create` (never `pop:admin`, never cross-org).
resource "keycloak_openid_client" "cicada_pop_publisher" {
  for_each                     = local.pop_keycloak_realms
  realm_id                     = each.value
  client_id                    = "cicada-pop-publisher"
  name                         = "Cicada Pop Publisher (${each.key})"
  enabled                      = true
  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  direct_access_grants_enabled = false
  implicit_flow_enabled        = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "cicada_pop_publisher_audience" {
  for_each                 = local.pop_keycloak_realms
  realm_id                 = each.value
  client_id                = keycloak_openid_client.cicada_pop_publisher[each.key].id
  name                     = "pop-audience"
  included_custom_audience = "pop"
  add_to_id_token          = false
  add_to_access_token      = true
}

resource "keycloak_openid_user_realm_role_protocol_mapper" "cicada_pop_publisher_roles" {
  for_each            = local.pop_keycloak_realms
  realm_id            = each.value
  client_id           = keycloak_openid_client.cicada_pop_publisher[each.key].id
  name                = "pop-roles"
  claim_name          = "roles"
  multivalued         = true
  add_to_id_token     = false
  add_to_access_token = true
  add_to_userinfo     = false
}

locals {
  cicada_pop_publisher_role_pairs = merge([
    for realm_key, realm_id in local.pop_keycloak_realms : {
      for role_name, role in {
        "pop:deploy" = keycloak_role.pop_deploy[realm_key]
        "pop:create" = keycloak_role.pop_create[realm_key]
        } : "${realm_key}:${role_name}" => {
        realm_key = realm_key
        realm_id  = realm_id
        role_id   = role.id
        role_name = role.name
      }
    }
  ]...)
}

resource "keycloak_generic_role_mapper" "cicada_pop_publisher_role_scope" {
  for_each  = local.cicada_pop_publisher_role_pairs
  realm_id  = each.value.realm_id
  client_id = keycloak_openid_client.cicada_pop_publisher[each.value.realm_key].id
  role_id   = each.value.role_id
}

resource "keycloak_openid_client_service_account_realm_role" "cicada_pop_publisher_role" {
  for_each                = local.cicada_pop_publisher_role_pairs
  realm_id                = each.value.realm_id
  service_account_user_id = keycloak_openid_client.cicada_pop_publisher[each.value.realm_key].service_account_user_id
  role                    = each.value.role_name
}

# Stored under `cicada/pop-publisher/<org>` (not `seven30/*`) so Seven30 CI,
# ESO, and developer policies cannot read Cicada's publisher credentials.
resource "vault_kv_secret_v2" "cicada_pop_publisher" {
  for_each = local.pop_keycloak_realms
  mount    = vault_mount.kv.path
  name     = "cicada/pop-publisher/${each.key}"
  data_json = jsonencode({
    client_id     = keycloak_openid_client.cicada_pop_publisher[each.key].client_id
    client_secret = keycloak_openid_client.cicada_pop_publisher[each.key].client_secret
    token_url     = "https://auth.shdr.ch/realms/${each.key}/protocol/openid-connect/token"
  })
}

resource "keycloak_openid_client" "turmeric" {
  realm_id  = keycloak_realm.aether.id
  client_id = "turmeric"
  name      = "Turmeric"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  standard_flow_enabled        = true
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false

  root_url  = "https://turmeric.home.shdr.ch"
  base_url  = "https://turmeric.home.shdr.ch/app/"
  admin_url = "https://turmeric.home.shdr.ch"

  valid_redirect_uris = [
    "https://turmeric.home.shdr.ch/auth/callback",
  ]

  web_origins = [
    "https://turmeric.home.shdr.ch",
  ]
}

# Keycloak 26.8.2 requires the kc-admin-api scope on admin API tokens; the
# upgrade adds it only to admin-cli and security-admin-console. These two
# service-account clients call the admin API, so they get it explicitly (the
# list is their default set at the upgrade, plus kc-admin-api).
resource "keycloak_openid_client_default_scopes" "gitlab_ci_default_scopes" {
  realm_id  = keycloak_openid_client.gitlab_ci.realm_id
  client_id = keycloak_openid_client.gitlab_ci.id
  default_scopes = [
    "acr", "basic", "email", "profile", "roles", "service_account", "web-origins",
    "kc-admin-api",
  ]
}

resource "keycloak_openid_client_default_scopes" "seven30_crossplane_default_scopes" {
  realm_id  = keycloak_openid_client.seven30_crossplane.realm_id
  client_id = keycloak_openid_client.seven30_crossplane.id
  default_scopes = [
    "acr", "basic", "email", "profile", "roles", "service_account", "web-origins",
    "kc-admin-api",
  ]
}
