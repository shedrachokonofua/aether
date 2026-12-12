output "backup_stack_password" {
  value     = random_password.backup_stack_password.result
  sensitive = true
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
    openbao_kv_mount_path             = var.openbao_kv_mount_path
    kubernetes_service_account_issuer = local.k8s_serviceaccount_issuer
    operator_oidc_subject             = var.operator_oidc_subject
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
    assay_oauth_client_secret           = var.identity_secrets["assay_oauth_client_secret"]
    openwebui_oauth_client_secret       = var.identity_secrets["openwebui_oauth_client_secret"]
    litellm_mcp_exchange_client_secret  = var.identity_secrets["litellm_mcp_exchange_client_secret"]
    meridian_exchange_client_secret     = var.identity_secrets["meridian_exchange_client_secret"]
    immich_oauth_client_secret          = var.identity_secrets["immich_oauth_client_secret"]
    nextcloud_oauth_client_secret       = var.identity_secrets["nextcloud_oauth_client_secret"]
    coder_oauth_client_secret           = var.identity_secrets["coder_oauth_client_secret"]
    orion_oauth_client_secret           = var.identity_secrets["orion_oauth_client_secret"]
    deskplane_oauth_client_secret       = var.identity_secrets["deskplane_oauth_client_secret"]
    deskplane_mcp_auth_token            = var.identity_secrets["deskplane_mcp_auth_token"]
    orion_ntfy_topic                    = var.identity_secrets["orion_ntfy_topic"]
    orion_feed_ingest_token             = var.identity_secrets["orion_feed_ingest_token"]
    karakeep_oauth_client_secret        = var.identity_secrets["karakeep_oauth_client_secret"]
    memos_oauth_client_secret           = var.identity_secrets["memos_oauth_client_secret"]
    turmeric_oauth_client_secret        = var.identity_secrets["turmeric_oauth_client_secret"]
    snapotter_oauth_client_secret       = var.identity_secrets["snapotter_oauth_client_secret"]
    nextexplorer_oauth_client_secret    = var.identity_secrets["nextexplorer_oauth_client_secret"]
    miniflux_oauth_client_secret        = var.identity_secrets["miniflux_oauth_client_secret"]
    matrix_oauth_client_secret          = var.identity_secrets["matrix_oauth_client_secret"]
    grafana_oauth_client_secret         = var.identity_secrets["grafana_oauth_client_secret"]
    sourcegull_oauth_client_secret      = var.identity_secrets["sourcegull_oauth_client_secret"]
    pharos_oauth_client_secret          = var.identity_secrets["pharos_oauth_client_secret"]
    metatron_oauth_client_secret        = var.identity_secrets["metatron_oauth_client_secret"]
    metatron_clickhouse_password        = random_password.metatron_clickhouse_password.result
    metatron_proxy_auth_client_secret   = var.identity_secrets["metatron_proxy_auth_client_secret"]
    metatron_pentest_user_a_password    = var.identity_secrets["metatron_pentest_user_a_password"]
    metatron_pentest_user_b_password    = var.identity_secrets["metatron_pentest_user_b_password"]
    morpheus_in_par_url                 = var.morpheus_in_par_url
    morpheus_out_par_url                = var.morpheus_out_par_url
    cloud_audit_tailscale_client_id     = var.cloud_audit_tailscale_client_id
    cloud_audit_tailscale_client_secret = var.cloud_audit_tailscale_client_secret
    litellm_google_maps_api_key         = var.litellm_google_maps_api_key
  }
}
