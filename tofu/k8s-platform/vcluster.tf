# =============================================================================
# vcluster: Seven30 Studio
# =============================================================================
# Virtual Kubernetes cluster for Seven30 co-founders.
#
# Routing: A Caddy reverse proxy runs inside the vcluster. Co-founders
# manage its Caddyfile (via ConfigMap) to route *.seven30.xyz traffic
# to their apps. A single wildcard HTTPRoute on the host forwards all
# *.seven30.xyz traffic to the synced Caddy service — never needs updating.
#
# Prerequisites:
#   1. Register a GitLab Agent in the seven30/ group (Operate -> K8s clusters)
#   2. Add the token to secrets/secrets.yml as seven30.gitlab_agent_token
#
# Access:
#   kubectl via Tailscale -> k8s.seven30.xyz (Caddy) -> 10.0.3.21 (LB)
#   CI/CD via GitLab Agent (KAS tunnel) running inside the vcluster

locals {
  vcluster_name      = "seven30"
  vcluster_namespace = "vc-seven30"
  vcluster_version   = "0.35.1"

  seven30_gitlab_agent_token = local.secrets["seven30.gitlab_agent_token"]

  seven30_oidc_issuer = "https://auth.shdr.ch/realms/seven30"
  seven30_oidc_client = "seven30-kubernetes"

  # Caddy ingress + RBAC bootstrapped inside the vcluster.
  # Co-founders update the ConfigMap from seven30/infra to add routes.
  seven30_bootstrap_manifests = join("\n---\n", [

    # Placeholder Caddyfile — seven30/infra owns the real config
    yamlencode({
      apiVersion = "v1"
      kind       = "ConfigMap"
      metadata = {
        name      = "caddy-ingress"
        namespace = "default"
      }
      data = {
        Caddyfile = <<-CADDYFILE
          :80 {
            respond "Seven30 — no routes configured yet" 503
          }
        CADDYFILE
      }
    }),

    # Caddy reverse proxy deployment
    yamlencode({
      apiVersion = "apps/v1"
      kind       = "Deployment"
      metadata = {
        name      = "caddy-ingress"
        namespace = "default"
        annotations = {
          "reloader.stakater.com/auto" = "true"
        }
      }
      spec = {
        replicas = 1
        selector = { matchLabels = { app = "caddy-ingress" } }
        template = {
          metadata = { labels = { app = "caddy-ingress" } }
          spec = {
            containers = [{
              name  = "caddy"
              image = "caddy:2-alpine"
              ports = [{ containerPort = 80 }]
              volumeMounts = [{
                name      = "caddyfile"
                mountPath = "/etc/caddy/Caddyfile"
                subPath   = "Caddyfile"
              }]
              resources = {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "128Mi" }
              }
            }]
            volumes = [{
              name      = "caddyfile"
              configMap = { name = "caddy-ingress" }
            }]
          }
        }
      }
    }),

    # Caddy ClusterIP service
    yamlencode({
      apiVersion = "v1"
      kind       = "Service"
      metadata = {
        name      = "caddy-ingress"
        namespace = "default"
      }
      spec = {
        selector = { app = "caddy-ingress" }
        ports    = [{ port = 80, targetPort = 80 }]
      }
    }),

    # RBAC: developer + admin roles in the seven30 realm get cluster-admin
    yamlencode({
      apiVersion = "rbac.authorization.k8s.io/v1"
      kind       = "ClusterRoleBinding"
      metadata   = { name = "seven30-developers" }
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io"
        kind     = "ClusterRole"
        name     = "cluster-admin"
      }
      subjects = [
        {
          apiGroup = "rbac.authorization.k8s.io"
          kind     = "Group"
          name     = "developer"
        },
        {
          apiGroup = "rbac.authorization.k8s.io"
          kind     = "Group"
          name     = "admin"
        },
      ]
    }),

    # RBAC: expose OIDC discovery for OpenBao JWT auth
    yamlencode({
      apiVersion = "rbac.authorization.k8s.io/v1"
      kind       = "ClusterRoleBinding"
      metadata   = { name = "oidc-discovery-public" }
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io"
        kind     = "ClusterRole"
        name     = "system:service-account-issuer-discovery"
      }
      subjects = [{
        apiGroup = "rbac.authorization.k8s.io"
        kind     = "Group"
        name     = "system:unauthenticated"
      }]
    }),

    # OTel gateway — stamps service.namespace and redacts sensitive span fields for tenant telemetry
    yamlencode({
      apiVersion = "v1"
      kind       = "ConfigMap"
      metadata = {
        name      = "otel-gateway"
        namespace = "default"
      }
      data = {
        "config.yaml" = <<-OTELCONFIG
          receivers:
            otlp:
              protocols:
                grpc:
                  endpoint: "0.0.0.0:4317"
                http:
                  endpoint: "0.0.0.0:4318"
          processors:
            memory_limiter:
              check_interval: 5s
              limit_mib: 180
              spike_limit_mib: 40
            resource/tenant:
              attributes:
                - key: service.namespace
                  value: seven30
                  action: upsert
                - key: deployment.environment.name
                  value: home
                  action: insert
                - key: aether.tenant
                  value: seven30
                  action: upsert
            filter/drop_health:
              error_mode: ignore
              traces:
                span:
                  - 'IsMatch(name, "^GET /health($|/.*)")'
                  - 'attributes["http.route"] != nil and IsMatch(attributes["http.route"], "^/health($|/.*)")'
            transform/redact_traces:
              error_mode: ignore
              trace_statements:
                - context: span
                  statements:
                    - 'replace_pattern(attributes["url.query"], "(?i)((?:^|&)(?:api_?key|token|access_token|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&]+", "$$1[REDACTED]") where attributes["url.query"] != nil'
                    - 'replace_pattern(attributes["url.full"], "(?i)([?&](?:api_?key|token|access_token|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+", "$$1[REDACTED]") where attributes["url.full"] != nil'
                    - 'replace_pattern(attributes["http.url"], "(?i)([?&](?:api_?key|token|access_token|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+", "$$1[REDACTED]") where attributes["http.url"] != nil'
                    - 'replace_pattern(attributes["http.target"], "(?i)([?&](?:api_?key|token|access_token|auth|code|password|passwd|secret|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|key)=)[^&#]+", "$$1[REDACTED]") where attributes["http.target"] != nil'
                    - 'replace_pattern(attributes["url.path"], "(/executions/webhook/[^/]+/[^/]+/)[^/?#]+", "$$1[REDACTED]") where attributes["url.path"] != nil'
                    - 'replace_pattern(attributes["url.full"], "(/executions/webhook/[^/]+/[^/]+/)[^/?#]+", "$$1[REDACTED]") where attributes["url.full"] != nil'
                    - 'delete_key(attributes, "http.request.header.authorization")'
                    - 'delete_key(attributes, "http.request.header.cookie")'
                    - 'delete_key(attributes, "http.request.header.x_api_key")'
                    - 'delete_key(attributes, "gen_ai.prompt")'
                    - 'delete_key(attributes, "gen_ai.completion")'
            batch:
              timeout: 10s
          exporters:
            otlphttp:
              endpoint: https://otel.home.shdr.ch
              compression: gzip
          service:
            telemetry:
              logs:
                level: warn
            pipelines:
              metrics:
                receivers: [otlp]
                processors: [memory_limiter, resource/tenant, batch]
                exporters: [otlphttp]
              logs:
                receivers: [otlp]
                processors: [memory_limiter, resource/tenant, batch]
                exporters: [otlphttp]
              traces:
                receivers: [otlp]
                processors: [memory_limiter, resource/tenant, filter/drop_health, transform/redact_traces, batch]
                exporters: [otlphttp]
        OTELCONFIG
      }
    }),

    yamlencode({
      apiVersion = "apps/v1"
      kind       = "Deployment"
      metadata = {
        name      = "otel-gateway"
        namespace = "default"
        annotations = {
          "reloader.stakater.com/auto" = "true"
        }
      }
      spec = {
        replicas = 1
        selector = { matchLabels = { app = "otel-gateway" } }
        template = {
          metadata = { labels = { app = "otel-gateway" } }
          spec = {
            containers = [{
              name  = "collector"
              image = trimspace(file("${path.module}/../../config/otel-collector-image.txt"))
              args  = ["--config=/etc/otelcol/config.yaml"]
              ports = [
                { containerPort = 4317, name = "otlp-grpc" },
                { containerPort = 4318, name = "otlp-http" },
              ]
              volumeMounts = [{
                name      = "config"
                mountPath = "/etc/otelcol/config.yaml"
                subPath   = "config.yaml"
              }]
              resources = {
                requests = { cpu = "50m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }
            }]
            volumes = [{
              name      = "config"
              configMap = { name = "otel-gateway" }
            }]
          }
        }
      }
    }),

    yamlencode({
      apiVersion = "v1"
      kind       = "Service"
      metadata = {
        name      = "otel-gateway"
        namespace = "default"
      }
      spec = {
        selector = { app = "otel-gateway" }
        ports = [
          { port = 4317, targetPort = 4317, name = "otlp-grpc" },
          { port = 4318, targetPort = 4318, name = "otlp-http" },
        ]
      }
    }),
  ])
}


resource "helm_release" "vcluster_seven30" {
  depends_on = [
    helm_release.cilium,
    null_resource.gateway_api_crds,
  ]

  name             = local.vcluster_name
  repository       = "https://charts.loft.sh"
  chart            = "vcluster"
  namespace        = local.vcluster_namespace
  version          = local.vcluster_version
  create_namespace = false
  wait             = true
  timeout          = 600

  values = [yamlencode({
    # -----------------------------------------------------------------
    # Sync from host
    # -----------------------------------------------------------------
    # Real host nodes (with labels + allocatable extended resources like
    # nvidia.com/gpu) and the host's RuntimeClasses are surfaced inside
    # the vcluster so workloads (e.g. crucible-linkedin-desktop) can
    # request GPUs and the "nvidia" runtime class.
    sync = {
      # Keep the pods' service account tokens in Secrets. By default vcluster
      # puts them in annotations on the host pods, where anyone who can read
      # pods can read them, and they last 10 years. Pods that already exist keep
      # their annotation until they are recreated.
      toHost = {
        pods = {
          useSecretsForSATokens = true
        }
      }
      fromHost = {
        nodes = {
          enabled = true
          selector = {
            all = true
          }
        }
        runtimeClasses = {
          enabled = true
        }
      }
    }

    # -----------------------------------------------------------------
    # Control Plane
    # -----------------------------------------------------------------
    controlPlane = {
      # TLS SANs so the vcluster cert is valid for our Caddy proxy hostname
      proxy = {
        extraSANs = ["k8s.seven30.xyz", local.vcluster_vip]
      }

      # OIDC authentication via Keycloak
      distro = {
        k8s = {
          # Init container copies K8s binaries; default 256Mi OOMs with v1.34
          resources = {
            limits = {
              memory = "512Mi"
            }
          }
          apiServer = {
            extraArgs = [
              "--oidc-issuer-url=${local.seven30_oidc_issuer}",
              "--oidc-client-id=${local.seven30_oidc_client}",
              "--oidc-username-claim=preferred_username",
              "--oidc-groups-claim=groups",
              "--service-account-issuer=https://k8s.seven30.xyz",
              "--service-account-issuer=https://kubernetes.default.svc.cluster.local",
              "--service-account-jwks-uri=https://k8s.seven30.xyz/openid/v1/jwks",
            ]
          }
        }
      }

      # Expose the API server as a LoadBalancer with a dedicated Cilium L2 IP
      service = {
        annotations = {
          "io.cilium/lb-ipam-ips" = local.vcluster_vip
        }
        spec = {
          type = "LoadBalancer"
        }
      }

      statefulSet = {
        probes = {
          livenessProbe = {
            enabled          = true
            failureThreshold = 120
            periodSeconds    = 3
            timeoutSeconds   = 5
          }
        }
        resources = {
          limits = {
            memory = "4Gi"
          }
          requests = {
            cpu    = "1"
            memory = "1Gi"
          }
        }
      }
    }

    # -----------------------------------------------------------------
    # Bootstrap: Caddy ingress + GitLab Agent inside the vcluster
    # -----------------------------------------------------------------
    experimental = {
      deploy = {
        vcluster = {
          # Caddy reverse proxy — co-founders manage the ConfigMap Caddyfile
          manifests = local.seven30_bootstrap_manifests

          helm = [
            {
              chart = {
                name = "gitlab-agent"
                repo = "https://charts.gitlab.io"
              }
              release = {
                name      = "gitlab-agent"
                namespace = "gitlab-agent"
              }
              values = yamlencode({
                config = {
                  token      = local.seven30_gitlab_agent_token
                  kasAddress = local.gitlab_kas_address
                }
                resources = {
                  requests = { cpu = "50m", memory = "64Mi" }
                  limits   = { cpu = "200m", memory = "256Mi" }
                }
              })
            },
          ]
        }
      }
    }
  })]
}

# =============================================================================
# Wildcard HTTPRoute: *.seven30.xyz -> Caddy inside vcluster
# =============================================================================
# vcluster syncs the caddy-ingress Service from virtual default namespace
# to host vc-seven30 namespace with rewritten name:
#   caddy-ingress-x-default-x-seven30
# This route is set once and never needs updating. Co-founders control
# routing by editing the Caddy ConfigMap inside the vcluster.

resource "kubernetes_manifest" "seven30_httproute" {
  depends_on = [
    kubernetes_manifest.main_gateway,
    helm_release.vcluster_seven30,
  ]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "seven30-ingress"
      namespace = local.vcluster_namespace
    }
    spec = {
      parentRefs = [
        {
          name        = "main-gateway"
          namespace   = "default"
          sectionName = "seven30"
        },
        {
          name        = "main-gateway"
          namespace   = "default"
          sectionName = "seven30-root"
        },
      ]
      hostnames = ["*.seven30.xyz", "seven30.xyz"]
      rules = [{
        backendRefs = [{
          name = "caddy-ingress-x-default-x-${local.vcluster_name}"
          port = 80
        }]
      }]
    }
  }
}
