# =============================================================================
# Per-Namespace Database Backup S3 Credentials (Platform-Owned)
# =============================================================================
# Every namespace with `backup != "none"` in `namespace_contracts.tf` (plus
# CNPG backup namespaces) gets a scoped SeaweedFS S3 keypair and in-namespace
# `db-backup-s3` Secret. Owned by `k8s-platform` so platform CNPG clusters
# (grafana, kestra, temporal, nix-cache) have zero back-edges into `k8s-apps`.
# `k8s-apps` consumes these credentials via `platform_secrets` to render
# `seaweedfs-s3.json` and run app backup CronJobs / CNPG ObjectStores.

locals {
  db_backup_bucket      = "aether-db-dumps"
  db_backup_s3_endpoint = "https://s3.seaweed.home.shdr.ch"
  db_backup_pg_image    = "postgres:18-alpine"

  # App CNPG namespaces unioned explicitly with namespace_contract_specs backup != "none"
  # to match the exact 43-namespace set created before the platform/apps split.
  db_backup_extra_cnpg_namespaces = toset([
    "acta",
    "assay",
    "coder",
    "grafana",
    "helios",
    "immich",
    "kestra",
    "litellm",
    "matrix",
    "miniflux",
    "mnemo",
    "nextcloud",
    "nix-cache",
    "openwebui",
    "orion",
    "pharos",
    "pop",
    "sourcegull",
    "temporal",
    "turmeric",
    "x-bridge",
  ])

  db_backup_namespaces = setunion(
    toset([
      for namespace, contract in local.namespace_contract_specs : namespace
      if contract.backup != "none"
    ]),
    local.db_backup_extra_cnpg_namespaces,
  )
}

resource "random_password" "db_backup_s3_access_key" {
  for_each = local.db_backup_namespaces

  length  = 20
  special = false
}

resource "random_password" "db_backup_s3_secret_key" {
  for_each = local.db_backup_namespaces

  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "db_backup_s3" {
  for_each = local.db_backup_namespaces

  metadata {
    name      = "db-backup-s3"
    namespace = each.key
    labels = {
      "aether.shdr.ch/component" = "db-backup"
    }
  }

  data = {
    AWS_ACCESS_KEY_ID                = random_password.db_backup_s3_access_key[each.key].result
    AWS_SECRET_ACCESS_KEY            = random_password.db_backup_s3_secret_key[each.key].result
    AWS_DEFAULT_REGION               = "us-east-1"
    AWS_EC2_METADATA_DISABLED        = "true"
    AWS_REQUEST_CHECKSUM_CALCULATION = "WHEN_REQUIRED"
    AWS_RESPONSE_CHECKSUM_VALIDATION = "WHEN_REQUIRED"
  }

  type = "Opaque"
}
