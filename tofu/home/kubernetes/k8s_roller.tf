# =============================================================================
# aether-k8s-roller — event-driven Kubernetes image roller (wasmCloud 2.13+)
# =============================================================================
# Replaces polling Keel with an event-driven Rust WebAssembly component
# (`so/aether-k8s-roller`, ~333 KB `wasm32-wasip2`) running on `hostgroup-ops`
# in `wasmcloud-system`.
#
# Flow:
#   GitLab Container Registry push
#     -> `so/gitlab-stream` -> `aether-nats` (`EVENTS` / `GITLAB` stream,
#        `gitlab.*.*[.…].registry.push`)
#     -> `wasmcloud-nats` durable JetStream push consumers
#        (`aether-k8s-roller-{2,3,4}` covering 2–4 path segments, `ack-mode: auto`)
#     -> `aether-k8s-roller` lists `apps/v1` Deployments and `batch/v1` CronJobs
#        over `wasi:http/outgoing-handler` (TLS verified via `/k8s-ca/ca.crt`)
#        and Strategic-Merge-Patches matching workloads (`roller.aether.sh/*` or
#        legacy `keel.sh/*` annotations), preserving `:latest` image strings for
#        OpenTofu coexistence and guarding idempotency via `change-cause` digest.
#
# Security posture vs. Keel:
#   - Minimal RBAC: `get/list/patch` on `apps/deployments` and `batch/cronjobs`
#     ONLY — zero `secrets`, `pods`, `nodes`, `create`, or `delete` permissions.
#   - Deny-by-default host egress (`allowedHosts` limited to K8s API + Apprise).
#   - Auto-rotated 24h `step-ca` mTLS NATS identity locked to read-only `GITLAB`
#     stream consumption (zero publish permission on `gitlab.>`).

locals {
  k8s_roller_name = "aether-k8s-roller"
  # so/aether-k8s-roller 80b6c576 (pipeline #21617, job #78449, 333 KB wasm32-wasip2)
  k8s_roller_image = "${local.wasmcloud_registry_host}/so/aether-k8s-roller@sha256:5fb17395b8a27ef608d57c903c44c3d0470cd16f663569a6cb6c920aae1c1682"
  k8s_roller_labels = {
    "app.kubernetes.io/name"       = "aether-k8s-roller"
    "app.kubernetes.io/part-of"    = "wasmcloud"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

resource "kubernetes_service_account_v1" "k8s_roller" {
  depends_on = [module.namespace["wasmcloud-system"]]

  metadata {
    name      = local.k8s_roller_name
    namespace = local.wasmcloud_ns
    labels    = local.k8s_roller_labels
  }

  automount_service_account_token = false
}

resource "kubernetes_cluster_role_v1" "k8s_roller" {
  metadata {
    name   = local.k8s_roller_name
    labels = local.k8s_roller_labels
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "patch"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["cronjobs"]
    verbs      = ["get", "list", "patch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "k8s_roller" {
  metadata {
    name   = local.k8s_roller_name
    labels = local.k8s_roller_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.k8s_roller.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.k8s_roller.metadata[0].name
    namespace = local.wasmcloud_ns
  }
}

resource "kubernetes_secret_v1" "k8s_roller_k8s_token" {
  depends_on = [kubernetes_service_account_v1.k8s_roller]

  metadata {
    name      = "${local.k8s_roller_name}-k8s-token"
    namespace = local.wasmcloud_ns
    labels    = local.k8s_roller_labels
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account_v1.k8s_roller.metadata[0].name
    }
  }

  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

resource "kubectl_manifest" "k8s_roller_workload" {
  depends_on = [
    helm_release.wasmcloud,
    helm_release.aether_nats,
    kubernetes_secret_v1.wasmcloud_gitlab_registry,
    kubernetes_cluster_role_binding_v1.k8s_roller,
    kubernetes_secret_v1.k8s_roller_k8s_token,
  ]

  yaml_body = yamlencode({
    apiVersion = "runtime.wasmcloud.dev/v1alpha1"
    kind       = "WorkloadDeployment"
    metadata = {
      name      = local.k8s_roller_name
      namespace = local.wasmcloud_ns
      labels    = local.k8s_roller_labels
    }
    spec = {
      replicas     = 1
      deployPolicy = "RollingUpdate"
      template = {
        spec = {
          hostSelector = { hostgroup = "ops" }
          components = [{
            name            = local.k8s_roller_name
            image           = local.k8s_roller_image
            imagePullPolicy = "Always"
            imagePullSecret = { name = "gitlab-registry" }
            localResources = {
              allowedHosts = [
                "kubernetes.default.svc",
                "apprise.home.shdr.ch",
              ]
              environment = {
                config = {
                  K8S_API_URL   = "https://kubernetes.default.svc"
                  REGISTRY_HOST = local.wasmcloud_registry_host
                  APPRISE_URL   = "https://apprise.home.shdr.ch/notify/aether?tags=standard"
                }
                secretFrom = [
                  { name = kubernetes_secret_v1.k8s_roller_k8s_token.metadata[0].name },
                ]
              }
            }
          }]
          hostInterfaces = [
            {
              namespace  = "wasmcloud"
              package    = "nats"
              version    = "0.1.4"
              interfaces = ["types", "jetstream", "jetstream-handler"]
              config = {
                "jetstream-subscriptions" = "GITLAB:gitlab.*.*.registry.push:new:aether-k8s-roller-2,GITLAB:gitlab.*.*.*.registry.push:new:aether-k8s-roller-3,GITLAB:gitlab.*.*.*.*.registry.push:new:aether-k8s-roller-4"
                "ack-mode"                = "auto"
                "max-in-flight"           = "8"
              }
            },
            {
              namespace  = "wasi"
              package    = "http"
              interfaces = ["outgoing-handler"]
            },
          ]
        }
      }
    }
  })
}
