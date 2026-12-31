# =============================================================================
# Individual Outputs (merged into secrets/tf-outputs.json by task tofu:write-outputs)
# =============================================================================

output "keycloak_grafana_client_secret" {
  value     = keycloak_openid_client.grafana.client_secret
  sensitive = true
}

output "keycloak_openwebui_client_secret" {
  value     = keycloak_openid_client.openwebui.client_secret
  sensitive = true
}

output "keycloak_gitlab_client_secret" {
  value     = keycloak_openid_client.gitlab.client_secret
  sensitive = true
}

output "keycloak_oauth2_proxy_client_secret" {
  value     = keycloak_openid_client.oauth2_proxy.client_secret
  sensitive = true
}

output "keycloak_karakeep_client_secret" {
  value     = keycloak_openid_client.karakeep.client_secret
  sensitive = true
}

output "keycloak_memos_client_secret" {
  value     = keycloak_openid_client.memos.client_secret
  sensitive = true
}

output "keycloak_cicada_client_secret" {
  description = "Keycloak client secret for the cicada service account (client credentials, realm aether)"
  value       = keycloak_openid_client.cicada.client_secret
  sensitive   = true
}

output "keycloak_cicada_automation_client_secret" {
  description = "Keycloak client secret for the cicada-automation operator service account (client credentials, realm aether)"
  value       = keycloak_openid_client.cicada_automation.client_secret
  sensitive   = true
}

output "keycloak_cicada_pop_publisher_aether_client_secret" {
  description = "Keycloak client secret for the cicada-pop-publisher service account (client credentials, realm aether; pop:deploy + pop:create)"
  value       = keycloak_openid_client.cicada_pop_publisher["aether"].client_secret
  sensitive   = true
}

output "keycloak_cicada_pop_publisher_seven30_client_secret" {
  description = "Keycloak client secret for the cicada-pop-publisher service account (client credentials, realm seven30; pop:deploy + pop:create)"
  value       = keycloak_openid_client.cicada_pop_publisher["seven30"].client_secret
  sensitive   = true
}

output "keycloak_orion_next_client_secret" {
  description = "Keycloak client secret Orion Next's worker exchanges tokens with (realm aether)"
  value       = keycloak_openid_client.orion_next.client_secret
  sensitive   = true
}

output "keycloak_metatron_client_secret" {
  description = "Keycloak client secret for the metatron service account (client credentials, realm aether)"
  value       = keycloak_openid_client.metatron.client_secret
  sensitive   = true
}

output "keycloak_beacon_cicada_client_secret" {
  description = "Keycloak client secret for the beacon-cicada service account (client credentials, realm aether)"
  value       = keycloak_openid_client.beacon_cicada.client_secret
  sensitive   = true
}

output "keycloak_ceph_rgw_client_id" {
  value = keycloak_openid_client.ceph_rgw.client_id
}

output "keycloak_realm_url" {
  description = "Keycloak aether realm OIDC issuer URL"
  value       = "https://auth.shdr.ch/realms/aether"
}

output "keycloak_shdrch_user_id" {
  description = "Keycloak shdrch user subject ID (for AWS/OCI OIDC sub claim and k8s operator binding)"
  value       = keycloak_user.shdrch_aether.id
}

# =============================================================================
# Cross-Stack Interface (consumed by core, k8s-platform, k8s-apps)
# =============================================================================

output "identity_config" {
  description = "Non-sensitive cross-stack identity configuration"
  value = {
    kv_mount_path           = vault_mount.kv.path
    keycloak_shdrch_user_id = keycloak_user.shdrch_aether.id
    cloud_audit_sub         = keycloak_openid_client.cloud_audit.service_account_user_id
    s3_jetstream_sub        = keycloak_openid_client.s3_jetstream.service_account_user_id
    keycloak_realm_url      = "https://auth.shdr.ch/realms/aether"
    keycloak_ceph_rgw_cid   = keycloak_openid_client.ceph_rgw.client_id
    delphi_admin_sa_sub     = keycloak_openid_client.delphi.service_account_user_id
    foundry_cicada_sa_sub   = keycloak_openid_client.foundry_cicada.service_account_user_id
    beacon_cicada_sa_sub    = keycloak_openid_client.beacon_cicada.service_account_user_id
    metatron_sa_sub         = keycloak_openid_client.metatron.service_account_user_id
  }
}

output "identity_secrets" {
  description = "Sensitive cross-stack identity secrets (Keycloak OAuth clients and OpenBao-managed tokens)"
  sensitive   = true
  value = {
    oauth2_proxy_client_secret                 = keycloak_openid_client.oauth2_proxy.client_secret
    assay_oauth_client_secret                  = keycloak_openid_client.assay_cockpit.client_secret
    openwebui_oauth_client_secret              = keycloak_openid_client.openwebui.client_secret
    litellm_mcp_exchange_client_secret         = keycloak_openid_client.litellm_mcp_exchange.client_secret
    meridian_exchange_client_secret            = keycloak_openid_client.meridian_exchange.client_secret
    immich_oauth_client_secret                 = keycloak_openid_client.immich.client_secret
    nextcloud_oauth_client_secret              = keycloak_openid_client.nextcloud.client_secret
    coder_oauth_client_secret                  = keycloak_openid_client.coder.client_secret
    orion_oauth_client_secret                  = keycloak_openid_client.orion.client_secret
    deskplane_oauth_client_secret              = keycloak_openid_client.deskplane.client_secret
    deskplane_mcp_auth_token                   = random_password.deskplane_mcp_auth.result
    orion_ntfy_topic                           = random_password.orion_ntfy_topic.result
    orion_feed_ingest_token                    = random_password.orion_feed_ingest_token.result
    karakeep_oauth_client_secret               = keycloak_openid_client.karakeep.client_secret
    memos_oauth_client_secret                  = keycloak_openid_client.memos.client_secret
    turmeric_runtime_client_secret             = keycloak_openid_client.turmeric_runtime.client_secret
    turmeric_oauth_client_secret               = keycloak_openid_client.turmeric.client_secret
    snapotter_oauth_client_secret              = keycloak_openid_client.snapotter.client_secret
    nextexplorer_oauth_client_secret           = keycloak_openid_client.nextexplorer.client_secret
    miniflux_oauth_client_secret               = keycloak_openid_client.miniflux.client_secret
    matrix_oauth_client_secret                 = keycloak_openid_client.matrix.client_secret
    grafana_oauth_client_secret                = keycloak_openid_client.grafana.client_secret
    sourcegull_oauth_client_secret             = keycloak_openid_client.sourcegull.client_secret
    pharos_oauth_client_secret                 = keycloak_openid_client.pharos.client_secret
    delphi_oauth_client_secret                 = keycloak_openid_client.delphi.client_secret
    metatron_oauth_client_secret               = keycloak_openid_client.metatron.client_secret
    cicada_pop_publisher_aether_client_secret  = keycloak_openid_client.cicada_pop_publisher["aether"].client_secret
    cicada_pop_publisher_seven30_client_secret = keycloak_openid_client.cicada_pop_publisher["seven30"].client_secret
    metatron_proxy_auth_client_secret          = keycloak_openid_client.metatron_proxy_auth.client_secret
    metatron_pentest_user_a_password           = random_password.metatron_pentest_user_a.result
    metatron_pentest_user_b_password           = random_password.metatron_pentest_user_b.result
    ntfy_shdrch_password                       = random_password.ntfy_shdrch_password.result
    ntfy_shdrch_bcrypt                         = random_password.ntfy_shdrch_password.bcrypt_hash
    ntfy_shdrch_token                          = "tk_${random_string.ntfy_shdrch_token_suffix.result}"
    ntfy_apprise_bcrypt                        = random_password.ntfy_apprise_password.bcrypt_hash
    ntfy_apprise_token                         = "tk_${random_string.ntfy_apprise_token_suffix.result}"
    ntfy_fleet_bcrypt                          = random_password.ntfy_fleet_password.bcrypt_hash
    ntfy_fleet_token                           = "tk_${random_string.ntfy_fleet_token_suffix.result}"
    ntfy_metatron_bcrypt                       = random_password.ntfy_metatron_password.bcrypt_hash
    ntfy_metatron_token                        = "tk_${random_string.ntfy_metatron_token_suffix.result}"
  }
}
