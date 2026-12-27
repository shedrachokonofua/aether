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
  # so/aether-k8s-roller a129caf3 (pipeline #30021, wasm32-wasip2)
  image = "${local.wasmcloud_registry_host}/so/aether-k8s-roller@sha256:95851e646938c8bd8611e330fb5c6f559eb1963811817007b2b5f2bdb888776e"

  jetstream_subscriptions = [
    { stream = "GITLAB", subject = "gitlab.*.*.registry.push" },
    { stream = "GITLAB", subject = "gitlab.*.*.*.registry.push" },
    { stream = "GITLAB", subject = "gitlab.*.*.*.*.registry.push" },
  ]

  # Without a cap wasmCloud waits forever for a NATS reply. A reply lost in a
  # disconnect would then stop the consumer loop at its liveness probe.
  nats_extra_config = {
    "request-timeout-ms" = "10000"
  }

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
