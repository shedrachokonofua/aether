# =============================================================================
# qBittorrent — Torrent client behind Gluetun VPN
# =============================================================================
# Migrated from media_stack podman pod (gluetun + qbittorrent + exporter).
# Single Deployment, three containers sharing one network namespace.
# Config restored from VM export tarball into the ceph-rbd PVC after first apply.
# Downloads share the existing media-hdd NFS PVC at sub_path "downloads"
# (same path as sabnzbd; the existing *arr remap rules continue to work).

locals {
  # Pinned on 2026-12-05 to the builds that were running (all three were
  # floating `latest` tags pulled at every container start).
  qbittorrent_image          = "lscr.io/linuxserver/qbittorrent:5.3.1_v2.1.3-ls491@sha256:bed7ec2b4268d7a904c864440a78c18ecc53e6b7e054413e9d1c99afb8c7f163"
  qbittorrent_exporter_image = "ghcr.io/martabal/qbittorrent-exporter:v2.0.4@sha256:9289fc5ad5cef7af6af5af5ab5ed7b8d609827490ba374df858905d66da7ec5f"
  # Gluetun master build 8e39ca5 (2026-12-04), not a release: remux needs
  # DNS_PUBLIC_NAMES_AS_LOCAL, which the latest release (v3.41.3) lacks.
  # Move to the first release that has it.
  gluetun_image = "ghcr.io/qdm12/gluetun@sha256:ebc2f52f2a7bd31fa48f37fb68be2bd56718280171e1a6b6393f1fb168afef5c"

  # Server choice for every Gluetun sidecar. PORT_FORWARD_ONLY=on (set per
  # sidecar) keeps Gluetun on Proton's P2P servers.
  gluetun_server_countries = "Canada,United States"
  gluetun_wireguard_mtu    = 1380 # same as the gateway's tunnels: the PPPoE uplink takes 1492

  qbittorrent_host          = "qbittorrent.home.shdr.ch"
  qbittorrent_port          = 8080
  qbittorrent_exporter_port = 8090
  qbittorrent_ns            = module.namespace["qbittorrent"].name
  qbittorrent_labels        = { app = "qbittorrent" }

  # Gluetun firewall needs the cluster pod + service CIDRs in OUTBOUND_SUBNETS
  # so liveness/readiness probes from kubelet and Service traffic to qbit/exporter
  # don't get black-holed when only the VPN tunnel is allowed out.
  cluster_pod_cidr     = "10.244.0.0/16"
  cluster_service_cidr = "10.96.0.0/12"
  cluster_dns_ip       = "10.96.0.10" # kube-dns Service

  # Start command for every Gluetun sidecar (qbittorrent, remux).
  # 2026-09-14: remove stale WireGuard rules before startup; a postStart hook races the entrypoint.
  # 2026-12-05: also put the cluster resolver back into /etc/resolv.conf.
  # Gluetun points that file at its own resolver (127.0.0.1) and, at each
  # container start, reads it to learn which resolver gets cluster names.
  # The file belongs to the pod, not the container, so after a container
  # restart it lists only 127.0.0.1 and Gluetun sends cluster names to the
  # VPN resolver (about 2 s each). With ndots:5 and three search domains
  # that uses up the whole 6 s startup check, so the VPN restarted every
  # 14 s and never became healthy until the pod was replaced.
  gluetun_command = [
    "/bin/sh",
    "-c",
    join("; ", [
      "ip rule del table 51820 2>/dev/null",
      "ip -6 rule del table 51820 2>/dev/null",
      "if grep -q '^nameserver 127[.]0[.]0[.]1$' /etc/resolv.conf; then c=$(sed 's/^nameserver 127[.]0[.]0[.]1$/nameserver ${local.cluster_dns_ip}/' /etc/resolv.conf) && echo \"$c\" > /etc/resolv.conf; fi",
      "exec /gluetun-entrypoint",
    ]),
  ]
}

# =============================================================================
# Secret — VPN credentials + exporter qbit basic-auth
# =============================================================================

resource "kubernetes_secret_v1" "qbittorrent" {
  depends_on = [module.namespace["qbittorrent"]]

  metadata {
    name      = "qbittorrent"
    namespace = local.qbittorrent_ns
  }

  type = "Opaque"

  data = {
    vpn_provider          = var.secrets["qbittorrent.vpn_provider"]
    wireguard_private_key = var.secrets["qbittorrent.vpn_wireguard_private_key"]
    qbit_username         = var.secrets["qbittorrent.username"]
    qbit_password         = var.secrets["qbittorrent.password"]
  }
}

# =============================================================================
# Config PVCs (Ceph RBD)
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "qbittorrent_config" {
  depends_on = [module.namespace["qbittorrent"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "qbittorrent-config"
    namespace = local.qbittorrent_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      requests = { storage = "5Gi" }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "gluetun_config" {
  depends_on = [module.namespace["qbittorrent"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "gluetun-config"
    namespace = local.qbittorrent_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      requests = { storage = "1Gi" }
    }
  }
}

resource "kubernetes_persistent_volume_v1" "qbittorrent_media_hdd" {
  depends_on = [helm_release.csi_driver_nfs]

  metadata {
    name = "qbittorrent-media-hdd"
  }

  spec {
    capacity = { storage = "1Ti" }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "qbittorrent-media-hdd"
        read_only     = false
        volume_attributes = {
          server = var.nfs_server_ip
          share  = "/mnt/hdd/data"
        }
      }
    }

    mount_options = ["nfsvers=4.1", "hard", "nointr"]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "qbittorrent_media_hdd" {
  depends_on = [module.namespace["qbittorrent"], kubernetes_persistent_volume_v1.qbittorrent_media_hdd]

  metadata {
    name      = "media-hdd"
    namespace = local.qbittorrent_ns
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name
    volume_name        = kubernetes_persistent_volume_v1.qbittorrent_media_hdd.metadata[0].name

    resources {
      requests = { storage = "1Ti" }
    }
  }
}

# =============================================================================
# Deployment — gluetun + qbittorrent + exporter, shared netns
# =============================================================================

resource "kubernetes_deployment_v1" "qbittorrent" {
  depends_on = [
    kubernetes_persistent_volume_claim_v1.qbittorrent_config,
    kubernetes_persistent_volume_claim_v1.gluetun_config,
    kubernetes_persistent_volume_claim_v1.qbittorrent_media_hdd,
    kubernetes_secret_v1.qbittorrent,
  ]

  metadata {
    name      = "qbittorrent"
    namespace = local.qbittorrent_ns
    labels    = local.qbittorrent_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.qbittorrent_labels
    }

    template {
      metadata {
        labels = local.qbittorrent_labels
        annotations = {
          # A new VPN key or qBittorrent login replaces the pod; the containers
          # read both from the environment, which is only set at start.
          "aether.shdr.ch/secret-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.qbittorrent.data)))
        }
      }

      spec {
        termination_grace_period_seconds = 120

        # ---------------------------------------------------------------------
        # Gluetun — WireGuard VPN, all pod traffic egresses through it
        # ---------------------------------------------------------------------
        container {
          name  = "gluetun"
          image = local.gluetun_image

          command = local.gluetun_command

          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }

          env {
            name = "VPN_SERVICE_PROVIDER"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.qbittorrent.metadata[0].name
                key  = "vpn_provider"
              }
            }
          }

          env {
            name  = "VPN_TYPE"
            value = "wireguard"
          }

          env {
            name = "WIREGUARD_PRIVATE_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.qbittorrent.metadata[0].name
                key  = "wireguard_private_key"
              }
            }
          }

          env {
            name  = "WIREGUARD_MTU"
            value = tostring(local.gluetun_wireguard_mtu)
          }

          env {
            name  = "SERVER_COUNTRIES"
            value = local.gluetun_server_countries
          }

          env {
            name  = "PORT_FORWARD_ONLY"
            value = "on"
          }

          env {
            name  = "TZ"
            value = "America/Toronto"
          }

          env {
            name  = "FIREWALL_INPUT_PORTS"
            value = "${local.qbittorrent_port},${local.qbittorrent_exporter_port}"
          }

          env {
            name  = "FIREWALL_OUTBOUND_SUBNETS"
            value = "${local.cluster_pod_cidr},${local.cluster_service_cidr}"
          }

          volume_mount {
            name       = "gluetun-config"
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
        # qBittorrent — WebUI + torrent client (talks to gluetun via localhost)
        # ---------------------------------------------------------------------
        container {
          name  = "qbittorrent"
          image = local.qbittorrent_image

          env {
            name  = "PUID"
            value = "1000"
          }

          env {
            name  = "PGID"
            value = "1000"
          }

          env {
            name  = "TZ"
            value = "America/Toronto"
          }

          env {
            name  = "WEBUI_PORT"
            value = tostring(local.qbittorrent_port)
          }

          volume_mount {
            name       = "qbittorrent-config"
            mount_path = "/config"
          }

          volume_mount {
            name       = "downloads"
            mount_path = "/downloads"
            sub_path   = "downloads"
          }

          # 2026-11-24: 30-day peak working set 109Mi; the request was 2Gi.
          resources {
            requests = {
              cpu    = "75m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "4"
              memory = "4Gi"
            }
          }

          liveness_probe {
            tcp_socket {
              port = local.qbittorrent_port
            }
            initial_delay_seconds = 60
            period_seconds        = 30
            failure_threshold     = 5
          }

          readiness_probe {
            tcp_socket {
              port = local.qbittorrent_port
            }
            initial_delay_seconds = 30
            period_seconds        = 10
          }
        }

        # ---------------------------------------------------------------------
        # qBittorrent Prometheus exporter — scraped by otel-collector
        # ---------------------------------------------------------------------
        container {
          name  = "exporter"
          image = local.qbittorrent_exporter_image

          env {
            name  = "QBITTORRENT_BASE_URL"
            value = "http://localhost:${local.qbittorrent_port}"
          }

          env {
            name = "QBITTORRENT_USERNAME"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.qbittorrent.metadata[0].name
                key  = "qbit_username"
              }
            }
          }

          env {
            name = "QBITTORRENT_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.qbittorrent.metadata[0].name
                key  = "qbit_password"
              }
            }
          }

          env {
            name  = "EXPORTER_PORT"
            value = tostring(local.qbittorrent_exporter_port)
          }

          env {
            name  = "LOG_LEVEL"
            value = "INFO"
          }

          env {
            name  = "ENABLE_HIGH_CARDINALITY"
            value = "false"
          }

          env {
            name  = "ENABLE_INCREASED_CARDINALITY"
            value = "false"
          }

          env {
            name  = "ENABLE_TRACKER"
            value = "true"
          }

          env {
            name  = "QBITTORRENT_COOKIE_NAME"
            value = "QBT_SID_${local.qbittorrent_port}"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "200m"
              memory = "128Mi"
            }
          }
        }

        volume {
          name = "qbittorrent-config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.qbittorrent_config.metadata[0].name
          }
        }

        volume {
          name = "gluetun-config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.gluetun_config.metadata[0].name
          }
        }

        volume {
          name = "downloads"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.qbittorrent_media_hdd.metadata[0].name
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
# Services
# =============================================================================

resource "kubernetes_service_v1" "qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = local.qbittorrent_ns
    labels    = local.qbittorrent_labels
  }

  spec {
    selector = local.qbittorrent_labels

    port {
      port        = local.qbittorrent_port
      target_port = local.qbittorrent_port
      name        = "http"
    }
  }
}

# Separate Service so the otel-collector scrape job can keep on a named "metrics"
# port without exposing the exporter alongside the WebUI on the main Service.
resource "kubernetes_service_v1" "qbittorrent_exporter" {
  metadata {
    name      = "qbittorrent-exporter"
    namespace = local.qbittorrent_ns
    labels    = local.qbittorrent_labels
  }

  spec {
    selector = local.qbittorrent_labels

    port {
      port        = local.qbittorrent_exporter_port
      target_port = local.qbittorrent_exporter_port
      name        = "metrics"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "qbittorrent_route" {
  depends_on = [kubernetes_manifest.main_gateway, kubernetes_service_v1.qbittorrent]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "qbittorrent"
      namespace = local.qbittorrent_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.qbittorrent_host]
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
          name = kubernetes_service_v1.qbittorrent.metadata[0].name
          port = local.qbittorrent_port
        }]
      }]
    }
  }
}
