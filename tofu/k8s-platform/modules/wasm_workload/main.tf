# =============================================================================
# Declarative wasmCloud Workload Module (NATS / HTTP / minimal K8s RBAC)
# =============================================================================
# Deploys a digest-pinned Rust/WASI WebAssembly component onto a wasmCloud 2.13+
# hostgroup (default: `hostgroup-ops`) with declarative NATS JetStream/core/KV
# routing, deny-by-default HTTP egress, and optional minimal Kubernetes RBAC.

locals {
  labels = merge(
    {
      "app.kubernetes.io/name"       = var.name
      "app.kubernetes.io/part-of"    = "wasmcloud"
      "app.kubernetes.io/managed-by" = "opentofu"
    },
    var.extra_labels,
  )

  enable_cluster_rbac    = length(var.k8s_rbac_rules) > 0
  enable_namespaced_rbac = length(var.k8s_namespaced_rbac) > 0
  enable_k8s_rbac        = local.enable_cluster_rbac || local.enable_namespaced_rbac

  effective_allowed_hosts = distinct(concat(
    local.enable_k8s_rbac ? ["kubernetes.default.svc"] : [],
    var.allowed_hosts,
  ))

  effective_env = merge(
    local.enable_k8s_rbac ? { K8S_API_URL = "https://kubernetes.default.svc" } : {},
    var.env,
  )

  effective_secret_from = distinct(concat(
    local.enable_k8s_rbac ? [kubernetes_secret_v1.k8s_token[0].metadata[0].name] : [],
    var.secret_from,
  ))

  has_jetstream = length(var.jetstream_subscriptions) > 0
  has_core      = length(var.core_subscriptions) > 0
  has_kv        = length(var.kv_watches) > 0
  has_nats      = local.has_jetstream || local.has_core || local.has_kv || var.nats_publish || var.nats_interfaces != null

  jetstream_sub_strings = [
    for s in var.jetstream_subscriptions :
    "${s.stream}:${s.subject}:${s.deliver_policy}:${coalesce(
      s.group,
      length(var.jetstream_subscriptions) == 1
      ? var.name
      : "${var.name}-${substr(sha256("${s.stream}:${s.subject}"), 0, 8)}"
    )}"
  ]

  derived_nats_interfaces = distinct(concat(
    local.has_nats ? ["types"] : [],
    local.has_jetstream || var.nats_publish ? ["jetstream"] : [],
    local.has_jetstream ? ["jetstream-handler"] : [],
    local.has_core || var.nats_publish ? ["core"] : [],
    local.has_core ? ["core-handler"] : [],
    local.has_kv ? ["kv", "kv-handler"] : [],
  ))

  nats_interfaces = var.nats_interfaces != null ? var.nats_interfaces : local.derived_nats_interfaces

  nats_config = merge(
    local.has_jetstream ? {
      "jetstream-subscriptions" = join(",", local.jetstream_sub_strings)
      "ack-mode"                = var.ack_mode
      "max-in-flight"           = tostring(var.max_in_flight)
    } : {},
    local.has_core ? {
      "subscriptions" = join(",", var.core_subscriptions)
    } : {},
    local.has_kv ? {
      "kv-watches" = join(",", var.kv_watches)
    } : {},
    var.nats_extra_config,
  )

  nats_host_interface = local.has_nats ? [merge(
    {
      namespace  = "wasmcloud"
      package    = "nats"
      version    = "0.1.4"
      interfaces = local.nats_interfaces
    },
    var.nats_binding != "" ? { name = var.nats_binding } : {},
    length(local.nats_config) > 0 ? { config = local.nats_config } : {},
  )] : []

  use_http_outgoing = var.http_outgoing != null ? var.http_outgoing : length(local.effective_allowed_hosts) > 0
  http_interfaces = compact([
    local.use_http_outgoing ? "outgoing-handler" : "",
    var.http_incoming ? "incoming-handler" : "",
  ])

  http_host_interface = length(local.http_interfaces) > 0 ? [{
    namespace  = "wasi"
    package    = "http"
    interfaces = local.http_interfaces
  }] : []

  environment_spec = merge(
    length(local.effective_env) > 0 ? { config = local.effective_env } : {},
    length(var.config_from) > 0 ? { configFrom = [for c in var.config_from : { name = c }] } : {},
    length(local.effective_secret_from) > 0 ? { secretFrom = [for s in local.effective_secret_from : { name = s }] } : {},
  )

  local_resources_spec = merge(
    length(local.effective_allowed_hosts) > 0 ? { allowedHosts = local.effective_allowed_hosts } : {},
    length(local.environment_spec) > 0 ? { environment = local.environment_spec } : {},
  )

  component_spec = merge(
    {
      name            = var.name
      image           = var.image
      imagePullPolicy = "Always"
    },
    var.image_pull_secret != "" ? { imagePullSecret = { name = var.image_pull_secret } } : {},
    length(local.local_resources_spec) > 0 ? { localResources = local.local_resources_spec } : {},
  )
}

# --- Optional minimal Kubernetes RBAC ----------------------------------------

resource "kubernetes_service_account_v1" "this" {
  count = local.enable_k8s_rbac ? 1 : 0

  metadata {
    name      = var.name
    namespace = var.namespace
    labels    = local.labels
  }

  automount_service_account_token = false
}

resource "kubernetes_cluster_role_v1" "this" {
  count = local.enable_cluster_rbac ? 1 : 0

  metadata {
    name   = var.name
    labels = local.labels
  }

  dynamic "rule" {
    for_each = var.k8s_rbac_rules
    content {
      api_groups     = rule.value.api_groups
      resources      = rule.value.resources
      verbs          = rule.value.verbs
      resource_names = length(rule.value.resource_names) > 0 ? rule.value.resource_names : null
    }
  }
}

resource "kubernetes_cluster_role_binding_v1" "this" {
  count = local.enable_cluster_rbac ? 1 : 0

  metadata {
    name   = var.name
    labels = local.labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.this[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.this[0].metadata[0].name
    namespace = var.namespace
  }
}

resource "kubernetes_role_v1" "namespaced" {
  for_each = var.k8s_namespaced_rbac

  metadata {
    name      = var.name
    namespace = each.key
    labels    = local.labels
  }

  dynamic "rule" {
    for_each = each.value
    content {
      api_groups     = rule.value.api_groups
      resources      = rule.value.resources
      verbs          = rule.value.verbs
      resource_names = length(rule.value.resource_names) > 0 ? rule.value.resource_names : null
    }
  }
}

resource "kubernetes_role_binding_v1" "namespaced" {
  for_each = var.k8s_namespaced_rbac

  metadata {
    name      = var.name
    namespace = each.key
    labels    = local.labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.namespaced[each.key].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.this[0].metadata[0].name
    namespace = var.namespace
  }
}

resource "kubernetes_secret_v1" "k8s_token" {
  count      = local.enable_k8s_rbac ? 1 : 0
  depends_on = [kubernetes_service_account_v1.this]

  metadata {
    name      = "${var.name}-k8s-token"
    namespace = var.namespace
    labels    = local.labels
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account_v1.this[0].metadata[0].name
    }
  }

  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

# --- wasmCloud WorkloadDeployment --------------------------------------------

resource "kubectl_manifest" "workload" {
  depends_on = [
    kubernetes_cluster_role_binding_v1.this,
    kubernetes_role_binding_v1.namespaced,
    kubernetes_secret_v1.k8s_token,
  ]

  yaml_body = yamlencode({
    apiVersion = "runtime.wasmcloud.dev/v1alpha1"
    kind       = "WorkloadDeployment"
    metadata = {
      name      = var.name
      namespace = var.namespace
      labels    = local.labels
    }
    spec = {
      replicas     = var.replicas
      deployPolicy = var.deploy_policy
      template = {
        spec = {
          hostSelector   = { hostgroup = var.hostgroup }
          components     = [local.component_spec]
          hostInterfaces = concat(local.nats_host_interface, local.http_host_interface)
        }
      }
    }
  })
}
