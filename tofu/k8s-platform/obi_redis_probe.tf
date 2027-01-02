# =============================================================================
# Controlled OBI Redis trace-loss probe
# =============================================================================
# Installs the probe Helm release in namespace `observability` so the release
# record survives deletion of the ephemeral `obi-redis-probe` namespace.
# Flip `obi_redis_probe_active = false` to remove every probe object via a
# normal Helm upgrade without manual release repair.

locals {
  obi_redis_probe_active = false
}

resource "helm_release" "obi_redis_probe" {
  depends_on = [
    module.namespace["observability"],
    helm_release.kyverno,
    helm_release.cert_manager,
  ]

  name             = "obi-redis-probe"
  chart            = "${path.module}/charts/obi-redis-probe"
  namespace        = "observability"
  create_namespace = false
  upgrade_install  = true
  wait             = false
  atomic           = false
  cleanup_on_fail  = false
  max_history      = 5

  values = [yamlencode({
    active = local.obi_redis_probe_active
  })]
}
