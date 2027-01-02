# =============================================================================
# kube-state-metrics — Kubernetes API object state as Prometheus metrics
# =============================================================================
# Complements kubeletstats (live usage) with declared/desired state from the
# API server: node capacity/allocatable, pod phases, deployment replicas,
# PVC binding, HPA targets, etc. Scraped by the cluster-mode otel-collector.

locals {
  kube_state_metrics_name          = "kube-state-metrics"
  kube_state_metrics_chart_version = "9.2.0"
  kube_state_metrics_port          = 8080
}

resource "helm_release" "kube_state_metrics" {
  depends_on = [helm_release.cilium]

  name        = local.kube_state_metrics_name
  repository  = "https://prometheus-community.github.io/helm-charts"
  chart       = "kube-state-metrics"
  namespace   = module.namespace["observability"].name
  version     = local.kube_state_metrics_chart_version
  wait        = true
  timeout     = 300
  max_history = 5

  values = [yamlencode({
    fullnameOverride = local.kube_state_metrics_name

    # Placement is left to the arch-labeler plus Kyverno.

    # kube-state-metrics lists every object of each collected type, in full, on
    # start and on every relist. Secrets were 148 MB of that on 2026-12-23
    # (Helm release history: 593 Secrets, 146 MB) against ~27 MB for the other
    # large types, so a relist filled the 256Mi limit, stalled the process and
    # the liveness probe killed it in a loop. Nothing reads kube_secret_*.
    collectorsExclude = ["secrets"]

    # KSM /livez calls the Kubernetes API server, so three missed calls
    # restarted a healthy KSM and removed the metrics that alerts read. 30
    # failures at 10 s still restart a KSM that stays stuck for about 5 minutes.
    livenessProbe = { failureThreshold = 30 }

    resources = {
      requests = { cpu = "20m", memory = "256Mi" }
      limits   = { cpu = "1", memory = "512Mi" }
    }

    extraArgs = [
      "--metric-labels-allowlist=namespaces=[aether.shdr.ch/tier,aether.shdr.ch/owner,aether.shdr.ch/backup,aether.shdr.ch/criticality,aether.shdr.ch/exposure]",
    ]
  })]
}
