# =============================================================================
# Topaz collector (so/topaz collector/): finished GitLab CI jobs -> one OTLP log
# record each (service.name=topaz-ci) -> otel.otel_logs, for Topaz's budget
# checks, alerts and agent. A CronJob every 15 minutes, matching the fastest
# Topaz alert evaluation; each run reads only what finished since its
# per-project cursors (kept on a small RBD volume) and exits.
#
# GitLab: user `topaz-collector`, Reporter on `so` and `seven30`, its read_api
# token `topaz-collector` (expires 2027-11-25) in SOPS as
# gitlab.topaz_collector_token. Rotate before expiry and replace the key.
# The image is public (so/topaz is public), so no pull secret.
# =============================================================================

locals {
  topaz_ns = local.namespaces["topaz"]
  # Rolled automatically by aether-k8s-roller on so/topaz/collector:main pushes.
  topaz_collector_image = "${local.gitlab_registry_host}/so/topaz/collector:main"
  topaz_labels          = { app = "topaz-collector" }
}

resource "kubernetes_secret_v1" "topaz_collector" {

  metadata {
    name      = "topaz-collector"
    namespace = local.topaz_ns
    labels    = local.topaz_labels
  }

  data = {
    GITLAB_TOKEN = local.secrets["gitlab.topaz_collector_token"]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "topaz_collector_state" {

  metadata {
    name      = "topaz-collector-state"
    namespace = local.topaz_ns
    labels    = local.topaz_labels
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources {
      requests = { storage = "1Gi" }
    }
  }

  wait_until_bound = false
}

resource "kubernetes_cron_job_v1" "topaz_collector" {
  metadata {
    name      = "topaz-collector"
    namespace = local.topaz_ns
    labels    = local.topaz_labels
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    schedule                      = "*/15 * * * *"
    timezone                      = "UTC"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = local.topaz_labels
      }

      spec {
        backoff_limit = 1
        # GitLab reads are capped at 240 s (TOPAZ_BUDGET_SECONDS); sends follow.
        active_deadline_seconds = 600

        template {
          metadata {
            labels = local.topaz_labels
          }

          spec {
            restart_policy = "Never"
            # The image is built by the amd64 GitLab runner.
            node_selector = { "kubernetes.io/arch" = "amd64" }

            security_context {
              run_as_user     = 1000
              run_as_group    = 1000
              run_as_non_root = true
              fs_group        = 1000
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name              = "collector"
              image             = local.topaz_collector_image
              image_pull_policy = "Always"

              env {
                name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
                value = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
              }
              env {
                name  = "TOPAZ_STATE_DIR"
                value = "/state"
              }
              env_from {
                secret_ref {
                  name = kubernetes_secret_v1.topaz_collector.metadata[0].name
                }
              }

              volume_mount {
                name       = "state"
                mount_path = "/state"
              }
              # bun writes its transpiler cache under HOME=/tmp.
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }

              resources {
                requests = { cpu = "50m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }

              security_context {
                allow_privilege_escalation = false
                # The provider sends false when unset, overriding the pod's true.
                run_as_non_root           = true
                read_only_root_filesystem = true
                capabilities {
                  drop = ["ALL"]
                }
              }
            }

            volume {
              name = "state"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim_v1.topaz_collector_state.metadata[0].name
              }
            }
            volume {
              name = "tmp"
              empty_dir {}
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      metadata[0].annotations["kubernetes.io/change-cause"],
      spec[0].job_template[0].spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
      spec[0].job_template[0].spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}
