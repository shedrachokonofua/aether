resource "keycloak_openid_client" "turmeric_runtime" {
  realm_id  = keycloak_realm.aether.id
  client_id = "turmeric-runtime"
  name      = "Turmeric investigations"
  enabled   = true

  access_type                  = "CONFIDENTIAL"
  service_accounts_enabled     = true
  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  full_scope_allowed           = false
}

resource "keycloak_openid_audience_protocol_mapper" "turmeric_runtime" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.turmeric_runtime.id
  name      = "daimyo-audience"

  included_client_audience = keycloak_openid_client.daimyo.client_id
  add_to_access_token      = true
}
