# =============================================================================
# Goldilocks + VPA Recommender
# =============================================================================
# Resource right-sizing advisor only. VPA updater and admission controller stay
# disabled so recommendations are reviewed and copied back into Tofu instead of
# mutating or evicting Pods at runtime.


resource "helm_release" "vpa_recommender" {
  depends_on = [
    module.namespace["goldilocks"],
    helm_release.metrics_server,
  ]

  name       = "vpa"
  repository = "https://charts.fairwinds.com/stable"
  chart      = "vpa"
  namespace  = module.namespace["goldilocks"].name
  version    = "5.2.1"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    metrics-server = { enabled = false }

    recommender = {
      enabled = true
      # History comes from VPA checkpoints (default storage), not Prometheus:
      # the monitoring stack moved to ClickHouse, which has no PromQL API.
      # Advisor-only (updater/admission off): 10m interval cuts 174-VPA API +
      # etcd PATCH churn by 10x (from ~365 PATCH/min to ~36/min) with zero loss.
      extraArgs = {
        memory-saver         = "true"
        recommender-interval = "10m"
        v                    = "2"
      }
      resources = {
        requests = {
          cpu    = "50m"
          memory = "500Mi"
        }
      }
    }

    updater = { enabled = false }

    admissionController = {
      enabled             = false
      generateCertificate = false
      registerWebhook     = false
    }
  })]
}

resource "helm_release" "goldilocks" {
  depends_on = [helm_release.vpa_recommender]

  name       = "goldilocks"
  repository = "https://charts.fairwinds.com/stable"
  chart      = "goldilocks"
  namespace  = module.namespace["goldilocks"].name
  version    = "11.3.2"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    vpa            = { enabled = false }
    metrics-server = { enabled = false }

    controller = {
      resources = {
        requests = {
          cpu    = "25m"
          memory = "256Mi"
        }
      }
    }

    dashboard = {
      replicaCount = 1
      resources = {
        requests = {
          cpu    = "25m"
          memory = "256Mi"
        }
      }
      service = {
        type = "ClusterIP"
        port = 80
      }
      httpRoute = { enabled = false }
      ingress   = { enabled = false }
    }
  })]
}

resource "kubernetes_manifest" "goldilocks_route" {
  depends_on = [kubernetes_manifest.main_gateway, helm_release.goldilocks]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "goldilocks"
      namespace = module.namespace["goldilocks"].name
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = ["goldilocks.home.shdr.ch"]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/"
          }
        }]
        backendRefs = [{
          kind = "Service"
          name = "goldilocks-dashboard"
          port = 80
        }]
      }]
    }
  }
}
