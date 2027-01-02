# =============================================================================
# Headlamp - Kubernetes Dashboard
# =============================================================================
# Modern Kubernetes UI with OIDC authentication via Keycloak

resource "helm_release" "headlamp" {
  depends_on = [helm_release.cilium]

  name             = "headlamp"
  repository       = "https://kubernetes-sigs.github.io/headlamp/"
  chart            = "headlamp"
  namespace        = "headlamp"
  create_namespace = false
  version          = "0.46.0"
  wait             = true
  timeout          = 300
  max_history      = 5

  values = [yamlencode({
    config = {
      oidc = {
        clientID  = local.oidc_client_id
        issuerURL = local.oidc_issuer_url
      }
      extraArgs = ["-oidc-callback-url", "https://headlamp.home.shdr.ch/oidc-callback"]
    }

    clusterRoleBinding = {
      create = false
    }

    service = {
      type = "ClusterIP"
      port = 80
    }

    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { cpu = "200m", memory = "256Mi" }
    }
  })]
}

# HTTPRoute for Headlamp via Gateway API
resource "kubernetes_manifest" "headlamp_route" {
  depends_on = [kubernetes_manifest.main_gateway, helm_release.headlamp]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "headlamp"
      namespace = "headlamp"
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = ["headlamp.home.shdr.ch"]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/"
          }
        }]
        backendRefs = [{
          kind = "Service"
          name = "headlamp"
          port = 80
        }]
      }]
    }
  }
}
