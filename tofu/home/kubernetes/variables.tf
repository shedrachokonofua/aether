variable "grafana_oauth_client_secret" {
  type        = string
  sensitive   = true
  description = "Grafana Keycloak OIDC client secret"
}

variable "cloud_audit_tailscale_client_id" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale OAuth client id for Metatron enrichment CronJob (sync-tailscale)"
}

variable "cloud_audit_tailscale_client_secret" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale OAuth client secret for Metatron enrichment CronJob (sync-tailscale)"
}

variable "morpheus_in_par_url" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Scoped write-only OCI PAR URL for Metatron Core to publish signed morpheus manifests"
}

variable "morpheus_out_par_url" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Scoped list+read OCI PAR URL for Metatron Core to ingest morpheus WAN sweeps"
}

variable "metatron_proxy_auth_client_secret" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Confidential Keycloak OIDC client secret for metatron-recording-proxy synthetic test auth profiles"
}

variable "metatron_pentest_user_a_password" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Synthetic low-priv test user-a password mounted strictly into metatron-recording-proxy"
}

variable "metatron_pentest_user_b_password" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Synthetic low-priv test user-b password mounted strictly into metatron-recording-proxy"
}

variable "projects_root" {
  type        = string
  default     = ""
  description = "Parent directory containing sibling repos (daimyo, pop, turmeric); empty auto-detects 4 or 5 levels up"
}

locals {
  projects_root = (
    var.projects_root != ""
    ? var.projects_root
    : (
      fileexists("${path.module}/../../../../daimyo/deploy/helm/daimyo/Chart.yaml") ||
      fileexists("${path.module}/../../../../turmeric/deploy/helm/turmeric/Chart.yaml")
      ? "${path.module}/../../../.."
      : "${path.module}/../../../../.."
    )
  )
}
