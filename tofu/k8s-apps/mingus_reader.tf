# The publisher and HTTP reader form one private application. Its part-of
# label keeps the Python rollback Deployment selector disjoint. Both use
# the established app name and port for the Pop network policies.
locals {
  mingus_reader_image    = "${local.gitlab_registry_host}/so/mingus/reader@sha256:61a3ab43f1bdab476a08b3308f45ac2acea93c52efb276fde29e9e5522b57689"
  mingus_reader_exporter = "${local.gitlab_registry_host}/so/mingus/service@sha256:e6af21c9bd3e81db76aa3c81e81661190e81c39cf5c42b4f108421055d2fd511"
  mingus_reader_labels = merge(local.mingus_labels, {
    "app.kubernetes.io/part-of"   = "mingus-api"
    "app.kubernetes.io/component" = "reader"
  })

  # A matching PostgreSQL publication can restore its independently
  # verified immutable digest without re-exporting after pod replacement.
  mingus_reader_bootstrap = [
    "--baseline", "lib-2d1db9356a63:62011",
    "--bootstrap", "b2ba92c5ca7bd39820c3d21cc0050b2c5ef66796e82b8bc2265a6e37fd1cc5a0",
  ]
}

resource "kubernetes_deployment_v1" "mingus_reader" {
  wait_for_rollout = false
  metadata {
    name      = "mingus-reader"
    namespace = local.mingus_namespace
    labels    = local.mingus_reader_labels
  }

  spec {
    replicas                  = 1
    min_ready_seconds         = 10
    progress_deadline_seconds = 1200
    revision_history_limit    = 3
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "1"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = local.mingus_reader_labels
    }
    template {
      metadata {
        labels = local.mingus_reader_labels
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode([
            kubernetes_secret_v1.mingus_env.data,
            kubernetes_secret_v1.mingus_s3.data,
          ])))
        }
      }
      spec {
        automount_service_account_token  = false
        enable_service_links             = false
        priority_class_name              = "aether-app"
        termination_grace_period_seconds = 75
        # Reserve CPU for the parallel fit and scan when the node is busy.
        # Neither container requests a GPU or loads an audio model.
        # The reader checks the backing device before serving. This node's
        # disk-backed emptyDir is XFS. The old RBD volume is never mounted.
        node_selector = {
          "kubernetes.io/arch"     = "amd64"
          "kubernetes.io/hostname" = "talos-neo"
        }
        image_pull_secrets {
          name = kubernetes_secret_v1.mingus_registry.metadata[0].name
        }
        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          fs_group        = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        # Share the pinned binary and the two exporter files with the
        # existing Mingus Python environment. No package installs at boot.
        init_container {
          name    = "publisher-tools"
          image   = local.mingus_reader_image
          command = ["/bin/cp"]
          args    = ["/usr/local/bin/mingus-reader", "/opt/catalog/pack.py", "/opt/catalog/refresh.py", "/tools/"]
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }
          resources {
            requests = { cpu = "50m", memory = "32Mi" }
            limits   = { cpu = "500m", memory = "128Mi" }
          }
          volume_mount {
            name       = "tools"
            mount_path = "/tools"
          }
        }

        # Only the exporter can read database or object credentials. It
        # uses read-only transactions, verifies a fresh S3 download, and
        # publishes the local pointer after a second check of the PG row.
        container {
          name    = "publisher"
          image   = local.mingus_reader_exporter
          command = ["python", "-Bu", "/tools/refresh.py"]
          args    = concat(["--root", "/tmp/snapshots", "--ack", "/run/catalog", "--poll", "60"], local.mingus_reader_bootstrap)

          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mingus_env.metadata[0].name
                key  = "DATABASE_URL"
              }
            }
          }
          dynamic "env" {
            for_each = toset(["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "S3_VECS_BUCKET"])
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.mingus_s3.metadata[0].name
                  key  = env.value
                }
              }
            }
          }
          dynamic "env" {
            for_each = {
              S3_ENDPOINT          = "http://10.0.2.11:8333"
              OPENBLAS_NUM_THREADS = "1"
              OMP_NUM_THREADS      = "1"
              MKL_NUM_THREADS      = "1"
              GOMAXPROCS           = "2"
              GOMEMLIMIT           = "96MiB"
              MALLOC_ARENA_MAX     = "2"
            }
            content {
              name  = env.key
              value = env.value
            }
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }
          resources {
            requests = { cpu = "100m", memory = "128Mi", ephemeral-storage = "2Gi" }
            limits   = { cpu = "2", memory = "1Gi", ephemeral-storage = "6Gi" }
          }
          volume_mount {
            name       = "tools"
            mount_path = "/tools"
            read_only  = true
          }
          volume_mount {
            name       = "snapshots"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "ack"
            mount_path = "/run/catalog"
            read_only  = true
          }
        }

        container {
          name    = "reader"
          image   = local.mingus_reader_image
          command = ["/bin/sh", "-ec"]
          args = [<<-SH
            until test -s /tmp/snapshots/active.json; do sleep 1; done
            exec /usr/local/bin/mingus-reader serve --root /tmp/snapshots --ack-root /run/catalog --listen 0.0.0.0:${local.mingus_port} --threads 12 --scan-memory-mib 192 --poll 5s
          SH
          ]
          env {
            name  = "GOMAXPROCS"
            value = "4"
          }
          env {
            name  = "GOMEMLIMIT"
            value = "128MiB"
          }
          env {
            name  = "MALLOC_ARENA_MAX"
            value = "2"
          }
          port {
            name           = "http"
            container_port = local.mingus_port
            protocol       = "TCP"
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }
          # Give EndpointSlice consumers time to remove a terminating pod
          # before the HTTP server stops accepting keep-alive requests.
          lifecycle {
            pre_stop {
              exec { command = ["/bin/sleep", "5"] }
            }
          }
          startup_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            failure_threshold = 180
            period_seconds    = 5
            timeout_seconds   = 3
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds    = 5
            timeout_seconds   = 3
            failure_threshold = 3
          }
          liveness_probe {
            tcp_socket { port = "http" }
            period_seconds    = 20
            timeout_seconds   = 5
            failure_threshold = 6
          }
          resources {
            requests = { cpu = "4", memory = "512Mi", ephemeral-storage = "64Mi" }
            limits   = { cpu = "8", memory = "1Gi", ephemeral-storage = "128Mi" }
          }
          volume_mount {
            name       = "snapshots"
            mount_path = "/tmp"
            read_only  = true
          }
          volume_mount {
            name       = "ack"
            mount_path = "/run/catalog"
          }
        }

        volume {
          name = "tools"
          empty_dir { size_limit = "128Mi" }
        }
        volume {
          name = "snapshots"
          empty_dir { size_limit = "5Gi" }
        }
        volume {
          name = "ack"
          empty_dir { size_limit = "4Mi" }
        }
      }
    }
  }
}
