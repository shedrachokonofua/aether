# =============================================================================
# Application CloudNativePG Barman Backups (18 app clusters + mnemo recovery)
# =============================================================================
# Platform CNPG backups (grafana, kestra, temporal, nix-cache) live in
# `tofu/k8s-platform/cnpg_backups.tf`.

locals {
  cnpg_backup_targets = merge({
    assay = {
      namespace = local.assay_namespace
      cluster   = local.assay_cnpg
      retention = "7d"
      schedule  = "0 17 22 * * *"
    }
    coder = {
      namespace = local.coder_namespace
      cluster   = local.coder_cnpg_cluster
      retention = "7d"
      schedule  = "0 24 22 * * *"
    }
    immich = {
      namespace = local.immich_namespace
      cluster   = local.immich_cnpg_cluster
      retention = "7d"
      schedule  = "0 13 23 * * *"
    }
    litellm = {
      namespace = local.litellm_ns
      cluster   = local.litellm_cnpg_cluster
      retention = "7d"
      schedule  = "0 0 20 * * *"
      # 7-day peak to 2026-12-29: working set 267.5Mi, RSS 236.4Mi.
      instance_sidecar_resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    matrix = {
      namespace = local.matrix_ns
      cluster   = local.matrix_cnpg_cluster
      retention = "7d"
      schedule  = "0 27 23 * * *"
    }
    miniflux = {
      namespace = local.miniflux_ns
      cluster   = local.miniflux_cnpg_cluster
      retention = "7d"
      schedule  = "0 34 23 * * *"
    }
    mnemo = {
      namespace = local.mnemo_namespace
      cluster   = local.mnemo_cnpg
      retention = "7d"
      schedule  = "0 15 21 * * *"
    }
    nextcloud = {
      namespace = local.nextcloud_namespace
      cluster   = local.nextcloud_cnpg_cluster
      retention = "7d"
      schedule  = "0 41 23 * * *"
    }
    openwebui = {
      namespace = local.openwebui_namespace
      cluster   = local.openwebui_cnpg_cluster
      retention = "7d"
      schedule  = "0 48 23 * * *"
    }
    orion = {
      namespace = local.orion_ns
      cluster   = local.orion_cnpg
      retention = "7d"
      schedule  = "0 20 23 * * *"
      # 7-day peak to 2026-12-29: working set 177.1Mi, RSS 166.0Mi.
      instance_sidecar_resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    pop = {
      namespace = local.pop_namespace
      cluster   = local.pop_database_cluster
      retention = "7d"
      schedule  = "0 35 21 * * *"
    }
    sourcegull = {
      namespace = local.sourcegull_namespace
      cluster   = local.sourcegull_cnpg
      retention = "7d"
      schedule  = "0 10 22 * * *"
    }
    pharos = {
      namespace = local.pharos_namespace
      cluster   = local.pharos_cnpg
      retention = "7d"
      schedule  = "0 38 22 * * *"
    }
    helios = {
      namespace = local.helios_namespace
      cluster   = local.helios_cnpg
      retention = "7d"
      schedule  = "0 31 22 * * *"
      # 7-day peak to 2026-12-29: working set 135.8Mi, RSS 105.1Mi.
      instance_sidecar_resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    mingus = {
      namespace = local.mingus_namespace
      cluster   = local.mingus_cnpg
      retention = "7d"
      schedule  = "0 52 22 * * *"
      # First 14 hours on 2026-12-29: working set peaked at 143.1Mi and RSS at 127.6Mi.
      instance_sidecar_resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    turmeric = {
      namespace   = local.turmeric_namespace
      cluster     = local.turmeric_cnpg
      retention   = "7d"
      schedule    = "0 59 22 * * *"
      server_name = "turmeric-cnpg-20261202"
      # 7-day peak to 2026-12-29: working set 121.2Mi, RSS 89.6Mi.
      instance_sidecar_resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    acta = {
      namespace = local.acta_ns
      cluster   = local.acta_cnpg
      retention = "7d"
      schedule  = "0 55 21 * * *"
    }
    x-bridge = {
      namespace = local.x_bridge_ns
      cluster   = local.x_bridge_cnpg
      retention = "7d"
      schedule  = "0 2 0 * * *"
    }
    delphi = {
      namespace = local.delphi_namespace
      cluster   = local.delphi_cnpg
      retention = "7d"
      schedule  = "0 15 19 * * *"
      instance_sidecar_resources = {
        requests = {
          cpu    = "100m"
          memory = "256Mi"
        }
        limits = { memory = "1Gi" }
      }
    }
    cicada = {
      namespace = local.cicada_ns
      cluster   = local.cicada_cnpg
      retention = "7d"
      schedule  = "0 16 0 * * *"
    }
    }, local.moira_pg19 ? {
    moira = {
      namespace = local.moira_ns
      cluster   = local.moira_pg19_cluster
      retention = "7d"
      schedule  = "0 23 0 * * *"
    }
    } : {}, local.metatron_pg19 ? {
    metatron = {
      namespace = local.metatron_ns
      cluster   = local.metatron_pg19_cluster
      retention = "7d"
      schedule  = "0 30 0 * * *"
    }
  } : {})

  cnpg_scheduled_backup_targets = {
    for name, target in local.cnpg_backup_targets : name => target
    if name != "mnemo"
  }

  cnpg_barman_object_store_targets = local.cnpg_backup_targets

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
        contains(keys(local.aether_postgres_images), name) ? { serverName = "${target.cluster}-pg19" } : {},
      )
    }]
  }

  # Default Barman sidecar resources for every ObjectStore in this file without
  # an explicit override (matches the litellm/orion/helios/mingus/turmeric
  # precedent).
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
            name = local.db_backup_s3_secret_names[target.namespace]
            key  = "AWS_ACCESS_KEY_ID"
          }
          secretAccessKey = {
            name = local.db_backup_s3_secret_names[target.namespace]
            key  = "AWS_SECRET_ACCESS_KEY"
          }
          region = {
            name = local.db_backup_s3_secret_names[target.namespace]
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

resource "kubectl_manifest" "mnemo_recovery_object_store" {
  yaml_body = yamlencode({
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata = {
      name      = local.mnemo_recovery_object_store_name
      namespace = local.mnemo_namespace
      labels = {
        "app.kubernetes.io/managed-by" = "tofu"
        "aether.sh/backup-kind"        = "cnpg-recovery"
      }
    }
    spec = {
      configuration = merge(local.cnpg_backup_specs["mnemo"].barmanObjectStore, {
        destinationPath = "s3://${local.db_backup_bucket}/cnpg/infra/${local.mnemo_cnpg}"
      })
      retentionPolicy = local.cnpg_backup_targets["mnemo"].retention
      instanceSidecarConfiguration = {
        resources = local.cnpg_default_sidecar_resources
      }
    }
  })
}

resource "kubectl_manifest" "cnpg_barman_object_store" {
  for_each = local.cnpg_barman_object_store_targets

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
    kubectl_manifest.cnpg_barman_object_store,
    kubectl_manifest.assay_cnpg_cluster,
    kubectl_manifest.coder_cnpg_cluster,
    kubectl_manifest.immich_cnpg_cluster,
    kubectl_manifest.helios_cnpg_cluster,
    kubectl_manifest.mingus_cnpg_cluster,
    kubectl_manifest.turmeric_cnpg_cluster,
    kubectl_manifest.litellm_cnpg_cluster,
    kubectl_manifest.matrix_cnpg_cluster,
    kubectl_manifest.miniflux_cnpg_cluster,
    kubectl_manifest.nextcloud_cnpg_cluster,
    kubectl_manifest.openwebui_cnpg_cluster,
    kubectl_manifest.orion_cnpg_cluster,
    kubectl_manifest.pharos_cnpg_cluster,
    kubectl_manifest.acta_cnpg_cluster,
    kubectl_manifest.x_bridge_cnpg_cluster,
    kubectl_manifest.delphi_cnpg_cluster,
    kubectl_manifest.cicada_cnpg_cluster,
    kubectl_manifest.moira_pg19,
    kubectl_manifest.metatron_pg19,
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
    spec = merge({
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
    }, contains(["metatron", "moira"], each.key) ? { immediate = true } : {})
  })
}

# Add a name only after the primary reports PG19 and its new WAL archive
# is working. A Backup submitted in the image change could run on PG18.
locals {
  pg19_verified_primaries = toset(["delphi", "orion", "mnemo", "pharos", "assay", "acta", "turmeric", "cicada", "helios", "pop", "x-bridge"])
}

resource "kubectl_manifest" "pg19_baseline" {
  for_each = local.pg19_verified_primaries
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Backup"
    metadata = {
      name      = "${local.cnpg_backup_targets[each.key].cluster}-pg19-baseline"
      namespace = local.cnpg_backup_targets[each.key].namespace
    }
    spec = {
      cluster             = { name = local.cnpg_backup_targets[each.key].cluster }
      method              = "plugin"
      target              = "primary"
      pluginConfiguration = { name = local.cnpg_barman_plugin_name }
    }
  })
}

# One-off base backup: without it, a LiteLLM restore depends on the
# 2026-12-27 03:06:06 UTC base backup and its long WAL chain. A failed object
# stays as evidence, so another attempt needs a new dated name.
resource "kubectl_manifest" "litellm_manual_backup" {
  depends_on = [
    kubectl_manifest.litellm_cnpg_cluster,
    kubectl_manifest.cnpg_barman_object_store,
  ]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Backup"
    metadata   = { name = "litellm-cnpg-manual-20261229", namespace = local.litellm_ns }
    spec = {
      cluster             = { name = local.litellm_cnpg_cluster }
      method              = "plugin"
      target              = "primary"
      pluginConfiguration = { name = local.cnpg_barman_plugin_name }
    }
  })
}

# Preserve Daimyo's existing bucket and PG17 server name when moving from
# the in-tree archiver. The chart manages its existing daily ScheduledBackup.
locals {
  daimyo_backup_store = "daimyo-pg-object-store"
}

resource "kubectl_manifest" "daimyo_backup_store" {
  yaml_body = yamlencode({
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata   = { name = local.daimyo_backup_store, namespace = local.daimyo_ns }
    spec = {
      retentionPolicy = "30d"
      configuration = {
        destinationPath = "s3://daimyo-backups/"
        endpointURL     = local.daimyo_s3_endpoint
        s3Credentials = {
          accessKeyId     = { name = kubernetes_secret_v1.daimyo_s3.metadata[0].name, key = "AWS_ACCESS_KEY_ID" }
          secretAccessKey = { name = kubernetes_secret_v1.daimyo_s3.metadata[0].name, key = "AWS_SECRET_ACCESS_KEY" }
          region          = { name = kubernetes_secret_v1.daimyo_s3.metadata[0].name, key = "AWS_DEFAULT_REGION" }
        }
        wal  = { compression = "gzip" }
        data = { compression = "gzip" }
      }
      instanceSidecarConfiguration = {
        resources = local.cnpg_default_sidecar_resources
      }
    }
  })
}

# The Helm-managed daily backup targets the same plugin. Capture a baseline
# after the first PG19 primary has archived WAL to the new server prefix.
resource "kubectl_manifest" "daimyo_pg19_baseline" {
  depends_on = [helm_release.daimyo]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Backup"
    metadata   = { name = "daimyo-pg-pg19-baseline", namespace = local.daimyo_ns }
    spec = {
      cluster             = { name = "daimyo-pg" }
      method              = "plugin"
      target              = "primary"
      pluginConfiguration = { name = local.cnpg_barman_plugin_name }
    }
  })
}
