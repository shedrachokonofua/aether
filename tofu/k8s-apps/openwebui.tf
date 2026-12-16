# =============================================================================
# OpenWebUI (Meridian tools via OpenWebUI's native MCP client)
# =============================================================================
# Migrated from the legacy Podman VM to Kubernetes.

locals {
  openwebui_namespace = "openwebui"
  openwebui_host      = "openwebui.home.shdr.ch"
  # Pinned for reproducible upgrades (was :latest). Bump intentionally.
  openwebui_image        = "ghcr.io/open-webui/open-webui:v0.14.0@sha256:91698f9fdb11b70a07db780f95a1d4dd06ffdfa36a0830424bb0ff4312e12c10"
  open_terminal_image    = "ghcr.io/open-webui/open-terminal:0.19.1@sha256:b3d522abeb4cf62a4cdbdc63575bb8631205b361bcfab9052131b1f951f7ba19" # full image (multi-user mode, pandoc, LibreOffice, python-docx); move tag and digest together
  postgres_image         = "pgvector/pgvector:pg16"
  postgres_service       = "openwebui-postgres"
  postgres_db            = "openwebui"
  postgres_user          = "openwebui"
  postgres_port          = 5432
  openwebui_cnpg_cluster = "openwebui-cnpg"
  postgres_host          = "${local.openwebui_cnpg_cluster}-rw.${local.openwebui_namespace}.svc.cluster.local"
  postgres_url           = "postgresql://${local.postgres_user}:${random_password.openwebui_postgres_password.result}@${local.postgres_host}:${local.postgres_port}/${local.postgres_db}?sslmode=disable"

  # Native MCP (Streamable HTTP) straight to LiteLLM's gateway. Replaced the
  # MCPO sidecar on 2026-09-25: MCPO converted MCP schemas to OpenAPI, asserted
  # on valid internal $refs ("#/properties/docId"), and did one-shot discovery, so one bad schema
  # silently broke every tool. The native client forwards schemas as-is and
  # connects per chat. Tool IDs are server:mcp:<info.id>.
  # system_oauth adds the signed-in user's Keycloak token as `Authorization`
  # next to the x-litellm-api-key admission header. LiteLLM forwards it as is
  # to oauth_delegate servers (pop) and exchanges it for a daimyo-audience
  # token for Daimyo (oauth2_token_exchange, keycloak.tf
  # litellm_mcp_exchange), so pop and Daimyo tools both run as the user.
  #
  # Meridian (meridian.tf) is the connection new chats use. system_oauth sends
  # the user's Keycloak token, which carries Meridian's audience
  # (keycloak.tf openwebui_meridian_audience), so Meridian's `access` decides
  # per user: a user it does not list sees no tools. `?tools=search` is the
  # search form: the chat gets meridian_search_tools and meridian_call_tool
  # (and the two skill tools) instead of every tool's schema. Meridian sends
  # pop and Deskplane a token naming the user, so those still run as the user.
  #
  # The LiteLLM connection stays for Daimyo's own MCP, which Meridian does not
  # serve yet (it needs LiteLLM's token exchange). It is no longer on by
  # default; remove it once Daimyo is a Meridian source.
  openwebui_tool_server_connections = jsonencode([{
    type      = "mcp"
    url       = "${local.meridian_url}/mcp?tools=search"
    spec_type = "url"
    spec      = ""
    path      = "openapi.json"
    auth_type = "system_oauth"
    key       = ""
    config = {
      enable = true
      # Every user: each reaches Meridian with their own Keycloak token, and
      # Meridian decides what that person may use (meridian.tf `access` and
      # `roles`). A user it gives nothing sees an empty tool list.
      access_grants = [{
        principal_type = "user"
        principal_id   = "*"
        permission     = "read"
      }]
    }
    info = {
      id          = "meridian"
      name        = "Meridian"
      description = "Home tools and skills"
    }
    }, {
    type      = "mcp"
    url       = local.litellm_mcp_url
    spec_type = "url"
    spec      = ""
    path      = "openapi.json"
    auth_type = "system_oauth"
    key       = ""
    headers = {
      "x-litellm-api-key" = "Bearer ${local.secrets["litellm.virtual_keys.openwebui"]}"
    }
    config = {
      enable = true
      # Empty = private, admin-only (OpenWebUI has_connection_access). Same
      # effective access as the legacy empty access_control block it replaces.
      access_grants = []
    }
    info = {
      id          = "litellm"
      name        = "LiteLLM"
      description = "LiteLLM"
    }
  }])

  openwebui_terminal_server_connections = jsonencode([{
    id        = "open-terminal"
    name      = "Open Terminal"
    enabled   = true
    url       = "http://127.0.0.1:8000"
    key       = random_password.openwebui_terminal_api_key.result
    auth_type = "bearer"
    config = {
      access_grants = [{
        principal_type = "user"
        principal_id   = "*"
        permission     = "read"
      }]
    }
  }])
}

resource "kubernetes_secret_v1" "openwebui_env" {

  metadata {
    name      = "openwebui-env"
    namespace = local.namespaces["openwebui"]
  }

  data = {
    WEBUI_SECRET_KEY                    = local.secrets["openwebui.secret_key"]
    OPENAI_API_KEY                      = local.secrets["litellm.virtual_keys.openwebui"]
    RAG_OPENAI_API_KEY                  = local.secrets["litellm.virtual_keys.openwebui"]
    RERANKER_API_KEY                    = local.secrets["litellm.virtual_keys.openwebui"]
    DATABASE_URL                        = local.postgres_url
    PGVECTOR_DB_URL                     = local.postgres_url
    OAUTH_CLIENT_SECRET                 = local.openwebui_oauth_client_secret
    TOOL_SERVER_CONNECTIONS             = local.openwebui_tool_server_connections
    OPEN_TERMINAL_API_KEY               = random_password.openwebui_terminal_api_key.result
    TERMINAL_SERVER_CONNECTIONS         = local.openwebui_terminal_server_connections
    CODE_EXECUTION_JUPYTER_AUTH_TOKEN   = random_password.jupyter_token.result
    CODE_INTERPRETER_JUPYTER_AUTH_TOKEN = random_password.jupyter_token.result
  }

  type = "Opaque"
}

resource "kubernetes_persistent_volume_claim_v1" "openwebui_data" {

  metadata {
    name      = "openwebui-data"
    namespace = local.namespaces["openwebui"]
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

resource "random_password" "openwebui_postgres_password" {
  length  = 32
  special = false
}

resource "random_password" "openwebui_terminal_api_key" {
  length  = 48
  special = false
}

# The single-user terminal's home (/home/user) from before multi-user mode:
# every account shared it. No longer mounted; kept so its files can be
# copied out or the volume deleted deliberately.
resource "kubernetes_persistent_volume_claim_v1" "openwebui_terminal_data" {

  metadata {
    name      = "openwebui-terminal-data"
    namespace = local.namespaces["openwebui"]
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

# Multi-user Open Terminal: /home holds one Linux account's home per
# Open WebUI user, created on first use.
resource "kubernetes_persistent_volume_claim_v1" "openwebui_terminal_homes" {

  metadata {
    name      = "openwebui-terminal-homes"
    namespace = local.namespaces["openwebui"]
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = {
        storage = "30Gi"
      }
    }
  }
}

resource "kubernetes_secret_v1" "openwebui_postgres" {

  metadata {
    name      = "openwebui-postgres"
    namespace = local.namespaces["openwebui"]
  }

  data = {
    POSTGRES_DB       = local.postgres_db
    POSTGRES_USER     = local.postgres_user
    POSTGRES_PASSWORD = random_password.openwebui_postgres_password.result
  }

  type = "Opaque"
}

resource "kubernetes_persistent_volume_claim_v1" "openwebui_postgres_data" {

  metadata {
    name      = "openwebui-postgres-data"
    namespace = local.namespaces["openwebui"]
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

  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_service_v1" "openwebui_postgres" {

  metadata {
    name      = local.postgres_service
    namespace = local.namespaces["openwebui"]
    labels = {
      app = local.postgres_service
    }
  }

  spec {
    selector = {
      app = local.postgres_service
    }

    port {
      port        = local.postgres_port
      target_port = local.postgres_port
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

resource "kubernetes_deployment_v1" "openwebui" {
  depends_on = [
    kubectl_manifest.openwebui_cnpg_cluster,
    kubernetes_secret_v1.openwebui_env,
    kubernetes_deployment_v1.litellm,
    kubernetes_persistent_volume_claim_v1.openwebui_data,
    kubernetes_persistent_volume_claim_v1.openwebui_terminal_homes,
  ]

  metadata {
    name      = "openwebui"
    namespace = local.namespaces["openwebui"]
    labels = {
      app = "openwebui"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "openwebui"
      }
    }

    template {
      metadata {
        labels = {
          app = "openwebui"
        }
        # Model routes are discovered at startup. Keep the UI's pod template
        # coupled to the declarative LiteLLM model configuration so a model
        # change is served without an imperative rollout restart.
        # The tool-connections hash rolls the pod when only a connection
        # changes (the Secret env is read at startup; persistent config is off).
        annotations = {
          "aether.shdr.ch/litellm-config-sha"   = sha256(local.litellm_config_yaml)
          "aether.shdr.ch/tool-connections-sha" = nonsensitive(sha256(local.openwebui_tool_server_connections))
          "aether.shdr.ch/jupyter-auth-sha"     = nonsensitive(sha256(random_password.jupyter_token.result))
        }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          fs_group        = 1000
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        # Wait for LiteLLM to serve traffic so the first chats' native MCP
        # connections do not race a co-rollout of LiteLLM.
        init_container {
          name  = "wait-for-litellm"
          image = "curlimages/curl:8.24.0"
          command = [
            "sh", "-c",
            "until curl -sf http://litellm.${local.litellm_ns}.svc.cluster.local:${local.litellm_port}/health/liveliness; do sleep 2; done; sleep 5",
          ]
          # curlimages/curl declares the non-numeric user curl_user (UID 100,
          # GID 101). Specify it numerically because the pod is non-root.
          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
            run_as_non_root = true
            run_as_user     = 100
            run_as_group    = 101
          }

          # Full-pod memory.max requires limits on every container (init
          # included) or the Talos OOM controller ranks this pod for PSI
          # sweeps — 18 restarts in 30h as a sweep victim before this
          # (docs/worklogs/talos-oom-sweeps-2026-08.md).
          resources {
            requests = { cpu = "25m", memory = "16Mi" }
            limits   = { cpu = "100m", memory = "64Mi" }
          }
        }

        container {
          name  = "openwebui"
          image = local.openwebui_image

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
            run_as_non_root = true
            run_as_user     = 1000
            run_as_group    = 1000
          }

          port {
            container_port = 8080
          }

          env {
            name  = "ENABLE_PERSISTENT_CONFIG"
            value = "false"
          }
          env {
            name = "WEBUI_SECRET_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "WEBUI_SECRET_KEY"
              }
            }
          }
          env {
            name  = "OPENAI_API_BASE_URL"
            value = "https://litellm.home.shdr.ch/v1"
          }
          env {
            name = "OPENAI_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "OPENAI_API_KEY"
              }
            }
          }
          env {
            name  = "ENABLE_OLLAMA_API"
            value = "false"
          }
          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "DATABASE_URL"
              }
            }
          }
          env {
            name  = "VECTOR_DB"
            value = "pgvector"
          }
          env {
            name = "PGVECTOR_DB_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "PGVECTOR_DB_URL"
              }
            }
          }
          env {
            name  = "PGVECTOR_CREATE_EXTENSION"
            value = "true"
          }
          env {
            name  = "ENABLE_WEB_SEARCH"
            value = "true"
          }
          env {
            name  = "WEB_SEARCH_RESULT_COUNT"
            value = "10"
          }
          env {
            name  = "WEB_SEARCH_ENGINE"
            value = "searxng"
          }
          env {
            name  = "SEARXNG_QUERY_URL"
            value = "https://searxng.home.shdr.ch/search?format=json&q=<query>"
          }
          # Built-in content extraction. Docling was removed on 2026-11-24: in
          # 30 days it served 5 conversions, all from here and all HTTP 500,
          # while reserving 3.25Gi on talos-neo.
          env {
            name  = "RAG_EMBEDDING_ENGINE"
            value = "openai"
          }
          env {
            name  = "RAG_OPENAI_API_BASE_URL"
            value = "https://litellm.home.shdr.ch/v1"
          }
          env {
            name = "RAG_OPENAI_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "RAG_OPENAI_API_KEY"
              }
            }
          }
          env {
            name  = "RAG_EMBEDDING_MODEL"
            value = "aether/wemm-embedding-omni-9b"
          }
          env {
            name  = "ENABLE_RAG_HYBRID_SEARCH"
            value = "true"
          }
          env {
            name  = "ENABLE_RAG_HYBRID_SEARCH_ENRICHED_TEXTS"
            value = "true"
          }
          env {
            name  = "RAG_RERANKING_MODEL"
            value = "aether/qwen3-vl-reranker-8b"
          }
          env {
            name  = "RAG_RERANKING_ENGINE"
            value = "external"
          }
          env {
            name  = "RAG_EXTERNAL_RERANKER_URL"
            value = "https://litellm.home.shdr.ch/rerank"
          }
          env {
            name = "RAG_EXTERNAL_RERANKER_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "RERANKER_API_KEY"
              }
            }
          }
          env {
            name  = "RAG_TOP_K"
            value = "10"
          }
          env {
            name  = "RAG_TOP_K_RERANKER"
            value = "10"
          }
          env {
            name  = "RAG_RELEVANCE_THRESHOLD"
            value = "0.0"
          }
          env {
            name  = "RAG_ALLOWED_FILE_EXTENSIONS"
            value = "pdf,docx,txt,pptx,csv,xlsx,xls"
          }
          env {
            name  = "CODE_EXECUTION_ENGINE"
            value = "jupyter"
          }
          env {
            name  = "CODE_EXECUTION_JUPYTER_URL"
            value = "http://jupyter.${local.jupyter_ns}.svc.cluster.local:${local.jupyter_port}"
          }
          env {
            name  = "CODE_EXECUTION_JUPYTER_AUTH"
            value = "token"
          }
          env {
            name = "CODE_EXECUTION_JUPYTER_AUTH_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "CODE_EXECUTION_JUPYTER_AUTH_TOKEN"
              }
            }
          }
          env {
            name  = "CODE_INTERPRETER_ENGINE"
            value = "jupyter"
          }
          env {
            name  = "CODE_INTERPRETER_JUPYTER_URL"
            value = "http://jupyter.${local.jupyter_ns}.svc.cluster.local:${local.jupyter_port}"
          }
          env {
            name  = "CODE_INTERPRETER_JUPYTER_AUTH"
            value = "token"
          }
          env {
            name = "CODE_INTERPRETER_JUPYTER_AUTH_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "CODE_INTERPRETER_JUPYTER_AUTH_TOKEN"
              }
            }
          }
          env {
            name = "TOOL_SERVER_CONNECTIONS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "TOOL_SERVER_CONNECTIONS"
              }
            }
          }
          env {
            name = "TERMINAL_SERVER_CONNECTIONS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "TERMINAL_SERVER_CONNECTIONS"
              }
            }
          }
          env {
            name  = "WEBUI_URL"
            value = "https://ai.shdr.ch"
          }
          env {
            name  = "FORWARDED_ALLOW_IPS"
            value = "*"
          }
          env {
            name  = "ENABLE_OTEL"
            value = "true"
          }
          env {
            name  = "ENABLE_OTEL_TRACES"
            value = "true"
          }
          env {
            name  = "ENABLE_OTEL_METRICS"
            value = "false"
          }
          env {
            name  = "ENABLE_OTEL_LOGS"
            value = "false"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4317"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_INSECURE"
            value = "true"
          }
          env {
            name  = "OTEL_SERVICE_NAME"
            value = "openwebui"
          }
          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "service.namespace=openwebui,deployment.environment.name=home"
          }
          env {
            name  = "ENABLE_LOGIN_FORM"
            value = "false"
          }
          env {
            name  = "ENABLE_API_KEYS"
            value = "true"
          }
          env {
            name  = "ENABLE_OAUTH_SIGNUP"
            value = "true"
          }
          env {
            name  = "OAUTH_PROVIDER_NAME"
            value = "Aether"
          }
          env {
            name  = "OAUTH_CLIENT_ID"
            value = "openwebui"
          }
          env {
            name = "OAUTH_CLIENT_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "OAUTH_CLIENT_SECRET"
              }
            }
          }
          env {
            name  = "OPENID_PROVIDER_URL"
            value = "https://auth.shdr.ch/realms/aether/.well-known/openid-configuration"
          }
          env {
            name  = "OPENID_REDIRECT_URI"
            value = "https://ai.shdr.ch/oauth/oidc/callback"
          }
          # offline_access: the refresh token outlives the realm's 2h-idle /
          # 12h-max SSO session. system_oauth tool connections (LiteLLM MCP,
          # Daimyo) need a live user token; when the SSO session expired,
          # OWUI dropped its OAuth session and every tool server went dark
          # while the OWUI login itself stayed valid (2026-10-12).
          env {
            name  = "OAUTH_SCOPES"
            value = "openid email profile roles offline_access"
          }
          env {
            name  = "ENABLE_OAUTH_ROLE_MANAGEMENT"
            value = "true"
          }
          env {
            name  = "OAUTH_ROLES_CLAIM"
            value = "roles"
          }
          env {
            name  = "OAUTH_ALLOWED_ROLES"
            value = "admin,openwebui-user"
          }
          env {
            name  = "OAUTH_ADMIN_ROLES"
            value = "admin"
          }
          # v0.11.0: sub-agents (model can hand work to tool-driven helpers).
          # Limits intentionally left at upstream defaults.
          env {
            name  = "ENABLE_SUBAGENTS"
            value = "true"
          }
          env {
            name  = "SUBAGENTS_BACKGROUND_ENABLED"
            value = "true"
          }

          # Pre-toggle chat features + Meridian's tools for new chats (users can still turn them off).
          env {
            name = "DEFAULT_MODEL_METADATA"
            value = jsonencode({
              defaultFeatureIds = ["web_search", "code_interpreter"]
              toolIds           = ["server:mcp:meridian"]
            })
          }

          # Default chat model for new chats. Keep the household "Family
          # Assistant" model row and read grant in OpenWebUI's DB in sync
          # through the declarative family-access policy reconciler.
          env {
            name  = "DEFAULT_MODELS"
            value = "moira/strong"
          }

          # Background tasks (titles, tags, follow-ups, search queries) use
          # non-streaming calls, which LiteLLM's ChatGPT subscription routes
          # reject. Run them on the always-on local default (qwen3.8-flash-next,
          # pinned in llama-swap) so no extra model is loaded just for tasks.
          env {
            name  = "TASK_MODEL_EXTERNAL"
            value = "aether/qwen4-35b-a3b"
          }

          # Performance tuning for small multi-user deployments.
          env {
            name  = "ENABLE_BASE_MODELS_CACHE"
            value = "true"
          }
          env {
            name  = "MODELS_CACHE_TTL"
            value = "300"
          }
          env {
            name  = "ENABLE_QUERIES_CACHE"
            value = "true"
          }
          env {
            name  = "RAG_SYSTEM_CONTEXT"
            value = "true"
          }
          env {
            name  = "ENABLE_REALTIME_CHAT_SAVE"
            value = "false"
          }
          env {
            name  = "DATABASE_ENABLE_SESSION_SHARING"
            value = "true"
          }
          env {
            name  = "CHAT_RESPONSE_STREAM_DELTA_CHUNK_SIZE"
            value = "7"
          }
          env {
            name  = "THREAD_POOL_SIZE"
            value = "200"
          }
          env {
            name  = "AIOHTTP_CLIENT_TIMEOUT"
            value = "1800"
          }
          env {
            name  = "AIOHTTP_CLIENT_TIMEOUT_MODEL_LIST"
            value = "15"
          }
          env {
            name  = "AIOHTTP_CLIENT_TIMEOUT_OPENAI_MODEL_LIST"
            value = "15"
          }

          # STT — Qwen3-ASR via llama-swap + audio.cpp
          env {
            name  = "AUDIO_STT_ENGINE"
            value = "openai"
          }
          env {
            name  = "AUDIO_STT_OPENAI_API_BASE_URL"
            value = "http://llama-swap.${local.llama_swap_ns}.svc.cluster.local:${local.llama_swap_port}/v1"
          }
          env {
            name  = "AUDIO_STT_MODEL"
            value = "qwen3-asr-1.7b"
          }

          # TTS — Qwen3-TTS via llama-swap + audio.cpp; voices are wav+transcript
          # pairs in /models/audiocpp/voices on the GPU PV.
          env {
            name  = "AUDIO_TTS_ENGINE"
            value = "openai"
          }
          env {
            name  = "AUDIO_TTS_OPENAI_API_BASE_URL"
            value = "http://llama-swap.${local.llama_swap_ns}.svc.cluster.local:${local.llama_swap_port}/v1"
          }
          env {
            name  = "AUDIO_TTS_MODEL"
            value = "qwen3-tts-1.7b"
          }
          env {
            name  = "AUDIO_TTS_VOICE"
            value = "default"
          }

          readiness_probe {
            tcp_socket {
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 10
          }

          liveness_probe {
            tcp_socket {
              port = 8080
            }
            initial_delay_seconds = 45
            period_seconds        = 20
          }

          # 2026-11-24: 30-day peak working set 1,049Mi; the request was 2Gi.
          resources {
            requests = {
              cpu    = "25m"
              memory = "1280Mi"
            }
            limits = {
              cpu    = "4000m"
              memory = "8Gi"
            }
          }

          volume_mount {
            name       = "openwebui-data"
            mount_path = "/app/backend/data"
          }
        }

        container {
          name  = "open-terminal"
          image = local.open_terminal_image

          # Full image in multi-user mode: the server runs as the in-image
          # `user` with passwordless sudo, creates one Linux account per
          # Open WebUI user (sudo useradd, X-User-Id) and runs that person's
          # commands with sudo -u. That needs privilege escalation and
          # SETUID/SETGID; CHOWN/FOWNER/DAC_OVERRIDE for home ownership;
          # AUDIT_WRITE for sudo's audit record; KILL to stop another
          # account's processes. Multi-user separates workspaces but is not a
          # security boundary between accounts (upstream docs): one trusted
          # household shares this container.
          security_context {
            allow_privilege_escalation = true
            run_as_non_root            = false
            capabilities {
              drop = ["ALL"]
              add  = ["SETUID", "SETGID", "CHOWN", "FOWNER", "DAC_OVERRIDE", "AUDIT_WRITE", "KILL"]
            }
          }

          port {
            container_port = 8000
          }

          env {
            name  = "OPEN_TERMINAL_MULTI_USER"
            value = "true"
          }

          env {
            name = "OPEN_TERMINAL_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_env.metadata[0].name
                key  = "OPEN_TERMINAL_API_KEY"
              }
            }
          }

          readiness_probe {
            tcp_socket {
              port = 8000
            }
            initial_delay_seconds = 15
            period_seconds        = 10
          }

          liveness_probe {
            tcp_socket {
              port = 8000
            }
            initial_delay_seconds = 45
            period_seconds        = 20
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            # pandoc/LaTeX and LibreOffice conversions, for several people.
            limits = {
              cpu    = "2000m"
              memory = "4Gi"
            }
          }

          volume_mount {
            name       = "open-terminal-homes"
            mount_path = "/home"
          }
        }

        volume {
          name = "openwebui-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.openwebui_data.metadata[0].name
          }
        }

        volume {
          name = "open-terminal-homes"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.openwebui_terminal_homes.metadata[0].name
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

resource "kubernetes_service_v1" "openwebui" {
  depends_on = [kubernetes_deployment_v1.openwebui]

  metadata {
    name      = "openwebui"
    namespace = local.namespaces["openwebui"]
    labels = {
      app = "openwebui"
    }
  }

  spec {
    selector = {
      app = "openwebui"
    }

    port {
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

resource "kubernetes_manifest" "openwebui_route" {
  depends_on = [kubernetes_service_v1.openwebui]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "openwebui"
      namespace = local.namespaces["openwebui"]
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.openwebui_host]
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
          name = kubernetes_service_v1.openwebui.metadata[0].name
          port = 8080
        }]
      }]
    }
  }
}

# OpenWebUI stores model visibility independently of environment defaults.
# Rename only the household persona; historical chat payloads stay untouched.
locals {
  openwebui_household_policy_sql = <<-SQL
    BEGIN;
    LOCK TABLE model, access_grant IN SHARE ROW EXCLUSIVE MODE;
    -- Tagged quotes survive Kubernetes command-argument expansion.
    DO $household_policy$
    BEGIN
      IF (SELECT count(*) FROM model WHERE name = 'Family Assistant'
          AND id IN ('moira/frontier', 'moira/strong')) <> 1 THEN
        RAISE EXCEPTION 'Expected exactly one known Family Assistant model';
      END IF;
      IF EXISTS (SELECT 1 FROM model WHERE id = 'moira/strong'
                 AND name <> 'Family Assistant') THEN
        RAISE EXCEPTION 'moira/strong already belongs to another model';
      END IF;
    END $household_policy$;

    -- Preserve the persona owner, capabilities, parameters and other metadata.
    INSERT INTO access_grant
      (id, resource_type, resource_id, principal_type, principal_id, permission, created_at)
    SELECT gen_random_uuid()::text, resource_type, 'moira/strong', principal_type,
           principal_id, permission, created_at
    FROM access_grant
    WHERE resource_type = 'model'
      AND resource_id IN (SELECT id FROM model WHERE name = 'Family Assistant'
                         AND id = 'moira/frontier')
    ON CONFLICT (resource_type, resource_id, principal_type, principal_id, permission)
      DO NOTHING;
    DELETE FROM access_grant WHERE resource_type = 'model'
      AND resource_id IN (SELECT id FROM model WHERE name = 'Family Assistant'
                         AND id = 'moira/frontier');
    UPDATE model
    SET id = 'moira/strong', base_model_id = NULL,
        meta = jsonb_set(meta::jsonb, '{description}',
          to_jsonb('Everyday assistant for study, health, writing, and questions about photos or documents. Routed through Moira strong.'::text))::text,
        updated_at = extract(epoch FROM now())::bigint
    WHERE name = 'Family Assistant'
      AND id IN ('moira/frontier', 'moira/strong');
    INSERT INTO access_grant
      (id, resource_type, resource_id, principal_type, principal_id, permission, created_at)
    VALUES (gen_random_uuid()::text, 'model', 'moira/strong', 'user', '*', 'read',
            extract(epoch FROM now())::bigint)
    ON CONFLICT (resource_type, resource_id, principal_type, principal_id, permission)
      DO NOTHING;

    -- The household persona works in the shared multi-user terminal (its own
    -- home folder per person) and makes Word/PDF files there; display_file
    -- puts the result in the reply with a Download button.
    UPDATE model
    SET meta = jsonb_set(meta::jsonb, '{machineId}', '"open-terminal"'::jsonb)::text,
        params = jsonb_set(coalesce(params::jsonb, '{}'::jsonb), '{system}', to_jsonb(
          'You can make files for people. When someone asks for a Word document or a PDF, '
          || 'write the content as Markdown in a file in your terminal home folder and convert it '
          || 'with pandoc, for example: pandoc notes.md -o notes.docx. For a PDF, make the .docx first '
          || 'and then run: soffice --headless --convert-to pdf notes.docx. Then call display_file on '
          || 'the finished file so the person can download it. Never tell someone you cannot create '
          || 'or attach files.'::text))::text,
        updated_at = extract(epoch FROM now())::bigint
    WHERE id = 'moira/strong' AND name = 'Family Assistant';

    -- Persistent config is disabled, but keep its stored default aligned too.
    INSERT INTO config (key, value, updated_at)
    VALUES ('ui.default_models', '"moira/strong"'::json, extract(epoch FROM now())::bigint)
    ON CONFLICT (key) DO UPDATE
      SET value = EXCLUDED.value, updated_at = EXCLUDED.updated_at;
    -- Only replace explicit household selections; keep all other preferences.
    UPDATE public."user" SET settings = jsonb_set(settings::jsonb, '{ui,models}',
      (SELECT jsonb_agg(CASE WHEN selected = '"moira/frontier"'::jsonb
                            THEN '"moira/strong"'::jsonb ELSE selected END ORDER BY position)
       FROM jsonb_array_elements(settings::jsonb->'ui'->'models') WITH ORDINALITY AS models(selected, position)))::json
    WHERE jsonb_typeof(settings::jsonb->'ui'->'models') = 'array'
      AND settings::jsonb->'ui'->'models' ? 'moira/frontier';
    COMMIT;
  SQL
}

resource "kubernetes_job_v1" "openwebui_household_policy" {
  depends_on = [kubernetes_deployment_v1.openwebui, kubernetes_secret_v1.openwebui_postgres]

  metadata {
    # A changed policy creates a new immutable Job instead of patching its pod.
    name      = "openwebui-household-${substr(sha256(local.openwebui_household_policy_sql), 0, 12)}"
    namespace = local.openwebui_namespace
  }

  spec {
    backoff_limit           = 3
    active_deadline_seconds = 300

    template {
      metadata {
        labels = { app = "openwebui-household-policy", job = "household-policy" }
      }
      spec {
        restart_policy                  = "OnFailure"
        enable_service_links            = false
        automount_service_account_token = false
        security_context {
          run_as_non_root = true
          run_as_user     = 999
          run_as_group    = 999
          seccomp_profile { type = "RuntimeDefault" }
        }
        container {
          name    = "reconcile"
          image   = local.postgres_image
          command = ["psql", "--no-psqlrc", "--set=ON_ERROR_STOP=1", "--command", local.openwebui_household_policy_sql]
          env {
            name  = "PGHOST"
            value = local.postgres_host
          }
          env {
            name  = "PGDATABASE"
            value = local.postgres_db
          }
          env {
            name  = "PGUSER"
            value = local.postgres_user
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.openwebui_postgres.metadata[0].name
                key  = "POSTGRES_PASSWORD"
              }
            }
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }
          resources {
            requests = { cpu = "25m", memory = "32Mi" }
            limits   = { cpu = "100m", memory = "64Mi" }
          }
        }
      }
    }
  }

  wait_for_completion = true
  timeouts { create = "6m" }
  lifecycle {
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}
