# =============================================================================
# osprey — upstream package intelligence & version-pinned docs MCP server
# =============================================================================
# Sibling repo ../osprey (GitLab so/osprey) owns the Go binary, Dockerfile,
# and multi-arch image pushed to registry.gitlab.home.shdr.ch/so/osprey:latest
# (rolled automatically by aether-k8s-roller).
#
# Storage: single-instance CNPG aether-postgres:19.0 (`osprey-cnpg`, backup=none
# because all cached upstream metadata/docs are rebuildable). Uses pg_ttl_index
# for expiry, pg_lattice for heterogeneous artifact JSONB, and pg_delphi +
# pg_jetstream to stream osprey_sources & osprey_doc_chunks into Delphi
# (`osprey.sources`, `osprey.docs`) over keyless step-ca mTLS NATS.
#
# Search: offloaded to Delphi (`osprey.*`) via projected Kubernetes
# ServiceAccount JWT (`audience: delphi`), strictly fail-closed to `osprey.`.
#
# Security: zero arbitrary URLs, strict identifier regex before discovery,
# dial-time IPv4/IPv6 SSRF guard, cross-host CDN Auth stripping, ArtifactHub
# dynamic Helm repo verification, and pod-scoped CiliumNetworkPolicies on both
# `osprey` and `osprey-cnpg` (zero internet egress from Postgres).

locals {
  osprey_ns     = local.namespaces["osprey"]
  osprey_port   = 8020
  osprey_labels = { app = "osprey" }
  osprey_image  = "${local.gitlab_registry_host}/so/osprey:latest"

  osprey_cnpg               = "osprey-cnpg"
  osprey_database           = "osprey"
  osprey_database_user      = "osprey"
  osprey_cnpg_app_secret    = "osprey-cnpg-app"
  osprey_pg_delphi_nats_uri = "spiffe://aether.shdr.ch/nats/delphi/source/osprey"

  osprey_delphi_url  = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
  osprey_searxng_url = "http://searxng.${local.searxng_ns}.svc.cluster.local:${local.searxng_port}"
  osprey_litellm_url = "http://litellm.${local.litellm_ns}.svc.cluster.local:4000"
  osprey_otlp_ep     = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4318"
}

# --- ServiceAccount (zero Kubernetes RBAC, projected Delphi JWT only) --------

resource "kubernetes_service_account_v1" "osprey" {
  metadata {
    name      = "osprey"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
  }
  automount_service_account_token = false
}

# --- Secrets -----------------------------------------------------------------

resource "kubernetes_secret_v1" "osprey_gitlab_registry" {
  metadata {
    name      = "osprey-gitlab-registry"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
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

resource "random_password" "osprey_database_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "osprey_cnpg_app" {
  metadata {
    name      = local.osprey_cnpg_app_secret
    namespace = local.osprey_ns
    labels    = local.osprey_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.osprey_database_user
    password = random_password.osprey_database_password.result
  }
}

resource "kubernetes_secret_v1" "osprey_env" {
  metadata {
    name      = "osprey-env"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
  }

  type = "Opaque"
  data = {
    OSPREY_DATABASE_URL = "postgres://${local.osprey_database_user}:${random_password.osprey_database_password.result}@${local.osprey_cnpg}-rw.${local.osprey_ns}.svc.cluster.local:5432/${local.osprey_database}?sslmode=disable"
    OSPREY_GITHUB_TOKEN = try(local.secrets["renovate.github_token"], "")
    OSPREY_LITELLM_KEY  = try(local.secrets["litellm.virtual_keys.osprey"], "")
  }
}

# --- step-ca issuer & 24h auto-rotated NATS mTLS cert for pg_jetstream -------

resource "kubernetes_secret_v1" "osprey_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "osprey_step_issuer" {
  depends_on = [kubernetes_secret_v1.osprey_step_ca_provisioner]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.osprey_ns
      labels    = local.osprey_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.osprey_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.osprey_ns
        }
      }
    }
  })
}

resource "kubectl_manifest" "osprey_pg_delphi_nats_cert" {
  depends_on = [kubectl_manifest.osprey_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "osprey-pg-delphi-nats-tls"
      namespace = local.osprey_ns
      labels    = local.osprey_labels
    }
    spec = {
      secretName  = "osprey-pg-delphi-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "osprey-pg-delphi"
      uris       = [local.osprey_pg_delphi_nats_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# --- Postgres 19 (CNPG aether-postgres:19.0, rebuildable cache) --------------

resource "kubectl_manifest" "osprey_cnpg_cluster" {
  depends_on = [
    kubernetes_secret_v1.osprey_cnpg_app,
    kubernetes_secret_v1.osprey_gitlab_registry,
    kubectl_manifest.osprey_pg_delphi_nats_cert,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.osprey_cnpg
      namespace = local.osprey_ns
      labels    = local.osprey_labels
    }
    spec = merge({
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = false
      imageName            = local.aether_postgres_images["osprey"]
      imagePullSecrets     = [{ name = kubernetes_secret_v1.osprey_gitlab_registry.metadata[0].name }]
      projectedVolumeTemplate = {
        defaultMode = 288
        sources = [{
          secret = {
            name = "osprey-pg-delphi-nats-tls"
            items = [
              { key = "tls.crt", path = "nats/tls.crt" },
              { key = "tls.key", path = "nats/tls.key" },
              { key = "ca.crt", path = "nats/ca.crt" },
            ]
          }
        }]
      }
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { cpu = "1000m", memory = "2Gi" }
      }
      storage = {
        size         = "5Gi"
        storageClass = local.cnpg_storage_class
      }
      bootstrap = {
        initdb = {
          database = local.osprey_database
          owner    = local.osprey_database_user
          secret   = { name = local.osprey_cnpg_app_secret }
          postInitApplicationSQL = [
            "CREATE EXTENSION IF NOT EXISTS pg_trgm",
            "CREATE EXTENSION IF NOT EXISTS pg_ttl_index",
            "CREATE EXTENSION IF NOT EXISTS pg_lattice",
            "CREATE EXTENSION IF NOT EXISTS pg_delphi CASCADE",
            "GRANT jetstream_publisher TO ${local.osprey_database_user}",
            "INSERT INTO jetstream.role_subjects (role_name, subject_prefix) VALUES ('${local.osprey_database_user}', 'delphi.ingest.osprey'), ('${local.osprey_database_user}', 'delphi.control.osprey') ON CONFLICT DO NOTHING",
          ]
        }
      }
    }, local.pg19_cluster_overrides["osprey"])
  })
}

# --- Osprey Deployment & Service (stateless, zero PVC) -----------------------

resource "kubernetes_deployment_v1" "osprey" {
  depends_on = [
    kubectl_manifest.osprey_cnpg_cluster,
    kubernetes_secret_v1.osprey_gitlab_registry,
    kubernetes_secret_v1.osprey_env,
    kubernetes_manifest.osprey_network,
  ]

  metadata {
    name      = "osprey"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "RollingUpdate"
    }

    selector {
      match_labels = local.osprey_labels
    }

    template {
      metadata {
        labels = merge(local.osprey_labels, {
          "aether.sh/arm-ok" = "true"
        })
      }

      spec {
        service_account_name            = kubernetes_service_account_v1.osprey.metadata[0].name
        enable_service_links            = false
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.osprey_gitlab_registry.metadata[0].name
        }

        container {
          name              = "osprey"
          image             = local.osprey_image
          image_pull_policy = "Always"

          port {
            container_port = local.osprey_port
            name           = "http"
          }

          env {
            name  = "OSPREY_LISTEN_ADDR"
            value = ":${local.osprey_port}"
          }
          env {
            name = "OSPREY_DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.osprey_env.metadata[0].name
                key  = "OSPREY_DATABASE_URL"
              }
            }
          }
          env {
            name = "OSPREY_GITHUB_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.osprey_env.metadata[0].name
                key  = "OSPREY_GITHUB_TOKEN"
              }
            }
          }
          env {
            name = "OSPREY_LITELLM_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.osprey_env.metadata[0].name
                key  = "OSPREY_LITELLM_KEY"
              }
            }
          }
          env {
            name  = "OSPREY_DELPHI_URL"
            value = local.osprey_delphi_url
          }
          env {
            name  = "OSPREY_DELPHI_TOKEN_FILE"
            value = "/var/run/secrets/delphi/token"
          }
          env {
            name  = "OSPREY_SEARXNG_URL"
            value = local.osprey_searxng_url
          }
          env {
            name  = "OSPREY_LITELLM_URL"
            value = local.osprey_litellm_url
          }
          env {
            name  = "OSPREY_LITELLM_MODEL"
            value = "aether/mistral-5-nano"
          }
          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = local.osprey_otlp_ep
          }
          env {
            name  = "OTEL_SERVICE_NAME"
            value = "osprey"
          }
          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "deployment.environment.name=home"
          }
          env {
            name  = "GOMEMLIMIT"
            value = "800MiB"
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
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "delphi-token"
            mount_path = "/var/run/secrets/delphi"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1000m"
              memory = "1Gi"
            }
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = local.osprey_port
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.osprey_port
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 5
          }
        }

        volume {
          name = "tmp"
          empty_dir {}
        }
        volume {
          name = "delphi-token"
          projected {
            sources {
              service_account_token {
                audience           = "delphi"
                expiration_seconds = 3600
                path               = "token"
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
    ]
  }
}

resource "kubernetes_service_v1" "osprey" {
  metadata {
    name      = "osprey"
    namespace = local.osprey_ns
    labels    = local.osprey_labels
  }

  spec {
    selector = local.osprey_labels

    port {
      port        = local.osprey_port
      target_port = local.osprey_port
      name        = "http"
    }
  }
}

# --- CiliumNetworkPolicies (zero internet egress from osprey-cnpg) -----------

resource "kubernetes_manifest" "osprey_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "osprey"
      namespace = local.osprey_ns
    }
    spec = {
      endpointSelector = { matchLabels = local.osprey_labels }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"      = "meridian"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.osprey_port), protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["observability"]
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.osprey_port), protocol = "TCP" }] }]
        },
      ]
      egress = [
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
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.osprey_ns
              "cnpg.io/cluster"             = local.osprey_cnpg
            }
          }]
          toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.delphi_namespace
              "app.kubernetes.io/name"      = "delphi"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.searxng_ns
              "app"                         = "searxng"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.searxng_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.litellm_ns
              "app"                         = "litellm"
            }
          }]
          toPorts = [{ ports = [{ port = "4000", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["observability"]
              "app.kubernetes.io/instance"  = "otel-daemonset"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        {
          toCIDRSet = [{
            cidr = "0.0.0.0/0"
            except = [
              "10.0.0.0/8",
              "100.64.0.0/10",
              "169.254.0.0/16",
              "172.16.0.0/12",
              "192.168.0.0/16",
            ]
          }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  }
}

resource "kubernetes_manifest" "osprey_cnpg_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "osprey-cnpg"
      namespace = local.osprey_ns
    }
    spec = {
      endpointSelector = { matchLabels = { "cnpg.io/cluster" = local.osprey_cnpg } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.osprey_ns
              "app"                         = "osprey"
            }
          }]
          toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "cnpg-system"
            }
          }]
          toPorts = [{
            ports = [
              { port = "8000", protocol = "TCP" },
              { port = "5432", protocol = "TCP" },
            ]
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["observability"]
            }
          }]
          toPorts = [{ ports = [{ port = "9187", protocol = "TCP" }] }]
        },
      ]
      egress = [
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
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "events"
              "app.kubernetes.io/name"      = "nats"
            }
          }]
          toPorts = [{ ports = [{ port = "4222", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.namespaces["observability"]
              "app.kubernetes.io/instance"  = "otel-daemonset"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
