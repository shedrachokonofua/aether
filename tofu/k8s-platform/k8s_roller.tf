# =============================================================================
# aether-k8s-roller — event-driven Kubernetes image roller (wasmCloud 2.13+)
# =============================================================================
# Replaces polling Keel with a 335 KB Rust WebAssembly component
# (`so/aether-k8s-roller`) deployed via `./modules/wasm_workload` on
# `hostgroup-ops` (`wasmcloud-system`).
#
# Flow:
#   GitLab Container Registry push
#     -> `so/gitlab-jetstream` -> `aether-nats` (`EVENTS` / `GITLAB` stream)
#     -> `wasmcloud-nats` durable JetStream push consumers (`aether-k8s-roller`)
#     -> `aether-k8s-roller` lists Deployments & CronJobs over verified HTTPS
#        (`/k8s-ca/ca.crt`) and Strategic-Merge-Patches matching workloads
#        (`roller.aether.sh/enabled: "true"` or legacy `keel.sh/*`), keeping
#        `:latest` image strings intact for OpenTofu coexistence.

module "k8s_roller" {
  source = "./modules/wasm_workload"

  depends_on = [
    module.namespace["wasmcloud-system"],
    helm_release.wasmcloud,
    helm_release.aether_nats,
    kubernetes_secret_v1.wasmcloud_gitlab_registry,
  ]

  name = "aether-k8s-roller"
  # so/aether-k8s-roller 4feaeb3d (pipeline #21623, 335 KB wasm32-wasip2)
  image = "${local.wasmcloud_registry_host}/so/aether-k8s-roller@sha256:0aa090a6855c3b1289a3910f790f2009a1e6cbd44cb0fa1ceee757c5bfd9a5b3"

  jetstream_subscriptions = [
    { stream = "GITLAB", subject = "gitlab.*.*.registry.push" },
    { stream = "GITLAB", subject = "gitlab.*.*.*.registry.push" },
    { stream = "GITLAB", subject = "gitlab.*.*.*.*.registry.push" },
  ]

  allowed_hosts = [
    "apprise.home.shdr.ch",
  ]

  env = {
    REGISTRY_HOST = local.wasmcloud_registry_host
    APPRISE_URL   = "https://apprise.home.shdr.ch/notify/aether?tags=standard"
  }

  # Minimal RBAC: get/list/patch on Deployments and CronJobs ONLY (zero secrets).
  k8s_rbac_rules = [
    {
      api_groups = ["apps"]
      resources  = ["deployments"]
      verbs      = ["get", "list", "patch"]
    },
    {
      api_groups = ["batch"]
      resources  = ["cronjobs"]
      verbs      = ["get", "list", "patch"]
    },
  ]
}
