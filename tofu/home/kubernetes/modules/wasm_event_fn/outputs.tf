output "name" {
  description = "WorkloadDeployment name."
  value       = var.name
}

output "namespace" {
  description = "WorkloadDeployment namespace."
  value       = var.namespace
}

output "image" {
  description = "Pinned OCI component image."
  value       = var.image
}

output "service_account_name" {
  description = "Provisioned ServiceAccount name (null when no K8s RBAC rules were supplied)."
  value       = local.enable_k8s_rbac ? kubernetes_service_account_v1.this[0].metadata[0].name : null
}

output "k8s_token_secret_name" {
  description = "Provisioned ServiceAccount token Secret name (null when no K8s RBAC rules were supplied)."
  value       = local.enable_k8s_rbac ? kubernetes_secret_v1.k8s_token[0].metadata[0].name : null
}

output "jetstream_subscriptions" {
  description = "Formatted JetStream subscription specs registered on wasmcloud-nats."
  value       = local.jetstream_sub_strings
}
