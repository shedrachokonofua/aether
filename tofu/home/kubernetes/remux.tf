# =============================================================================
# Remux — media remuxing service
# =============================================================================

locals {
  remux_image  = "ghcr.io/lostb1t/remux:0.19.0"
  remux_host   = "remux.home.shdr.ch"
  remux_port   = 3000
  remux_ns     = local.media_ns
  remux_labels = { app = "remux" }
}

# =============================================================================
# Move to the remux namespace (2026-12-05)
# =============================================================================
# Remux joins BitTorrent (DHT, port 6881) and talked to it from the home
# address. It moves to its own namespace, where a Gluetun sidecar may hold
# NET_ADMIN, and its traffic leaves through ProtonVPN like qbittorrent's.
#
# Step 1 (this state): the remux namespace, a new volume and the VPN key exist;
# remux is stopped, and one pod in each namespace mounts a volume so the data
# can be copied with tar between them. Step 2 runs remux in the new namespace
# and removes the two pods. The old volume stays until the move is verified.

moved {
  from = kubernetes_persistent_volume_claim_v1.remux_data
  to   = kubernetes_persistent_volume_claim_v1.remux_data_media
}

resource "kubernetes_persistent_volume_claim_v1" "remux" {
  depends_on = [module.namespace["remux"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "remux-data"
    namespace = module.namespace["remux"].name
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      requests = { storage = "2Gi" }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_secret_v1" "remux" {
  depends_on = [module.namespace["remux"]]

  metadata {
    name      = "remux"
    namespace = module.namespace["remux"].name
  }

  type = "Opaque"

  data = {
    wireguard_private_key = var.secrets["remux.vpn_wireguard_private_key"]
  }
}

resource "kubernetes_pod_v1" "remux_move" {
  for_each = {
    media = { namespace = local.media_ns, claim = kubernetes_persistent_volume_claim_v1.remux_data_media.metadata[0].name, read_only = true }
    remux = { namespace = module.namespace["remux"].name, claim = kubernetes_persistent_volume_claim_v1.remux.metadata[0].name, read_only = false }
  }

  depends_on = [kubernetes_deployment_v1.remux]

  metadata {
    name      = "remux-move"
    namespace = each.value.namespace
    labels    = { app = "remux-move" }
  }

  spec {
    restart_policy                   = "Never"
    termination_grace_period_seconds = 1

    container {
      name    = "move"
      image   = local.remux_image
      command = ["sleep", "infinity"]

      volume_mount {
        name       = "data"
        mount_path = "/data"
        read_only  = each.value.read_only
      }

      resources {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { cpu = "1", memory = "256Mi" }
      }
    }

    volume {
      name = "data"
      persistent_volume_claim {
        claim_name = each.value.claim
        read_only  = each.value.read_only
      }
    }
  }

  lifecycle {
    # Set at admission by Kyverno.
    ignore_changes = [spec[0].priority_class_name, spec[0].image_pull_secrets]
  }
}

# =============================================================================
# PVC in media (Ceph RBD): the data before the move, kept until it is verified
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "remux_data_media" {
  depends_on = [module.namespace["media"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "remux-data"
    namespace = local.media_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      requests = { storage = "2Gi" }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# =============================================================================
# Deployment
# =============================================================================

resource "kubernetes_deployment_v1" "remux" {
  depends_on = [kubernetes_persistent_volume_claim_v1.remux_data_media]

  metadata {
    name      = "remux"
    namespace = local.remux_ns
    labels    = local.remux_labels
  }

  spec {
    # Stopped while its data is copied to the remux namespace (step 1).
    replicas = 0

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.remux_labels
    }

    template {
      metadata {
        labels = local.remux_labels
      }

      spec {
        container {
          name  = "remux"
          image = local.remux_image

          port {
            container_port = local.remux_port
            name           = "http"
          }

          env {
            name  = "TZ"
            value = "America/Toronto"
          }

          volume_mount {
            name       = "data"
            mount_path = "/data"
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "2"
              memory = "1Gi"
            }
          }

          liveness_probe {
            http_get {
              path = "/system/info/public"
              port = local.remux_port
            }
            period_seconds  = 30
            timeout_seconds = 2
          }

          readiness_probe {
            http_get {
              path = "/system/info/public"
              port = local.remux_port
            }
            period_seconds  = 10
            timeout_seconds = 2
          }

          startup_probe {
            http_get {
              path = "/system/info/public"
              port = local.remux_port
            }
            failure_threshold = 30
            period_seconds    = 2
            timeout_seconds   = 2
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.remux_data_media.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

# =============================================================================
# Service
# =============================================================================

resource "kubernetes_service_v1" "remux" {
  metadata {
    name      = "remux"
    namespace = local.remux_ns
    labels    = local.remux_labels
  }

  spec {
    selector = local.remux_labels

    port {
      port        = local.remux_port
      target_port = local.remux_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "remux_route" {
  depends_on = [kubernetes_manifest.main_gateway, kubernetes_service_v1.remux]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "remux"
      namespace = local.remux_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.remux_host]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/"
          }
        }]
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [
              { name = "X-Forwarded-Proto", value = "https" }
            ]
          }
        }]
        backendRefs = [{
          kind = "Service"
          name = kubernetes_service_v1.remux.metadata[0].name
          port = local.remux_port
        }]
      }]
    }
  }
}
