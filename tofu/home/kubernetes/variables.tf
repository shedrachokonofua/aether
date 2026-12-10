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
