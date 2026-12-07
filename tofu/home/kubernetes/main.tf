# =============================================================================
# Kubernetes Workloads Module
# =============================================================================
# Platform components deployed to the Talos cluster after bootstrap.
#
# This module manages:
#   - Cilium CNI (networking, L2 announcements, Gateway API)
#   - cert-manager + step-issuer + istio-csr (certificate management via step-ca)
#   - Istio Ambient (service mesh, CA delegated to cert-manager)
#   - Gateway API (ingress)
#   - Ceph CSI (storage)
#   - OTEL Collectors (observability)
#   - Metrics Server (resource metrics API)
#   - Kyverno (policy guardrails)
#   - Tetragon, Trivy Operator (security observability)
#   - Headlamp (dashboard)
#   - GitLab Agent (CI/CD deployments)

terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.23.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = ">= 2.11.0"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.0.0"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = ">= 1.14.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.0.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = ">= 5.0.0"
    }
    grafana = {
      source  = "grafana/grafana"
      version = "4.49.0"
    }
  }
}

variable "cluster_name" {
  type        = string
  description = "Kubernetes cluster name"
}

variable "workload_vip" {
  type        = string
  description = "Cilium L2 VIP for LoadBalancer services"
}

variable "vcluster_vip" {
  type        = string
  description = "Cilium L2 VIP for Seven30 vcluster API server"
}

variable "oidc_issuer_url" {
  type        = string
  description = "OIDC issuer URL for authentication"
}

variable "oidc_client_id" {
  type        = string
  description = "OIDC client ID"
}

variable "cloud_audit" {
  type = object({
    aws_role_arn          = string
    aws_region            = string
    gcp_wif_provider      = string
    gcp_service_account   = string
    gcp_project_id        = string
    oci_domain_url        = string
    oci_tenancy_ocid      = string
    tailnet               = string
    cloudflare_account_id = string
  })
  default     = null
  description = "vigil runtime config (cloud_audit.tf); null disables the cloud-audit deployment"
}

variable "gateway_api_version" {
  type        = string
  description = "Gateway API CRD version"
}

variable "kubeconfig_raw" {
  type        = string
  sensitive   = true
  description = "Raw kubeconfig for kubectl commands"
}

variable "kubernetes_host" {
  type        = string
  sensitive   = true
  description = "Kubernetes API server URL for OpenBao Kubernetes auth"
}

variable "kubernetes_ca_certificate" {
  type        = string
  sensitive   = true
  description = "Base64-encoded Kubernetes API CA certificate for OpenBao Kubernetes auth"
}

variable "kubernetes_service_account_issuer" {
  type        = string
  description = "Issuer of projected Kubernetes service-account JWTs for OpenBao validation"
}

variable "openbao_kv_mount_path" {
  type        = string
  description = "OpenBao KV v2 mount path used by External Secrets"
}

variable "secrets" {
  type        = map(string)
  sensitive   = true
  description = "SOPS secrets map (for Ceph credentials)"
}


# =============================================================================
# OpenWebUI OIDC
# =============================================================================

variable "assay_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Assay Cockpit Keycloak OIDC client secret"
}

variable "assay_allowed_email" {
  type        = string
  description = "Email address allowed to access the Assay Cockpit"
}

variable "litellm_mcp_exchange_client_secret" {
  type        = string
  sensitive   = true
  description = "Keycloak client secret LiteLLM uses to exchange callers' tokens for Daimyo-audience tokens (keycloak.tf litellm_mcp_exchange)"
}

variable "meridian_exchange_client_secret" {
  type        = string
  sensitive   = true
  description = "Client secret Meridian exchanges callers' tokens with at Keycloak (keycloak.tf meridian_exchange)"
}

variable "deskplane_mcp_auth_token" {
  type        = string
  sensitive   = true
  description = "Bearer token Deskplane's MCP server requires on /mcp (openbao_daimyo.tf)"
}

variable "orion_ntfy_topic" {
  type        = string
  sensitive   = true
  description = "Random ntfy topic Orion publishes needsYou feed cards to (openbao_daimyo.tf)"
}

variable "orion_feed_ingest_token" {
  type        = string
  sensitive   = true
  description = "Bearer token authorizing Daimyo workflows (e.g. Inquest v2) to POST /api/feed/cards on Orion (openbao_daimyo.tf)"
}

variable "openwebui_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "OpenWebUI Keycloak OIDC client secret"
}

variable "immich_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Immich Keycloak OIDC client secret"
}

variable "nextcloud_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Nextcloud Keycloak OIDC client secret (registered as user_oidc provider after install)"
}

variable "litellm_mcp_url" {
  type        = string
  description = "LiteLLM MCP endpoint URL used by OpenWebUI's native MCP client"
}

variable "litellm_google_maps_api_key" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Google Maps API key used by LiteLLM's Google Maps MCP sidecar"
}

variable "litellm_google_maps_enabled" {
  type        = bool
  default     = false
  description = "Whether to deploy LiteLLM's Google Maps MCP sidecar"
}

variable "coder_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Coder Keycloak OIDC client secret"
}

variable "orion_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Orion Keycloak OIDC client secret"
}

variable "deskplane_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Deskplane Keycloak OIDC client secret"
}

variable "karakeep_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Karakeep Keycloak OIDC client secret"
}

variable "turmeric_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Turmeric Keycloak OIDC client secret"
}

variable "memos_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Memos Keycloak OIDC client secret (consumed by bootstrap Job — Memos has no OIDC env vars)"
}

variable "snapotter_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "SnapOtter Keycloak OIDC client secret"
}

variable "nextexplorer_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "nextExplorer Keycloak OIDC client secret"
}

variable "miniflux_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Miniflux Keycloak OIDC client secret"
}

variable "matrix_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Matrix Synapse Keycloak OIDC client secret"
}

variable "sourcegull_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Sourcegull Keycloak OIDC client secret"
}

variable "pharos_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Pharos Keycloak OIDC client secret"
}

variable "metatron_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Metatron Keycloak OIDC service-account client secret"
}

variable "metatron_clickhouse_password" {
  type        = string
  sensitive   = true
  description = "Metatron ClickHouse service password on monitoring-stack"
}

# =============================================================================
# NFS Storage
# =============================================================================

variable "nfs_server_ip" {
  type        = string
  description = "NFS server IP (smith NFS LXC on vyos network)"
}

# =============================================================================
# Media Stack
# =============================================================================

variable "rotating_proxy_addr" {
  type        = string
  description = "SOCKS5 rotating proxy address for tuliprox (host:port)"
}

# =============================================================================
# Shared Locals
# =============================================================================

locals {
  # Cilium creates a service for the Gateway
  cilium_gateway_service = "cilium-gateway-main-gateway.default.svc.cluster.local"

  # Shared placement rule for components kept out of the 4GB Pi pool.
  # This is a capacity/scope decision, not an architecture one; genuine arch
  # limits belong in the arch-labeler.
  off_arm_pool = {
    nodeAffinity = {
      requiredDuringSchedulingIgnoredDuringExecution = {
        nodeSelectorTerms = [{
          matchExpressions = [{
            key      = "aether.sh/node-pool"
            operator = "NotIn"
            values   = ["arm"]
          }]
        }]
      }
    }
  }
}

variable "operator_oidc_subject" {
  description = "OIDC subject (Keycloak user id) of the human operator."
  type        = string
}
