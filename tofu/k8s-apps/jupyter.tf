# =============================================================================
# JupyterLab — GPU Notebook Environment
# =============================================================================
# PyTorch + CUDA notebook for ML experimentation and OpenWebUI code execution.
# Defense in depth: native token auth (consumed in-cluster by OpenWebUI) PLUS
# Caddy oauth2-proxy (Keycloak realm `admin`) on jupyter.home.shdr.ch.

locals {
  jupyter_image  = "quay.io/jupyter/pytorch-notebook:cuda12-latest"
  jupyter_host   = "jupyter.home.shdr.ch"
  jupyter_port   = 8888
  jupyter_ns     = local.namespaces["jupyter"]
  jupyter_labels = { app = "jupyter" }
}

# =============================================================================
# Auth — Native Token Secret (shared with OpenWebUI code execution)
# =============================================================================

resource "random_password" "jupyter_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "jupyter_auth" {
  metadata {
    name      = "jupyter-auth"
    namespace = local.jupyter_ns
    labels    = local.jupyter_labels
  }

  data = {
    JUPYTER_TOKEN = random_password.jupyter_token.result
  }

  type = "Opaque"
}

# =============================================================================
# PVC — Notebook Workspace (Ceph RBD)
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "jupyter_workspace" {

  metadata {
    name      = "jupyter-workspace"
    namespace = local.jupyter_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = { storage = "40Gi" }
    }
  }
}

# =============================================================================
# Deployment
# =============================================================================

resource "kubernetes_deployment_v1" "jupyter" {
  depends_on = [
    kubernetes_persistent_volume_claim_v1.jupyter_workspace,
    kubernetes_secret_v1.jupyter_auth,
  ]

  metadata {
    name      = "jupyter"
    namespace = local.jupyter_ns
    labels    = local.jupyter_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.jupyter_labels
    }

    template {
      metadata {
        labels = local.jupyter_labels
        annotations = {
          "aether.shdr.ch/auth-sha" = nonsensitive(sha256(random_password.jupyter_token.result))
        }
      }

      spec {
        runtime_class_name = "nvidia"

        node_selector = local.gpu_neo_node_selector

        security_context {
          fs_group = 100
        }

        container {
          name  = "jupyter"
          image = local.jupyter_image
          args  = ["jupyter", "lab", "--ip=0.0.0.0", "--port=8888", "--no-browser", "--ServerApp.password=", "--ServerApp.allow_remote_access=True", "--ServerApp.trust_xheaders=True"]

          port {
            container_port = local.jupyter_port
            name           = "http"
          }

          env {
            name = "JUPYTER_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.jupyter_auth.metadata[0].name
                key  = "JUPYTER_TOKEN"
              }
            }
          }

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,utility"
          }

          volume_mount {
            name       = "workspace"
            mount_path = "/home/jovyan/work"
          }

          resources {
            requests = {
              cpu              = "50m"
              memory           = "1Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              "nvidia.com/gpu" = "1"
            }
          }

          liveness_probe {
            http_get {
              path = "/api"
              port = local.jupyter_port
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            failure_threshold     = 5
          }

          readiness_probe {
            http_get {
              path = "/api"
              port = local.jupyter_port
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
        }

        volume {
          name = "workspace"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jupyter_workspace.metadata[0].name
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

# =============================================================================
# Service
# =============================================================================

resource "kubernetes_service_v1" "jupyter" {
  metadata {
    name      = "jupyter"
    namespace = local.jupyter_ns
    labels    = local.jupyter_labels
  }

  spec {
    selector = local.jupyter_labels

    port {
      port        = local.jupyter_port
      target_port = local.jupyter_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "jupyter_route" {
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "jupyter"
      namespace = local.jupyter_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.jupyter_host]
      rules = [{
        backendRefs = [{
          name = kubernetes_service_v1.jupyter.metadata[0].name
          port = local.jupyter_port
        }]
      }]
    }
  }
}
