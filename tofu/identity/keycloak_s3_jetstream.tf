# =============================================================================
# s3-jetstream — keyless identity for AWS SQS (same federated-jwt pattern as vigil)
# =============================================================================
# The events/s3-jetstream pod presents its projected Kubernetes SA JWT
# (aud=https://auth.shdr.ch/realms/aether, sub=system:serviceaccount:events:s3-jetstream)
# to Keycloak via `federated-jwt`, minting an aether-realm JWT with
# aud=s3-jetstream and sub=s3_jetstream_sub for AWS STS AssumeRoleWithWebIdentity.

resource "keycloak_openid_client" "s3_jetstream" {
  realm_id  = keycloak_realm.aether.id
  client_id = "s3-jetstream"
  name      = "S3 JetStream Bridge"
  enabled   = true

  access_type               = "CONFIDENTIAL"
  service_accounts_enabled  = true
  client_authenticator_type = "federated-jwt"

  standard_flow_enabled        = false
  implicit_flow_enabled        = false
  direct_access_grants_enabled = false
  consent_required             = false
  full_scope_allowed           = false

  extra_config = {
    "jwt.credential.issuer" = keycloak_oidc_identity_provider.talos_k8s.alias
    "jwt.credential.sub"    = "system:serviceaccount:events:s3-jetstream"
  }
}

resource "keycloak_openid_audience_protocol_mapper" "s3_jetstream_audience" {
  realm_id  = keycloak_realm.aether.id
  client_id = keycloak_openid_client.s3_jetstream.id
  name      = "s3-jetstream-audience"

  included_client_audience = keycloak_openid_client.s3_jetstream.client_id
  add_to_id_token          = true
  add_to_access_token      = true
}

output "s3_jetstream_sub" {
  description = "Keycloak sub of the s3-jetstream client's service-account user — pinned in AWS IAM role trust"
  value       = keycloak_openid_client.s3_jetstream.service_account_user_id
}
