# =============================================================================
# Gateway API
# =============================================================================
# CRDs installed via kubectl, resources managed by Terraform

# Gateway API CRDs - must exist before GatewayClass/Gateway can be created
resource "null_resource" "gateway_api_crds" {
  depends_on = [helm_release.cilium]

  triggers = {
    version = local.gateway_api_version
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      KCFG="$(mktemp)"
      trap 'rm -f "$KCFG"' EXIT
      chmod 600 "$KCFG"
      printf '%s' "$KUBECONFIG_RAW" > "$KCFG"
      # Server-side apply: the v1.5+ HTTPRoute CRD exceeds the 256KiB
      # last-applied-configuration annotation limit of client-side apply.
      KUBECONFIG="$KCFG" kubectl apply --server-side --force-conflicts -f https://github.com/kubernetes-sigs/gateway-api/releases/download/${local.gateway_api_version}/experimental-install.yaml
    EOT
    environment = {
      KUBECONFIG_RAW = local.kubeconfig_raw
    }
  }
}

# GatewayClass - tells Cilium to handle Gateway resources
resource "kubernetes_manifest" "gateway_class" {
  depends_on = [null_resource.gateway_api_crds]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "GatewayClass"
    metadata = {
      name = "cilium"
    }
    spec = {
      controllerName = "io.cilium/gateway-controller"
    }
  }
}

locals {
  gateway_allowed_routes_internal = {
    namespaces = {
      from = "Selector"
      selector = {
        matchLabels = {
          "aether.shdr.ch/gateway-access" = "internal"
        }
      }
    }
  }

  gateway_allowed_routes_public = {
    namespaces = {
      from = "Selector"
      selector = {
        matchLabels = {
          "aether.shdr.ch/gateway-access-public" = "true"
        }
      }
    }
  }
}

# Main Gateway - ingress point for all HTTP traffic
resource "kubernetes_manifest" "main_gateway" {
  depends_on = [kubernetes_manifest.gateway_class]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "Gateway"
    metadata = {
      name      = "main-gateway"
      namespace = "default"
      annotations = {
        "io.cilium/lb-ipam-ips" = local.workload_vip
      }
    }
    spec = {
      gatewayClassName = "cilium"
      listeners = [
        {
          name          = "http"
          protocol      = "HTTP"
          port          = 80
          hostname      = "*.home.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_internal
        },
        {
          name          = "seven30"
          protocol      = "HTTP"
          port          = 80
          hostname      = "*.seven30.xyz"
          allowedRoutes = local.gateway_allowed_routes_public
        },
        {
          name          = "seven30-root"
          protocol      = "HTTP"
          port          = 80
          hostname      = "seven30.xyz"
          allowedRoutes = local.gateway_allowed_routes_public
        },
        {
          name          = "attaining"
          protocol      = "HTTP"
          port          = 80
          hostname      = "*.attain.ing"
          allowedRoutes = local.gateway_allowed_routes_public
        },
        {
          name          = "attaining-arpa"
          protocol      = "HTTP"
          port          = 80
          hostname      = "*.arpa.attain.ing"
          allowedRoutes = local.gateway_allowed_routes_internal
        },
        {
          name          = "tv"
          protocol      = "HTTP"
          port          = 80
          hostname      = "tv.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_public
        },
        {
          name          = "nextcloud-public"
          protocol      = "HTTP"
          port          = 80
          hostname      = "nextcloud.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_public
        },
        {
          name          = "litellm-home"
          protocol      = "HTTP"
          port          = 80
          hostname      = "litellm.home.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_internal
        },
        {
          name          = "siren-api"
          protocol      = "HTTP"
          port          = 80
          hostname      = "api.siren.home.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_internal
        },
        {
          name          = "home-root"
          protocol      = "HTTP"
          port          = 80
          hostname      = "home.shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_internal
        },
        {
          name          = "shdrch-root"
          protocol      = "HTTP"
          port          = 80
          hostname      = "shdr.ch"
          allowedRoutes = local.gateway_allowed_routes_public
        },
      ]
    }
  }
}
