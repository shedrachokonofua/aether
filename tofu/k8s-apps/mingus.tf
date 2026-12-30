# =============================================================================
# Mingus — in-cluster sound matching API, catalog DB, and ingestion queues
# =============================================================================
# Sibling repo /Users/shdrch/projects/mingus (so/mingus).
# Cluster-internal only: no HTTPRoute or Ingress. Pop's wasmCloud hostgroup
# (Monk server functions) is granted narrow CiliumNetworkPolicy access to :8080.
# Do not apply without explicit user approval.

locals {
  mingus_namespace      = local.namespaces["mingus"]
  mingus_image          = "${local.gitlab_registry_host}/so/mingus/service:latest"
  mingus_ingest_image   = "${local.gitlab_registry_host}/so/mingus/ingest:latest"
  mingus_listener_image = "${local.gitlab_registry_host}/so/mingus/listener:latest"
  mingus_port           = 8080
  mingus_cnpg           = "mingus-cnpg"
  mingus_database       = "mingus"
  mingus_database_user  = "mingus"
  mingus_cnpg_image     = "${local.gitlab_registry_host}/so/aether-postgres:19.0@sha256:c807dbf32c9a53f96eb135cafc79c29c716f900a46c7f2faff793c99083ee4d2"
  mingus_model_version  = "v4-fast"
  mingus_s3_endpoint    = "https://s3.seaweed.home.shdr.ch"
  mingus_clips_bucket   = "mingus-clips"
  mingus_vecs_bucket    = "mingus-vecs"
  mingus_labels = {
    "app.kubernetes.io/name"       = "mingus-service"
    "app.kubernetes.io/part-of"    = "mingus"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

resource "random_password" "mingus_database_password" {
  length  = 32
  special = false
}

# Scoped SeaweedFS S3 credentials for permanent preview clip storage
# (registered in db_backups.tf, pushed with `task seaweedfs:s3-identities:deploy`).
resource "random_password" "mingus_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "mingus_s3_secret_key" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "mingus_s3" {
  metadata {
    name      = "mingus-s3"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  type = "Opaque"
  data = {
    S3_ENDPOINT           = local.mingus_s3_endpoint
    S3_BUCKET             = local.mingus_clips_bucket
    S3_VECS_BUCKET        = local.mingus_vecs_bucket
    AWS_ACCESS_KEY_ID     = random_password.mingus_s3_access_key.result
    AWS_SECRET_ACCESS_KEY = random_password.mingus_s3_secret_key.result
  }
}

resource "terraform_data" "mingus_clips_bucket" {
  triggers_replace = [local.mingus_clips_bucket]

  provisioner "local-exec" {
    command = <<-EOT
      aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
        aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = local.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = "us-east-1"
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.mingus_s3_endpoint
      S3_BUCKET                 = local.mingus_clips_bucket
    }
  }
}

resource "terraform_data" "mingus_vecs_bucket" {
  triggers_replace = [local.mingus_vecs_bucket]

  provisioner "local-exec" {
    command = <<-EOT
      aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
        aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = local.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = "us-east-1"
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.mingus_s3_endpoint
      S3_BUCKET                 = local.mingus_vecs_bucket
    }
  }
}

resource "kubernetes_secret_v1" "mingus_cnpg_app" {
  metadata {
    name      = "mingus-cnpg-app"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.mingus_database_user
    password = random_password.mingus_database_password.result
  }
}

resource "kubernetes_secret_v1" "mingus_env" {
  metadata {
    name      = "mingus-env"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  type = "Opaque"
  data = {
    DATABASE_URL         = "postgresql://${local.mingus_database_user}:${random_password.mingus_database_password.result}@${local.mingus_cnpg}-rw.${local.mingus_namespace}.svc.cluster.local:5432/${local.mingus_database}"
    MINGUS_MODEL_VERSION = local.mingus_model_version
    MINGUS_MMAP_DIR      = "/var/lib/mingus/mmap"
    PORT                 = tostring(local.mingus_port)
  }
}

resource "kubernetes_secret_v1" "mingus_registry" {
  metadata {
    name      = "mingus-gitlab-registry"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  type = "kubernetes.io/dockerconfigjson"
  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.gitlab_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# --- Postgres (CNPG) ---------------------------------------------------------
# Holds immutable song/artist/album catalog, quantized 256-dim vectors, and the
# durable SKIP LOCKED ingestion queues (pipeline_albums, pipeline_recordings).
# Backed up daily via cnpg_backups.tf.

resource "kubectl_manifest" "mingus_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["mingus"],
    kubernetes_secret_v1.mingus_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.mingus_cnpg
      namespace = local.mingus_namespace
      labels    = local.mingus_labels
      annotations = {
        # An ObjectStore change does not restart pods. Restart the single
        # instance once so the backup helper gets its memory limit.
        "kubectl.kubernetes.io/restartedAt" = "2026-12-29T17:22:34Z"
      }
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      priorityClassName    = "aether-app"
      imageName            = local.mingus_cnpg_image
      imagePullSecrets     = [{ name = kubernetes_secret_v1.mingus_registry.metadata[0].name }]
      affinity = {
        nodeSelector = { "kubernetes.io/arch" = "amd64" }
        nodeAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = {
            nodeSelectorTerms = [{
              matchExpressions = [{
                key      = "kubernetes.io/hostname"
                operator = "NotIn"
                values   = ["talos-neo"]
              }]
            }]
          }
        }
      }
      resources = {
        requests = { cpu = "250m", memory = "2560Mi" }
        limits   = { cpu = "4", memory = "5Gi" }
      }
      storage = {
        size         = "20Gi"
        storageClass = local.cnpg_storage_class
      }
      postgresql = {
        shared_preload_libraries = ["pg_stat_statements"]
        parameters = {
          shared_buffers             = "2GB"
          work_mem                   = "16MB"
          effective_cache_size       = "4GB"
          random_page_cost           = "1.1"
          track_io_timing            = "on"
          log_temp_files             = "0"
          compute_query_id           = "on"
          "pg_stat_statements.track" = "top"
        }
      }
      plugins = local.cnpg_plugin_specs["mingus"]
      bootstrap = {
        initdb = {
          database = local.mingus_database
          owner    = local.mingus_database_user
          secret   = { name = kubernetes_secret_v1.mingus_cnpg_app.metadata[0].name }
        }
      }
      # Optional later opt-in to shared PG19 profile (pg_otel, pgsentinel, pg_cron,
      # pg_ttl_index, pg_durable, pg_jetstream, pg_parquet, pg_trgm, vector, pgmq).
      # Add "mingus" to aether_postgres_defaults.tf once the initial DB is live.
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# --- Mmap snapshot volume (read-only by API; avoids in-memory search/map/vector copy) ---

resource "kubernetes_persistent_volume_claim_v1" "mingus_mmap" {
  metadata {
    name      = "mingus-mmap"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.cnpg_storage_class

    resources {
      requests = { storage = "10Gi" }
    }
  }
}

# --- API Service (CPU-only, cluster-internal) --------------------------------

resource "kubernetes_deployment_v1" "mingus_service" {
  depends_on = [
    kubernetes_secret_v1.mingus_env,
    kubernetes_secret_v1.mingus_s3,
    kubernetes_secret_v1.mingus_registry,
    kubernetes_persistent_volume_claim_v1.mingus_mmap,
    kubectl_manifest.mingus_cnpg_cluster,
  ]

  wait_for_rollout = false

  metadata {
    name      = "mingus-service"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    # Zero-downtime rollouts: mmap files are read-only while serving, so the surge
    # pod co-locates on the same node (sharing the RWO volume), passes /healthz,
    # and only then replaces the old pod.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "1"
        max_unavailable = "0"
      }
    }

    selector {
      match_labels = local.mingus_labels
    }

    template {
      metadata {
        labels = local.mingus_labels
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mingus_env.data)))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "kubernetes.io/arch"
                  operator = "In"
                  values   = ["amd64"]
                }
              }
            }
          }
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              topology_key = "kubernetes.io/hostname"
              label_selector {
                match_labels = local.mingus_labels
              }
            }
          }
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.mingus_registry.metadata[0].name
        }

        container {
          name              = "mingus-service"
          image             = local.mingus_image
          image_pull_policy = "Always"

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_env.metadata[0].name
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_s3.metadata[0].name
            }
          }

          # Bypass Caddy/gateway 10.0.2.2 for internal S3 bundle sync.
          env {
            name  = "S3_ENDPOINT"
            value = "http://10.0.2.11:8333"
          }
          env {
            name  = "MINGUS_MMAP_CACHE_DIR"
            value = "/tmp/mingus-mmap"
          }
          env {
            name  = "MINGUS_RELOAD_POLL_SECONDS"
            value = "60"
          }
          env {
            name  = "OPENBLAS_NUM_THREADS"
            value = "2"
          }
          env {
            name  = "OMP_NUM_THREADS"
            value = "2"
          }
          env {
            name  = "MKL_NUM_THREADS"
            value = "2"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          port {
            name           = "http"
            container_port = local.mingus_port
          }

          # At start, the service reads the active library ID from Postgres and
          # downloads that bundle from object storage into /tmp/mingus-mmap.
          # The mingus-mmap claim is only a fallback: the service opens it when
          # it already holds the active library, when no library is active, or
          # when the download fails. An empty or replacement claim needs no copy
          # pod if Postgres has an active library and object storage holds its
          # bundle (mingus-promoter publishes both).
          #
          # startup_probe gives cold bundle download a 900s budget (90 x 10s),
          # based on a 72s cold start at 313893 songs as the catalog grows. It
          # holds readiness and liveness until /healthz responds; a process exit
          # still restarts immediately.
          startup_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 90
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
          }

          liveness_probe {
            tcp_socket {
              port = "http"
            }
            initial_delay_seconds = 30
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 6
          }

          resources {
            requests = { cpu = "500m", memory = "1Gi" }
            limits   = { cpu = "4", memory = "6Gi" }
          }

          volume_mount {
            name       = "mmap"
            mount_path = "/var/lib/mingus/mmap"
            read_only  = true
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
        }

        volume {
          name = "mmap"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.mingus_mmap.metadata[0].name
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "4Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
      metadata[0].annotations["kubernetes.io/change-cause"],
    ]
  }
}

resource "kubernetes_service_v1" "mingus_service" {
  metadata {
    name      = "mingus-service"
    namespace = local.mingus_namespace
    labels    = local.mingus_labels
  }

  spec {
    selector = local.mingus_labels

    port {
      name        = "http"
      port        = local.mingus_port
      target_port = "http"
    }
  }
}

# --- Network policy: Pop wasmCloud hostgroup <-> mingus-service:8080 only ---

resource "kubernetes_manifest" "mingus_service_ingress" {
  depends_on = [kubernetes_service_v1.mingus_service]
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "mingus-service-ingress", namespace = local.mingus_namespace }
    spec = {
      endpointSelector = { matchLabels = { "k8s:app.kubernetes.io/name" = "mingus-service" } }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = local.pop_namespace
            "k8s:wasmcloud.com/name"          = "hostgroup"
            "k8s:wasmcloud.com/hostgroup"     = "pop"
          }
        }]
        toPorts = [{ ports = [{ port = tostring(local.mingus_port), protocol = "TCP" }] }]
      }]
    }
  }
}

resource "kubernetes_manifest" "pop_mingus_egress" {
  depends_on = [helm_release.pop, kubernetes_service_v1.mingus_service]
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-mingus-egress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = {
        matchLabels = {
          "k8s:wasmcloud.com/name"      = "hostgroup"
          "k8s:wasmcloud.com/hostgroup" = "pop"
        }
      }
      egress = [{
        toEndpoints = [{
          matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = local.mingus_namespace
            "k8s:app.kubernetes.io/name"      = "mingus-service"
          }
        }]
        toPorts = [{ ports = [{ port = tostring(local.mingus_port), protocol = "TCP" }] }]
      }]
    }
  }
}

# --- Automatic shard-to-catalog promoter & S3 index publisher ----------------
# Promotes pipeline_recordings state='heard' -> 'live' in shard batches,
# places new songs on the frozen 2D map via k-NN, and auto-publishes versioned
# mmap bundles to SeaweedFS every 25,000 songs or after 30 min idle.

resource "kubernetes_deployment_v1" "mingus_promoter" {
  depends_on = [
    kubernetes_secret_v1.mingus_env,
    kubernetes_secret_v1.mingus_s3,
    kubernetes_secret_v1.mingus_registry,
    kubectl_manifest.mingus_cnpg_cluster,
  ]

  wait_for_rollout = false

  metadata {
    name      = "mingus-promoter"
    namespace = local.mingus_namespace
    labels = {
      "app.kubernetes.io/name"       = "mingus-promoter"
      "app.kubernetes.io/part-of"    = "mingus"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "mingus-promoter"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"       = "mingus-promoter"
          "app.kubernetes.io/part-of"    = "mingus"
          "app.kubernetes.io/managed-by" = "opentofu"
        }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(merge(
            kubernetes_secret_v1.mingus_env.data,
            kubernetes_secret_v1.mingus_s3.data,
          ))))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "kubernetes.io/arch"
                  operator = "In"
                  values   = ["amd64"]
                }
              }
            }
          }
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.mingus_registry.metadata[0].name
        }

        container {
          name              = "mingus-promoter"
          image             = local.mingus_image
          image_pull_policy = "Always"
          command = [
            "python", "-m", "mingus.pipeline.cli", "promote",
            "--model-version", local.mingus_model_version,
            "--s3-endpoint", "http://10.0.2.11:8333",
            "--mmap-dir", "/tmp/mingus-mmap-build",
            "--batch-shards", "24",
            "--publish-every", "25000",
            "--publish-idle-seconds", "1800",
            "--poll-seconds", "10",
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_env.metadata[0].name
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_s3.metadata[0].name
            }
          }

          env {
            name  = "S3_ENDPOINT"
            value = "http://10.0.2.11:8333"
          }
          env {
            name  = "OPENBLAS_NUM_THREADS"
            value = "2"
          }
          env {
            name  = "OMP_NUM_THREADS"
            value = "2"
          }
          env {
            name  = "MKL_NUM_THREADS"
            value = "2"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          resources {
            requests = { cpu = "250m", memory = "512Mi" }
            limits   = { cpu = "2", memory = "6Gi" }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "4Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
      metadata[0].annotations["kubernetes.io/change-cause"],
    ]
  }
}


# --- Proxied Deezer preview fetcher pool (100% SOCKS proxy, direct S3) -------
# Eight independent workers, each with its own GatewayBrake, writing previews
# permanently to SeaweedFS (http://10.0.2.11:8333) while respecting the 5,000-clip
# waiting cap. Both api.deezer.com metadata and preview MP3s stay on the proxy.

resource "kubernetes_deployment_v1" "mingus_fetcher" {
  depends_on = [
    kubernetes_secret_v1.mingus_env,
    kubernetes_secret_v1.mingus_s3,
    kubernetes_secret_v1.mingus_registry,
    kubectl_manifest.mingus_cnpg_cluster,
  ]

  wait_for_rollout = false

  metadata {
    name      = "mingus-fetcher"
    namespace = local.mingus_namespace
    labels = {
      "app.kubernetes.io/name"       = "mingus-fetcher"
      "app.kubernetes.io/part-of"    = "mingus"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 8

    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "2"
        max_unavailable = "2"
      }
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "mingus-fetcher"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"       = "mingus-fetcher"
          "app.kubernetes.io/part-of"    = "mingus"
          "app.kubernetes.io/managed-by" = "opentofu"
        }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(merge(
            kubernetes_secret_v1.mingus_env.data,
            kubernetes_secret_v1.mingus_s3.data,
          ))))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "kubernetes.io/arch"
                  operator = "In"
                  values   = ["amd64"]
                }
              }
            }
          }
          pod_anti_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 50
              pod_affinity_term {
                topology_key = "kubernetes.io/hostname"
                label_selector {
                  match_labels = {
                    "app.kubernetes.io/name" = "mingus-fetcher"
                  }
                }
              }
            }
          }
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.mingus_registry.metadata[0].name
        }

        container {
          name              = "mingus-fetcher"
          image             = local.mingus_ingest_image
          image_pull_policy = "Always"
          command = [
            "python", "-m", "mingus.pipeline.cli", "fetch",
            "--model-version", local.mingus_model_version,
            "--clip-dir", "/tmp/mingus-clips",
            "--s3-endpoint", "http://10.0.2.11:8333",
            "--proxy", "socks5://proxy.home.shdr.ch:1080",
            "--rps", "4",
            "--concurrency", "4",
            "--keepalive", "20",
            "--slow-threshold", "3.0",
            "--max-slow", "3",
            "--max-failures", "2",
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_env.metadata[0].name
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_s3.metadata[0].name
            }
          }

          env {
            name  = "S3_ENDPOINT"
            value = "http://10.0.2.11:8333"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          resources {
            requests = { cpu = "100m", memory = "128Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "256Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
      metadata[0].annotations["kubernetes.io/change-cause"],
    ]
  }
}

# --- Standalone GPU audio listener (zero Jupyter dependency) -----------------
# Pulls SHA-256-verified v4-fast release and MAEST/MERT-v2 backbones from
# SeaweedFS S3 (http://10.0.2.11:8333), scores fetched clips on the BF16
# Blackwell GPU (talos-neo), and writes shards to SeaweedFS for mingus-promoter.

resource "kubernetes_deployment_v1" "mingus_listener" {
  depends_on = [
    kubernetes_secret_v1.mingus_env,
    kubernetes_secret_v1.mingus_s3,
    kubernetes_secret_v1.mingus_registry,
    kubectl_manifest.mingus_cnpg_cluster,
  ]

  wait_for_rollout = false

  metadata {
    name      = "mingus-listener"
    namespace = local.mingus_namespace
    labels = {
      "app.kubernetes.io/name"       = "mingus-listener"
      "app.kubernetes.io/part-of"    = "mingus"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    # Paused during Neo's memory incident (#498). Allow for the observed
    # 11.6 GiB peak before restoring the GPU listener.
    replicas = 0

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "mingus-listener"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"       = "mingus-listener"
          "app.kubernetes.io/part-of"    = "mingus"
          "app.kubernetes.io/managed-by" = "opentofu"
        }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(merge(
            kubernetes_secret_v1.mingus_env.data,
            kubernetes_secret_v1.mingus_s3.data,
          ))))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false
        runtime_class_name              = "nvidia"
        node_selector                   = local.gpu_neo_node_selector

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.mingus_registry.metadata[0].name
        }

        container {
          name              = "mingus-listener"
          image             = local.mingus_listener_image
          image_pull_policy = "Always"
          args = [
            "--model-version", local.mingus_model_version,
            "--models-s3-manifest", "models/${local.mingus_model_version}/listener-manifest.json",
            "--models-root", "/tmp/mingus-models",
            "--experiments-v4", "/app/experiments/v4",
            "--out-dir", "/tmp/mingus-shards",
            "--s3-endpoint", "http://10.0.2.11:8333",
            "--batch-size", "96",
            "--max-wait-seconds", "30",
            "--lease-seconds", "600",
            "--prefetch-batches", "1",
            "--gpu-resident",
            "--max-gpu-resident-gb", "3.5",
            "--min-free-gpu-gb", "3.5",
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_env.metadata[0].name
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mingus_s3.metadata[0].name
            }
          }

          env {
            name  = "S3_ENDPOINT"
            value = "http://10.0.2.11:8333"
          }
          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }
          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,utility"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          resources {
            requests = {
              cpu              = "500m"
              memory           = "1Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              cpu              = "8"
              memory           = "14Gi"
              "nvidia.com/gpu" = "1"
            }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          # Six persistent av decoder workers allocate ~72 MiB in /dev/shm (> 64Mi default).
          volume_mount {
            name       = "dshm"
            mount_path = "/dev/shm"
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "10Gi"
          }
        }

        volume {
          name = "dshm"
          empty_dir {
            medium     = "Memory"
            size_limit = "256Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
      metadata[0].annotations["kubernetes.io/change-cause"],
    ]
  }
}
