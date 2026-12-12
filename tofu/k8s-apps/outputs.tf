output "openwebui_k8s_url" {
  description = "OpenWebUI URL running in Kubernetes"
  value       = "https://${local.openwebui_host}"
}

output "coder_url" {
  description = "Coder public URL via Gateway API"
  value       = "https://${local.coder_host}"
}
