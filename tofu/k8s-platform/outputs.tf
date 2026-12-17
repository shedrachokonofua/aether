# =============================================================================
# Public Outputs (merged into secrets/tf-outputs.json by task tofu:write-outputs)
# =============================================================================

output "k8s_storage_class" {
  description = "Default Kubernetes storage class"
  value       = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name
}

output "k8s_otel_endpoint" {
  description = "OTLP endpoint for apps to send telemetry"
  value       = "otel-daemonset-opentelemetry-collector.${module.namespace["system"].name}.svc.cluster.local:4317"
}

output "synthetic_probe_targets" {
  description = "HTTP synthetic probe targets from Kubernetes namespace contracts and explicit off-Kubernetes services"
  value       = distinct(concat(local.synthetic_probe_targets, local.synthetic_probe_off_k8s_targets))
}

output "cilium_version" {
  description = "Installed Cilium version"
  value       = helm_release.cilium.version
}

output "vcluster_seven30_version" {
  description = "Installed vcluster version for Seven30 studio"
  value       = helm_release.vcluster_seven30.version
}

output "goldilocks_version" {
  description = "Installed Goldilocks chart version"
  value       = helm_release.goldilocks.version
}

output "tetragon_version" {
  description = "Installed Tetragon chart version"
  value       = helm_release.tetragon.version
}

output "trivy_operator_version" {
  description = "Installed Trivy Operator chart version"
  value       = helm_release.trivy_operator.version
}

# =============================================================================
# Cross-Stack Interface (consumed by tofu/k8s-apps/)
# =============================================================================

output "platform_config" {
  description = "Non-sensitive Kubernetes platform configuration consumed by k8s-apps"
  value = {
    namespaces = { for k, m in module.namespace : k => m.name }

    # Storage & PVCs
    storage_class_ceph_rbd     = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name
    storage_class_cephfs       = kubernetes_storage_class_v1.cephfs.metadata[0].name
    storage_class_nfs_hdd      = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name
    cephfs_name                = local.cephfs_name
    ceph_csi_fs_secret_name    = kubernetes_secret_v1.ceph_csi_fs.metadata[0].name
    gpu_model_storage_pvc_name = kubernetes_persistent_volume_claim_v1.gpu_model_storage.metadata[0].name

    # Auth / PKI / ESO
    vault_k8s_auth_path               = vault_auth_backend.kubernetes_aether.path
    eso_secret_path_prefix            = local.eso_secret_path_prefix
    openbao_external_secrets_audience = local.openbao_external_secrets_audience
    step_ca_url                       = local.step_ca_url
    step_ca_root_pem                  = local.step_ca_root_pem
    machine_bootstrap_kid             = local.machine_bootstrap_kid

    # CNPG & DB Backups
    cnpg_namespace              = local.cnpg_namespace
    cnpg_node_maintenance       = local.cnpg_node_maintenance
    cnpg_smart_shutdown_timeout = local.cnpg_smart_shutdown_timeout
    cnpg_storage_class          = local.cnpg_storage_class
    cnpg_barman_plugin_name     = local.cnpg_barman_plugin_name
    db_backup_bucket            = local.db_backup_bucket
    db_backup_s3_endpoint       = local.db_backup_s3_endpoint
    db_backup_pg_image          = local.db_backup_pg_image
    db_backup_namespaces        = sort(tolist(local.db_backup_namespaces))
    db_backup_s3_secret_names   = { for k, s in kubernetes_secret_v1.db_backup_s3 : k => s.metadata[0].name }

    # Temporal / Nix Cache coordinates (needed by db_backups.tf in k8s-apps)
    temporal_cnpg_cluster = local.temporal_cnpg_cluster
    temporal_pg_user      = local.temporal_pg_user
    temporal_pg_db        = local.temporal_pg_db
    temporal_pg_port      = local.temporal_pg_port
    nix_cache_namespace   = local.nix_cache_namespace
    ncps_bucket           = local.ncps_bucket
    ncps_port             = local.ncps_port
    attic_bucket          = local.attic_bucket
    attic_port            = local.attic_port

    # Events (NATS)
    events_ns                         = local.events_ns
    events_nats_url                   = local.events_nats_url
    events_nats_daimyo_default_uri    = local.events_nats_daimyo_default_uri
    events_nats_daimyo_dev_client_uri = local.events_nats_daimyo_dev_client_uri
    events_nats_daimyo_org_uris       = local.events_nats_daimyo_org_uris
    events_nats_turmeric_api_uri      = local.events_nats_turmeric_api_uri
    events_nats_turmeric_ingest_uri   = local.events_nats_turmeric_ingest_uri
    events_nats_turmeric_worker_uri   = local.events_nats_turmeric_worker_uri
    events_nats_augur_uri             = local.events_nats_augur_uri
    events_nats_augur_trainer_uri     = local.events_nats_augur_trainer_uri
    events_nats_delphi_server_uri     = local.events_nats_delphi_server_uri
    events_nats_cicada_events_uri     = local.events_nats_cicada_events_uri
    events_nats_cicada_org_uris       = local.events_nats_cicada_org_uris
    events_nats_metatron_personal_uri = local.events_nats_metatron_personal_uri
    events_nats_orion_personal_uri    = local.events_nats_orion_personal_uri
    events_nats_pop_live_personal_uri = local.events_nats_pop_live_personal_uri

    # Scheduling / GPU / Observability / Registries / vCluster
    aether_priority_classes = local.aether_priority_classes
    gpu_node_selector       = local.gpu_node_selector
    gpu_neo_node_selector   = local.gpu_neo_node_selector
    grafana_host            = local.grafana_host
    vcluster_namespace      = local.vcluster_namespace
    pop_registry_host       = local.pop_registry_host
    wasmcloud_registry_host = local.wasmcloud_registry_host
  }
}

output "platform_secrets" {
  description = "Sensitive Kubernetes platform secrets consumed by k8s-apps"
  sensitive   = true
  value = {
    grafana_orion_sa_token        = grafana_service_account_token.orion.key
    temporal_postgres_password    = random_password.temporal_postgres_password.result
    nix_cache_s3_access_key       = random_password.nix_cache_s3_access_key.result
    nix_cache_s3_secret_key       = random_password.nix_cache_s3_secret_key.result
    db_backup_s3_access_keys      = { for k, p in random_password.db_backup_s3_access_key : k => p.result }
    db_backup_s3_secret_keys      = { for k, p in random_password.db_backup_s3_secret_key : k => p.result }
    cicada_grafana_webhook_secret = random_password.cicada_grafana_webhook_secret.result
  }
}
