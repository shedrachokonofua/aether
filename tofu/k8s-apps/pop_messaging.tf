# =============================================================================
# pop app messaging and search (so/pop docs/db.md)
# =============================================================================
# Jobs, schedules, NATS KV and file events use the `POP_DATA` NATS account
# (k8s-platform events_nats.tf). One account serves every org: pop builds each
# subject from the org and project, and every client has its own narrow NATS
# user. Search goes to Delphi, one collection `pop.<org>.<project>._files` per
# app that has files.

locals {
  # NATS user per client. Same literals in k8s-platform/events_nats.tf.
  pop_data_nats_uris = {
    api      = "spiffe://aether.shdr.ch/nats/pop-data/api"
    origin   = "spiffe://aether.shdr.ch/nats/pop-data/origin"
    postgres = "spiffe://aether.shdr.ch/nats/pop-data/postgres"
  }
  pop_delphi_url = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
  # Delphi reads scanned images here. pop_api_ingress admits only this path.
  pop_delphi_media_base = "http://pop-api-internal.${local.pop_namespace}.svc.cluster.local:8081/internal/media"

  # pg_jetstream needs message schedules and TTLs on POP. allow_msg_schedules
  # cannot be turned off again.
  pop_data_streams = {
    POP = {
      name                = "POP"
      subjects            = ["pop.>"]
      storage             = "file"
      retention           = "limits"
      discard             = "old"
      num_replicas        = 3
      max_bytes           = 256 * 1024 * 1024
      max_msg_size        = 1024 * 1024
      max_age             = 7 * 24 * 3600 * 1000000000
      duplicate_window    = 600 * 1000000000
      allow_atomic        = true
      allow_msg_schedules = true
      allow_msg_ttl       = true
    }
    POP_PREVIEW = {
      name             = "POP_PREVIEW"
      subjects         = ["pop-preview.>"]
      storage          = "file"
      retention        = "limits"
      discard          = "old"
      num_replicas     = 1
      max_bytes        = 64 * 1024 * 1024
      max_msg_size     = 1024 * 1024
      max_age          = 24 * 3600 * 1000000000
      duplicate_window = 120 * 1000000000
    }
  }
}

# Auto-rotated 24h client certs. The step-ca StepIssuer in this namespace comes
# from k8s-platform wasmcloud.tf.
resource "kubectl_manifest" "pop_data_nats_cert" {
  for_each = local.pop_data_nats_uris
  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata   = { name = "pop-data-nats-${each.key}-tls", namespace = local.pop_namespace }
    spec = {
      secretName  = "pop-data-nats-${each.key}-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey  = { algorithm = "ECDSA", size = 256 }
      usages      = ["client auth"]
      commonName  = "pop-data-${each.key}"
      uris        = [each.value]
      issuerRef   = { name = "step-ca", kind = "StepIssuer", group = "certmanager.step.sm" }
    }
  })
}

# Creates or updates the shared streams with the pop host group's data-plane
# identity (wasmcloud-data-tls). Neither functions nor pop create them.
resource "kubernetes_job_v1" "pop_fn_streams" {
  metadata {
    name      = "pop-fn-streams"
    namespace = local.pop_namespace
  }

  spec {
    backoff_limit = 6
    template {
      metadata { labels = { app = "pop-fn-streams" } }
      spec {
        restart_policy       = "OnFailure"
        enable_service_links = false
        container {
          name  = "streams"
          image = "natsio/nats-box:0.18.0"
          command = ["/bin/sh", "-ec", <<-EOT
            api() { nats req --raw --timeout 10s "\$JS.API.STREAM.$1" "$2"; }
            ensure() {
              case "$(api "INFO.$1" '')" in
                *'"err_code":10059'*) op=CREATE ;;
                *) op=UPDATE ;;
              esac
              reply="$(api "$op.$1" "$2")"
              case "$reply" in
                *'"error"'*) echo "$1: $reply" >&2; return 1 ;;
                *'"config"'*) echo "$1: $op done" ;;
                *) echo "$1: no answer from JetStream" >&2; return 1 ;;
              esac
            }
            ensure POP "$POP"
            ensure POP_PREVIEW "$POP_PREVIEW"
          EOT
          ]
          dynamic "env" {
            for_each = local.pop_data_streams
            content {
              name  = env.key
              value = jsonencode(env.value)
            }
          }
          env {
            name  = "NATS_URL"
            value = local.events_nats_url
          }
          env {
            name  = "NATS_CA"
            value = "/data-cert/ca.crt"
          }
          env {
            name  = "NATS_CERT"
            value = "/data-cert/tls.crt"
          }
          env {
            name  = "NATS_KEY"
            value = "/data-cert/tls.key"
          }
          volume_mount {
            name       = "data-cert"
            mount_path = "/data-cert"
            read_only  = true
          }
        }
        volume {
          name = "data-cert"
          secret { secret_name = "wasmcloud-data-tls" }
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
    update = "10m"
  }

  lifecycle {
    # Kyverno owns priorityClassName (see pop_data_role in pop_data.tf).
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

# pop-api asks Delphi for a visitor's own files. Delphi reads the scanned
# images from pop-api (pop_api_ingress).
resource "kubernetes_manifest" "pop_delphi_egress" {
  depends_on = [helm_release.pop]
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-delphi-egress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = { matchLabels = { "k8s:app.kubernetes.io/component" = "api" } }
      egress = [{
        toEndpoints = [{ matchLabels = {
          "k8s:io.kubernetes.pod.namespace" = local.delphi_namespace
          "k8s:app.kubernetes.io/instance"  = "delphi"
        } }]
        toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
      }]
    }
  }
}
