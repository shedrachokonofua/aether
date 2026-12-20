# =============================================================================
# Unified S3 Object Event Bridge (`so/s3-jetstream` in `namespace: events`)
# =============================================================================
# Turns object events from Ceph RGW (push HTTP), SeaweedFS Filer (outbound gRPC
# SubscribeMetadata), and AWS S3 (outbound SQS pull) into normalized, durable,
# deduplicated CloudEvents 1.0 messages on `aether-nats` (`EVENTS` / `STORAGE`).

locals {
  s3_jetstream_vip      = "10.0.3.31"
  s3_jetstream_image    = "registry.gitlab.home.shdr.ch/so/s3-jetstream:9313cf6b26b08f599d9c4cd398569cfe4fe7342d@sha256:b17a98783d610389a387955d82737e75fd5d23615fde7b4fd324aec9a95e7ff1"
  s3_jetstream_port     = 9096
  s3_jetstream_name     = "s3-jetstream"
  s3_jetstream_aws_url  = try(data.terraform_remote_state.core.outputs.aws_s3_jetstream_sqs_queue_url, "")
  s3_jetstream_aws_role = try(data.terraform_remote_state.core.outputs.aws_s3_jetstream_sqs_role_arn, "")
  s3_jetstream_aws_reg  = "us-east-1"
  s3_jetstream_labels = merge(local.events_nats_labels, {
    "app.kubernetes.io/name"     = local.s3_jetstream_name
    "app.kubernetes.io/instance" = local.s3_jetstream_name
  })
}

resource "kubernetes_service_account_v1" "s3_jetstream" {
  depends_on = [module.namespace["events"]]

  metadata {
    name      = local.s3_jetstream_name
    namespace = local.events_ns
    labels    = local.s3_jetstream_labels
  }
}

resource "random_password" "s3_jetstream_ceph_webhook_token" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "s3_jetstream_secrets" {
  depends_on = [module.namespace["events"]]

  metadata {
    name      = "s3-jetstream-secrets"
    namespace = local.events_ns
    labels    = local.s3_jetstream_labels
  }

  data = {
    "ceph-webhook-token" = random_password.s3_jetstream_ceph_webhook_token.result
  }
}

resource "kubectl_manifest" "s3_jetstream_nats_cert" {
  depends_on = [kubectl_manifest.events_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "s3-jetstream-nats-tls"
      namespace = local.events_ns
      labels    = local.s3_jetstream_labels
    }
    spec = {
      secretName  = "s3-jetstream-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "s3-jetstream"
      uris       = [local.events_nats_s3_jetstream_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "kubernetes_config_map_v1" "s3_jetstream_config" {
  depends_on = [module.namespace["events"]]

  metadata {
    name      = "s3-jetstream-config"
    namespace = local.events_ns
    labels    = local.s3_jetstream_labels
  }

  data = {
    "config.yaml" = yamlencode({
      nats = {
        mode             = "nats"
        url              = local.events_nats_url
        stream_name      = "STORAGE"
        subject_prefix   = "storage"
        state_bucket     = "s3_jetstream_state"
        manage_stream    = true
        manage_kv        = true
        replicas         = 3
        max_age          = "720h"
        max_bytes        = 512 * local.events_nats_mib
        duplicate_window = "5m"
        publish_timeout  = "10s"
        tls = {
          enabled   = true
          ca_file   = "/etc/s3-jetstream/ca/ca.crt"
          cert_file = "/etc/s3-jetstream/tls/tls.crt"
          key_file  = "/etc/s3-jetstream/tls/tls.key"
        }
      }
      http = {
        listen_addr    = "0.0.0.0:${local.s3_jetstream_port}"
        max_body_bytes = 1048576
        read_timeout   = "10s"
        write_timeout  = "15s"
      }
      sources = [
        {
          name            = "ceph"
          provider        = "ceph"
          enabled         = true
          source_uri      = "https://s3.home.shdr.ch"
          include_removed = true
          # Ceph RGW rejects HTTP basic credentials in cleartext by default;
          # s3_jetstream_network_policy restricts ingress strictly to the 3 RGW
          # hosts (trinity/smith/neo) with externalTrafficPolicy=Local.
          auth = {
            mode = "none"
          }
        },
        {
          name            = "seaweedfs"
          provider        = "seaweedfs-filer"
          enabled         = true
          source_uri      = "https://s3.seaweed.home.shdr.ch"
          include_removed = true
          seaweedfs_filer = {
            address        = "10.0.2.11:18888"
            buckets_prefix = "/buckets"
            path_prefix    = "/buckets"
            initial_since  = "now"
            tls            = false
            min_backoff    = "1s"
            max_backoff    = "30s"
          }
        },
        {
          name            = "aws"
          provider        = "sqs"
          enabled         = true
          source_uri      = "https://s3.${local.s3_jetstream_aws_reg}.amazonaws.com"
          include_removed = true
          sqs = {
            queue_url                = local.s3_jetstream_aws_url != "" ? local.s3_jetstream_aws_url : "https://sqs.${local.s3_jetstream_aws_reg}.amazonaws.com/000000000000/aether-s3-jetstream"
            region                   = local.s3_jetstream_aws_reg
            role_arn                 = local.s3_jetstream_aws_role
            web_identity_token_file  = "/var/run/secrets/tokens/keycloak"
            token_exchange_url       = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
            token_exchange_client_id = "s3-jetstream"
            max_messages             = 10
            wait_time_seconds        = 20
          }
        },
      ]
      log = {
        level  = "info"
        format = "json"
      }
    })
  }
}

resource "kubernetes_deployment_v1" "s3_jetstream" {
  depends_on = [
    helm_release.aether_nats,
    kubectl_manifest.s3_jetstream_nats_cert,
    kubernetes_config_map_v1.s3_jetstream_config,
    kubernetes_secret_v1.s3_jetstream_secrets,
    kubernetes_config_map_v1.events_step_ca_root,
  ]

  metadata {
    name      = local.s3_jetstream_name
    namespace = local.events_ns
    labels    = local.s3_jetstream_labels
  }

  spec {
    replicas = 1

    # Single active follower avoids duplicate cursor updates.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name"     = local.s3_jetstream_name
        "app.kubernetes.io/instance" = local.s3_jetstream_name
      }
    }

    template {
      metadata {
        labels = local.s3_jetstream_labels
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.s3_jetstream_config.data["config.yaml"])
        }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.s3_jetstream.metadata[0].name
        priority_class_name  = local.aether_priority_classes.platform
        node_selector = {
          "kubernetes.io/arch" = "amd64"
        }

        security_context {
          fs_group        = 65532
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = local.s3_jetstream_name
          image = local.s3_jetstream_image
          args  = ["serve", "-config", "/etc/s3-jetstream/config/config.yaml"]

          env {
            name = "POD_NAME"
            value_from {
              field_ref {
                field_path = "metadata.name"
              }
            }
          }
          env {
            name = "POD_NAMESPACE"
            value_from {
              field_ref {
                field_path = "metadata.namespace"
              }
            }
          }
          env {
            name = "NODE_NAME"
            value_from {
              field_ref {
                field_path = "spec.nodeName"
              }
            }
          }
          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "k8s.pod.name=$(POD_NAME),k8s.namespace.name=$(POD_NAMESPACE),k8s.node.name=$(NODE_NAME)"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_PROTOCOL"
            value = "http/protobuf"
          }
          env {
            name  = "OTEL_SERVICE_NAME"
            value = local.s3_jetstream_name
          }
          env {
            name  = "DEPLOYMENT_ENVIRONMENT"
            value = "production"
          }

          port {
            name           = "http"
            container_port = local.s3_jetstream_port
            protocol       = "TCP"
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities {
              drop = ["ALL"]
            }
            seccomp_profile {
              type = "RuntimeDefault"
            }
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "32Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = "http"
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/s3-jetstream/config"
            read_only  = true
          }
          volume_mount {
            name       = "secrets"
            mount_path = "/etc/s3-jetstream/secrets"
            read_only  = true
          }
          volume_mount {
            name       = "nats-ca"
            mount_path = "/etc/s3-jetstream/ca"
            read_only  = true
          }
          volume_mount {
            name       = "nats-tls"
            mount_path = "/etc/s3-jetstream/tls"
            read_only  = true
          }
          volume_mount {
            name       = "tokens"
            mount_path = "/var/run/secrets/tokens"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.s3_jetstream_config.metadata[0].name
          }
        }
        volume {
          name = "secrets"
          secret {
            secret_name  = kubernetes_secret_v1.s3_jetstream_secrets.metadata[0].name
            default_mode = "0440"
          }
        }
        volume {
          name = "nats-ca"
          config_map {
            name = kubernetes_config_map_v1.events_step_ca_root.metadata[0].name
          }
        }
        volume {
          name = "nats-tls"
          secret {
            secret_name  = "s3-jetstream-nats-tls"
            default_mode = "0440"
          }
        }
        volume {
          name = "tokens"
          projected {
            sources {
              service_account_token {
                audience           = "https://auth.shdr.ch/realms/aether"
                expiration_seconds = 600
                path               = "keycloak"
              }
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "s3_jetstream" {
  depends_on = [
    kubernetes_deployment_v1.s3_jetstream,
    kubernetes_manifest.cilium_ip_pool,
  ]

  metadata {
    name      = local.s3_jetstream_name
    namespace = local.events_ns
    labels    = local.s3_jetstream_labels
    annotations = {
      "io.cilium/lb-ipam-ips" = local.s3_jetstream_vip
    }
  }

  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Local"

    selector = {
      "app.kubernetes.io/name"     = local.s3_jetstream_name
      "app.kubernetes.io/instance" = local.s3_jetstream_name
    }

    port {
      name        = "http"
      port        = local.s3_jetstream_port
      target_port = "http"
      protocol    = "TCP"
    }
  }
}

resource "kubernetes_manifest" "s3_jetstream_network_policy" {
  depends_on = [
    helm_release.cilium,
    kubernetes_deployment_v1.s3_jetstream,
    kubernetes_manifest.cilium_cluster_baseline_network,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.s3_jetstream_name
      namespace = local.events_ns
      labels    = local.s3_jetstream_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name"     = local.s3_jetstream_name
          "app.kubernetes.io/instance" = local.s3_jetstream_name
        }
      }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          # OTel cluster collector scraping /metrics on :9096.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.s3_jetstream_port), protocol = "TCP" }]
          }]
        },
        {
          # Ceph RGW hosts ONLY (trinity 192.168.2.202, smith 192.168.2.204,
          # neo 192.168.2.205) posting persistent HTTP bucket notifications to
          # http://10.0.3.31:9096/webhooks/ceph (externalTrafficPolicy=Local
          # preserves exact client source IP).
          fromCIDR = [
            "192.168.2.202/32",
            "192.168.2.204/32",
            "192.168.2.205/32",
          ]
          toPorts = [{
            ports = [{ port = tostring(local.s3_jetstream_port), protocol = "TCP" }]
          }]
        },
      ]
      egress = [
        {
          # Intra-namespace publish to aether-nats (:4222).
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.events_ns
              "app.kubernetes.io/name"      = "nats"
              "app.kubernetes.io/instance"  = "aether-nats"
            }
          }]
          toPorts = [{
            ports = [{ port = "4222", protocol = "TCP" }]
          }]
        },
        {
          # SeaweedFS Filer gRPC SubscribeMetadata (10.0.2.11:18888).
          toCIDR = ["10.0.2.11/32"]
          toPorts = [{
            ports = [{ port = "18888", protocol = "TCP" }]
          }]
        },
        {
          # OTLP/HTTP trace export to the node-local OTel collector daemonset (:4318).
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-daemonset"
              "component"                   = "agent-collector"
            }
          }]
          toPorts = [{
            ports = [{ port = "4318", protocol = "TCP" }]
          }]
        },
        {
          # Keycloak federated-jwt token exchange (split-horizon auth.shdr.ch -> Caddy 10.0.2.2).
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
        {
          # Outbound HTTPS for AWS STS/SQS and future remote S3 pull/poll sources.
          toEntities = ["world"]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}
