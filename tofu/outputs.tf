output "home_backup_stack_password" {
  value     = module.home.backup_stack_password
  sensitive = true
}

output "ssh_authorized_keys" {
  value = local.authorized_keys
}

output "aws_offsite_backup_bucket_name" {
  value = module.aws.offsite_backup_bucket_name
}

output "aws_offsite_backup_bucket_arn" {
  value = module.aws.offsite_backup_bucket_arn
}

output "aws_offsite_backup_role_arn" {
  value = module.aws.offsite_backup_role_arn
}

output "aws_offsite_backup_profile_arn" {
  value = module.aws.offsite_backup_profile_arn
}

output "aws_offsite_backup_trust_anchor_arn" {
  value = module.aws.offsite_backup_trust_anchor_arn
}

output "aws_public_gateway_ip" {
  value = module.aws.public_gateway_ip
}

output "aws_public_gateway_public_key" {
  value = module.aws.public_gateway_public_key
}

output "aws_public_gateway_private_key" {
  value     = module.aws.public_gateway_private_key
  sensitive = true
}

output "google_uptime_monitor_ip" {
  value       = try(module.google[0].uptime_monitor_ip, "")
  description = "Public IP of the GCP uptime monitor VM"
}

output "google_uptime_monitor_public_key" {
  value       = try(module.google[0].uptime_monitor_public_key, "")
  description = "Public SSH key for the GCP uptime monitor VM"
}

output "google_uptime_monitor_private_key" {
  value       = try(module.google[0].uptime_monitor_private_key, "")
  sensitive   = true
  description = "Private SSH key for the GCP uptime monitor VM"
}

output "oci_a1_ip" {
  value       = try(module.oci[0].a1_ip, "")
  description = "Public IP of the offsite OCI A1 workhorse"
}

output "oci_a1_private_key" {
  value       = try(module.oci[0].a1_private_key, "")
  sensitive   = true
  description = "Private SSH key for the OCI A1 box"
}

output "oci_domain_url" {
  value       = try(module.oci[0].domain_url, "")
  description = "OCI Identity Domain OAuth/SCIM base URL (token-exchange endpoint)"
}

output "oci_tokenexchange_client_id" {
  value       = try(module.oci[0].tokenexchange_client_id, "")
  description = "Confidential app client_id for Keycloak->OCI UPST token-exchange"
}

output "oci_tokenexchange_client_secret" {
  value       = try(module.oci[0].tokenexchange_client_secret, "")
  sensitive   = true
  description = "Confidential app client_secret for Keycloak->OCI UPST token-exchange"
}

output "oci_morpheus_public_ip" {
  value       = try(module.oci[0].morpheus_public_ip, "")
  description = "Public IPv4 address of the stateless morpheus OCI vantage"
}

output "oci_morpheus_instance_id" {
  value       = try(module.oci[0].morpheus_instance_id, "")
  description = "OCID of the morpheus OCI instance"
}

output "oci_morpheus_in_bucket" {
  value       = try(module.oci[0].morpheus_in_bucket, "")
  description = "OCI Object Storage bucket for signed morpheus scan manifests"
}

output "oci_morpheus_out_bucket" {
  value       = try(module.oci[0].morpheus_out_bucket, "")
  description = "OCI Object Storage bucket for write-only morpheus sweep results"
}

output "oci_morpheus_object_storage_namespace" {
  value       = try(module.oci[0].morpheus_object_storage_namespace, "")
  description = "OCI Object Storage namespace hosting morpheus In/Out buckets"
}

output "tailscale_admin_gateway_oauth_client_id" {
  value = tailscale_oauth_client.admin_gateway_oauth_client.id
}

output "tailscale_admin_gateway_oauth_client_secret" {
  value     = tailscale_oauth_client.admin_gateway_oauth_client.key
  sensitive = true
}

output "tailscale_home_gateway_oauth_client_secret" {
  value     = tailscale_oauth_client.home_gateway_oauth_client.key
  sensitive = true
}

output "cloudflare_caddy_home_token" {
  description = "DNS-01 token for Caddy on the home gateway"
  value       = cloudflare_api_token.caddy_home.value
  sensitive   = true
}

output "cloudflare_caddy_public_token" {
  description = "DNS-01 token for Caddy on the public gateway"
  value       = cloudflare_api_token.caddy_public.value
  sensitive   = true
}

output "home_gateway_tailscale_ip" {
  description = "Shared home gateway Tailscale IP (for co-founder split DNS and Caddy bind)"
  value       = data.tailscale_device.home_gateway.addresses[0]
}

output "home_admin_gateway_tailscale_ip" {
  description = "Admin-only home gateway Tailscale IP (diagnostic; admin split DNS uses the LAN router)"
  value       = data.tailscale_device.admin_gateway.addresses[0]
}

output "aws_ses_smtp_username" {
  value = module.aws.ses_smtp_username
}

output "aws_ses_smtp_password" {
  value     = module.aws.ses_smtp_password
  sensitive = true
}

output "aws_ses_domain_dkim_tokens" {
  value = module.aws.ses_domain_dkim_tokens
}

output "aws_ses_domain_verification_token" {
  value = module.aws.ses_domain_verification_token
}

output "google_maps_litellm_api_key" {
  description = "Google Maps API key used by the LiteLLM Google Maps MCP sidecar"
  value       = local.litellm_google_maps_api_key
  sensitive   = true
}

output "google_project_id" {
  description = "Google Cloud project used for Aether resources"
  value       = nonsensitive(local.google.project_id)
}

output "google_workload_identity_provider_audience" {
  description = "Workload Identity Federation audience used by task login"
  value       = try(module.google[0].workload_identity_provider_audience, "")
}

output "google_tofu_service_account_email" {
  description = "Google service account impersonated by task login through WIF"
  value       = try(module.google[0].tofu_service_account_email, "")
}




output "keycloak_grafana_client_secret" {
  value     = module.home.keycloak_grafana_client_secret
  sensitive = true
}

output "keycloak_openwebui_client_secret" {
  value     = module.home.keycloak_openwebui_client_secret
  sensitive = true
}

output "keycloak_gitlab_client_secret" {
  value     = module.home.keycloak_gitlab_client_secret
  sensitive = true
}

output "keycloak_oauth2_proxy_client_secret" {
  value     = module.home.keycloak_oauth2_proxy_client_secret
  sensitive = true
}

output "keycloak_cicada_client_secret" {
  description = "Keycloak client secret for the cicada service account (client credentials, realm aether)"
  value       = module.home.keycloak_cicada_client_secret
  sensitive   = true
}

output "keycloak_cicada_automation_client_secret" {
  description = "Keycloak client secret for the cicada-automation operator service account (client credentials, realm aether)"
  value       = module.home.keycloak_cicada_automation_client_secret
  sensitive   = true
}

# AWS OIDC Federation (for task login)
output "keycloak_oidc_provider_arn" {
  description = "ARN of the Keycloak OIDC identity provider in AWS"
  value       = module.aws.keycloak_oidc_provider_arn
}

output "aws_admin_role_arn" {
  description = "ARN of the admin role for SSO users in AWS"
  value       = module.aws.admin_role_arn
}

# Kubernetes / Talos
output "talos_kubeconfig" {
  description = "Kubeconfig for the Talos Kubernetes cluster"
  value       = module.home.talos_kubeconfig
  sensitive   = true
}

output "talos_client_configuration" {
  description = "Talosconfig for talosctl"
  value       = module.home.talos_client_configuration
  sensitive   = true
}

output "cloudflare_uptime_monitor_tunnel_token" {
  description = "Cloudflare Tunnel Token for the uptime monitor"
  value       = data.cloudflare_zero_trust_tunnel_cloudflared_token.uptime_monitor_tunnel_token.token
  sensitive   = true
}

output "cloudflare_aop_ca_cert_pem" {
  description = "Private CA certificate PEM verifying Cloudflare Authenticated Origin Pulls mTLS client certs on link"
  value       = tls_self_signed_cert.cloudflare_aop_ca.cert_pem
}

output "kubernetes_config" {
  description = "Non-sensitive cross-stack configuration from core to standalone tofu/kubernetes root"
  value       = module.home.kubernetes_config
  sensitive   = true
}

output "kubernetes_secrets" {
  description = "Sensitive cross-stack secrets from core to standalone tofu/kubernetes root"
  value       = module.home.kubernetes_secrets
  sensitive   = true
}
