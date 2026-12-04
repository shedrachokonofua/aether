# =============================================================================
# BentoPDF — PDF Toolbox
# =============================================================================
# Stateless. No data migration needed.
# Public URL pdf.shdr.ch remains behind oauth2-proxy on the gateway.

locals {
  bentopdf_image  = "bentopdf/bentopdf-simple:latest@sha256:ed728002dede243e99da3b5f66a88ef4aa842962d5fc1313a75ab841cc9af237" # digest of the running pod (status imageID), pinned 2026-12-04; move tag and digest together
  bentopdf_host   = "bentopdf.home.shdr.ch"
  bentopdf_port   = 8080
  bentopdf_ns     = module.namespace["bentopdf"].name
  bentopdf_labels = { app = "bentopdf" }
}

resource "kubernetes_deployment_v1" "bentopdf" {
  depends_on = [module.namespace["bentopdf"]]

  metadata {
    name      = "bentopdf"
    namespace = local.bentopdf_ns
    labels    = local.bentopdf_labels
  }

  spec {
    replicas = 1

    selector {
      match_labels = local.bentopdf_labels
    }

    template {
      metadata {
        labels = local.bentopdf_labels
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        enable_service_links = false

        container {
          name  = "bentopdf"
          image = local.bentopdf_image

          port {
            container_port = local.bentopdf_port
            name           = "http"
          }

          # 30d p95 6Mi +20% (was 128Mi); 32Mi floor applies.
          resources {
            requests = { cpu = "50m", memory = "32Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          readiness_probe {
            http_get {
              path = "/"
              port = local.bentopdf_port
            }
            initial_delay_seconds = 10
            period_seconds        = 15
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "bentopdf" {
  metadata {
    name      = "bentopdf"
    namespace = local.bentopdf_ns
    labels    = local.bentopdf_labels
  }
  spec {
    selector = local.bentopdf_labels
    port {
      port        = local.bentopdf_port
      target_port = local.bentopdf_port
      name        = "http"
    }
  }
}

resource "kubernetes_manifest" "bentopdf_route" {
  depends_on = [kubernetes_manifest.main_gateway, kubernetes_service_v1.bentopdf]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "bentopdf", namespace = local.bentopdf_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.bentopdf_host]
      rules      = [{ backendRefs = [{ name = "bentopdf", port = local.bentopdf_port }] }]
    }
  }
}
