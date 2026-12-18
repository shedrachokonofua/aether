# One-time CPU build on the node holding llama-swap's local model cache.
resource "kubernetes_job_v1" "nano_gguf" {
  metadata {
    name      = "nano-gguf-ebe02149"
    namespace = local.llama_swap_ns
  }
  spec {
    backoff_limit           = 1
    active_deadline_seconds = 14400
    template {
      metadata {
        labels = { app = "nano-gguf" }
      }
      spec {
        automount_service_account_token = false
        priority_class_name             = "aether-app"
        restart_policy                  = "Never"
        node_selector                   = local.gpu_neo_node_selector
        container {
          name    = "convert"
          image   = "nvidia/cuda:13.0.2-devel-ubuntu24.04"
          command = ["bash", "-c", file("${path.module}/nano-build.sh")]
          resources {
            requests = { cpu = "2", memory = "8Gi" }
            limits   = { cpu = "6", memory = "24Gi" }
          }
          volume_mount {
            name       = "models"
            mount_path = "/models"
            sub_path   = local.llama_swap_subpath
          }
        }
        volume {
          name = "models"
          persistent_volume_claim {
            claim_name = local.platform_cfg.gpu_model_storage_pvc_name
          }
        }
      }
    }
  }
  wait_for_completion = false
}
