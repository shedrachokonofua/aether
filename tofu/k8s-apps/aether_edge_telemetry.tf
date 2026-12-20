# =============================================================================
# aether-edge-telemetry — Outbound Cloudflare Puller (so/aether-edge-telemetry)
# =============================================================================
# Single Deployment inside the `turmeric` namespace that leases buffered
# Turmeric replays/events and OTLP batches outbound over HTTPS from every
# configured Cloudflare Pull Queue (+ R2 v4 REST spill), forwards them to
# cluster-internal sinks, and syncs active Turmeric edge/config payloads to
# Cloudflare KV and immutable SDK bundles to R2 every 30s.
#
# Secret model (1 scoped CF API token per CF account, 0 cluster secrets):
#   - Product Workers reach the private aether-edge-telemetry Worker via CF
#     Service Binding (`TELEMETRY_EDGE`) — zero public DNS, zero token.
#   - Puller -> CF Queue + KV + R2 uses ONE scoped Bearer token per account
#     (Queues Write, KV Storage Write, R2 Storage Write) stored in OpenBao.
#   - Puller -> turmeric-turmeric-ingest:8081 (`X-Edge-Received-At`) and
#     turmeric-turmeric-api:8082 (`/api/v1/internal/edge/snapshot`) are
#     authorized strictly by Istio Ambient mTLS + AuthorizationPolicy +
#     CiliumNetworkPolicy (no shared static secrets).
#
# Automatically activates once `core` applies `cloudflare_edge_telemetry.tf`
# and exports `output.edge_telemetry_accounts` (zero manual IDs or toggles).
#
# Before enabling `TURMERIC_TRUST_EDGE_RECEIVED_AT=1` /
# `TURMERIC_ENABLE_EDGE_SNAPSHOT=1` on Turmeric, enroll `turmeric` in Istio
# Ambient mTLS with an L7 waypoint policy scoped to `/api/v1/internal/edge/snapshot`.

locals {
  edge_telemetry_accounts = nonsensitive(try(data.terraform_remote_state.core.outputs.edge_telemetry_accounts, {}))
  edge_telemetry_enabled  = length(local.edge_telemetry_accounts) > 0
  edge_telemetry_name     = "aether-edge-telemetry"
  edge_telemetry_image    = "${local.gitlab_registry_host}/so/aether-edge-telemetry@sha256:474e2d8e9fa0b5af4a92126f44e0197b792394876899dbd07c9a5ef241394977"

  edge_telemetry_labels = {
    "app.kubernetes.io/name"       = "aether-edge-telemetry"
    "app.kubernetes.io/part-of"    = "turmeric"
    "app.kubernetes.io/managed-by" = "opentofu"
  }

  edge_telemetry_config = {
    listen_addr          = ":8080"
    otlp_traces_endpoint = local.turmeric_otel_endpoint
    sinks = {
      turmeric_url     = "http://turmeric-turmeric-ingest.${local.turmeric_namespace}.svc.cluster.local:8081"
      turmeric_api_url = "http://turmeric-turmeric-api.${local.turmeric_namespace}.svc.cluster.local:8082"
      otlp_url         = local.turmeric_otel_endpoint
      request_timeout  = "15s"
    }
    sync = {
      enabled       = true
      interval      = "30s"
      snapshot_path = "/api/v1/internal/edge/snapshot"
      sdk_paths     = []
    }
    accounts = [
      for name, acc in local.edge_telemetry_accounts : {
        name                  = name
        account_id            = acc.account_id
        queue_id              = acc.queue_id
        kv_namespace_id       = acc.kv_namespace_id
        r2_bucket             = acc.r2_bucket
        api_token_env         = acc.api_token_env
        turmeric_projects     = []
        batch_size            = 25
        visibility_timeout_ms = 60000
        max_in_flight         = 4
        empty_poll_interval   = "2s"
      }
    ]
  }
}

resource "kubernetes_service_account_v1" "edge_telemetry" {
  count = local.edge_telemetry_enabled ? 1 : 0

  metadata {
    name      = local.edge_telemetry_name
    namespace = local.turmeric_namespace
    labels    = local.edge_telemetry_labels
  }
}

resource "kubernetes_config_map_v1" "edge_telemetry" {
  count = local.edge_telemetry_enabled ? 1 : 0

  metadata {
    name      = "${local.edge_telemetry_name}-config"
    namespace = local.turmeric_namespace
    labels    = local.edge_telemetry_labels
  }

  data = {
    "config.yaml" = yamlencode(local.edge_telemetry_config)
  }
}

resource "kubectl_manifest" "edge_telemetry_secret" {
  count = local.edge_telemetry_enabled ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.edge_telemetry_name}-tokens"
      namespace = local.turmeric_namespace
      labels    = local.edge_telemetry_labels
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "openbao"
        kind = "SecretStore"
      }
      target = {
        name           = "${local.edge_telemetry_name}-tokens"
        creationPolicy = "Owner"
      }
      data = [
        for _, acc in local.edge_telemetry_accounts : {
          secretKey = acc.api_token_env
          remoteRef = {
            key      = "aether/kubernetes/turmeric/edge-telemetry"
            property = acc.openbao_property
          }
        }
      ]
    }
  })
}

resource "kubernetes_service_v1" "edge_telemetry" {
  count = local.edge_telemetry_enabled ? 1 : 0

  metadata {
    name      = local.edge_telemetry_name
    namespace = local.turmeric_namespace
    labels    = local.edge_telemetry_labels
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = local.edge_telemetry_name
    }
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

resource "kubernetes_deployment_v1" "edge_telemetry" {
  count = local.edge_telemetry_enabled ? 1 : 0

  depends_on = [
    kubernetes_config_map_v1.edge_telemetry,
    kubectl_manifest.edge_telemetry_secret,
    kubernetes_secret_v1.turmeric_registry,
  ]

  metadata {
    name      = local.edge_telemetry_name
    namespace = local.turmeric_namespace
    labels    = local.edge_telemetry_labels
  }

  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = local.edge_telemetry_name
      }
    }

    template {
      metadata {
        labels = local.edge_telemetry_labels
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "8080"
          "prometheus.io/path"   = "/metrics"
        }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.edge_telemetry[0].metadata[0].name
        image_pull_secrets {
          name = kubernetes_secret_v1.turmeric_registry.metadata[0].name
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          fs_group        = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = local.edge_telemetry_name
          image = local.edge_telemetry_image
          args  = ["-config", "/etc/edge-telemetry/config.yaml"]

          port {
            name           = "http"
            container_port = 8080
          }

          env_from {
            secret_ref {
              name = "${local.edge_telemetry_name}-tokens"
            }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/edge-telemetry"
            read_only  = true
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "32Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "128Mi"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.edge_telemetry[0].metadata[0].name
          }
        }
      }
    }
  }
}

# Restrict outbound egress to Cloudflare HTTPS APIs + cluster-internal sinks.
resource "kubectl_manifest" "edge_telemetry_netpol" {
  count = local.edge_telemetry_enabled ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.edge_telemetry_name
      namespace = local.turmeric_namespace
      labels    = local.edge_telemetry_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name" = local.edge_telemetry_name
        }
      }
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                         = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [{ port = "53", protocol = "ANY" }]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.turmeric_namespace
              "app.kubernetes.io/component"     = "ingest"
            }
          }]
          toPorts = [{ ports = [{ port = "8081", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.turmeric_namespace
              "app.kubernetes.io/component"     = "api"
            }
          }]
          toPorts = [{ ports = [{ port = "8082", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "observability"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        {
          toFQDNs = [{ matchName = "api.cloudflare.com" }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  })
}

# NOTE: Do NOT attach a bare L4 `ALLOW` AuthorizationPolicy on
# `app.kubernetes.io/component = api` port 8082 — in Istio that implicitly
# denies Gateway/UI/MCP traffic to turmeric-api. Enforce path-level isolation
# for `/api/v1/internal/edge/snapshot` using an Istio L7 waypoint proxy
# (`security.istio.io/v1` AuthorizationPolicy targeting the waypoint with
# `action: DENY` when `paths: ["/api/v1/internal/edge/snapshot"]` and
# `notPrincipals: ["cluster.local/ns/${local.turmeric_namespace}/sa/${local.edge_telemetry_name}"]`)
# before setting `TURMERIC_ENABLE_EDGE_SNAPSHOT=1`.
