output "k8s_storage_class" {
  description = "Default Kubernetes storage class"
  value       = module.kubernetes.storage_class
}

output "k8s_otel_endpoint" {
  description = "OTLP endpoint for apps to send telemetry"
  value       = module.kubernetes.otel_daemonset_service
}

output "openwebui_k8s_url" {
  description = "OpenWebUI URL running in Kubernetes"
  value       = module.kubernetes.openwebui_url
}

output "synthetic_probe_targets" {
  description = "HTTP synthetic probe targets from Kubernetes namespace contracts and explicit off-Kubernetes services"
  value       = distinct(concat(module.kubernetes.synthetic_probe_targets, local.core_cfg.synthetic_probe_off_k8s_targets))
}
