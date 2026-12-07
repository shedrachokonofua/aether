# =============================================================================
# Jellyfin — Media Server
# =============================================================================
# Migrated from media_stack podman quadlet to Kubernetes.
# GPU transcoding on whichever node has a free nvidia.com/gpu slice (talos-neo or talos-smith).
# Includes rclone sidecar for nzbdav WebDAV mount.

locals {
  jellyfin_image = "docker.io/jellyfin/jellyfin:12.1@sha256:78d3ea1207d1322471fcac39a614f004f2ccf7e878f95ab2977d752f07e4dd7e" # digest of the running pod (status imageID), pinned 2026-12-04; move tag and digest together
  # Gateway API matches the Host header from Caddy (header_up Host …); public URL is tv.shdr.ch.
  jellyfin_host           = "jellyfin.home.shdr.ch"
  jellyfin_public_url     = "https://tv.shdr.ch"
  jellyfin_port           = 8096
  media_ns                = module.namespace["media"].name
  jellyfin_ns             = module.namespace["jellyfin"].name
  jellyfin_labels         = { app = "jellyfin" }
  jellyfin_exporter_image = "docker.io/rebelcore/jellyfin-exporter:v1.5.2"
  jellyfin_exporter_port  = 9594

  rclone_image = "rclone/rclone:latest"
}

# =============================================================================
# Namespace
# =============================================================================


# =============================================================================
# PVCs
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_config" {
  depends_on = [module.namespace["jellyfin"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "jellyfin-config"
    namespace = local.jellyfin_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      # 20Gi (was 10): 2026-08-04 — /config hit 2.2GiB free, brushing
      # Jellyfin's 2GiB startup minimum; slow SQLite on the nearly-full
      # volume degraded /health for days.
      requests = { storage = "20Gi" }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_cache" {
  depends_on = [module.namespace["jellyfin"], kubernetes_storage_class_v1.ceph_rbd]

  metadata {
    name      = "jellyfin-cache"
    namespace = local.jellyfin_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name

    resources {
      # 60Gi (was 20): 2026-08-04 — /cache filled to 92KiB free; Jellyfin's
      # startup storage check (2GiB min) hard-refused to boot -> crash-loop,
      # tv.shdr.ch 503s. Transcode + image cache need real headroom.
      requests = { storage = "60Gi" }
    }
  }
}

resource "kubernetes_persistent_volume_v1" "media_hdd" {
  depends_on = [helm_release.csi_driver_nfs]

  metadata {
    name = "media-hdd"
  }

  spec {
    capacity = { storage = "1Ti" }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "media-hdd"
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

resource "kubernetes_persistent_volume_claim_v1" "media_hdd" {
  depends_on = [module.namespace["media"], kubernetes_persistent_volume_v1.media_hdd]

  metadata {
    name      = "media-hdd"
    namespace = local.media_ns
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name
    volume_name        = kubernetes_persistent_volume_v1.media_hdd.metadata[0].name

    resources {
      requests = { storage = "1Ti" }
    }
  }
}

resource "kubernetes_persistent_volume_v1" "jellyfin_media_hdd" {
  depends_on = [helm_release.csi_driver_nfs]

  metadata {
    name = "jellyfin-media-hdd"
  }

  spec {
    capacity = { storage = "1Ti" }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "jellyfin-media-hdd"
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

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_media_hdd" {
  depends_on = [module.namespace["jellyfin"], kubernetes_persistent_volume_v1.jellyfin_media_hdd]

  metadata {
    name      = "media-hdd"
    namespace = local.jellyfin_ns
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class_v1.nfs_hdd.metadata[0].name
    volume_name        = kubernetes_persistent_volume_v1.jellyfin_media_hdd.metadata[0].name

    resources {
      requests = { storage = "1Ti" }
    }
  }
}

# =============================================================================
# Exporter Secret
# =============================================================================

resource "kubernetes_secret_v1" "jellyfin_exporter" {
  depends_on = [module.namespace["jellyfin"]]

  metadata {
    name      = "jellyfin-exporter"
    namespace = local.jellyfin_ns
    labels    = local.jellyfin_labels
  }

  data = {
    token = var.secrets["jellyfin.exporter_api_key"]
  }
}

# =============================================================================
# =============================================================================
# Logging ConfigMap — overrides PVC /config/config/logging.json
# Quiets IPTV/chapter spam that was destroying stdout retention; keeps
# BaseItem WRN ("Unable to find linked item") at Warning so the strm-link-rot
# alert rule still fires. Uses subPath overlay so the rest of /config stays PVC-owned.
# =============================================================================

locals {
  jellyfin_logging_config = jsonencode({
    Serilog = {
      MinimumLevel = {
        Default = "Information"
        Override = {
          Microsoft                              = "Warning"
          System                                 = "Warning"
          "Jellyfin.LiveTv"                      = "Warning"
          "Emby.Server.Implementations.Chapters" = "Warning"
        }
      }
      WriteTo = [
        {
          Name = "Console"
          Args = {
            outputTemplate = "[{Timestamp:HH:mm:ss}] [{Level:u3}] [{ThreadId}] {SourceContext}: {Message:lj}{NewLine}{Exception}"
          }
        },
        {
          Name = "Async"
          Args = {
            configure = [
              {
                Name = "File"
                Args = {
                  path                   = "%JELLYFIN_LOG_DIR%//log_.log"
                  rollingInterval        = "Day"
                  retainedFileCountLimit = 7
                  rollOnFileSizeLimit    = true
                  fileSizeLimitBytes     = 100000000
                  outputTemplate         = "[{Timestamp:yyyy-MM-dd HH:mm:ss.fff zzz}] [{Level:u3}] [{ThreadId}] {SourceContext}: {Message}{NewLine}{Exception}"
                }
              }
            ]
          }
        }
      ]
      Enrich = ["FromLogContext", "WithThreadId"]
    }
  })

  jellyfin_logging_sha = sha256(local.jellyfin_logging_config)

  # Reconciled into the config PVC on every start; Jellyfin's UI would otherwise
  # own these files.
  #  - EnableSubtitleExtraction=false: extracting embedded subtitles makes ffmpeg
  #    read the whole source. For Gelato's remote debrid streams that is a full
  #    download per track, which saturated the pod's ~1Gbps link while the
  #    client got 1-9Mbps (2026-09-26 buffering).
  #  - Only the newest Gelato_* plugin dir is kept: auto-update left a superseded
  #    copy (0.26.19.2 beside 0.26.20.0), both marked Active.
  jellyfin_reconcile_script = <<-SH
    set -eu
    enc=/config/config/encoding.xml
    if [ -f "$enc" ]; then
      if grep -q '<EnableSubtitleExtraction>' "$enc"; then
        sed -i 's#<EnableSubtitleExtraction>[^<]*</EnableSubtitleExtraction>#<EnableSubtitleExtraction>false</EnableSubtitleExtraction>#' "$enc"
      else
        sed -i 's#</EncodingOptions>#  <EnableSubtitleExtraction>false</EnableSubtitleExtraction>\n</EncodingOptions>#' "$enc"
      fi
      echo "encoding.xml: $(grep -o '<EnableSubtitleExtraction>[^<]*' "$enc")"
    fi
    newest=$(ls -d /config/plugins/Gelato_* 2>/dev/null | sort -V | tail -n 1 || true)
    for d in /config/plugins/Gelato_*; do
      [ -d "$d" ] && [ "$d" != "$newest" ] || continue
      echo "removing superseded plugin $d"
      rm -rf -- "$d"
    done
  SH
}

resource "kubernetes_config_map_v1" "jellyfin_logging" {
  depends_on = [module.namespace["jellyfin"]]

  metadata {
    name      = "jellyfin-logging"
    namespace = local.jellyfin_ns
    labels    = local.jellyfin_labels
  }

  data = {
    "logging.json" = local.jellyfin_logging_config
  }
}


# Deployment
# =============================================================================

resource "kubernetes_deployment_v1" "jellyfin" {
  depends_on = [
    helm_release.nvidia_device_plugin,
    kubernetes_persistent_volume_claim_v1.jellyfin_config,
    kubernetes_persistent_volume_claim_v1.jellyfin_cache,
    kubernetes_persistent_volume_claim_v1.jellyfin_media_hdd,
    kubernetes_secret_v1.jellyfin_exporter,
  ]

  metadata {
    name      = "jellyfin"
    namespace = local.jellyfin_ns
    labels    = local.jellyfin_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.jellyfin_labels
    }

    template {
      metadata {
        labels = local.jellyfin_labels
        annotations = {
          "checksum/logging-config"       = local.jellyfin_logging_sha
          "checksum/reconcile"            = sha256(local.jellyfin_reconcile_script)
          "aether.shdr.ch/gelato-refresh" = "2026-11-07"
          # The exporter sidecar reads its API key from the environment at
          # start, so the pod has to restart when the key changes.
          "aether.shdr.ch/exporter-token-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.jellyfin_exporter.data)))
        }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        runtime_class_name = "nvidia"

        node_selector = local.gpu_node_selector

        init_container {
          name    = "reconcile-config"
          image   = local.jellyfin_image
          command = ["sh", "-c", local.jellyfin_reconcile_script]

          volume_mount {
            name       = "config"
            mount_path = "/config"
          }

          resources {
            requests = { cpu = "10m", memory = "16Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        # Jellyfin container
        container {
          name  = "jellyfin"
          image = local.jellyfin_image

          port {
            container_port = local.jellyfin_port
            name           = "http"
          }

          env {
            name  = "JELLYFIN_PublishedServerUrl"
            value = local.jellyfin_public_url
          }

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,video,utility"
          }

          volume_mount {
            name       = "config"
            mount_path = "/config"
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }

          volume_mount {
            name       = "media-hdd"
            mount_path = "/media/hdd"
          }
          volume_mount {
            name       = "logging-config"
            mount_path = "/config/config/logging.json"
            sub_path   = "logging.json"
          }


          resources {
            requests = {
              cpu              = "1"
              memory           = "2Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              # Memory limit is load-bearing beyond hygiene: Talos's OOM
              # controller ranks pod cgroups by
              #   memory_max.hasValue() ? 0.0 : qos_weight * memory_current
              # A pod-level memory.max (requires EVERY container limited)
              # makes this pod immune to node PSI sweeps — which killed
              # jellyfin 11x on 2026-08-04, mid-stream, while the node had
              # 30GB+ available.
              memory           = "8Gi"
              "nvidia.com/gpu" = "1"
            }
          }

          # Probe contract (2026-08-04 incident): /health legitimately exceeds
          # 1s under transcode load, and boot ("Jellyfin Server is loading",
          # HTTP 503) can outlast 3min with the plugin set. The old
          # timeout_seconds=1 liveness killed busy-but-healthy servers, then
          # killed them again mid-boot -> crash-loop -> tv.shdr.ch 503s.
          # startup_probe owns boot (up to 5min); liveness fires only on a
          # truly hung process; readiness pulls a slow pod from rotation
          # without killing it.
          startup_probe {
            http_get {
              path = "/health"
              port = local.jellyfin_port
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 30
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = local.jellyfin_port
            }
            period_seconds    = 30
            timeout_seconds   = 10
            failure_threshold = 6
          }

          readiness_probe {
            http_get {
              path = "/health"
              port = local.jellyfin_port
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
        }

        # ---------------------------------------------------------------------
        # Prometheus exporter sidecar — scraped by otel-collector
        # ---------------------------------------------------------------------
        container {
          name  = "exporter"
          image = local.jellyfin_exporter_image

          port {
            container_port = local.jellyfin_exporter_port
            name           = "metrics"
          }

          args = [
            "--jellyfin.address=http://localhost:${local.jellyfin_port}",
            "--collector.transcoding",
            "--collector.tasks",
          ]

          env {
            name = "JELLYFIN_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.jellyfin_exporter.metadata[0].name
                key  = "token"
              }
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "32Mi"
            }
            limits = {
              cpu    = "200m"
              memory = "96Mi"
            }
          }
        }


        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_config.metadata[0].name
          }
        }

        volume {
          name = "cache"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_cache.metadata[0].name
          }
        }

        volume {
          name = "media-hdd"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_media_hdd.metadata[0].name
          }
        }
        volume {
          name = "logging-config"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_logging.metadata[0].name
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

resource "kubernetes_service_v1" "jellyfin" {
  metadata {
    name      = "jellyfin"
    namespace = local.jellyfin_ns
    labels    = local.jellyfin_labels
  }

  spec {
    selector = local.jellyfin_labels

    port {
      port        = local.jellyfin_port
      target_port = local.jellyfin_port
      name        = "http"
    }
  }
}

# Separate Service so the otel-collector scrape job can keep on a named "metrics"
# port without exposing the exporter alongside the WebUI on the main Service.
resource "kubernetes_service_v1" "jellyfin_exporter" {
  metadata {
    name      = "jellyfin-exporter"
    namespace = local.jellyfin_ns
    labels    = local.jellyfin_labels
  }

  spec {
    selector = local.jellyfin_labels

    port {
      port        = local.jellyfin_exporter_port
      target_port = local.jellyfin_exporter_port
      name        = "metrics"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "jellyfin_route" {
  depends_on = [kubernetes_manifest.main_gateway, kubernetes_service_v1.jellyfin]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "jellyfin"
      namespace = local.jellyfin_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.jellyfin_host, "tv.shdr.ch"]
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
          name = kubernetes_service_v1.jellyfin.metadata[0].name
          port = local.jellyfin_port
        }]
      }]
    }
  }
}

# =============================================================================
# CiliumNetworkPolicy — default-deny for the Jellyfin pod
# =============================================================================
# Derived from aether.k8s_flows (Hubble export, 2026-12-05 14:13Z to
# 2026-12-07 14:10Z) plus the peers Jellyfin's own config names but the
# recording could not show: the pod started at 12:26Z, before recording, so
# keep-alive connections opened at startup (the collector scrape) never
# produced a SYN, and the jellyfin-mcp bridge made no call in the window.
#
# Ingress: every client (TVs, phones, browsers, tv.shdr.ch through either
# Caddy) reaches the pod through the Cilium gateway, seen as the `ingress`
# entity. Kubelet probes come from the host, which Cilium always allows.
#
# Egress: media (NFS) and the config/cache volumes (Ceph RBD) are mounted by
# the node, not the pod, so they are outside this policy. Everything Jellyfin
# itself fetches is HTTPS: metadata (TMDB, OMDb, MusicBrainz, AudioDb, studio
# images), plugin repositories (repo.jellyfin.org and its mirrors, GitHub,
# intro-skipper.org), Gelato's IntroDB and RemuxDB, and the debrid CDNs that
# Gelato streams play from, whose host names vary per file. The world rule is
# therefore TCP 443 to anywhere rather than an FQDN list; the DNS rule sends
# lookups through Cilium's DNS proxy so Hubble records the name behind every
# connection, which is the evidence needed to narrow it to toFQDNs later.
# The home gateway rule covers the *.home.shdr.ch hairpins (aiostreams for
# Gelato, tuliprox for Live TV, auth.shdr.ch for the SSO plugin); it is also
# inside `world`, and is listed so it survives that narrowing.
# Not allowed on purpose: the HDHomeRun tuner discovery broadcast
# (255.255.255.255 UDP 65001) Live TV sends; no tuner is reachable from a pod.

resource "kubernetes_manifest" "jellyfin_network" {
  depends_on = [
    helm_release.cilium,
    kubernetes_manifest.cilium_cluster_baseline_network,
    kubernetes_deployment_v1.jellyfin,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "jellyfin"
      namespace = local.jellyfin_ns
    }
    spec = {
      endpointSelector = { matchLabels = local.jellyfin_labels }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        # Web UI, API and streams via the gateway (HTTPRoute above).
        {
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.jellyfin_port), protocol = "TCP" }] }]
        },
        # jellyfin-mcp (mcp.tf), the Meridian `jellyfin` source, calls the
        # Service directly.
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.mcp_namespace
              app                               = "jellyfin"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.jellyfin_port), protocol = "TCP" }] }]
        },
        # Exporter scrape (otel_collector.tf job `jellyfin-exporter`).
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = module.namespace["observability"].name
              "app.kubernetes.io/name"          = "opentelemetry-collector"
              "app.kubernetes.io/instance"      = "otel-cluster"
              "component"                       = "standalone-collector"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.jellyfin_exporter_port), protocol = "TCP" }] }]
        },
      ]
      egress = [
        # kube-dns, through the DNS proxy so flows carry the looked-up name.
        {
          toEndpoints = [{
            matchLabels = {
              "k8s-app"                     = "kube-dns"
              "io.kubernetes.pod.namespace" = "kube-system"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        # Home gateway Caddy: aiostreams, tuliprox, auth.shdr.ch.
        {
          toCIDR  = [local.home_gateway_cidr]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        # Metadata, plugin repositories and debrid stream CDNs.
        {
          toEntities = ["world"]
          toPorts    = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
