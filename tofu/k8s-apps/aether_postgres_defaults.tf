# Platform ownership of the main application database in each PG19 cluster.
# Leave maintenance databases, tenant DBs, retained archives and restore clones alone.
locals {
  pg19_databases = {
    acta     = { name = local.acta_database, owner = "app" }
    assay    = { name = local.assay_database, owner = local.assay_database_user }
    augur    = { name = local.augur_db_name, owner = local.augur_db_user }
    cicada   = { name = local.cicada_v3_database, owner = local.cicada_database_user }
    daimyo   = { name = "daimyo", owner = "daimyo" }
    delphi   = { name = local.delphi_database, owner = local.delphi_database_user }
    helios   = { name = local.helios_database, owner = local.helios_database_user }
    metatron = { name = "metatron", owner = "metatron" }
    mnemo    = { name = local.mnemo_db, owner = local.mnemo_db_user }
    moira    = { name = "moira", owner = "moira" }
    orion    = { name = local.orion_database, owner = local.orion_database_user }
    pharos   = { name = local.pharos_database, owner = local.pharos_database_user }
    pop      = { name = local.pop_database, owner = local.pop_database_user }
    turmeric = { name = local.turmeric_database, owner = local.turmeric_database_user }
    x-bridge = { name = local.x_bridge_database, owner = "app" }
  }

  # Temporary rollout state. Remove an entry after verifying the preload restart.
  # CNPG requires separate image and configuration changes.
  pg19_rollout = {
    acta     = "legacy"
    assay    = "legacy"
    augur    = "legacy"
    cicada   = "legacy"
    daimyo   = "legacy"
    delphi   = "legacy"
    helios   = "legacy"
    metatron = "legacy"
    mnemo    = "legacy"
    moira    = "legacy"
    orion    = "preload"
    pharos   = "legacy"
    pop      = "legacy"
    turmeric = "legacy"
    x-bridge = "legacy"
  }

  # Only provisioned identities may send data. No automatic stream creation.
  pg19_delivery = {
    orion = { cluster = local.orion_cnpg, urls = local.events_nats_url, stream = "DELPHI_INGEST" }
  }
  pg19_extra_preloads = {
    delphi = ["pg_textsearch"]
    pop    = ["gnomon_c"]
  }
  pg19_locations = merge(local.cnpg_backup_targets, {
    augur = { namespace = local.augur_namespace, cluster = local.augur_cnpg }
  })
  pg19_configs = { for app, profile in module.pg19 : app => profile.postgresql }
  pg19_cluster_overrides = {
    for app, config in local.pg19_configs : app => {
      for key, value in { postgresql = config } : key => value
      if lookup(local.pg19_rollout, app, "ready") != "legacy"
    }
  }
}

module "pg19" {
  source         = "./modules/postgres_defaults"
  for_each       = local.pg19_databases
  database       = each.value.name
  stage          = contains(keys(local.aether_postgres_images), each.key) ? lookup(local.pg19_rollout, each.key, "ready") : "legacy"
  delivery       = lookup(local.pg19_delivery, each.key, null)
  extra_preloads = lookup(local.pg19_extra_preloads, each.key, [])
}

# These bootstrap DBs have no existing Database object. Adopt with retain.
# Reuse existing CRs (including Helm's Daimyo CR) everywhere else.
resource "kubectl_manifest" "pg19_database" {
  for_each = {
    for app, db in local.pg19_databases : app => db
    if contains(["augur", "helios", "metatron", "moira", "pop", "turmeric", "x-bridge"], app) &&
    contains(keys(local.aether_postgres_images), app) && lookup(local.pg19_rollout, app, "ready") == "ready"
  }
  depends_on = [
    kubectl_manifest.augur_cnpg,
    kubectl_manifest.helios_cnpg_cluster,
    kubectl_manifest.metatron_pg19,
    kubectl_manifest.moira_pg19,
    kubectl_manifest.pop_cnpg_cluster,
    kubectl_manifest.turmeric_cnpg_cluster,
    kubectl_manifest.x_bridge_cnpg_cluster,
  ]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata   = { name = "${each.key}-db", namespace = local.pg19_locations[each.key].namespace }
    spec = {
      name                  = each.value.name
      owner                 = each.value.owner
      cluster               = { name = local.pg19_locations[each.key].cluster }
      databaseReclaimPolicy = "retain"
      extensions            = module.pg19[each.key].extensions
    }
  })
  lifecycle { prevent_destroy = true }
}
