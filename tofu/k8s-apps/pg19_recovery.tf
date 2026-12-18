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
      name      = local.pg19_recovery_name
      namespace = local.x_bridge_ns
    }
    spec = {
      instances        = 1
      plugins          = local.cnpg_plugin_specs["pg19_recovery"]
      enablePDB        = false
      imageName        = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5"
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
