output "backup_stack_password" {
  value     = random_password.backup_stack_password.result
  sensitive = true
}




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

output "keycloak_metatron_client_secret" {
  description = "Keycloak client secret for the metatron service account (client credentials, realm aether)"
  value       = keycloak_openid_client.metatron.client_secret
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
  description = "Keycloak shdrch user subject ID (for AWS OIDC sub claim)"
  value       = keycloak_user.shdrch_aether.id
}

# =============================================================================
# Talos Kubernetes Cluster
# =============================================================================

output "talos_kubeconfig" {
  description = "Kubeconfig for the Talos Kubernetes cluster"
  value       = talos_cluster_kubeconfig.this.kubeconfig_raw
  sensitive   = true
}

output "talos_client_configuration" {
  description = "Talosctl client configuration"
  value       = data.talos_client_configuration.this.talos_config
  sensitive   = true
}

output "talos_cluster_endpoint" {
  description = "Kubernetes API server endpoint (uses API VIP)"
  value       = local.talos_cluster_endpoint
}

output "talos_api_vip" {
  description = "Talos native VIP for API server / kubectl"
  value       = local.talos_api_vip
}

output "talos_workload_vip" {
  description = "Cilium L2 announced VIP for LoadBalancer services"
  value       = local.talos_workload_vip
}

output "talos_machine_secrets" {
  description = "Talos machine secrets for generating configs"
  value       = talos_machine_secrets.this.machine_secrets
  sensitive   = true
}

# =============================================================================
# Cross-Stack Interface to tofu/kubernetes/
# =============================================================================

output "kubernetes_config" {
  description = "Non-sensitive cross-stack configuration from core/home to standalone tofu/kubernetes root"
  sensitive   = true
  value = {
    cluster_name                      = local.talos_cluster_name
    workload_vip                      = local.talos_workload_vip
    vcluster_vip                      = local.talos_vcluster_vip
    oidc_issuer_url                   = local.oidc_issuer_url
    oidc_client_id                    = local.oidc_client_id
    gateway_api_version               = local.gateway_api_version
    kubernetes_host                   = local.talos_cluster_endpoint
    kubernetes_provider_host          = local.kubernetes_provider_host
    kubernetes_ca_certificate         = talos_cluster_kubeconfig.this.kubernetes_client_configuration.ca_certificate
    openbao_kv_mount_path             = vault_mount.kv.path
    kubernetes_service_account_issuer = local.k8s_serviceaccount_issuer
    operator_oidc_subject             = keycloak_user.shdrch_aether.id
    assay_allowed_email               = var.keycloak_shdrch_email
    litellm_mcp_url                   = "http://litellm.litellm.svc.cluster.local:4000/mcp"
    litellm_google_maps_enabled       = var.litellm_google_maps_enabled
    nfs_server_ip                     = local.vm.nfs.ip.vyos
    rotating_proxy_addr               = "${local.vm.home_gateway_stack.ip}:${local.vm.home_gateway_stack.ports.rotating_proxy}"
    synthetic_probe_off_k8s_targets   = local.synthetic_probe_off_k8s_targets
    cloud_audit = {
      aws_role_arn          = var.cloud_audit_aws_role_arn
      aws_region            = var.cloud_audit_aws_region
      gcp_wif_provider      = var.cloud_audit_gcp_wif_provider
      gcp_service_account   = var.cloud_audit_gcp_service_account
      gcp_project_id        = var.cloud_audit_gcp_project_id
      oci_domain_url        = var.cloud_audit_oci_domain_url
      oci_tenancy_ocid      = var.cloud_audit_oci_tenancy_ocid
      tailnet               = var.cloud_audit_tailnet
      cloudflare_account_id = var.cloud_audit_cloudflare_account_id
    }
  }
}

output "kubernetes_secrets" {
  description = "Sensitive cross-stack secrets from core/home to standalone tofu/kubernetes root"
  sensitive   = true
  value = {
    kubeconfig_raw                      = talos_cluster_kubeconfig.this.kubeconfig_raw
    kubernetes_client_certificate       = try(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_certificate, null)
    kubernetes_client_key               = try(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_key, null)
    assay_oauth_client_secret           = keycloak_openid_client.assay_cockpit.client_secret
    openwebui_oauth_client_secret       = keycloak_openid_client.openwebui.client_secret
    litellm_mcp_exchange_client_secret  = keycloak_openid_client.litellm_mcp_exchange.client_secret
    meridian_exchange_client_secret     = keycloak_openid_client.meridian_exchange.client_secret
    immich_oauth_client_secret          = keycloak_openid_client.immich.client_secret
    nextcloud_oauth_client_secret       = keycloak_openid_client.nextcloud.client_secret
    coder_oauth_client_secret           = keycloak_openid_client.coder.client_secret
    orion_oauth_client_secret           = keycloak_openid_client.orion.client_secret
    deskplane_oauth_client_secret       = keycloak_openid_client.deskplane.client_secret
    deskplane_mcp_auth_token            = random_password.deskplane_mcp_auth.result
    orion_ntfy_topic                    = random_password.orion_ntfy_topic.result
    orion_feed_ingest_token             = random_password.orion_feed_ingest_token.result
    karakeep_oauth_client_secret        = keycloak_openid_client.karakeep.client_secret
    memos_oauth_client_secret           = keycloak_openid_client.memos.client_secret
    turmeric_oauth_client_secret        = keycloak_openid_client.turmeric.client_secret
    snapotter_oauth_client_secret       = keycloak_openid_client.snapotter.client_secret
    nextexplorer_oauth_client_secret    = keycloak_openid_client.nextexplorer.client_secret
    miniflux_oauth_client_secret        = keycloak_openid_client.miniflux.client_secret
    matrix_oauth_client_secret          = keycloak_openid_client.matrix.client_secret
    grafana_oauth_client_secret         = keycloak_openid_client.grafana.client_secret
    sourcegull_oauth_client_secret      = keycloak_openid_client.sourcegull.client_secret
    pharos_oauth_client_secret          = keycloak_openid_client.pharos.client_secret
    metatron_oauth_client_secret        = keycloak_openid_client.metatron.client_secret
    metatron_clickhouse_password        = random_password.metatron_clickhouse_password.result
    metatron_proxy_auth_client_secret   = keycloak_openid_client.metatron_proxy_auth.client_secret
    metatron_pentest_user_a_password    = random_password.metatron_pentest_user_a.result
    metatron_pentest_user_b_password    = random_password.metatron_pentest_user_b.result
    morpheus_in_par_url                 = var.morpheus_in_par_url
    morpheus_out_par_url                = var.morpheus_out_par_url
    cloud_audit_tailscale_client_id     = var.cloud_audit_tailscale_client_id
    cloud_audit_tailscale_client_secret = var.cloud_audit_tailscale_client_secret
    litellm_google_maps_api_key         = var.litellm_google_maps_api_key
  }
}
