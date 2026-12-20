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
#   - Puller -> turmeric-turmeric-ingest:8081 (`X-Edge-Received-At`) is
#     cluster-internal, and Puller -> turmeric-turmeric-api:8082
#     (`/api/v1/internal/edge/snapshot`) uses keyless projected Kubernetes
#     ServiceAccount JWTs (`audience = "turmeric-edge-snapshot"`, 1h rotation)
#     verified against cluster OIDC JWKS (`https://oidc.k8s.home.shdr.ch`)
#     and pinned strictly to `system:serviceaccount:turmeric:aether-edge-telemetry`.
#
# Automatically activates once `core` applies `cloudflare_edge_telemetry.tf`
# and exports `output.edge_telemetry_accounts` (zero manual IDs or toggles).

locals {
  edge_telemetry_accounts = nonsensitive(try(data.terraform_remote_state.core.outputs.edge_telemetry_accounts, {}))
  edge_telemetry_enabled  = length(local.edge_telemetry_accounts) > 0
  edge_telemetry_name     = "aether-edge-telemetry"
  edge_telemetry_image    = "${local.gitlab_registry_host}/so/aether-edge-telemetry@sha256:3d2bbe15006b658cf4d6ccd35185367cc688de2137130dd6943fd3e1e6a72518"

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
      enabled         = true
      interval        = "30s"
      snapshot_path   = "/api/v1/internal/edge/snapshot"
      auth_token_file = "/var/run/secrets/turmeric-snapshot/token"
      sdk_paths       = []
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
          "aether.sh/config-sha" = sha256(yamlencode(local.edge_telemetry_config))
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

          volume_mount {
            name       = "turmeric-snapshot-token"
            mount_path = "/var/run/secrets/turmeric-snapshot"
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

        volume {
          name = "turmeric-snapshot-token"
          projected {
            sources {
              service_account_token {
                path               = "token"
                expiration_seconds = 3600
                audience           = "turmeric-edge-snapshot"
              }
            }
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
            }
          }]
          toPorts = [{ ports = [{ port = "15008", protocol = "TCP" }] }]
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

# Istio Ambient L7 waypoint for `turmeric-turmeric-api` (Service-scoped so
# CNPG Postgres and NATS TCP traffic stay off the L7 proxy).
resource "kubectl_manifest" "turmeric_waypoint" {
  count = local.edge_telemetry_enabled ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "Gateway"
    metadata = {
      name      = "turmeric-waypoint"
      namespace = local.turmeric_namespace
      labels = merge(local.edge_telemetry_labels, {
        "istio.io/waypoint-for" = "service"
      })
    }
    spec = {
      gatewayClassName = "istio-waypoint"
      listeners = [{
        name     = "mesh"
        port     = 15008
        protocol = "HBONE"
      }]
    }
  })
}

# L7 AuthorizationPolicy enforced by `turmeric-waypoint`: denies every caller
# other than `sa/aether-edge-telemetry` from hitting `/api/v1/internal/edge/snapshot`
# while leaving all other Turmeric UI/API/MCP routes untouched.
resource "kubectl_manifest" "turmeric_edge_snapshot_authz" {
  count      = local.edge_telemetry_enabled ? 1 : 0
  depends_on = [kubectl_manifest.turmeric_waypoint]

  yaml_body = yamlencode({
    apiVersion = "security.istio.io/v1"
    kind       = "AuthorizationPolicy"
    metadata = {
      name      = "turmeric-edge-snapshot-deny"
      namespace = local.turmeric_namespace
      labels    = local.edge_telemetry_labels
    }
    spec = {
      targetRefs = [{
        kind  = "Service"
        group = ""
        name  = "turmeric-turmeric-api"
      }]
      action = "DENY"
      rules = [{
        from = [{
          source = {
            notPrincipals = [
              "cluster.local/ns/${local.turmeric_namespace}/sa/${local.edge_telemetry_name}",
            ]
          }
        }]
        to = [{
          operation = {
            paths = [
              "/api/v1/internal/edge/snapshot",
              "/api/v1/internal/edge/snapshot/*",
            ]
          }
        }]
      }]
    }
  })
}

# Temporary permissive ingress policy on `turmeric-turmeric-api` while
# `turmeric-waypoint` image pull (`registry.istio.io/release/proxyv2:1.30.5-distroless`)
# is resolved separately; keeps kubelet probes, Gateway, meridian, and pop healthy
# with zero patch-mode deletes.
resource "kubectl_manifest" "turmeric_api_ingress_netpol" {
  count      = local.edge_telemetry_enabled ? 1 : 0
  depends_on = [kubectl_manifest.turmeric_waypoint]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "turmeric-api-ingress"
      namespace = local.turmeric_namespace
      labels    = local.edge_telemetry_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/instance"  = "turmeric"
          "app.kubernetes.io/component" = "api"
        }
      }
      ingress = [{
        fromEntities = ["all"]
        toPorts = [{
          ports = [
            { port = "8082", protocol = "TCP" },
            { port = "15008", protocol = "TCP" },
          ]
        }]
      }]
    }
  })
}
