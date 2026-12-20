# Reconcile the final schema only after each app has replayed its migrations.
# Acta 001 and Mnemo's initial migrations need superuser-created extensions
# on a fresh database. Their Delphi migrations cannot drop postgres-owned
# extensions as the application role. Assay 0002 uses digest() for a backfill.
locals {
  retired_app_extensions = {
    acta = {
      database = local.acta_database
      owner    = "app"
      retired  = ["pg_trgm", "vector"]
    }
    assay = {
      database = local.assay_database
      owner    = local.assay_database_user
      retired  = ["pgcrypto"]
    }
    mnemo = {
      database = local.mnemo_db
      owner    = local.mnemo_db_user
      # Keep pg_trgm for Mnemo.Search sender alias matching.
      retired = ["pg_prewarm", "unaccent", "vector"]
    }
    pharos = {
      database = local.pharos_database
      owner    = local.pharos_database_user
      retired  = ["vector"]
    }
  }
}

resource "kubectl_manifest" "app_extension_cleanup" {
  for_each = local.retired_app_extensions
  depends_on = [
    kubernetes_deployment_v1.acta,
    helm_release.assay,
    helm_release.mnemo,
    helm_release.pharos,
  ]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "${each.key}-db"
      namespace = local.cnpg_backup_targets[each.key].namespace
    }
    spec = {
      name                  = each.value.database
      owner                 = each.value.owner
      cluster               = { name = local.cnpg_backup_targets[each.key].cluster }
      databaseReclaimPolicy = "retain"
      extensions            = concat([for name in each.value.retired : { name = name, ensure = "absent" }], module.pg19[each.key].extensions)
    }
  })
  lifecycle {
    prevent_destroy = true
  }
}
