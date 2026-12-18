# Recover the small PG18 database before attempting an in-place major upgrade.
# The rehearsal has a distinct identity, no WAL writer to the original archive
# and no application traffic. Hibernate it after the upgrade check.
locals {
  pg19_recovery_name = "x-bridge-restore-18"
}

resource "kubectl_manifest" "pg19_recovery_isolation" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = local.pg19_recovery_name, namespace = local.x_bridge_ns }
    spec = {
      endpointSelector  = { matchLabels = { "cnpg.io/cluster" = local.pg19_recovery_name } }
      enableDefaultDeny = { ingress = false }
      ingressDeny       = [{ toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }] }]
    }
  })
}

resource "kubectl_manifest" "pg19_recovery" {
  depends_on = [kubectl_manifest.pg19_recovery_isolation, kubectl_manifest.cnpg_barman_object_store]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name        = local.pg19_recovery_name
      namespace   = local.x_bridge_ns
      annotations = { "cnpg.io/hibernation" = "on" }
    }
    spec = {
      instances        = 1
      plugins          = local.cnpg_plugin_specs["pg19_recovery"]
      enablePDB        = false
      imageName        = local.pg19_rehearsal_image
      imagePullSecrets = [{ name = kubernetes_secret_v1.x_bridge_gitlab_registry.metadata[0].name }]
      storage          = { size = "5Gi", storageClass = local.cnpg_storage_class }
      bootstrap        = { recovery = { source = local.x_bridge_cnpg } }
      externalClusters = [{
        name = local.x_bridge_cnpg
        plugin = {
          name = local.cnpg_barman_plugin_name
          parameters = {
            barmanObjectName = local.cnpg_barman_object_store_names["x-bridge"]
            serverName       = local.x_bridge_cnpg
          }
        }
      }]
    }
  })
}
