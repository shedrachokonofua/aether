# =============================================================================
# Remux — media remuxing service
# =============================================================================

locals {
  remux_image  = "ghcr.io/lostb1t/remux:0.44.0"
  remux_host   = "remux.home.shdr.ch"
  remux_port   = 3000
  remux_ns     = local.namespaces["remux"]
  remux_labels = { app = "remux" }

  # Stopped on 2026-12-23: the owner is retiring this app. Its data stays until
  # they say otherwise. To bring the app back, set this to true and restore its
  # hostname in ../k8s-platform/namespace_contracts.tf.
  remux_enabled = false

  # Remux reaches two of its addons (aiometadata, aiostreams) through the home
  # gateway's Caddy; these are all the shdr.ch, cluster and private addresses
  # in its data on 2026-12-05. Those names resolve through the cluster
  # resolver, and the gateway's address must be reachable past Gluetun's
  # firewall; everything else leaves through the VPN. A new internal addon
  # host must be added here.
  home_gateway_cidr     = "10.0.2.2/32" # home gateway (Caddy), as in the network policies
  remux_local_hostnames = ["aiometadata.home.shdr.ch", "aiostreams.home.shdr.ch"]
}

# =============================================================================
# Move to the remux namespace (2026-12-05)
# =============================================================================
# Remux joins BitTorrent (DHT, port 6881) and talked to it from the home
# address. It moves to its own namespace, where a Gluetun sidecar may hold
# NET_ADMIN, and its traffic leaves through ProtonVPN like qbittorrent's.
#
# Step 1 (0f13a56a) created the namespace, a new volume and the VPN key, and
# copied the data while remux was stopped (41 files, checksums identical).
# Step 2 (this state) runs remux in the new namespace. The old volume in media
# stays, unused, as the way back until 2026-12-12.

moved {
  from = kubernetes_persistent_volume_claim_v1.remux_data
  to   = kubernetes_persistent_volume_claim_v1.remux_data_media
}

resource "kubernetes_persistent_volume_claim_v1" "remux" {

  metadata {
    name      = "remux-data"
    namespace = local.namespaces["remux"]
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = { storage = "2Gi" }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_secret_v1" "remux" {

  metadata {
    name      = "remux"
    namespace = local.namespaces["remux"]
  }

  type = "Opaque"

  data = {
    wireguard_private_key = local.secrets["remux.vpn_wireguard_private_key"]
  }
}

# =============================================================================
# PVC in media (Ceph RBD): the data as it was before the move; unused, kept as
# the way back until 2026-12-12, then removed
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "remux_data_media" {

  metadata {
    name      = "remux-data"
    namespace = local.media_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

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
  depends_on = [kubernetes_persistent_volume_claim_v1.remux, kubernetes_secret_v1.remux]

  metadata {
    name      = "remux"
    namespace = local.remux_ns
    labels    = local.remux_labels
  }

  spec {
    replicas = local.remux_enabled ? 1 : 0

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.remux_labels
    }

    template {
      metadata {
        labels = local.remux_labels
        annotations = {
          # A new VPN key replaces the pod; Gluetun reads it at start.
          "aether.shdr.ch/secret-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.remux.data)))
        }
      }

      spec {
        # ---------------------------------------------------------------------
        # Gluetun: ProtonVPN tunnel and firewall for the pod's network.
        # A native sidecar, so remux starts only once the VPN has passed its
        # startup check: remux loads its addons once at start and skips any
        # it cannot reach, and until the tunnel is up Gluetun blocks traffic.
        # ---------------------------------------------------------------------
        init_container {
          name           = "gluetun"
          restart_policy = "Always"
          image          = local.gluetun_image
          command        = local.gluetun_command

          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }

          env {
            name  = "VPN_SERVICE_PROVIDER"
            value = "protonvpn"
          }

          env {
            name  = "VPN_TYPE"
            value = "wireguard"
          }

          env {
            name = "WIREGUARD_PRIVATE_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.remux.metadata[0].name
                key  = "wireguard_private_key"
              }
            }
          }

          env {
            name  = "WIREGUARD_MTU"
            value = tostring(local.gluetun_wireguard_mtu)
          }

          # Nearby exits for streaming, on servers that allow BitTorrent
          # (Proton's port-forwarding servers are its P2P servers).
          env {
            name  = "SERVER_COUNTRIES"
            value = local.gluetun_server_countries
          }

          env {
            name  = "PORT_FORWARD_ONLY"
            value = "on"
          }

          env {
            name  = "DNS_PUBLIC_NAMES_AS_LOCAL"
            value = join(",", local.remux_local_hostnames)
          }

          env {
            name  = "TZ"
            value = "America/Toronto"
          }

          env {
            name  = "FIREWALL_INPUT_PORTS"
            value = tostring(local.remux_port)
          }

          env {
            name  = "FIREWALL_OUTBOUND_SUBNETS"
            value = join(",", [local.cluster_pod_cidr, local.cluster_service_cidr, local.home_gateway_cidr])
          }

          volume_mount {
            name       = "gluetun"
            mount_path = "/gluetun"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }

          startup_probe {
            exec {
              command = ["/gluetun-entrypoint", "healthcheck"]
            }
            failure_threshold = 30
            period_seconds    = 10
            timeout_seconds   = 10
          }

          liveness_probe {
            exec {
              command = ["/gluetun-entrypoint", "healthcheck"]
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 10
            failure_threshold     = 5
          }
        }

        # ---------------------------------------------------------------------
        # Remux (shares Gluetun's network namespace)
        # ---------------------------------------------------------------------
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

          # Page cache counts against the limit: the ~1 GB db.sqlite must fit
          # in it, or every slow UPDATE re-reads the file from Ceph (it read
          # ~200 MiB/s at 1Gi in Dec 2026).
          resources {
            requests = {
              cpu    = "100m"
              memory = "1Gi"
            }
            limits = {
              cpu    = "2"
              memory = "3Gi"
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
            failure_threshold = 60
            period_seconds    = 10
            timeout_seconds   = 2
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.remux.metadata[0].name
          }
        }

        volume {
          name = "gluetun"
          empty_dir {}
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
  depends_on = [kubernetes_service_v1.remux]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "remux"
      namespace = local.remux_ns
    }
    spec = {
      # A stopped app's route is detached, not deleted: the deploy pipeline
      # refuses deletes. Both lists must be empty together, because Kyverno
      # rejects a hostname that the namespace contract no longer declares.
      parentRefs = local.remux_enabled ? [{
        name      = "main-gateway"
        namespace = "default"
      }] : []
      hostnames = local.remux_enabled ? [local.remux_host] : []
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
