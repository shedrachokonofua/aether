variable "proxmox_endpoint" {
  type = string
}

variable "proxmox_username" {
  type = string
}

variable "proxmox_password" {
  type = string
}

variable "router_password" {
  type = string
}

variable "desktop_password" {
  type = string
}

variable "authorized_keys" {
  type = list(string)
}

variable "keycloak_admin_password" {
  type      = string
  sensitive = true
}

variable "keycloak_admin_username" {
  type    = string
  default = "admin"
}

# Where the Keycloak provider talks to. Always https://auth.shdr.ch, except
# to rehearse the NixOS move: a plan against the build guest through an SSH
# tunnel (TF_VAR_keycloak_url=http://127.0.0.1:18080) must show no changes.
variable "keycloak_url" {
  type    = string
  default = "https://auth.shdr.ch"
}

variable "keycloak_shdrch_email" {
  type = string
}

variable "keycloak_shdrch_initial_password" {
  type      = string
  sensitive = true
}

variable "secrets" {
  type        = map(string)
  sensitive   = true
  description = "SOPS secrets map passed from root module"
}

variable "litellm_google_maps_api_key" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Google Maps API key for LiteLLM's Google Maps MCP server"
}

variable "cloud_audit_tailscale_client_id" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale OAuth client id for vigil (cloud_audit.tf)"
}

variable "cloud_audit_tailscale_client_secret" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale OAuth client secret for vigil (cloud_audit.tf)"
}

variable "home_gateway_cloudflare_dns_token" {
  type        = string
  sensitive   = true
  description = "DNS-01 token for the home gateway's Caddy (cloudflare_api_token.caddy_home), for kv/aether/home-gateway-stack"
}

variable "cloud_audit_cloudflare_api_token" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Cloudflare Audit-Logs-Read token for vigil (cloud_audit.tf)"
}

variable "cloud_audit_oci_token_exchange_client_id" {
  type        = string
  sensitive   = false # client ids are not secrets; kept with the secret for convenience
  default     = ""
  description = "OCI token-exchange app client id for the UPST exchange (oci/federation.tf output)"
}

variable "cloud_audit_oci_token_exchange_client_secret" {
  type        = string
  sensitive   = true
  default     = ""
  description = "OCI token-exchange app client secret for the UPST exchange (oci/federation.tf output)"
}

variable "cloud_audit_aws_role_arn" {
  type        = string
  default     = ""
  description = "AWS role vigil assumes (module.aws.cloud_audit_role_arn)"
}

variable "cloud_audit_aws_region" {
  type        = string
  default     = "us-east-1"
  description = "AWS region for vigil's signed calls"
}

variable "cloud_audit_gcp_wif_provider" {
  type        = string
  default     = ""
  description = "GCP WIF provider resource name for vigil (module.google cloud_audit_wif_provider)"
}

variable "cloud_audit_gcp_service_account" {
  type        = string
  default     = ""
  description = "GCP service account vigil impersonates (module.google cloud_audit_service_account_email)"
}

variable "cloud_audit_gcp_project_id" {
  type        = string
  default     = ""
  description = "GCP project for vigil's logging reads"
}

variable "cloud_audit_oci_domain_url" {
  type        = string
  default     = ""
  description = "OCI Identity Domain base URL (module.oci domain_url)"
}

variable "cloud_audit_oci_tenancy_ocid" {
  type        = string
  default     = ""
  description = "OCI tenancy OCID (audit compartment)"
}

variable "cloud_audit_tailnet" {
  type        = string
  default     = ""
  description = "Tailscale tailnet name for vigil's state differ"
}

variable "cloud_audit_cloudflare_account_id" {
  type        = string
  default     = ""
  description = "Cloudflare account id for vigil's audit-log reads"
}

variable "projects_root" {
  type        = string
  default     = ""
  description = "Parent directory containing sibling repos (daimyo, pop, turmeric); empty auto-detects from repo layout"
}

variable "litellm_google_maps_enabled" {
  type        = bool
  default     = false
  description = "Whether to deploy LiteLLM's Google Maps MCP server"
}

variable "morpheus_in_par_url" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Scoped write-only OCI PAR URL for metatron-morpheus-in manifests"
}

variable "morpheus_out_par_url" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Scoped list+read OCI PAR URL for metatron-morpheus-out sweep bundles"
}

variable "metatron_tailscale_guest_oauth_secret" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale OAuth client secret scoped to tag:metatron-guest for Metatron's active guest probe"
}

locals {
  vm = yamldecode(file("${path.module}/../../config/vm.yml"))
}

terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.71.0"
    }

    keycloak = {
      source  = "keycloak/keycloak"
      version = ">= 5.5.0"
    }

    vault = {
      source  = "hashicorp/vault"
      version = ">= 4.0.0"
    }

    talos = {
      source  = "siderolabs/talos"
      version = "~> 0.10"
    }

    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.0.1"
    }

    helm = {
      source  = "hashicorp/helm"
      version = "3.1.1"
    }

    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "1.18.0"
    }

    local = {
      source  = "hashicorp/local"
      version = ">= 2.5.0"
    }
    grafana = {
      source  = "grafana/grafana"
      version = "4.49.0"
    }
  }
}

provider "proxmox" {
  endpoint = var.proxmox_endpoint
  username = var.proxmox_username
  password = var.proxmox_password
  insecure = true
}

# OpenBao provider (Vault-compatible)
# Requires: task bao:login (token cached), then export VAULT_TOKEN=$(cat ~/.aether-toolbox/bao/token)
provider "vault" {
  address = "https://bao.home.shdr.ch"
}

provider "grafana" {
  url  = "https://grafana.home.shdr.ch"
  auth = "admin:${var.secrets["grafana_password"]}"
}

locals {
  # The Kubernetes providers reach the API through the Talos VIP, not through the single control-plane
  # node the generated kubeconfig names (talos-trinity). When that node's API server is down, a plan
  # cannot read the cluster and proposes creating releases that already exist; the VIP moves to a
  # healthy node. Null until a kubeconfig exists, exactly as before.
  kubernetes_provider_host = can(talos_cluster_kubeconfig.this.kubernetes_client_configuration.host) ? local.talos_cluster_endpoint : null
}

provider "kubernetes" {
  host                   = local.kubernetes_provider_host
  client_certificate     = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_certificate), null)
  client_key             = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_key), null)
  cluster_ca_certificate = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.ca_certificate), null)
}

provider "helm" {
  kubernetes = {
    host                   = local.kubernetes_provider_host
    client_certificate     = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_certificate), null)
    client_key             = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_key), null)
    cluster_ca_certificate = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.ca_certificate), null)
  }
}

provider "kubectl" {
  host                   = local.kubernetes_provider_host
  client_certificate     = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_certificate), null)
  client_key             = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.client_key), null)
  cluster_ca_certificate = try(base64decode(talos_cluster_kubeconfig.this.kubernetes_client_configuration.ca_certificate), null)
  load_config_file       = false
}
