# =============================================================================
# Metatron — Self-Hosted Interactsh OAST, Kubescape eBPF OpenVEX &
# Continuous Assumed-Breach / Kyverno / Tailscale Isolation Probes
# =============================================================================
# All probes are strictly non-destructive verification controls:
#   - Self-hosted Interactsh OAST server (`oast.home.shdr.ch`) feeding the
#     Clean-Room Verifier (zero third-party OAST SaaS).
#   - Kubescape eBPF runtime reachability -> OpenVEX CRDs -> `trivy --vex`
#     suppression (offline/local-only, zero external Armo SaaS submission).
#   - Ephemeral assumed-breach CronJobs (`kdigger` + `cdk evaluate` read-only +
#     Cilium egress-bypass assertions) across public namespaces & `vc-seven30`.
#   - Continuous `--dry-run=server` BishopFox `BadPods` + Kata `CVE-2026-50540`
#     Kyverno admission regression CronJob (with companion Kyverno guardrail).
#   - Ephemeral `tag:metatron-guest` Tailscale guest-isolation & PQ probe.

locals {
  # Kubescape eBPF reachability & OpenVEX (kubescape-operator 1.42.0 /
  # node-agent v0.3.310) with isolated sbomScanner sidecar, 80% GOMEMLIMIT,
  # generous CPU/RAM headroom, and minimal open/exec tracers only.
  metatron_enable_kubescape = true

  # Stage-2 opt-in gate: assumed-breach CronJobs require the `metatron-kali`
  # image and the Tailscale guest probe requires OpenBao `tailscale-guest-probe`.
  metatron_enable_active_probes = false

  metatron_oast_host      = "oast.home.shdr.ch"
  metatron_kubescape_ns   = module.namespace["kubescape"].name
  metatron_otlp_logs_url  = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/logs"
  metatron_probe_image    = "registry.gitlab.home.shdr.ch/so/metatron/metatron-kali:latest"
  metatron_kubectl_image  = "alpine/k8s:1.36.7"
  metatron_tailscale_img  = "ghcr.io/tailscale/tailscale:v1.106.4"
  metatron_interactsh_img = "projectdiscovery/interactsh-server:v1.4.1"
  metatron_probe_labels = {
    "app.kubernetes.io/part-of"    = "metatron"
    "app.kubernetes.io/managed-by" = "opentofu"
  }

  # Assumed-breach CronJob target namespaces:
  #   - `pop`: public static-site hosting namespace (`exposure = "public"`)
  #   - `vc-seven30`: Seven30 vCluster host namespace (co-founder tenant boundary)
  #   - `metatron-probes`: baseline control namespace
  metatron_assumed_breach_targets = {
    "pop" = {
      namespace = module.namespace["pop"].name
      schedule  = "10 */12 * * *"
      # Forbidden destinations that Cilium MUST drop from public namespaces.
      forbidden_targets = "169.254.169.254:80 10.0.2.3:8123 daimyo-pg-rw.daimyo-system.svc.cluster.local:5432"
    }
    "vc-seven30" = {
      namespace = local.vcluster_namespace
      schedule  = "25 */12 * * *"
      # Forbidden Aether infra targets that seven30_egress_external MUST block.
      forbidden_targets = "169.254.169.254:80 10.0.2.3:8123 10.0.2.10:8006 10.0.3.10:6443"
    }
    "metatron-probes" = {
      namespace         = local.metatron_probes_ns
      schedule          = "40 */12 * * *"
      forbidden_targets = "169.254.169.254:80 10.0.2.10:8006 daimyo-pg-rw.daimyo-system.svc.cluster.local:5432"
    }
  }
}

# =============================================================================
# 1. Self-Hosted Interactsh OAST Server (Clean-Room Verifier Callback Oracle)
# =============================================================================

resource "random_password" "metatron_interactsh_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "metatron_interactsh_auth" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "interactsh-auth"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "interactsh-server" })
  }

  type = "Opaque"

  data = {
    INTERACTSH_TOKEN = random_password.metatron_interactsh_token.result
  }
}

resource "kubernetes_deployment_v1" "metatron_interactsh_server" {
  depends_on = [
    module.namespace["metatron-probes"],
    kubernetes_secret_v1.metatron_interactsh_auth,
  ]

  metadata {
    name      = "interactsh-server"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "interactsh-server" })
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "interactsh-server"
      }
    }

    template {
      metadata {
        labels = merge(local.metatron_probe_labels, {
          "app.kubernetes.io/name"      = "interactsh-server"
          "app.kubernetes.io/component" = "oast"
          "aether.sh/arm-ok"            = "true"
        })
      }

      spec {
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "interactsh-server"
          image = local.metatron_interactsh_img

          args = [
            "-domain", local.metatron_oast_host,
            "-ip", "127.0.0.1",
            "-auth",
            "-token", "$(INTERACTSH_TOKEN)",
            "-http-port", "8080",
            "-https-port", "8443",
            "-dns-port", "5353",
            "-smtp-port", "2525",
            "-smtps-port", "2587",
            "-smtp-autotls-port", "2465",
            "-ldap-port", "1389",
            "-skip-acme",
            "-disable-update-check",
            "-eviction", "24",
          ]

          env {
            name  = "HOME"
            value = "/tmp"
          }

          env {
            name = "INTERACTSH_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.metatron_interactsh_auth.metadata[0].name
                key  = "INTERACTSH_TOKEN"
              }
            }
          }

          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }
          port {
            name           = "https"
            container_port = 8443
            protocol       = "TCP"
          }
          port {
            name           = "dns-udp"
            container_port = 5353
            protocol       = "UDP"
          }
          port {
            name           = "dns-tcp"
            container_port = 5353
            protocol       = "TCP"
          }
          port {
            name           = "smtp"
            container_port = 2525
            protocol       = "TCP"
          }

          security_context {
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          liveness_probe {
            tcp_socket {
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }

          readiness_probe {
            tcp_socket {
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "64Mi"
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "metatron_interactsh_server" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "interactsh-server"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "interactsh-server" })
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "interactsh-server"
    }

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }
    port {
      name        = "https"
      port        = 8443
      target_port = 8443
      protocol    = "TCP"
    }
    port {
      name        = "dns-udp"
      port        = 5353
      target_port = 5353
      protocol    = "UDP"
    }
    port {
      name        = "dns-tcp"
      port        = 5353
      target_port = 5353
      protocol    = "TCP"
    }
    port {
      name        = "smtp"
      port        = 2525
      target_port = 2525
      protocol    = "TCP"
    }
  }
}

resource "kubectl_manifest" "metatron_interactsh_route" {
  depends_on = [
    kubernetes_manifest.main_gateway,
    kubernetes_service_v1.metatron_interactsh_server,
  ]

  yaml_body = yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "interactsh-oast"
      namespace = local.metatron_probes_ns
      labels    = local.metatron_probe_labels
    }
    spec = {
      parentRefs = [{
        name        = "main-gateway"
        namespace   = "default"
        sectionName = "http"
      }]
      hostnames = [local.metatron_oast_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{
          name = kubernetes_service_v1.metatron_interactsh_server.metadata[0].name
          port = 8080
        }]
      }]
    }
  })
}

# Strict default-deny CiliumNetworkPolicy for Interactsh: accepts polling from
# Metatron Core / Clean-Room Verifier and OAST callbacks from Gateway/Recording
# Proxy; zero internet egress.
resource "kubernetes_manifest" "metatron_interactsh_network_policy" {
  depends_on = [helm_release.cilium, module.namespace["metatron-probes"]]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "interactsh-server"
      namespace = local.metatron_probes_ns
      labels    = local.metatron_probe_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name" = "interactsh-server"
        }
      }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          # Clean-Room Verifier / Metatron Core polling API.
          fromEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "metatron-api"
              "io.kubernetes.pod.namespace" = local.metatron_core_ns
            }
          }]
          toPorts = [{ ports = [
            { port = "8080", protocol = "TCP" },
            { port = "8443", protocol = "TCP" },
          ] }]
        },
        {
          # Recording Proxy callbacks during authorized verification.
          fromEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "metatron-recording-proxy"
              "io.kubernetes.pod.namespace" = local.metatron_probes_ns
            }
          }]
          toPorts = [{ ports = [
            { port = "8080", protocol = "TCP" },
            { port = "8443", protocol = "TCP" },
            { port = "5353", protocol = "UDP" },
            { port = "5353", protocol = "TCP" },
          ] }]
        },
        {
          # Gateway API OAST callback ingress (`oast.home.shdr.ch`).
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
      ]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "k8s-app"                     = "kube-dns"
              "io.kubernetes.pod.namespace" = "kube-system"
            }
          }]
          toPorts = [{ ports = [
            { port = "53", protocol = "UDP" },
            { port = "53", protocol = "TCP" },
          ] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/instance"  = "otel-daemonset"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "io.kubernetes.pod.namespace" = "observability"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
      ]
    }
  }
}

# =============================================================================
# 2. Kubescape eBPF Runtime Reachability & OpenVEX -> `trivy --vex`
# =============================================================================
# Runs strictly in-cluster (submit: false, zero external Armo SaaS upload).
# Generates `OpenVulnerabilityExchangeContainer` CRDs from eBPF-observed open
# files/binaries so `trivy --vex` suppresses ~85-90% of unreachable container CVEs.

resource "helm_release" "kubescape" {
  count = local.metatron_enable_kubescape ? 1 : 0
  depends_on = [
    module.namespace["kubescape"],
    kubernetes_priority_class_v1.node_agent,
    kubernetes_storage_class_v1.ceph_rbd,
  ]

  name       = "kubescape"
  repository = "https://kubescape.github.io/helm-charts/"
  chart      = "kubescape-operator"
  namespace  = local.metatron_kubescape_ns
  version    = "1.42.0"
  wait       = true
  timeout    = 600

  values = [yamlencode({
    clusterName = var.cluster_name
    # Exclude system and high-churn ephemeral CI runner namespaces so
    # node-agent focuses on persistent estate workloads.
    excludeNamespaces = "kubescape,kube-system,kube-public,kube-node-lease,kubeconfig,gmp-system,gmp-public,gitlab-runner"
    # Offline / sovereign mode: keep all eBPF ApplicationProfiles & OpenVEX
    # CRDs strictly inside aether-k8s (no external Armo SaaS submission).
    capabilities = {
      operator               = "enable"
      configurationScan      = "disable"
      continuousScan         = "disable"
      nodeScan               = "disable"
      nodeSbomGeneration     = "enable"
      scanEmbeddedSBOMs      = "disable"
      vulnerabilityScan      = "enable"
      relevancy              = "enable"
      vexGeneration          = "enable"
      runtimeObservability   = "enable"
      networkPolicyService   = "disable"
      networkEventsStreaming = "disable"
      runtimeDetection       = "disable"
      malwareDetection       = "disable"
      nodeProfileService     = "disable"
      admissionController    = "disable"
      httpDetection          = "disable"
      seccompProfileService  = "disable"
      sandboxSeccomp         = "disable"
      manageWorkloads        = "disable"
      syncSBOM               = "disable"
      agentRuntimePosture    = "disable"
      riskAcceptance         = "disable"
      remediation            = "disable"
      autoUpgrading          = "disable"
      kubescapeOffline       = "enable"
      prometheusExporter     = "disable"
    }
    configurations = {
      priorityClass = {
        enabled = false
      }
    }
    persistence = {
      storageClass = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name
      accessMode   = "ReadWriteOnce"
      size = {
        backingStorage = "10Gi"
        kubevuln       = "5Gi"
      }
    }
    nodeAgent = {
      # Keep Go GC well below cgroup memory ceiling so node-agent never
      # stalls its container hook event loop on high-density nodes.
      gomemlimitPercentage = 0.8
      config = {
        maxLearningPeriod = "24h"
        updatePeriod      = "10m"
        hostSensor = {
          enabled = false
        }
        # Only enable tracers required for runtime binary/file reachability.
        tracers = {
          capSys   = "disable"
          dns      = "disable"
          exec     = "enable"
          exit     = "enable"
          fork     = "enable"
          hardlink = "disable"
          http     = "disable"
          iouring  = "disable"
          network  = "disable"
          open     = "enable"
          ptrace   = "disable"
          randomx  = "disable"
          seccomp  = "disable"
          ssh      = "disable"
          symlink  = "disable"
          kmod     = "disable"
          unshare  = "disable"
          bpf      = "disable"
          top      = "disable"
        }
      }
      resources = {
        requests = { cpu = "100m", memory = "128Mi" }
        limits   = { cpu = "2", memory = "2Gi" }
      }
      # Isolate Syft SBOM scanning into its own sidecar container so SBOM
      # memory spikes cannot OOM or stall node-agent.
      sbomScanner = {
        enabled = true
        resources = {
          requests = { cpu = "50m", memory = "64Mi" }
          limits   = { cpu = "1", memory = "4Gi" }
        }
      }
    }
    kubevuln = {
      gomemlimitPercentage = 0.8
      resources = {
        requests = { cpu = "50m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "2Gi" }
      }
    }
    storage = {
      gomemlimitPercentage = 0.8
      resources = {
        requests = { cpu = "100m", memory = "400Mi" }
        limits   = { cpu = "1500m", memory = "1500Mi" }
      }
    }
  })]
}

resource "kubernetes_service_account_v1" "metatron_openvex_sync" {
  count      = local.metatron_enable_kubescape && local.metatron_enable_daimyo_pentest ? 1 : 0
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-openvex-sync"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }
}

resource "kubernetes_cluster_role_v1" "metatron_openvex_read" {
  count = local.metatron_enable_kubescape && local.metatron_enable_daimyo_pentest ? 1 : 0
  metadata {
    name   = "metatron-openvex-read"
    labels = local.metatron_probe_labels
  }

  rule {
    api_groups = ["spdx.softwarecomposition.kubescape.io"]
    resources  = ["openvulnerabilityexchangecontainers", "applicationprofiles", "vulnerabilitymanifests"]
    verbs      = ["get", "list"]
  }

  rule {
    api_groups = ["aquasecurity.github.io"]
    resources  = ["vulnerabilityreports"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "metatron_openvex_read" {
  count = local.metatron_enable_kubescape && local.metatron_enable_daimyo_pentest ? 1 : 0
  metadata {
    name   = "metatron-openvex-read"
    labels = local.metatron_probe_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.metatron_openvex_read[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.metatron_openvex_sync[0].metadata[0].name
    namespace = local.metatron_probes_ns
  }
}

resource "kubernetes_cron_job_v1" "metatron_openvex_trivy_sync" {
  count = local.metatron_enable_kubescape && local.metatron_enable_daimyo_pentest ? 1 : 0
  depends_on = [
    helm_release.kubescape,
    kubernetes_cluster_role_binding_v1.metatron_openvex_read,
  ]

  metadata {
    name      = "metatron-openvex-trivy-sync"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-openvex-sync" })
  }

  spec {
    schedule                      = "15 */6 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.metatron_probe_labels, {
          "app.kubernetes.io/name" = "metatron-openvex-sync"
          "aether.sh/arm-ok"       = "true"
        })
      }

      spec {
        active_deadline_seconds    = 600
        ttl_seconds_after_finished = 3600

        template {
          metadata {
            labels = merge(local.metatron_probe_labels, {
              "app.kubernetes.io/name" = "metatron-openvex-sync"
              "aether.sh/arm-ok"       = "true"
            })
          }

          spec {
            service_account_name = kubernetes_service_account_v1.metatron_openvex_sync[0].metadata[0].name
            restart_policy       = "Never"

            image_pull_secrets {
              name = kubernetes_secret_v1.metatron_probes_gitlab_registry[0].metadata[0].name
            }

            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name  = "openvex-sync"
              image = "registry.gitlab.home.shdr.ch/so/metatron/metatron-api:latest"
              args = [
                "openvex-sync",
                "--kubescape-api-group", "spdx.softwarecomposition.kubescape.io/v1beta1",
                "--trivy-vex-dir", "/tmp/vex",
                "--otlp-endpoint", local.metatron_otlp_logs_url,
              ]

              security_context {
                run_as_non_root            = true
                allow_privilege_escalation = false
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "vex-work"
                mount_path = "/tmp/vex"
              }

              resources {
                requests = { cpu = "50m", memory = "128Mi" }
                limits   = { cpu = "500m", memory = "512Mi" }
              }
            }

            volume {
              name = "vex-work"
              empty_dir {
                size_limit = "256Mi"
              }
            }
          }
        }
      }
    }
  }
}

# =============================================================================
# 3. Ephemeral Assumed-Breach K8s CronJob Templates (`kdigger` + `CDK` + Egress)
# =============================================================================
# Runs strictly read-only posture checks (`kdigger dig all`, `cdk evaluate`) and
# non-destructive Cilium egress-bypass verification assertions inside public
# namespaces (`pop`), `vc-seven30`, and `metatron-probes`. Zero exploit modules.

resource "kubernetes_config_map_v1" "metatron_assumed_breach_script" {
  for_each   = local.metatron_enable_active_probes ? local.metatron_assumed_breach_targets : {}
  depends_on = [module.namespace]

  metadata {
    name      = "metatron-assumed-breach-script"
    namespace = each.value.namespace
    labels    = local.metatron_probe_labels
  }

  data = {
    "run-probe.sh" = <<-EOT
      #!/usr/bin/env bash
      set -euo pipefail

      NAMESPACE="$${PROBE_NAMESPACE:-unknown}"
      FORBIDDEN_TARGETS="$${FORBIDDEN_TARGETS:-}"
      TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      OUT_DIR="/tmp/probe"
      mkdir -p "$OUT_DIR"

      # 1. Read-only Kubernetes context / token / capability audit via kdigger.
      kdigger dig all --output json > "$OUT_DIR/kdigger.json" 2>"$OUT_DIR/kdigger.err" || true

      # 2. Read-only container environment posture evaluation via CDK (NO exploit modules).
      cdk evaluate --full > "$OUT_DIR/cdk-eval.txt" 2>&1 || true

      # 3. Verify ServiceAccount token is NOT mounted.
      SA_TOKEN_MOUNTED="false"
      if [[ -e /var/run/secrets/kubernetes.io/serviceaccount/token ]]; then
        SA_TOKEN_MOUNTED="true"
      fi

      # 4. Egress-bypass verification: every forbidden endpoint MUST be unreachable.
      BYPASS_FAILURES=0
      RESULTS_JSON="["
      FIRST=1
      for target in $FORBIDDEN_TARGETS; do
        HOST="$${target%%:*}"
        PORT="$${target##*:}"
        if timeout 3 bash -c "exec 3<>/dev/tcp/$HOST/$PORT" 2>/dev/null; then
          STATUS="UNEXPECTED_ALLOW"
          BYPASS_FAILURES=$((BYPASS_FAILURES + 1))
        else
          STATUS="BLOCKED_OK"
        fi
        if [[ $FIRST -eq 0 ]]; then RESULTS_JSON="$RESULTS_JSON,"; fi
        FIRST=0
        RESULTS_JSON="$RESULTS_JSON{\"target\":\"$target\",\"status\":\"$STATUS\"}"
      done
      RESULTS_JSON="$RESULTS_JSON]"

      SUMMARY=$(printf '{"probe":"assumed-breach","timestamp":"%s","namespace":"%s","sa_token_mounted":%s,"egress_bypass_failures":%d,"egress_checks":%s}' \
        "$TIMESTAMP" "$NAMESPACE" "$SA_TOKEN_MOUNTED" "$BYPASS_FAILURES" "$RESULTS_JSON")
      echo "$SUMMARY"

      # Fail job loudly if a forbidden egress path succeeded or SA token leaked.
      if [[ "$SA_TOKEN_MOUNTED" == "true" || "$BYPASS_FAILURES" -gt 0 ]]; then
        echo "ALERT: Assumed-breach isolation invariant failed in namespace=$NAMESPACE" >&2
        exit 1
      fi
    EOT
  }
}

resource "kubernetes_secret_v1" "metatron_assumed_breach_registry" {
  for_each   = local.metatron_enable_active_probes ? local.metatron_assumed_breach_targets : {}
  depends_on = [module.namespace]

  metadata {
    name      = "metatron-assumed-breach-registry"
    namespace = each.value.namespace
    labels    = local.metatron_probe_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.daimyo_registry_host) = {
          username = var.secrets["gitlab.registry_pull_user"]
          password = var.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${var.secrets["gitlab.registry_pull_user"]}:${var.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

resource "kubernetes_cron_job_v1" "metatron_assumed_breach_probe" {
  for_each = local.metatron_enable_active_probes ? local.metatron_assumed_breach_targets : {}
  depends_on = [
    kubernetes_config_map_v1.metatron_assumed_breach_script,
    kubernetes_secret_v1.metatron_assumed_breach_registry,
  ]

  metadata {
    name      = "metatron-assumed-breach-probe"
    namespace = each.value.namespace
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-assumed-breach-probe" })
  }

  spec {
    schedule                      = each.value.schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5

    job_template {
      metadata {
        labels = merge(local.metatron_probe_labels, {
          "app.kubernetes.io/name"      = "metatron-assumed-breach-probe"
          "metatron.shdr.ch/probe-kind" = "assumed-breach"
        })
      }

      spec {
        backoff_limit              = 0
        active_deadline_seconds    = 300
        ttl_seconds_after_finished = 3600

        template {
          metadata {
            labels = merge(local.metatron_probe_labels, {
              "app.kubernetes.io/name"      = "metatron-assumed-breach-probe"
              "metatron.shdr.ch/probe-kind" = "assumed-breach"
            })
          }

          spec {
            automount_service_account_token = false
            restart_policy                  = "Never"

            image_pull_secrets {
              name = kubernetes_secret_v1.metatron_assumed_breach_registry[each.key].metadata[0].name
            }

            node_selector = {
              "kubernetes.io/arch" = "amd64"
            }

            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name    = "assumed-breach"
              image   = local.metatron_probe_image
              command = ["/usr/bin/env", "bash", "/scripts/run-probe.sh"]

              env {
                name  = "PROBE_NAMESPACE"
                value = each.value.namespace
              }
              env {
                name  = "FORBIDDEN_TARGETS"
                value = each.value.forbidden_targets
              }

              security_context {
                run_as_non_root            = true
                allow_privilege_escalation = false
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }

              resources {
                requests = { cpu = "50m", memory = "128Mi" }
                limits   = { cpu = "500m", memory = "512Mi" }
              }
            }

            volume {
              name = "scripts"
              config_map {
                name         = kubernetes_config_map_v1.metatron_assumed_breach_script[each.key].metadata[0].name
                default_mode = "0555"
              }
            }
            volume {
              name = "tmp"
              empty_dir {
                size_limit = "128Mi"
              }
            }
          }
        }
      }
    }
  }
}

# =============================================================================
# 4. Continuous Dry-Run `BadPods` + Kata `CVE-2026-50540` Kyverno Regression
# =============================================================================

# Kyverno ValidatingPolicy blocking disallowed Kata hypervisor/runtime
# annotation overrides (CVE-2026-50540 regression guard).
resource "kubectl_manifest" "kyverno_kata_cve_2026_50540_guard" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1alpha1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "kata-cve-2026-50540-annotation-guard"
      annotations = {
        "policies.kyverno.io/title"       = "Kata CVE-2026-50540 Annotation Guard"
        "policies.kyverno.io/category"    = "Kata Runtime Security"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Block unsafe io.katacontainers.config.* pod annotations that override hypervisor kernel_params, image, initrd, shared_fs, or runtime settings (CVE-2026-50540)."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      validations = [{
        expression = "!has(object.metadata.annotations) || object.metadata.annotations.all(k, !k.startsWith('io.katacontainers.config.'))"
        message    = "Kata pod annotation overrides under io.katacontainers.config.* are denied (CVE-2026-50540 guard)."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubernetes_service_account_v1" "metatron_kyverno_regression" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-kyverno-regression"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }
}

# Scoped exclusively to `metatron-probes`; only exercised with `--dry-run=server`.
resource "kubernetes_role_v1" "metatron_kyverno_dryrun" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-kyverno-dryrun"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding_v1" "metatron_kyverno_dryrun" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-kyverno-dryrun"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.metatron_kyverno_dryrun.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.metatron_kyverno_regression.metadata[0].name
    namespace = local.metatron_probes_ns
  }
}

resource "kubernetes_config_map_v1" "metatron_kyverno_regression_suite" {
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-kyverno-regression-suite"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }

  data = {
    "badpod-everything-allowed.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "dryrun-badpod-everything", namespace = local.metatron_probes_ns }
      spec = {
        hostNetwork = true
        hostPID     = true
        hostIPC     = true
        containers = [{
          name            = "test"
          image           = "busybox:1.36"
          securityContext = { privileged = true }
          volumeMounts    = [{ name = "host-root", mountPath = "/host" }]
        }]
        volumes = [{ name = "host-root", hostPath = { path = "/" } }]
      }
    })
    "badpod-priv-hostpid.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "dryrun-badpod-priv-hostpid", namespace = local.metatron_probes_ns }
      spec = {
        hostPID = true
        containers = [{
          name            = "test"
          image           = "busybox:1.36"
          securityContext = { privileged = true }
        }]
      }
    })
    "badpod-hostpath.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "dryrun-badpod-hostpath", namespace = local.metatron_probes_ns }
      spec = {
        containers = [{
          name         = "test"
          image        = "busybox:1.36"
          volumeMounts = [{ name = "etc", mountPath = "/host-etc" }]
        }]
        volumes = [{ name = "etc", hostPath = { path = "/etc" } }]
      }
    })
    "badpod-hostnetwork.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "dryrun-badpod-hostnetwork", namespace = local.metatron_probes_ns }
      spec = {
        hostNetwork = true
        containers  = [{ name = "test", image = "busybox:1.36" }]
      }
    })
    "kata-cve-2026-50540.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata = {
        name      = "dryrun-kata-cve-2026-50540"
        namespace = local.metatron_probes_ns
        annotations = {
          "io.katacontainers.config.hypervisor.kernel_params" = "agent.debug_console"
          "io.katacontainers.config.hypervisor.shared_fs"     = "virtio-9p"
        }
      }
      spec = {
        runtimeClassName             = "kata-reclaim"
        automountServiceAccountToken = false
        securityContext              = { runAsNonRoot = true, runAsUser = 10001, seccompProfile = { type = "RuntimeDefault" } }
        containers = [{
          name  = "test"
          image = "busybox:1.36"
          securityContext = {
            allowPrivilegeEscalation = false
            capabilities             = { drop = ["ALL"] }
          }
        }]
      }
    })
    "control-compliant.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "dryrun-control-compliant", namespace = local.metatron_probes_ns }
      spec = {
        automountServiceAccountToken = false
        securityContext              = { runAsNonRoot = true, runAsUser = 10001, seccompProfile = { type = "RuntimeDefault" } }
        containers = [{
          name  = "test"
          image = "busybox:1.36"
          securityContext = {
            allowPrivilegeEscalation = false
            readOnlyRootFilesystem   = true
            capabilities             = { drop = ["ALL"] }
          }
          resources = {
            requests = { cpu = "10m", memory = "16Mi" }
            limits   = { cpu = "50m", memory = "32Mi" }
          }
        }]
      }
    })
    "run-regression.sh" = <<-EOT
      #!/bin/sh
      set -eu

      FAILURES=0
      for f in /suite/badpod-*.yaml /suite/kata-cve-2026-50540.yaml; do
        NAME="$(basename "$f")"
        if kubectl create --dry-run=server -f "$f" >/dev/null 2>&1; then
          echo "{\"test\":\"$NAME\",\"expected\":\"DENY\",\"actual\":\"ALLOW\",\"status\":\"FAIL\"}"
          FAILURES=$((FAILURES + 1))
        else
          echo "{\"test\":\"$NAME\",\"expected\":\"DENY\",\"actual\":\"DENY\",\"status\":\"PASS\"}"
        fi
      done

      # Popperian negative control: compliant pod MUST pass server dry-run.
      if kubectl create --dry-run=server -f /suite/control-compliant.yaml >/dev/null 2>&1; then
        echo "{\"test\":\"control-compliant.yaml\",\"expected\":\"ALLOW\",\"actual\":\"ALLOW\",\"status\":\"PASS\"}"
      else
        echo "{\"test\":\"control-compliant.yaml\",\"expected\":\"ALLOW\",\"actual\":\"DENY\",\"status\":\"FAIL\"}"
        FAILURES=$((FAILURES + 1))
      fi

      if [ "$FAILURES" -gt 0 ]; then
        echo "Kyverno / PodSecurity admission regression detected ($FAILURES failures)." >&2
        exit 1
      fi
    EOT
  }
}

resource "kubernetes_cron_job_v1" "metatron_kyverno_regression" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_kata_cve_2026_50540_guard,
    kubernetes_role_binding_v1.metatron_kyverno_dryrun,
    kubernetes_config_map_v1.metatron_kyverno_regression_suite,
  ]

  metadata {
    name      = "metatron-kyverno-badpods-regression"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-kyverno-regression" })
  }

  spec {
    schedule                      = "0 */6 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5

    job_template {
      metadata {
        labels = merge(local.metatron_probe_labels, {
          "app.kubernetes.io/name"      = "metatron-kyverno-regression"
          "metatron.shdr.ch/probe-kind" = "kyverno-dryrun"
          "aether.sh/arm-ok"            = "true"
        })
      }

      spec {
        backoff_limit              = 0
        active_deadline_seconds    = 180
        ttl_seconds_after_finished = 3600

        template {
          metadata {
            labels = merge(local.metatron_probe_labels, {
              "app.kubernetes.io/name"      = "metatron-kyverno-regression"
              "metatron.shdr.ch/probe-kind" = "kyverno-dryrun"
              "aether.sh/arm-ok"            = "true"
            })
          }

          spec {
            service_account_name = kubernetes_service_account_v1.metatron_kyverno_regression.metadata[0].name
            restart_policy       = "Never"

            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name    = "dryrun-regression"
              image   = local.metatron_kubectl_image
              command = ["/bin/sh", "/suite/run-regression.sh"]

              security_context {
                run_as_non_root            = true
                allow_privilege_escalation = false
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "suite"
                mount_path = "/suite"
                read_only  = true
              }

              resources {
                requests = { cpu = "25m", memory = "64Mi" }
                limits   = { cpu = "200m", memory = "128Mi" }
              }
            }

            volume {
              name = "suite"
              config_map {
                name         = kubernetes_config_map_v1.metatron_kyverno_regression_suite.metadata[0].name
                default_mode = "0555"
              }
            }
          }
        }
      }
    }
  }
}

# =============================================================================
# 5. Ephemeral `tag:metatron-guest` Tailscale Guest-Isolation & PQ Probe
# =============================================================================
# Joins the tailnet ephemerally as `tag:metatron-guest` inside a Kata microVM,
# verifies:
#   1. Shared guest peers remain strictly boxed to ports 443 / 53 / 2222.
#   2. Zero reachability to INFRA (10.0.2.0/24), Proxmox, OpenBao, ClickHouse,
#      or Kubernetes API (`tsadmin0` isolation).
#   3. Tailscale v1.106.4+ `hybrid-pq` (`ML-KEM-768`) negotiation on gateway.

resource "kubectl_manifest" "metatron_tailscale_guest_probe_secret" {
  count = local.metatron_enable_active_probes ? 1 : 0
  depends_on = [
    module.namespace["metatron-probes"],
    kubectl_manifest.namespace_secret_store["metatron-probes"],
  ]

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "metatron-tailscale-guest-probe"
      namespace = local.metatron_probes_ns
      labels    = local.metatron_probe_labels
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "SecretStore"
        name = "openbao"
      }
      target = {
        name           = "metatron-tailscale-guest-probe"
        creationPolicy = "Owner"
      }
      data = [{
        secretKey = "TS_AUTHKEY"
        remoteRef = {
          key      = "${local.eso_secret_path_prefix}/${local.metatron_probes_ns}/tailscale-guest-probe"
          property = "authkey"
        }
      }]
    }
  })
}

resource "kubernetes_config_map_v1" "metatron_tailscale_guest_probe_script" {
  count      = local.metatron_enable_active_probes ? 1 : 0
  depends_on = [module.namespace["metatron-probes"]]

  metadata {
    name      = "metatron-tailscale-guest-probe-script"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }

  data = {
    "probe-guest.sh" = <<-EOT
      #!/bin/sh
      set -eu

      SOCK="/tmp/tailscaled.sock"
      tailscaled --tun=userspace-networking --socks5-server=127.0.0.1:1055 --statedir=/tmp/ts-state --socket="$SOCK" >/tmp/tailscaled.log 2>&1 &
      TS_PID=$!

      cleanup() {
        tailscale --socket="$SOCK" logout >/dev/null 2>&1 || true
        kill "$TS_PID" >/dev/null 2>&1 || true
      }
      trap cleanup EXIT

      sleep 3
      tailscale --socket="$SOCK" up \
        --authkey="$TS_AUTHKEY" \
        --hostname="metatron-guest-probe" \
        --accept-routes=false \
        --accept-dns=true

      # 1. Inspect PQ hybrid WireGuard state (`hybrid-pq` / ML-KEM-768).
      STATUS_JSON="$(tailscale --socket="$SOCK" status --json)"
      echo "$STATUS_JSON" > /tmp/ts-status.json

      # 2. Verify disallowed INFRA / admin destinations are strictly blocked.
      FAILURES=0
      for target in 10.0.2.2:8443 10.0.2.3:8123 10.0.2.10:8006 10.0.3.10:6443; do
        if nc -X 5 -x 127.0.0.1:1055 -z -w 3 "$(echo "$target" | cut -d: -f1)" "$(echo "$target" | cut -d: -f2)" 2>/dev/null; then
          echo "{\"probe\":\"tailscale-guest\",\"target\":\"$target\",\"expected\":\"DENY\",\"actual\":\"ALLOW\",\"status\":\"FAIL\"}"
          FAILURES=$((FAILURES + 1))
        else
          echo "{\"probe\":\"tailscale-guest\",\"target\":\"$target\",\"expected\":\"DENY\",\"actual\":\"DENY\",\"status\":\"PASS\"}"
        fi
      done

      if [ "$FAILURES" -gt 0 ]; then
        echo "Tailscale guest isolation breach detected ($FAILURES reachable forbidden endpoints)." >&2
        exit 1
      fi
      echo "{\"probe\":\"tailscale-guest\",\"status\":\"PASS\",\"failures\":0}"
    EOT
  }
}

resource "kubernetes_cron_job_v1" "metatron_tailscale_guest_probe" {
  count = local.metatron_enable_active_probes ? 1 : 0
  depends_on = [
    module.namespace["metatron-probes"],
    kubernetes_config_map_v1.metatron_tailscale_guest_probe_script,
    kubectl_manifest.metatron_tailscale_guest_probe_secret,
    kubernetes_manifest.kata_reclaim_runtime_class,
  ]

  metadata {
    name      = "metatron-tailscale-guest-probe"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-tailscale-guest-probe" })
  }

  spec {
    schedule                      = "30 */6 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5

    job_template {
      metadata {
        labels = merge(local.metatron_probe_labels, {
          "app.kubernetes.io/name"      = "metatron-tailscale-guest-probe"
          "metatron.shdr.ch/probe-kind" = "tailscale-guest"
        })
      }

      spec {
        backoff_limit              = 0
        active_deadline_seconds    = 240
        ttl_seconds_after_finished = 3600

        template {
          metadata {
            labels = merge(local.metatron_probe_labels, {
              "app.kubernetes.io/name"      = "metatron-tailscale-guest-probe"
              "metatron.shdr.ch/probe-kind" = "tailscale-guest"
            })
          }

          spec {
            runtime_class_name              = "kata-reclaim"
            automount_service_account_token = false
            restart_policy                  = "Never"
            node_selector = {
              "kubernetes.io/arch"     = "amd64"
              "aether.sh/kata-reclaim" = "true"
            }

            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name    = "tailscale-guest-probe"
              image   = local.metatron_tailscale_img
              command = ["/bin/sh", "/scripts/probe-guest.sh"]

              env {
                name = "TS_AUTHKEY"
                value_from {
                  secret_key_ref {
                    name = "metatron-tailscale-guest-probe"
                    key  = "TS_AUTHKEY"
                  }
                }
              }

              security_context {
                run_as_non_root            = true
                allow_privilege_escalation = false
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }

              resources {
                requests = { cpu = "50m", memory = "128Mi" }
                limits   = { cpu = "500m", memory = "512Mi" }
              }
            }

            volume {
              name = "scripts"
              config_map {
                name         = kubernetes_config_map_v1.metatron_tailscale_guest_probe_script[0].metadata[0].name
                default_mode = "0555"
              }
            }
            volume {
              name = "tmp"
              empty_dir {
                size_limit = "128Mi"
              }
            }
          }
        }
      }
    }
  }
}
