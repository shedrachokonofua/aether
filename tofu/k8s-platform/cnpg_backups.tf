# =============================================================================
# Platform CloudNativePG Barman Backups (grafana, kestra, temporal, nix-cache)
# =============================================================================
# App CNPG backups (17 app clusters + mnemo recovery store) live in
# `tofu/k8s-apps/cnpg_backups.tf`.

locals {
  cnpg_backup_targets = {
    grafana = {
      namespace = local.grafana_namespace
      cluster   = local.grafana_cnpg_cluster
      retention = "7d"
      schedule  = "0 45 22 * * *"
    }
    kestra = {
      namespace = local.kestra_ns
      cluster   = local.kestra_cnpg_cluster
      retention = "7d"
      schedule  = "0 6 23 * * *"
      instance_sidecar_resources = {
        requests = { memory = "128Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    temporal = {
      namespace = local.temporal_namespace
      cluster   = local.temporal_cnpg_cluster
      retention = "7d"
      schedule  = "0 55 23 * * *"
    }
    nix-cache = {
      namespace = local.nix_cache_namespace
      cluster   = local.nix_cache_cnpg
      retention = "7d"
      schedule  = "0 9 0 * * *"
    }
  }

  cnpg_scheduled_backup_targets    = local.cnpg_backup_targets
  cnpg_barman_object_store_targets = local.cnpg_backup_targets
  cnpg_barman_plugin_name          = "barman-cloud.cloudnative-pg.io"

  cnpg_barman_object_store_names = {
    for name, target in local.cnpg_backup_targets : name => "${target.cluster}-object-store"
  }

  cnpg_plugin_specs = {
    for name, target in local.cnpg_backup_targets : name => [{
      name          = local.cnpg_barman_plugin_name
      isWALArchiver = true
      parameters = merge(
        { barmanObjectName = local.cnpg_barman_object_store_names[name] },
        try(target.server_name, null) == null ? {} : { serverName = target.server_name },
      )
    }]
  }

  # Default Barman sidecar resources for every ObjectStore in this file without
  # an explicit override (matches the litellm/orion/helios/mingus/turmeric
  # precedent in tofu/k8s-apps/cnpg_backups.tf; kestra keeps its existing
  # 128Mi request / 512Mi limit).
  cnpg_default_sidecar_resources = {
    requests = { cpu = "100m", memory = "256Mi" }
    limits   = { memory = "512Mi" }
  }

  cnpg_backup_specs = {
    for name, target in local.cnpg_backup_targets : name => {
      target          = "primary"
      retentionPolicy = target.retention
      barmanObjectStore = {
        destinationPath = "s3://${local.db_backup_bucket}/cnpg/${target.namespace}/${target.cluster}"
        endpointURL     = local.db_backup_s3_endpoint
        s3Credentials = {
          accessKeyId = {
            name = kubernetes_secret_v1.db_backup_s3[target.namespace].metadata[0].name
            key  = "AWS_ACCESS_KEY_ID"
          }
          secretAccessKey = {
            name = kubernetes_secret_v1.db_backup_s3[target.namespace].metadata[0].name
            key  = "AWS_SECRET_ACCESS_KEY"
          }
          region = {
            name = kubernetes_secret_v1.db_backup_s3[target.namespace].metadata[0].name
            key  = "AWS_DEFAULT_REGION"
          }
        }
        wal = {
          compression = "gzip"
        }
        data = {
          compression = "gzip"
        }
      }
    }
  }
}

resource "kubectl_manifest" "cnpg_barman_object_store" {
  for_each = local.cnpg_barman_object_store_targets

  depends_on = [
    helm_release.cnpg_barman_cloud,
    kubernetes_secret_v1.db_backup_s3,
  ]

  yaml_body = yamlencode({
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata = {
      name      = local.cnpg_barman_object_store_names[each.key]
      namespace = each.value.namespace
      labels = {
        "app.kubernetes.io/managed-by" = "tofu"
        "aether.sh/backup-kind"        = "cnpg"
      }
    }
    spec = {
      configuration   = local.cnpg_backup_specs[each.key].barmanObjectStore
      retentionPolicy = each.value.retention
      instanceSidecarConfiguration = {
        resources = try(each.value.instance_sidecar_resources, null) != null ? each.value.instance_sidecar_resources : local.cnpg_default_sidecar_resources
      }
    }
  })
}

resource "kubectl_manifest" "cnpg_scheduled_backup" {
  for_each = local.cnpg_scheduled_backup_targets

  depends_on = [
    helm_release.cnpg_barman_cloud,
    kubectl_manifest.cnpg_barman_object_store,
    kubectl_manifest.kestra_cnpg_cluster,
    kubectl_manifest.temporal_cnpg_cluster,
    kubectl_manifest.nix_cache_cnpg_cluster,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata = {
      name      = "${each.value.cluster}-backup"
      namespace = each.value.namespace
      labels = {
        "app.kubernetes.io/managed-by" = "tofu"
        "aether.sh/backup-kind"        = "cnpg"
      }
    }
    spec = {
      schedule             = each.value.schedule
      backupOwnerReference = "self"
      method               = "plugin"
      target               = "primary"
      pluginConfiguration = {
        name = local.cnpg_barman_plugin_name
      }
      cluster = {
        name = each.value.cluster
      }
    }
  })
}
