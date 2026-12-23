# =============================================================================
# GPU Model Storage — Local PV pinned to talos-neo
# =============================================================================
# A 500Gi static local-PV backed by /var/mnt/gpu-storage on talos-neo (the
# GPU node). Exposed to workloads through a single shared PVC; ComfyUI and
# (future) llama-swap mount sub-paths so model weights and runtime state sit
# on local NVMe instead of Ceph RBD.
#
# Layout under the PV root:
#   /comfyui/root/        ComfyUI state
#   /docling/models/      Docling weights; Docling was removed 2026-11-24, safe to delete
#   /llama-swap/models/   GGUF cache (migration TBD)

locals {
  gpu_local_sc_name       = "talos-neo-local"
  gpu_model_storage_pv    = "gpu-model-storage"
  gpu_model_storage_pvc   = "gpu-model-storage"
  gpu_model_storage_size  = "500Gi"
  gpu_model_storage_path  = "/var/mnt/gpu-storage"
  gpu_model_storage_node  = "talos-neo"
  gpu_model_storage_ns    = module.namespace["ai-serving"].name
  filestat_exporter_image = "docker.io/mdoubez/filestat_exporter:0.4.5"
  filestat_exporter_port  = 9943
  gpu_model_filestat_yaml = yamlencode({
    exporter = {
      listen_address        = ":9943"
      enable_crc32_metric   = false
      enable_nb_line_metric = false
      trees = [{
        tree_name = "gpu-model-storage"
        tree_root = "/gpu-storage/"
        files = [{
          patterns = [
            "comfyui/root/ComfyUI/models/**/*.safetensors",
            "comfyui/root/ComfyUI/models/**/*.ckpt",
            "comfyui/root/ComfyUI/models/**/*.pt",
            "comfyui/root/ComfyUI/models/**/*.pth",
            "comfyui/root/ComfyUI/models/**/*.gguf",
            "comfyui/root/ComfyUI/models/**/*.bin",
            "comfyui/root/ComfyUI/extra_model_paths.yaml",
            "llama-swap/models/**/*.gguf",
            "llama-swap/models/**/*.safetensors",
            "llama-swap/models/**/*.bin",
          ]
        }]
      }]
    }
  })
}

# =============================================================================
# StorageClass — no-provisioner with WaitForFirstConsumer binding
# =============================================================================
# WaitForFirstConsumer ensures binding only happens once a Pod that can
# actually schedule on talos-neo references the PVC. Otherwise the PVC could
# bind to a PV whose nodeAffinity blocks every running Pod.

resource "kubernetes_storage_class_v1" "talos_neo_local" {
  metadata {
    name = local.gpu_local_sc_name
  }

  storage_provisioner = "kubernetes.io/no-provisioner"
  reclaim_policy      = "Retain"
  volume_binding_mode = "WaitForFirstConsumer"
}

# =============================================================================
# PV — talos-neo local disk
# =============================================================================

resource "kubernetes_persistent_volume_v1" "gpu_model_storage" {
  depends_on = [kubernetes_storage_class_v1.talos_neo_local]

  metadata {
    name = local.gpu_model_storage_pv
  }

  spec {
    capacity = { storage = local.gpu_model_storage_size }

    access_modes                     = ["ReadWriteOnce"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.talos_neo_local.metadata[0].name

    persistent_volume_source {
      local {
        path = local.gpu_model_storage_path
      }
    }

    node_affinity {
      required {
        node_selector_term {
          match_expressions {
            key      = "kubernetes.io/hostname"
            operator = "In"
            values   = [local.gpu_model_storage_node]
          }
        }
      }
    }
  }
}

# =============================================================================
# PVC — bound to the static PV
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "gpu_model_storage" {
  depends_on = [
    module.namespace["ai-serving"],
    kubernetes_persistent_volume_v1.gpu_model_storage,
  ]

  metadata {
    name      = local.gpu_model_storage_pvc
    namespace = local.gpu_model_storage_ns
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = kubernetes_storage_class_v1.talos_neo_local.metadata[0].name
    volume_name        = kubernetes_persistent_volume_v1.gpu_model_storage.metadata[0].name

    resources {
      requests = { storage = local.gpu_model_storage_size }
    }
  }
}

# =============================================================================
# Read-only Model Inventory Exporter (filestat_exporter)
# =============================================================================
# Mounts gpu-model-storage read-only on talos-neo and exports stat() metadata
# (presence, size_bytes, mtime — never file contents or CRC32 hashes) for
# model weights and ComfyUI path configs so ClickStack/agents can verify
# model availability without exec access.

resource "kubernetes_config_map_v1" "gpu_model_filestat_config" {
  metadata {
    name      = "gpu-model-filestat-config"
    namespace = local.gpu_model_storage_ns
    labels = {
      "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
    }
  }

  data = {
    "filestat.yaml" = local.gpu_model_filestat_yaml
  }
}

resource "kubernetes_deployment_v1" "gpu_model_filestat_exporter" {
  depends_on = [
    kubernetes_persistent_volume_claim_v1.gpu_model_storage,
    kubernetes_config_map_v1.gpu_model_filestat_config,
  ]

  metadata {
    name      = "gpu-model-filestat-exporter"
    namespace = local.gpu_model_storage_ns
    labels = {
      "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
        }
        annotations = {
          "aether.sh/config-sha256" = sha256(local.gpu_model_filestat_yaml)
        }
      }

      spec {
        node_selector = local.gpu_neo_node_selector

        container {
          name  = "filestat-exporter"
          image = local.filestat_exporter_image
          args  = ["-config.file=/etc/filestat/filestat.yaml"]

          port {
            name           = "metrics"
            container_port = local.filestat_exporter_port
          }

          security_context {
            read_only_root_filesystem  = true
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          liveness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
          }

          readiness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 3
            period_seconds        = 15
            timeout_seconds       = 5
          }

          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { cpu = "100m", memory = "128Mi" }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/filestat"
            read_only  = true
          }

          volume_mount {
            name       = "gpu-storage"
            mount_path = "/gpu-storage"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.gpu_model_filestat_config.metadata[0].name
          }
        }

        volume {
          name = "gpu-storage"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.gpu_model_storage.metadata[0].name
            read_only  = true
          }
        }
      }
    }
  }

  lifecycle {
    # Kyverno sets priorityClassName from the namespace's tier.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "gpu_model_filestat_exporter" {
  metadata {
    name      = "gpu-model-filestat-exporter"
    namespace = local.gpu_model_storage_ns
    labels = {
      "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
    }
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "gpu-model-filestat-exporter"
    }
    port {
      name        = "metrics"
      port        = local.filestat_exporter_port
      target_port = "metrics"
    }
  }
}
