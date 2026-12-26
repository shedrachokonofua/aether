# Vendored from so/aether-postgres/build/defaults.json. One profile per
# application database. Source image changes and preloads roll separately.
variable "database" {
  type = string
}

variable "service_name" {
  description = "Service name on exported spans, so clusters can be told apart."
  type        = string
}

variable "defer_traces" {
  description = "Hold trace export off. Changing it needs a reload only."
  type        = bool
  default     = false
}

variable "defer_history" {
  description = "Hold pgSentinel statement history off until the cluster's scheduled restart."
  type        = bool
  default     = false
}

variable "stage" {
  type    = string
  default = "ready"
  validation {
    condition     = contains(["legacy", "preload", "ready"], var.stage)
    error_message = "Use legacy, preload or ready."
  }
}

variable "delivery" {
  type = object({
    cluster = string
    urls    = string
    stream  = string
  })
  default = null
  validation {
    condition     = var.delivery == null ? true : alltrue([for value in values(var.delivery) : length(trimspace(value)) > 0])
    error_message = "Delivery requires a cluster identity, NATS endpoint and stream."
  }
}

variable "extra_preloads" {
  type    = list(string)
  default = []
}

variable "exclude_preloads" {
  description = "Preloaded libraries (and their `<lib>.*` parameters) to omit for this cluster."
  type        = list(string)
  default     = []
  validation {
    condition     = var.delivery == null || !contains(var.exclude_preloads, "pg_jetstream")
    error_message = "Cannot exclude pg_jetstream while delivery is enabled."
  }
}

locals {
  profile          = jsondecode(file("${path.module}/defaults.json"))
  bound            = var.delivery != null
  exclude_prefixes = [for lib in var.exclude_preloads : "${lib}."]
  # Retain existing delivery throughout the restart. Unbound clusters cannot
  # auto-discover databases, allocate slots or connect to a broker.
  preloads = [
    for lib in distinct(concat(
      var.stage == "legacy" ? [] : tolist(local.profile.preload),
      var.extra_preloads,
      local.bound ? ["pg_jetstream"] : []
    )) : lib if !contains(var.exclude_preloads, lib)
  ]
  parameters = merge(
    { for k, v in local.profile.parameters : k => v if var.stage != "legacy" &&
      !(var.defer_traces && startswith(k, "otel.")) &&
      !(var.defer_history && k == "pgsentinel_pgssh.enable") &&
      !anytrue([for prefix in local.exclude_prefixes : startswith(k, prefix)])
    },
    var.stage == "legacy" || var.defer_traces ? {} : { "otel.service_name" = var.service_name },
    { for k in local.profile.database_parameters : k => var.database if var.stage != "legacy" &&
      !anytrue([for prefix in local.exclude_prefixes : startswith(k, prefix)])
    },
    local.bound ? {
      output_plugin_libraries           = "pgoutput, pg_jetstream"
      hot_standby_feedback              = "on"
      sync_replication_slots            = "on"
      max_slot_wal_keep_size            = "4GB"
      "pg_jetstream.databases"          = var.database
      "pg_jetstream.cluster_name"       = var.delivery.cluster
      "pg_jetstream.nats_urls"          = var.delivery.urls
      "pg_jetstream.nats_tls_ca_file"   = "/projected/nats/ca.crt"
      "pg_jetstream.nats_tls_cert_file" = "/projected/nats/tls.crt"
      "pg_jetstream.nats_tls_key_file"  = "/projected/nats/tls.key"
      "pg_jetstream.stream_name"        = var.delivery.stream
      "pg_jetstream.failover_slot"      = "on"
    } : {},
    local.bound && var.stage != "legacy" ? { "pg_jetstream.enabled" = "on" } : {}
  )
  extensions = [
    for ext in local.profile.extensions : merge(ext, { ensure = "present" })
    if var.stage == "ready" || (local.bound && contains(["pg_jetstream", "pg_delphi"], ext.name))
  ]
}

output "postgresql" {
  value = {
    shared_preload_libraries = local.preloads
    parameters               = local.parameters
  }
}

output "extensions" {
  value = local.extensions
  precondition {
    condition     = local.profile.major == 19 && length(distinct(local.profile.extensions[*].name)) == length(local.profile.extensions)
    error_message = "Expected a PG19 release manifest with unique extensions."
  }
}
