# =============================================================================
# Reloader — restart workloads when referenced Secrets/ConfigMaps rotate
# =============================================================================

locals {
  reloader_chart_version = "2.2.21"
}

resource "helm_release" "reloader" {
  depends_on = [
    helm_release.cilium,
    module.namespace["system"],
  ]

  name        = "reloader"
  repository  = "https://stakater.github.io/stakater-charts"
  chart       = "reloader"
  namespace   = module.namespace["system"].name
  version     = local.reloader_chart_version
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    reloader = {
      watchGlobally = true
      # Keep both flags on permanently so changes made while Reloader is down
      # replay on the next start (syncAfterRestart alone replays nothing).
      # Startup replays every Secret and ConfigMap through the create handler
      # and lists workloads once per object, which can take many minutes.
      # Annotated workloads with missing or stale STAKATER_* hashes restart.
      reloadOnCreate   = true
      syncAfterRestart = true
      deployment = {
        gomemlimitOverride = "640MiB"
        resources = {
          requests = { cpu = "25m", memory = "384Mi" }
          limits   = { cpu = "1", memory = "768Mi" }
        }
      }
    }
  })]
}
