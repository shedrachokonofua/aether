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
