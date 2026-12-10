# Realm event logging: who signed in, from where, and what failed.
#
# The jboss-logging listener writes each event to org.keycloak.events, which
# the keycloak host's collector ships from keycloak.log to otel.otel_logs
# (ServiceName 'keycloak'). The success level is raised to INFO in
# nix/hosts/oracle/keycloak/default.nix; without it LOGIN lines are DEBUG and
# never written. Events are also kept in the database for the admin console.
#
# SG-E6: login + admin event auditing enabled across ALL realms (`aether`,
# `master`, and `seven30`).

locals {
  # Security set. REFRESH_TOKEN (success) and CLIENT_LOGIN (success) are left
  # out: service accounts and token refreshes would drown the sign-ins.
  keycloak_security_event_types = [
    "LOGIN",
    "LOGIN_ERROR",
    "LOGOUT",
    "LOGOUT_ERROR",
    "CODE_TO_TOKEN",
    "CODE_TO_TOKEN_ERROR",
    "REFRESH_TOKEN_ERROR",
    "CLIENT_LOGIN_ERROR",
    "TOKEN_EXCHANGE",
    "TOKEN_EXCHANGE_ERROR",
    "IMPERSONATE",
    "IMPERSONATE_ERROR",
    "REGISTER",
    "REGISTER_ERROR",
    "RESET_PASSWORD",
    "RESET_PASSWORD_ERROR",
    "SEND_RESET_PASSWORD",
    "SEND_RESET_PASSWORD_ERROR",
    "UPDATE_PASSWORD",
    "UPDATE_PASSWORD_ERROR",
    "UPDATE_TOTP",
    "REMOVE_TOTP",
    "UPDATE_CREDENTIAL",
    "REMOVE_CREDENTIAL",
    "UPDATE_EMAIL",
    "USER_DISABLED_BY_PERMANENT_LOCKOUT",
    "USER_DISABLED_BY_TEMPORARY_LOCKOUT",
  ]
}

resource "keycloak_realm_events" "aether" {
  realm_id = keycloak_realm.aether.id

  events_enabled    = true
  events_expiration = 7776000 # 90 days, seconds

  # Representations carry request bodies (passwords, secrets): keep them off.
  admin_events_enabled         = true
  admin_events_details_enabled = false

  events_listeners    = ["jboss-logging"]
  enabled_event_types = local.keycloak_security_event_types
}

resource "keycloak_realm_events" "master" {
  realm_id = "master"

  events_enabled    = true
  events_expiration = 7776000 # 90 days, seconds

  admin_events_enabled         = true
  admin_events_details_enabled = false

  events_listeners    = ["jboss-logging"]
  enabled_event_types = local.keycloak_security_event_types
}

resource "keycloak_realm_events" "seven30" {
  realm_id = keycloak_realm.seven30.id

  events_enabled    = true
  events_expiration = 7776000 # 90 days, seconds

  admin_events_enabled         = true
  admin_events_details_enabled = false

  events_listeners    = ["jboss-logging"]
  enabled_event_types = local.keycloak_security_event_types
}
