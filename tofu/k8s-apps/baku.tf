# =============================================================================
# baku — hardened GPU-enabled headless Blender / Blood MCP server
# =============================================================================
# Runs `so/baku-mcp` (`ba mcp` behind `supergateway@4.2.1`) on
# talos-neo with NVIDIA compute+graphics+utility capabilities (OptiX, EGL, GLX,
# Vulkan ICD, CUDA). Exposes compact tools: ba_run, ba_call, ba_guide, ba_status.
# Defense-in-depth:
#   - Non-root 10001:10001, readOnlyRootFilesystem, capabilities drop ALL,
#     RuntimeDefault seccomp, automountServiceAccountToken = false, zero Secrets.
#   - Pod-scoped CiliumNetworkPolicy: ingress ONLY from Meridian on 8022;
#     egress ONLY to kube-dns (no LAN, internet, cluster pods, or kube-apiserver).
#   - Persistent CephRBD RWO PVC (`baku-state`, 20Gi) for runtime sockets,
#     sessions, workspace, Blood cache, and OptiX/CUDA/GL shader caches so
#     talos-neo's root/imagefs (>70% used) is not pressured.

locals {
  # Built by so/baku-mcp CI (linux/amd64): Baku + Blood + supergateway@4.2.1.
  # Tracks mutable :latest so aether-k8s-roller rolls mcp/baku automatically
  # on every push to so/baku-mcp main (Renovate + scripts/bump-baku.sh).
  mcp_baku_image      = "registry.gitlab.home.shdr.ch/so/baku-mcp:latest"
  mcp_baku_files_port = 8023
}

resource "kubernetes_persistent_volume_claim_v1" "mcp_baku_state" {
  metadata {
    name      = "baku-state"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = {
        storage = "20Gi"
      }
    }
  }
}

resource "kubernetes_manifest" "mcp_baku_cilium_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "baku"
      namespace = local.mcp_namespace
      labels    = { app = "baku" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "baku" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"      = "meridian"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mcp_port["baku"]), protocol = "TCP" }]
          }]
        },
        {
          # Internal streaming HTTP files server (PUT/GET /files/{path}) for
          # Daimyo `fileRules` (§9.6): admitted strictly from daimyo-molecule.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "molecule"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mcp_baku_files_port), protocol = "TCP" }]
          }]
        },
      ]
      # Air-gapped authoring/render pod: /opt/baku, /opt/blood, and Cycles
      # kernels are baked into the image, so only DNS is permitted outbound.
      egress = [{
        toEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = "kube-system"
            "k8s-app"                     = "kube-dns"
          }
        }]
        toPorts = [{
          ports = [
            { port = "53", protocol = "UDP" },
            { port = "53", protocol = "TCP" },
          ]
        }]
      }]
    }
  }
}

# Serializes GPU work on talos-neo's shared RTX PRO 6000 Blackwell card
# (`gpu_slots = 1`, `max_gpu_sessions = 1`, `gpu_min_free_mib = 2048`) so
# concurrent sessions queue for one warm OptiX context instead of OOMing OIDN.
resource "kubernetes_config_map_v1" "mcp_baku_config" {
  metadata {
    name      = "baku-config"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
  }

  data = {
    "config.json" = jsonencode({
      gpu_slots        = 1
      max_gpu_sessions = 1
      gpu_min_free_mib = 2048
    })
  }
}

resource "kubernetes_deployment_v1" "mcp_baku" {
  depends_on = [
    kubernetes_config_map_v1.mcp_baku_config,
    kubernetes_manifest.mcp_baku_cilium_network,
    kubernetes_persistent_volume_claim_v1.mcp_baku_state,
    kubernetes_secret_v1.mcp_gitlab_registry,
  ]

  metadata {
    name      = "baku"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    # RWO CephRBD PVC requires Recreate so the old pod detaches before the new one mounts.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = { app = "baku" }
    }

    template {
      metadata {
        labels = { app = "baku" }
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(kubernetes_config_map_v1.mcp_baku_config.data["config.json"])
        }
      }

      spec {
        # Reap orphaned Blender/render child processes cleanly.
        share_process_namespace         = true
        automount_service_account_token = false
        enable_service_links            = false
        runtime_class_name              = "nvidia"
        node_selector                   = local.gpu_neo_node_selector

        image_pull_secrets {
          name = kubernetes_secret_v1.mcp_gitlab_registry.metadata[0].name
        }

        security_context {
          run_as_non_root        = true
          run_as_user            = 10001
          run_as_group           = 10001
          fs_group               = 10001
          fs_group_change_policy = "OnRootMismatch"
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "baku"
          image             = local.mcp_baku_image
          image_pull_policy = "Always"

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 10001
            run_as_group               = 10001
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["baku"]
            name           = "baku-mcp"
          }

          port {
            container_port = local.mcp_baku_files_port
            name           = "baku-files"
          }

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,graphics,utility"
          }

          env {
            name  = "BAKU_PORT"
            value = tostring(local.mcp_port["baku"])
          }

          env {
            name  = "BAKU_FILES_PORT"
            value = tostring(local.mcp_baku_files_port)
          }

          env {
            name  = "BAKU_SESSION_TIMEOUT_MS"
            value = "1800000"
          }

          env {
            name  = "HOME"
            value = "/var/lib/baku/home"
          }

          env {
            name  = "XDG_CONFIG_HOME"
            value = "/var/lib/baku/config"
          }

          env {
            name  = "XDG_CACHE_HOME"
            value = "/var/lib/baku/cache"
          }

          env {
            name  = "BAKU_RUNTIME_DIR"
            value = "/var/lib/baku/run"
          }

          env {
            name  = "BAKU_STATE_DIR"
            value = "/var/lib/baku/state"
          }

          env {
            name  = "BAKU_CACHE_DIR"
            value = "/var/lib/baku/cache/baku"
          }

          env {
            name  = "BLOOD_CACHE_DIR"
            value = "/var/lib/baku/blood-cache"
          }

          env {
            name  = "TMPDIR"
            value = "/var/lib/baku/tmp"
          }

          env {
            name  = "BAKU_CONFIG"
            value = "/etc/baku/config.json"
          }

          env {
            name  = "BAKU_GPU_SLOTS"
            value = "1"
          }

          env {
            name  = "BAKU_GPU_MIN_FREE_MIB"
            value = "2048"
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/baku"
            read_only  = true
          }

          volume_mount {
            name       = "state"
            mount_path = "/var/lib/baku"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["baku"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["baku"]
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }

          # Modest RAM request to avoid crowding talos-neo (~79% requested);
          # no CPU limit (matches comfyui.tf / nvidia.tf pattern).
          resources {
            requests = {
              cpu              = "250m"
              memory           = "1Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              memory           = "10Gi"
              "nvidia.com/gpu" = "1"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.mcp_baku_config.metadata[0].name
          }
        }

        volume {
          name = "state"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.mcp_baku_state.metadata[0].name
          }
        }

        # Tiny RAM-backed /tmp for anything ignoring TMPDIR; keeps writes off
        # talos-neo's imagefs (>70% used).
        volume {
          name = "tmp"
          empty_dir {
            medium     = "Memory"
            size_limit = "64Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# Internal streaming HTTP files endpoint (PUT/GET /files/{path}) for Daimyo
# `fileRules` (§9.6). Kept as a dedicated Service so mcp/baku's MCP listener
# (:8022) and internal files listener (:8023) remain cleanly separated.
resource "kubernetes_service_v1" "mcp_baku_files" {
  metadata {
    name      = "baku-files"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
  }

  spec {
    selector = { app = "baku" }

    port {
      name        = "baku-files"
      port        = local.mcp_baku_files_port
      target_port = local.mcp_baku_files_port
      protocol    = "TCP"
    }
  }
}
