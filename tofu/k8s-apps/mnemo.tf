# =============================================================================
# mnemo — personal memory service
# =============================================================================
# Elixir/Phoenix app ingesting OpenWebUI, Matrix, and email into a unified
# message model with RAG, API, and MCP transport.
# Docs: ../mnemo/docs/HANDOFF.md, ../mnemo/docs/DEPLOYMENT.md

locals {
  mnemo_namespace       = local.namespaces["mnemo"]
  mnemo_host            = "mnemo.home.shdr.ch"
  mnemo_image           = "registry.gitlab.home.shdr.ch/so/mnemo:latest"
  mnemo_port            = 4000
  mnemo_appservice_port = 4001
  mnemo_chart_version   = "0.1.0-g0adce7e297814a9cd10db96ce005c38084f7141a"
  mnemo_image_tag       = "latest"
  mnemo_cnpg            = "mnemo-cnpg"
  mnemo_db              = "mnemo"
  mnemo_db_user         = "mnemo"
  mnemo_db_service      = "${local.mnemo_cnpg}-rw.${local.mnemo_namespace}.svc.cluster.local"
  mnemo_db_url          = "postgresql://${local.mnemo_db_user}:${kubernetes_secret_v1.mnemo_cnpg_app.data["password"]}@${local.mnemo_db_service}:5432/${local.mnemo_db}?sslmode=disable"

  mnemo_openwebui_db_host = "${local.openwebui_cnpg_cluster}-rw.${local.openwebui_namespace}.svc.cluster.local"
  mnemo_openwebui_db_url  = "postgresql://${local.postgres_user}:${kubernetes_secret_v1.openwebui_cnpg_app.data["password"]}@${local.mnemo_openwebui_db_host}:${local.postgres_port}/${local.postgres_db}?sslmode=disable"

  mnemo_seaweed_endpoint           = "https://s3.seaweed.home.shdr.ch"
  mnemo_seaweed_bucket             = "mnemo-objects"
  mnemo_recovery_object_store_name = "${local.mnemo_cnpg}-object-store-recovery"

  mnemo_labels         = { app = "mnemo" }
  gitlab_registry_host = "registry.gitlab.home.shdr.ch"
}

# --- Secrets -----------------------------------------------------------------

resource "kubernetes_secret_v1" "mnemo_env" {
  depends_on = [
    kubernetes_secret_v1.openwebui_cnpg_app,
  ]

  metadata {
    name      = "mnemo-env"
    namespace = local.mnemo_namespace
    labels    = local.mnemo_labels
  }

  data = {
    DATABASE_URL    = local.mnemo_db_url
    SECRET_KEY_BASE = local.secrets["mnemo.secret_key_base"]
    PHX_HOST        = local.mnemo_host
    PHX_SERVER      = "true"

    # Seaweed S3 object storage
    SEAWEED_S3_ENDPOINT   = local.mnemo_seaweed_endpoint
    SEAWEED_S3_BUCKET     = local.mnemo_seaweed_bucket
    SEAWEED_S3_ACCESS_KEY = local.secrets["seaweedfs.s3_admin_access_key"]
    SEAWEED_S3_SECRET_KEY = local.secrets["seaweedfs.s3_admin_secret_key"]

    # OpenWebUI source (read-only API access). USER_IDS: OpenWebUI is
    # multi-user — without the allowlist every household account's private
    # LLM chats get ingested (2026-07-09 incident: 5 other accounts found;
    # purged). Shedrach's openwebui user id only.
    OPENWEBUI_DATABASE_URL = local.mnemo_openwebui_db_url
    OPENWEBUI_API_KEY      = local.secrets["openwebui.mcpo_api_key"]
    OPENWEBUI_USER_IDS     = "b7f57dc0-1575-4467-8d46-82100ec33a80"

    # Matrix push is now the sole ingestion path (Phase 3 retirement). The bot
    # /sync polling scheduler is disabled and the bot access token is removed
    # from the runtime, so mnemo holds no Matrix read/write credential — only
    # the inbound application-service hs_token. MATRIX_HOMESERVER_URL is kept for
    # display/base-URL only (no credential). The bot token remains in SOPS and
    # the SyncMatrix code remains, so re-enabling is a config revert; revoking
    # the bot token server-side is a separate, explicitly-authorized step.
    # See ../mnemo/docs/MATRIX_APPSERVICE_PLAN.md / MATRIX_APPSERVICE_RUNBOOK.md.
    MATRIX_HOMESERVER_URL         = "https://matrix.home.shdr.ch"
    MATRIX_SYNC_SCHEDULER_ENABLED = "false"

    # Matrix inbound application service (Synapse → mnemo push). mnemo holds
    # only the hs_token, never the as_token.
    MATRIX_APPSERVICE_ENABLED  = "true"
    MATRIX_APPSERVICE_HS_TOKEN = local.secrets["matrix.mnemo_appservice_hs_token"]
    MATRIX_APPSERVICE_PORT     = "4001"

    # Gmail source (OAuth refresh token)
    GMAIL_CLIENT_ID             = local.secrets["gmail.client_id"]
    GMAIL_CLIENT_SECRET         = local.secrets["gmail.client_secret"]
    GMAIL_REFRESH_TOKEN         = local.secrets["gmail.refresh_token"]
    GMAIL_SYNC_INTERVAL_SECONDS = "10"

    # OTEL (Aether in-cluster collector)
    # opentelemetry_exporter uses HTTP (:httpc); collector HTTP receiver is 4318 (4317 is gRPC).
    OTEL_SERVICE_NAME           = "mnemo"
    OTEL_EXPORTER_OTLP_ENDPOINT = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
    OTEL_RESOURCE_ATTRIBUTES    = "service.namespace=mnemo,deployment.environment.name=home"

    # Delphi unified search & RAG (keyless projected K8s ServiceAccount JWT, aud=delphi).
    # Delphi is the sole search & RAG backend; legacy local Postgres FTS/pgvector removed.
    DELPHI_URL          = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
    DELPHI_COLLECTION   = "mnemo"
    DELPHI_TOKEN_FILE   = "/var/run/secrets/delphi/token"
    DELPHI_SYNC_ENABLED = "true"
  }

  type = "Opaque"
}

# CNPG app secret (username/password for the mnemo CNPG cluster)
resource "kubernetes_secret_v1" "mnemo_cnpg_app" {

  metadata {
    name      = "mnemo-cnpg-app"
    namespace = local.mnemo_namespace
    labels    = local.mnemo_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = local.mnemo_db_user
    password = local.secrets["mnemo.database_password"]
  }
}

# --- CNPG Postgres Cluster ---------------------------------------------------

resource "kubectl_manifest" "mnemo_cnpg_cluster" {
  depends_on = [
    kubernetes_secret_v1.mnemo_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.mnemo_cnpg
      namespace = local.mnemo_namespace
      labels    = merge(local.mnemo_labels, { "aether.sh/arm-ok" = "true" })
    }
    spec = merge({
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = lookup(local.aether_postgres_images, "mnemo", "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5")
      resources = {
        claims   = []
        requests = { cpu = "250m", memory = "1Gi" }
        limits   = { cpu = "2000m", memory = "4Gi" }
      }
      # Default 128MB shared_buffers churned every search: the scored stage
      # detoasts ~2000 candidate tsvectors/body prefixes per query and ceph
      # cold reads dominated (20-30s default search after the 2026-08-02
      # transactional un-bulking grew the visible corpus). random_page_cost
      # matches ceph-rbd-on-flash reality so GIN/ivfflat index scans win
      # over parallel seq scans.
      postgresql = merge(try(local.pg19_cluster_overrides["mnemo"].postgresql, {}), {
        parameters = merge(local.pg19_configs["mnemo"].parameters, {
          shared_buffers           = "1GB"
          effective_cache_size     = "3GB"
          random_page_cost         = "1.1"
          effective_io_concurrency = "64"
          max_wal_size             = "2GB"
        })
      })
      affinity = { nodeSelector = { "kubernetes.io/arch" = "amd64" } }
      storage = {
        # 10Gi → 30Gi (2026-07-09): the messages table rewrite for the
        # is_bulk generated column needs a full second copy of the table +
        # WAL burst; 10Gi filled mid-migration and took postgres down.
        size         = "30Gi"
        storageClass = local.cnpg_storage_class
      }
      plugins = local.cnpg_plugin_specs["mnemo"]
      bootstrap = {
        initdb = {
          database = local.mnemo_db
          owner    = local.mnemo_db_user
          secret = {
            name = kubernetes_secret_v1.mnemo_cnpg_app.metadata[0].name
          }
          postInitApplicationSQL = [
            "CREATE EXTENSION IF NOT EXISTS vector",
            "CREATE EXTENSION IF NOT EXISTS pg_trgm",
            "CREATE EXTENSION IF NOT EXISTS unaccent"
          ]
        }
      }
      }, contains(keys(local.aether_postgres_images), "mnemo") ? {
      imagePullSecrets = [{ name = kubernetes_secret_v1.mnemo_gitlab_registry.metadata[0].name }]
    } : {})
  })

  lifecycle {
    prevent_destroy = true
  }
}

# --- Database Migration + Source Bootstrap -----------------------------------
resource "kubernetes_job_v1" "mnemo_migration" {
  depends_on = [
    kubectl_manifest.mnemo_cnpg_cluster,
    kubernetes_secret_v1.mnemo_env,
  ]


  metadata {
    name      = "mnemo-migrate"
    namespace = local.mnemo_namespace
    labels    = merge(local.mnemo_labels, { job = "mnemo-migrate" })
  }

  spec {
    backoff_limit = 3

    template {
      metadata {
        labels = merge(local.mnemo_labels, { job = "mnemo-migrate" })
      }

      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        node_selector        = { "kubernetes.io/arch" = "amd64" }

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "migrate"
          image             = local.mnemo_image
          image_pull_policy = "Always"
          command           = ["/app/bin/mnemo", "eval", "Mnemo.Release.migrate()"]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mnemo_env.metadata[0].name
            }
          }

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1000m", memory = "1Gi" }
          }
        }
      }
    }

    completions = 1
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
    update = "10m"
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_job_v1" "mnemo_bootstrap_openwebui" {
  depends_on = [
    kubernetes_job_v1.mnemo_migration,
    kubernetes_secret_v1.mnemo_env,
  ]

  metadata {
    name      = "mnemo-bootstrap-openwebui"
    namespace = local.mnemo_namespace
    labels    = merge(local.mnemo_labels, { job = "mnemo-bootstrap-openwebui" })
  }

  spec {
    backoff_limit = 3

    template {
      metadata {
        labels = merge(local.mnemo_labels, { job = "mnemo-bootstrap-openwebui" })
      }

      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        node_selector        = { "kubernetes.io/arch" = "amd64" }

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "bootstrap"
          image             = local.mnemo_image
          image_pull_policy = "Always"
          command = ["/app/bin/mnemo", "eval", <<-EOT
            Application.ensure_all_started(:mnemo)

            result =
              Mnemo.Repo.query!("""
              WITH existing AS (
                SELECT id
                FROM source_accounts
                WHERE source_kind = 'openwebui' AND name = 'default'
                LIMIT 1
              ),
              inserted AS (
                INSERT INTO source_accounts (source_kind, name, config, enabled, inserted_at, updated_at)
                SELECT 'openwebui', 'default', jsonb_build_object('database_url_configured', true), true, now(), now()
                WHERE NOT EXISTS (SELECT 1 FROM existing)
                RETURNING id
              )
              SELECT id FROM inserted
              UNION ALL
              SELECT id FROM existing
              LIMIT 1
              """)

            [[source_account_id]] = result.rows

            IO.puts("openwebui source_account_id=" <> Ecto.UUID.cast!(source_account_id))

            job =
              Mnemo.Jobs.SyncOpenWebUI.new(Map.new(),
                unique: [
                  period: 3600,
                  fields: [:worker, :queue, :args],
                  states: [:available, :scheduled, :executing, :retryable]
                ]
              )

            case Oban.insert(job) do
              {:ok, job} -> IO.puts("queued openwebui sync job " <> Integer.to_string(job.id))
              {:error, changeset} -> IO.puts("openwebui sync job not queued: " <> inspect(changeset.errors))
            end
          EOT
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mnemo_env.metadata[0].name
            }
          }

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1000m", memory = "1Gi" }
          }
        }
      }
    }

    completions = 1
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
    update = "10m"
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}
resource "kubernetes_job_v1" "mnemo_bootstrap_gmail" {
  depends_on = [
    kubernetes_job_v1.mnemo_migration,
    kubernetes_secret_v1.mnemo_env,
  ]

  metadata {
    name      = "mnemo-bootstrap-gmail"
    namespace = local.mnemo_namespace
    labels    = merge(local.mnemo_labels, { job = "mnemo-bootstrap-gmail" })
  }

  spec {
    backoff_limit = 3

    template {
      metadata {
        labels = merge(local.mnemo_labels, { job = "mnemo-bootstrap-gmail" })
      }

      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        node_selector        = { "kubernetes.io/arch" = "amd64" }

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "bootstrap"
          image             = local.mnemo_image
          image_pull_policy = "Always"
          command = ["/app/bin/mnemo", "eval", <<-EOT
            Application.ensure_all_started(:mnemo)

            result =
              Mnemo.Repo.query!("""
              WITH existing AS (
                SELECT id
                FROM source_accounts
                WHERE source_kind = 'email' AND name = 'default'
                LIMIT 1
              ),
              inserted AS (
                INSERT INTO source_accounts (source_kind, name, config, enabled, inserted_at, updated_at)
                SELECT 'email', 'default', '{}'::jsonb, true, now(), now()
                WHERE NOT EXISTS (SELECT 1 FROM existing)
                RETURNING id
              )
              SELECT id FROM inserted
              UNION ALL
              SELECT id FROM existing
              LIMIT 1
              """)

            [[source_account_id]] = result.rows

            IO.puts("email source_account_id=" <> Ecto.UUID.cast!(source_account_id))

            job =
              Mnemo.Jobs.SyncGmail.new(%%{"source_account_id" => Ecto.UUID.cast!(source_account_id)},
                unique: [
                  period: 3600,
                  fields: [:worker, :queue, :args],
                  states: [:available, :scheduled, :executing, :retryable]
                ]
              )

            case Oban.insert(job) do
              {:ok, job} -> IO.puts("queued gmail sync job " <> Integer.to_string(job.id))
              {:error, changeset} -> IO.puts("gmail sync job not queued: " <> inspect(changeset.errors))
            end
          EOT
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mnemo_env.metadata[0].name
            }
          }

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1000m", memory = "1Gi" }
          }
        }
      }
    }

    completions = 1
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
    update = "10m"
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}


resource "kubernetes_job_v1" "mnemo_bootstrap_matrix" {
  depends_on = [
    kubernetes_job_v1.mnemo_migration,
    kubernetes_secret_v1.mnemo_env,
  ]

  metadata {
    name      = "mnemo-bootstrap-matrix"
    namespace = local.mnemo_namespace
    labels    = merge(local.mnemo_labels, { job = "mnemo-bootstrap-matrix" })
  }

  spec {
    backoff_limit = 3

    template {
      metadata {
        labels = merge(local.mnemo_labels, { job = "mnemo-bootstrap-matrix" })
      }

      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        node_selector        = { "kubernetes.io/arch" = "amd64" }

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "bootstrap"
          image             = local.mnemo_image
          image_pull_policy = "Always"
          command = ["/app/bin/mnemo", "eval", <<-EOT
            Application.ensure_all_started(:mnemo)

            result =
              Mnemo.Repo.query!("""
              WITH existing AS (
                SELECT id
                FROM source_accounts
                WHERE source_kind = 'matrix' AND name = 'default'
                LIMIT 1
              ),
              inserted AS (
                INSERT INTO source_accounts (source_kind, name, config, enabled, inserted_at, updated_at)
                SELECT 'matrix', 'default', jsonb_build_object('homeserver', 'https://matrix.home.shdr.ch'), true, now(), now()
                WHERE NOT EXISTS (SELECT 1 FROM existing)
                RETURNING id
              )
              SELECT id FROM inserted
              UNION ALL
              SELECT id FROM existing
              LIMIT 1
              """)

            [[source_account_id]] = result.rows

            IO.puts("matrix source_account_id=" <> Ecto.UUID.cast!(source_account_id))

            job =
              Mnemo.Jobs.SyncMatrix.new(%%{"source_account_id" => Ecto.UUID.cast!(source_account_id)},
                unique: [
                  period: 3600,
                  fields: [:worker, :queue, :args],
                  states: [:available, :scheduled, :executing, :retryable]
                ]
              )

            case Oban.insert(job) do
              {:ok, job} -> IO.puts("queued matrix sync job " <> Integer.to_string(job.id))
              {:error, changeset} -> IO.puts("matrix sync job not queued: " <> inspect(changeset.errors))
            end
          EOT
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mnemo_env.metadata[0].name
            }
          }

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1000m", memory = "1Gi" }
          }
        }
      }
    }

    completions = 1
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
    update = "10m"
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}



# --- GitLab Registry Pull Secret --------------------------------------------

resource "kubernetes_secret_v1" "mnemo_gitlab_registry" {

  metadata {
    name      = "mnemo-gitlab-registry"
    namespace = local.mnemo_namespace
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

# --- Helm Release ------------------------------------------------------------

resource "helm_release" "mnemo" {
  depends_on = [
    kubectl_manifest.mnemo_cnpg_cluster,
    kubernetes_job_v1.mnemo_migration,
    kubernetes_job_v1.mnemo_bootstrap_openwebui,
    kubernetes_job_v1.mnemo_bootstrap_gmail,
    kubernetes_job_v1.mnemo_bootstrap_matrix,
    kubernetes_secret_v1.mnemo_env,
    kubernetes_secret_v1.mnemo_gitlab_registry,
  ]

  name        = "mnemo"
  repository  = "oci://${local.gitlab_registry_host}/so/mnemo"
  chart       = "mnemo"
  version     = local.mnemo_chart_version
  namespace   = local.mnemo_namespace
  wait        = true
  atomic      = true
  timeout     = 900
  max_history = 5

  values = [yamlencode({
    image = {
      repository = "registry.gitlab.home.shdr.ch/so/mnemo"
      tag        = local.mnemo_image_tag
      pullPolicy = "Always"
      pullSecret = kubernetes_secret_v1.mnemo_gitlab_registry.metadata[0].name
    }

    envSecretName = kubernetes_secret_v1.mnemo_env.metadata[0].name
    port          = local.mnemo_port
    # Internal Matrix application-service listener; second ClusterIP port only,
    # never added to the public HTTPRoute. See MATRIX_APPSERVICE_PLAN.md.
    matrixAppservicePort = local.mnemo_appservice_port

    priorityClassName = local.aether_priority_classes.app

    gateway = {
      host            = local.mnemo_host
      parentName      = "main-gateway"
      parentNamespace = "default"
    }

    # The 7-day peak working set was 221Mi (2026-12-23 to 12-30, ~20s samples).
    # Stay above the arch labeler's 512Mi cap so the Pod is never sent to a Pi.
    resources = {
      requests = { cpu = "100m", memory = "640Mi" }
      limits   = { cpu = "1000m", memory = "1Gi" }
    }

    delphiTokenMount = {
      enabled           = true
      audience          = "delphi"
      mountPath         = "/var/run/secrets/delphi"
      expirationSeconds = 3600
    }
  })]

  set = [
    { name = "image.tag", value = local.mnemo_image_tag }
  ]
}

# Keel opt-in for the chart-produced Deployment. The mnemo chart exposes no
# annotation/label passthrough, so attach the keel.sh/* config to the live
# Deployment metadata via server-side apply. Keel's Kubernetes provider reads
# these and force-updates on a new :latest digest; registry auth reuses the
# chart's imagePullSecret. This field manager owns only these keys, so Keel's
# keel.sh/update-time + kubernetes.io/change-cause writes never fight tofu.
resource "kubernetes_annotations" "mnemo_keel" {
  depends_on = [helm_release.mnemo]

  api_version = "apps/v1"
  kind        = "Deployment"

  metadata {
    name      = "mnemo"
    namespace = local.mnemo_namespace
  }

  annotations = {
    "roller.aether.sh/enabled"   = "true"
    "reloader.stakater.com/auto" = "true"
  }

  field_manager = "keel-optin"
  force         = true
}

# Gate PromEx /metrics from the external/LAN HTTPRoute (`mnemo.home.shdr.ch`).
# The Helm chart owns the main `mnemo` HTTPRoute (PathPrefix: "/"); per Gateway
# API & Cilium SortableRoute precedence, this longer PathPrefix ("/metrics")
# takes priority and rewrites to a guaranteed-404 path without disturbing
# in-cluster pod-IP scraping by `otel-cluster` (otel_collector.tf job `mnemo`).
resource "kubernetes_manifest" "mnemo_block_metrics_route" {
  depends_on = [helm_release.mnemo]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "mnemo-block-metrics"
      namespace = local.mnemo_namespace
      labels    = local.mnemo_labels
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.mnemo_host]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/metrics"
          }
        }]
        filters = [
          {
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          },
          {
            type = "URLRewrite"
            urlRewrite = {
              path = {
                type            = "ReplaceFullPath"
                replaceFullPath = "/.well-known/aether-blocked"
              }
            }
          },
        ]
        backendRefs = [{
          kind = "Service"
          name = "mnemo"
          port = local.mnemo_port
        }]
      }]
    }
  }
}

# --- DB Backup Target --------------------------------------------------------

resource "kubectl_manifest" "mnemo_cnpg_backup" {
  depends_on = [kubectl_manifest.mnemo_cnpg_cluster, kubectl_manifest.cnpg_barman_object_store]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata = {
      name      = "mnemo-cnpg-backup"
      namespace = local.mnemo_namespace
    }
    spec = {
      schedule             = "0 0 2 * * *" # Daily at 02:00 UTC; CNPG schedules include seconds.
      backupOwnerReference = "self"
      method               = "plugin"
      target               = "primary"
      pluginConfiguration = {
        name = local.cnpg_barman_plugin_name
      }
      cluster = {
        name = local.mnemo_cnpg
      }
    }
  })
}

# --- Network policy ----------------------------------------------------------
# Defense-in-depth ingress lockdown for the mnemo namespace, modeled on the
# miniflux default-deny canary. Restricts who may reach mnemo — notably its
# in-cluster HTTP API (:4000, unauthenticated in-cluster) and the inbound
# application-service listener (:4001, Synapse push only).
#
# Egress is intentionally left open (cluster + world) for this first release:
# mnemo talks to many namespaces (CNPG, OpenWebUI DB, LiteLLM, reranker, OTel)
# plus external S3 and Gmail. The plan's "deny mnemo -> matrix egress" requires
# L7 FQDN policy (S3 and matrix.home.shdr.ch share the gateway VIP, so L4 cannot
# distinguish them), which would be the cluster's first toFQDNs policy and a
# default-deny egress flip — a monitored-window task, not an unattended one.
# Invariant #1 (mnemo cannot act on Matrix) is already enforced by credential
# separation: after Phase 3 retirement mnemo holds no Matrix access token, only
# the inbound hs_token. See ../mnemo/docs/MATRIX_APPSERVICE_RUNBOOK.md.
resource "kubernetes_manifest" "mnemo_cilium_network" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "mnemo-ingress"
      namespace = local.mnemo_namespace
    }
    spec = {
      endpointSelector = {}
      ingress = [
        # Public HTTP API via the gateway — application port only, never :4001.
        {
          fromEntities = ["ingress"]
          toPorts = [{
            ports = [{ port = tostring(local.mnemo_port), protocol = "TCP" }]
          }]
        },
        # Inbound application-service push from Synapse (matrix namespace) — :4001 only.
        {
          fromEndpoints = [{
            matchLabels = { "io.kubernetes.pod.namespace" = local.matrix_ns }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mnemo_appservice_port), protocol = "TCP" }]
          }]
        },
        # Assay's Playwright worker reads the one-time TD code through Mnemo's
        # in-cluster API. Keep the unauthenticated API grant scoped to that
        # component rather than the whole assay namespace.
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.assay_namespace
              "app.kubernetes.io/component" = "worker"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mnemo_port), protocol = "TCP" }]
          }]
        },
        # Instacart MCP uses Mnemo's in-cluster API to fetch login OTP messages.
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["instacart-mcp"]
              "app"                         = "instacart-mcp"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mnemo_port), protocol = "TCP" }]
          }]
        },
        # Daimyo molecule runners (Orion / personal agents) call Mnemo's MCP
        # endpoint in-cluster instead of hairpinning through Caddy + main-gateway.
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "molecule"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.mnemo_port), protocol = "TCP" }]
          }]
        },
        # OTel standalone collector metrics on :9187.
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{
            ports = [{ port = "9187", protocol = "TCP" }]
          }]
        },
        # OTel standalone collector API on :4000.
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{
            ports = [{ port = "4000", protocol = "TCP" }]
          }]
        },
        # Same-namespace (app <-> mnemo-cnpg) and node/system agents.
        {
          fromEndpoints = [{
            matchLabels = { "io.kubernetes.pod.namespace" = local.mnemo_namespace }
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = { "io.kubernetes.pod.namespace" = "system" }
          }]
        },
        # CNPG operator polls each instance manager on :8000.
        {
          fromEndpoints = [{
            matchLabels = { "io.kubernetes.pod.namespace" = local.cnpg_namespace }
          }]
          toPorts = [{
            ports = [{ port = "8000", protocol = "TCP" }]
          }]
        },
      ]
      # Egress open (DNS + apiserver come from the cluster baseline). Tightening
      # to deny Matrix egress is the documented FQDN follow-up.
      egress = [
        { toEntities = ["cluster", "world"] },
      ]
    }
  }
}
