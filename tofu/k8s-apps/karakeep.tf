# =============================================================================
# Karakeep — Bookmark Manager (formerly Hoarder)
# =============================================================================
# Stack: main app + headless Chrome (for previews) + Meilisearch.
#
# Data migration:
#   data-default-hoarder-xlt9m2 (_data/karakeep.db sqlite) → karakeep-data PVC
#   meilisearch-default-hoarder-xlt9m2 → karakeep-meilisearch PVC
#
# Settings fix: OPENAI_BASE_URL was pointing at litellm.d.home.shdr.ch
# (a Dokploy service now dead). Updated to litellm.home.shdr.ch below.
#
# Required sops keys:
#   karakeep.nextauth_secret   (NEXTAUTH_SECRET — 32+ char random string)
#   karakeep.meili_master_key  (MEILI_MASTER_KEY — 32+ char random string)
#   litellm.virtual_keys.karakeep (OPENAI_API_KEY for LiteLLM)


resource "random_password" "karakeep_nextauth_secret" {
  length  = 32
  special = false
}

resource "random_password" "karakeep_meili_master_key" {
  length  = 32
  special = false
}

locals {
  karakeep_image = "ghcr.io/karakeep-app/karakeep:0.36.0@sha256:b6edd18580d4db13093fcddc6cd1fafc9787524a265c4060352f34c91ca8c9d2"
  # Karakeep's own Chrome image (the `release` tag at 0.34.1): Google Chrome on
  # amd64, Debian Chromium on arm64, DevTools forwarded to :9222 by socat.
  karakeep_chrome_image = "ghcr.io/karakeep-app/karakeep-chrome:158.0.8127.88-r2@sha256:c3c6c4c0ec25cc0a843bbf3bc92f51f6c4ba0bbf2bbcbef97854fc83cf88196d"
  karakeep_meili_image  = "getmeili/meilisearch:v1.13.3"

  karakeep_host = "karakeep.home.shdr.ch"

  karakeep_port        = 3000
  karakeep_chrome_port = 9222
  karakeep_meili_port  = 7700

  karakeep_ns            = local.namespaces["karakeep"]
  karakeep_labels        = { app = "karakeep" }
  karakeep_chrome_labels = { app = "karakeep-chrome" }
  karakeep_meili_labels  = { app = "karakeep-meilisearch" }
}

resource "kubernetes_persistent_volume_claim_v1" "karakeep_data" {
  metadata {
    name      = "karakeep-data"
    namespace = local.karakeep_ns
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources { requests = { storage = "10Gi" } }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_persistent_volume_claim_v1" "karakeep_meilisearch" {
  metadata {
    name      = "karakeep-meilisearch"
    namespace = local.karakeep_ns
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources { requests = { storage = "5Gi" } }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_secret_v1" "karakeep_env" {
  metadata {
    name      = "karakeep-env"
    namespace = local.karakeep_ns
    labels    = local.karakeep_labels
  }

  data = {
    NEXTAUTH_SECRET     = random_password.karakeep_nextauth_secret.result
    MEILI_MASTER_KEY    = random_password.karakeep_meili_master_key.result
    OPENAI_API_KEY      = local.secrets["litellm.virtual_keys.karakeep"]
    OAUTH_CLIENT_SECRET = local.karakeep_oauth_client_secret
  }
}

# Meilisearch
resource "kubernetes_deployment_v1" "karakeep_meilisearch" {
  depends_on = [kubernetes_persistent_volume_claim_v1.karakeep_meilisearch]
  metadata {
    name      = "karakeep-meilisearch"
    namespace = local.karakeep_ns
    labels    = local.karakeep_meili_labels
  }
  spec {
    replicas               = 1
    revision_history_limit = 0 # Remove old ReplicaSets holding literal secret values after rollout.
    strategy { type = "Recreate" }
    selector { match_labels = local.karakeep_meili_labels }
    template {
      metadata {
        labels = local.karakeep_meili_labels
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(kubernetes_secret_v1.karakeep_env.data["MEILI_MASTER_KEY"]))
        }
      }
      spec {
        enable_service_links = false
        container {
          name  = "meilisearch"
          image = local.karakeep_meili_image
          env {
            name = "MEILI_MASTER_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.karakeep_env.metadata[0].name
                key  = "MEILI_MASTER_KEY"
              }
            }
          }
          env {
            name  = "MEILI_NO_ANALYTICS"
            value = "true"
          }
          port { container_port = local.karakeep_meili_port }
          volume_mount {
            name       = "data"
            mount_path = "/meili_data"
          }
          # The 2Gi limit was OOM relief for a Meilisearch crash loop. 2026-11-24:
          # no restarts in 30 days and a 30-day peak working set of 82Mi, so the
          # request drops from 1Gi; the limit stays.
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1", memory = "2Gi" }
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = local.karakeep_meili_port
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
        }
        volume {
          name = "data"
          persistent_volume_claim { claim_name = kubernetes_persistent_volume_claim_v1.karakeep_meilisearch.metadata[0].name }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "karakeep_meilisearch" {
  metadata {
    name      = "karakeep-meilisearch"
    namespace = local.karakeep_ns
    labels    = local.karakeep_meili_labels
  }
  spec {
    selector = local.karakeep_meili_labels
    port {
      port        = local.karakeep_meili_port
      target_port = local.karakeep_meili_port
    }
  }
}

# Headless Chrome for link previews
resource "kubernetes_deployment_v1" "karakeep_chrome" {
  metadata {
    name      = "karakeep-chrome"
    namespace = local.karakeep_ns
    labels    = local.karakeep_chrome_labels
  }
  spec {
    replicas = 1
    selector { match_labels = local.karakeep_chrome_labels }
    template {
      metadata { labels = local.karakeep_chrome_labels }
      spec {
        enable_service_links = false
        # Compose's `init: true`: the pause container reaps the entrypoint's
        # socat children, since Chrome runs as PID 1 of its container.
        share_process_namespace = true
        container {
          name  = "chrome"
          image = local.karakeep_chrome_image
          # The entrypoint supplies --no-sandbox and the DevTools address/port;
          # overriding the port breaks its 9222 forwarder.
          args = [
            "--disable-gpu",
            "--disable-dev-shm-usage",
            "--hide-scrollbars",
            "--disable-blink-features=AutomationControlled",
            "--window-size=1440,900",
          ]
          port { container_port = local.karakeep_chrome_port }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1", memory = "1Gi" }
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

resource "kubernetes_service_v1" "karakeep_chrome" {
  metadata {
    name      = "karakeep-chrome"
    namespace = local.karakeep_ns
    labels    = local.karakeep_chrome_labels
  }
  spec {
    selector = local.karakeep_chrome_labels
    port {
      port        = local.karakeep_chrome_port
      target_port = local.karakeep_chrome_port
    }
  }
}

# Karakeep main app
resource "kubernetes_deployment_v1" "karakeep" {
  depends_on = [
    kubernetes_service_v1.karakeep_meilisearch,
    kubernetes_service_v1.karakeep_chrome,
    kubernetes_persistent_volume_claim_v1.karakeep_data,
  ]
  metadata {
    name      = "karakeep"
    namespace = local.karakeep_ns
    labels    = local.karakeep_labels
  }
  spec {
    replicas               = 1
    revision_history_limit = 0 # Remove old ReplicaSets holding literal secret values after rollout.
    strategy { type = "Recreate" }
    selector { match_labels = local.karakeep_labels }
    template {
      metadata {
        labels = local.karakeep_labels
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.karakeep_env.data)))
        }
      }
      spec {
        enable_service_links = false
        container {
          name  = "karakeep"
          image = local.karakeep_image

          env {
            name = "NEXTAUTH_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.karakeep_env.metadata[0].name
                key  = "NEXTAUTH_SECRET"
              }
            }
          }
          env {
            name  = "NEXTAUTH_URL"
            value = "https://${local.karakeep_host}"
          }
          env {
            name  = "MEILI_ADDR"
            value = "http://karakeep-meilisearch.${local.karakeep_ns}.svc.cluster.local:${local.karakeep_meili_port}"
          }
          env {
            name = "MEILI_MASTER_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.karakeep_env.metadata[0].name
                key  = "MEILI_MASTER_KEY"
              }
            }
          }
          env {
            name  = "BROWSER_WEB_URL"
            value = "http://karakeep-chrome.${local.karakeep_ns}.svc.cluster.local:${local.karakeep_chrome_port}"
          }
          env {
            name = "OPENAI_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.karakeep_env.metadata[0].name
                key  = "OPENAI_API_KEY"
              }
            }
          }
          env {
            name  = "OPENAI_BASE_URL"
            value = "https://litellm.home.shdr.ch/v1"
          }
          env {
            name  = "INFERENCE_TEXT_MODEL"
            value = "aether/mistral-5-nano"
          }
          env {
            name  = "INFERENCE_IMAGE_MODEL"
            value = "aether/qwen4-35b-a3b"
          }
          env {
            name  = "EMBEDDING_TEXT_MODEL"
            value = "gemini-embedding-exp-03-07"
          }
          env {
            name  = "INFERENCE_CONTEXT_LENGTH"
            value = "32000"
          }
          env {
            name  = "INFERENCE_ENABLE_AUTO_SUMMARIZATION"
            value = "true"
          }
          env {
            name  = "DATA_DIR"
            value = "/data"
          }
          env {
            name  = "OCR_USE_LLM"
            value = "true"
          }
          env {
            name  = "CRAWLER_STORE_SCREENSHOT"
            value = "true"
          }
          env {
            name  = "CRAWLER_FULL_PAGE_SCREENSHOT"
            value = "true"
          }
          env {
            name  = "CRAWLER_FULL_PAGE_ARCHIVE"
            value = "true"
          }
          env {
            name  = "CRAWLER_VIDEO_DOWNLOAD"
            value = "true"
          }
          env {
            name  = "OAUTH_WELLKNOWN_URL"
            value = "${local.oidc_issuer_url}/.well-known/openid-configuration"
          }
          env {
            name  = "OAUTH_CLIENT_ID"
            value = "karakeep"
          }
          env {
            name = "OAUTH_CLIENT_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.karakeep_env.metadata[0].name
                key  = "OAUTH_CLIENT_SECRET"
              }
            }
          }
          env {
            name  = "OAUTH_PROVIDER_NAME"
            value = "Aether"
          }
          env {
            name  = "OAUTH_SCOPE"
            value = "openid email profile"
          }
          env {
            name  = "DISABLE_PASSWORD_AUTH"
            value = "true"
          }

          port {
            container_port = local.karakeep_port
            name           = "http"
          }

          volume_mount {
            name       = "data"
            mount_path = "/data"
          }

          # 4Gi (was 2): 0.34.1 OOMKilled at 2Gi within 20 minutes of the
          # upgrade (2026-11-02) while draining the crawl/parse/archive queue.
          resources {
            requests = { cpu = "100m", memory = "1.5Gi" }
            limits   = { cpu = "2", memory = "4Gi" }
          }

          readiness_probe {
            http_get {
              path = "/"
              port = local.karakeep_port
            }
            initial_delay_seconds = 20
            period_seconds        = 15
          }
        }
        volume {
          name = "data"
          persistent_volume_claim { claim_name = kubernetes_persistent_volume_claim_v1.karakeep_data.metadata[0].name }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "karakeep" {
  metadata {
    name      = "karakeep"
    namespace = local.karakeep_ns
    labels    = local.karakeep_labels
  }
  spec {
    selector = local.karakeep_labels
    port {
      port        = local.karakeep_port
      target_port = local.karakeep_port
      name        = "http"
    }
  }
}

resource "kubernetes_manifest" "karakeep_route" {
  depends_on = [kubernetes_service_v1.karakeep]
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "karakeep", namespace = local.karakeep_ns }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default" }]
      hostnames  = [local.karakeep_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{ name = "karakeep", port = local.karakeep_port }]
      }]
    }
  }
}
