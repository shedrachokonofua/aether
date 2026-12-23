# One reviewed entry per completed cutover. Keep the digest in Git across all
# subsequent plans. Removing an entry after pg_upgrade is not a rollback.
variable "aether_postgres_digests" {
  description = "Per-cluster PG19 OCI index digests. Stage one offline upgrade at a time. See docs/aether-postgres.md."
  type        = map(string)
  nullable    = false
  default = {
    daimyo   = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    delphi   = "sha256:e702b51ce0d748b62d6053774317cf926edfeaa6e083b44966848b8f1132a467"
    orion    = "sha256:c270889c13d987daca9ff8e1974b84e07fad32e2a8358655c762bab2a2d2690b"
    mnemo    = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    pharos   = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    assay    = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    acta     = "sha256:c270889c13d987daca9ff8e1974b84e07fad32e2a8358655c762bab2a2d2690b"
    turmeric = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    cicada   = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    helios   = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    pop      = "sha256:b7882932d460689c35b71d24a6fd56ffad6064ed35d6c034bdbb2053f62aeaee"
    x-bridge = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    moira    = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    metatron = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    augur    = "sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
    osprey   = "sha256:c270889c13d987daca9ff8e1974b84e07fad32e2a8358655c762bab2a2d2690b"
  }

  validation {
    condition = alltrue([
      for app, digest in var.aether_postgres_digests :
      contains(["acta", "assay", "augur", "cicada", "daimyo", "delphi", "helios", "metatron", "mnemo", "moira", "orion", "osprey", "pharos", "pop", "turmeric", "x-bridge"], app) &&
      can(regex("^sha256:[0-9a-f]{64}$", digest))
    ])
    error_message = "Use a supported app cluster name and a full sha256 OCI index digest."
  }
}

locals {
  aether_postgres_images = {
    for app, digest in var.aether_postgres_digests :
    app => "${local.gitlab_registry_host}/so/aether-postgres${contains(["delphi"], app) ? "/bm25" : ""}:19.0@${digest}"
  }
}

# Moira shares a cluster with LiteLLM. Quiesce both writers before adding
# the digest so the one-time CNPG import captures all committed writes.
variable "moira_postgres_phase" {
  type        = string
  default     = "active"
  description = "Move through legacy, paused, import and active in separate reviewed applies."
  validation {
    condition     = contains(["legacy", "paused", "import", "active"], var.moira_postgres_phase)
    error_message = "Unknown Moira cutover phase."
  }
}

locals {
  moira_pg19         = contains(keys(local.aether_postgres_images), "moira")
  moira_pg19_cluster = "moira-cnpg"
  moira_paused       = contains(["paused", "import"], var.moira_postgres_phase)
  moira_db_host      = var.moira_postgres_phase == "active" ? "${local.moira_pg19_cluster}-rw.${local.moira_ns}.svc.cluster.local" : local.litellm_db_host
}

resource "kubectl_manifest" "moira_pg19" {
  count      = local.moira_pg19 ? 1 : 0
  depends_on = [kubectl_manifest.moira_db, kubectl_manifest.cnpg_barman_object_store]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata   = { name = local.moira_pg19_cluster, namespace = local.moira_ns }
    spec = merge({
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = local.aether_postgres_images["moira"]
      imagePullSecrets     = [{ name = kubernetes_secret_v1.moira_registry.metadata[0].name }]
      storage              = { size = "5Gi", storageClass = local.cnpg_storage_class }
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { cpu = "2", memory = "2Gi" }
      }
      plugins = local.cnpg_plugin_specs["moira"]
      bootstrap = {
        initdb = {
          database      = "moira"
          owner         = "moira"
          secret        = { name = kubernetes_secret_v1.moira_db_credentials.metadata[0].name }
          localeCType   = "en_US.utf8"
          localeCollate = "en_US.utf8"
          import = {
            type      = "microservice"
            databases = ["moira"]
            source    = { externalCluster = "moira-source" }
          }
        }
      }
      externalClusters = [{
        name                 = "moira-source"
        connectionParameters = { host = local.litellm_db_host, user = "moira", dbname = "moira", sslmode = "require" }
        password             = { name = kubernetes_secret_v1.moira_db_credentials.metadata[0].name, key = "password" }
      }]
    }, local.pg19_cluster_overrides["moira"])
  })
  lifecycle {
    prevent_destroy = true
  }
}

variable "metatron_postgres_phase" {
  type        = string
  default     = "active"
  description = "Pause both Metatron writers before importing from Daimyo. Activate only after verifying the copy."
  validation {
    condition     = contains(["legacy", "paused", "import", "active"], var.metatron_postgres_phase)
    error_message = "Unknown Metatron cutover phase."
  }
}

locals {
  metatron_pg19         = contains(keys(local.aether_postgres_images), "metatron")
  metatron_pg19_cluster = "metatron-cnpg"
  metatron_paused       = contains(["paused", "import"], var.metatron_postgres_phase)
  metatron_active       = var.metatron_postgres_phase == "active"
  metatron_db_host      = local.metatron_active ? "${local.metatron_pg19_cluster}-rw.${local.metatron_ns}.svc.cluster.local" : local.metatron_source_host
  metatron_db_url       = "postgres://metatron:${local.metatron_active && local.metatron_pg19 ? random_password.metatron_pg19[0].result : random_password.metatron_db_password.result}@${local.metatron_db_host}:5432/metatron?sslmode=${local.metatron_active ? "require" : "disable"}"
}

resource "random_password" "metatron_pg19" {
  count   = local.metatron_pg19 ? 1 : 0
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "metatron_pg19_credentials" {
  for_each = local.metatron_pg19 ? toset(["source", "owner"]) : toset(["source"])
  metadata {
    name      = "metatron-pg19-${each.key}"
    namespace = local.metatron_ns
  }
  type = "kubernetes.io/basic-auth"
  data = {
    username = "metatron"
    password = each.key == "owner" ? random_password.metatron_pg19[0].result : random_password.metatron_db_password.result
  }
}

resource "kubectl_manifest" "metatron_pg19" {
  count      = local.metatron_pg19 ? 1 : 0
  depends_on = [kubectl_manifest.metatron_db, kubectl_manifest.cnpg_barman_object_store]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata   = { name = local.metatron_pg19_cluster, namespace = local.metatron_ns }
    spec = merge({
      instances            = 2
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = local.aether_postgres_images["metatron"]
      imagePullSecrets     = [{ name = kubernetes_secret_v1.metatron_registry.metadata[0].name }]
      storage              = { size = "5Gi", storageClass = local.cnpg_storage_class }
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { cpu = "2", memory = "2Gi" }
      }
      plugins = local.cnpg_plugin_specs["metatron"]
      bootstrap = {
        initdb = {
          database      = "metatron"
          owner         = "metatron"
          secret        = { name = kubernetes_secret_v1.metatron_pg19_credentials["owner"].metadata[0].name }
          localeCType   = "C"
          localeCollate = "C"
          import = {
            type      = "microservice"
            databases = ["metatron"]
            source    = { externalCluster = "metatron-source" }
          }
        }
      }
      externalClusters = [{
        name                 = "metatron-source"
        connectionParameters = { host = local.metatron_source_host, user = "metatron", dbname = "metatron", sslmode = "require" }
        password             = { name = kubernetes_secret_v1.metatron_pg19_credentials["source"].metadata[0].name, key = "password" }
      }]
    }, local.pg19_cluster_overrides["metatron"])
  })
  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = contains(["import", "active"], var.metatron_postgres_phase)
      error_message = "Pause the writers before adding the Metatron digest in the import phase."
    }
  }
}

# The pinned chart only permits the API to reach Postgres in daimyo-system.
resource "kubectl_manifest" "metatron_pg19_egress" {
  count = local.metatron_pg19 ? 1 : 0
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "metatron-postgres", namespace = local.metatron_ns }
    spec = {
      endpointSelector = { matchLabels = {
        "app.kubernetes.io/name"     = "metatron"
        "app.kubernetes.io/instance" = "metatron"
      } }
      egress = [{
        toEndpoints = [{ matchLabels = { "cnpg.io/cluster" = local.metatron_pg19_cluster } }]
        toPorts     = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
      }]
    }
  })
}
