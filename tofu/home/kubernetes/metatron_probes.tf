# =============================================================================
# Metatron Probes — Boundary Secrets & Offline Kubescape OpenVEX Operator
# =============================================================================
# Workloads, HTTPRoutes (`oast.home.shdr.ch`), Kyverno Kata CVE-2026-50540
# guard, Recording Proxy, and probe CronJobs are rendered by `helm_release.metatron`.
# This file retains ONLY probe boundary secrets and upstream `helm_release.kubescape`.

locals {
  metatron_enable_kubescape          = true
  metatron_enable_active_probes      = true
  metatron_oast_host                 = "oast.home.shdr.ch"
  metatron_oast_vip                  = "10.0.3.29"
  metatron_kubescape_ns              = module.namespace["kubescape"].name
  metatron_otlp_logs_url             = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/logs"
  metatron_probe_labels              = { "app.kubernetes.io/part-of" = "metatron", "app.kubernetes.io/managed-by" = "opentofu" }
  metatron_assumed_breach_namespaces = { "pop" = module.namespace["pop"].name, "vc-seven30" = local.vcluster_namespace, "metatron-probes" = local.metatron_probes_ns }
}

# --- 1. Interactsh OAST Auth Secret -------------------------------------------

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
  data = { INTERACTSH_TOKEN = random_password.metatron_interactsh_token.result }
}

# --- 2. Kubescape eBPF Runtime Reachability & OpenVEX (offline/local-only) ----

resource "helm_release" "kubescape" {
  count      = local.metatron_enable_kubescape ? 1 : 0
  depends_on = [module.namespace["kubescape"], kubernetes_priority_class_v1.node_agent, kubernetes_storage_class_v1.ceph_rbd]

  name       = "kubescape"
  repository = "https://kubescape.github.io/helm-charts/"
  chart      = "kubescape-operator"
  namespace  = local.metatron_kubescape_ns
  version    = "1.42.0"
  wait       = true
  timeout    = 600

  values = [yamlencode({
    clusterName       = var.cluster_name
    excludeNamespaces = "kubescape,kube-system,kube-public,kube-node-lease,kubeconfig,gmp-system,gmp-public,gitlab-runner"
    capabilities = {
      operator           = "enable", configurationScan = "disable", continuousScan = "disable", nodeScan = "disable",
      nodeSbomGeneration = "enable", scanEmbeddedSBOMs = "disable", vulnerabilityScan = "enable", relevancy = "enable",
      vexGeneration      = "enable", runtimeObservability = "enable", networkPolicyService = "disable", networkEventsStreaming = "disable",
      runtimeDetection   = "disable", malwareDetection = "disable", nodeProfileService = "disable", admissionController = "disable",
      httpDetection      = "disable", seccompProfileService = "disable", sandboxSeccomp = "disable", manageWorkloads = "disable",
      syncSBOM           = "disable", agentRuntimePosture = "disable", riskAcceptance = "disable", remediation = "disable",
      autoUpgrading      = "disable", kubescapeOffline = "enable", prometheusExporter = "disable",
    }
    configurations = { priorityClass = { enabled = false } }
    persistence    = { storageClass = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name, accessMode = "ReadWriteOnce", size = { backingStorage = "10Gi", kubevuln = "5Gi" } }
    nodeAgent = {
      gomemlimitPercentage = 0.8
      config = {
        maxLearningPeriod = "24h", updatePeriod = "10m", hostSensor = { enabled = false },
        tracers = {
          capSys  = "disable", dns = "disable", exec = "enable", exit = "enable",
          fork    = "enable", hardlink = "disable", http = "disable", iouring = "disable",
          network = "disable", open = "enable", ptrace = "disable", randomx = "disable",
          seccomp = "disable", ssh = "disable", symlink = "disable", kmod = "disable",
          unshare = "disable", bpf = "disable", top = "disable",
        }
      }
      resources   = { requests = { cpu = "100m", memory = "128Mi" }, limits = { cpu = "2", memory = "2Gi" } }
      sbomScanner = { enabled = true, resources = { requests = { cpu = "50m", memory = "64Mi" }, limits = { cpu = "1", memory = "4Gi" } } }
    }
    kubevuln = { gomemlimitPercentage = 0.8, resources = { requests = { cpu = "50m", memory = "256Mi" }, limits = { cpu = "2", memory = "2Gi" } } }
    storage  = { gomemlimitPercentage = 0.8, resources = { requests = { cpu = "100m", memory = "400Mi" }, limits = { cpu = "1500m", memory = "1500Mi" } } }
  })]
}

# --- 3. Active Probe Secrets (Phase-2/3 gated) --------------------------------

resource "kubernetes_secret_v1" "metatron_assumed_breach_registry" {
  for_each   = local.metatron_enable_active_probes ? local.metatron_assumed_breach_namespaces : {}
  depends_on = [module.namespace]
  metadata {
    name      = "metatron-assumed-breach-registry"
    namespace = each.value
    labels    = local.metatron_probe_labels
  }
  type = "kubernetes.io/dockerconfigjson"
  data = { ".dockerconfigjson" = local.metatron_dockerconfigjson }
}

resource "kubectl_manifest" "metatron_tailscale_guest_probe_secret" {
  count      = local.metatron_enable_active_probes ? 1 : 0
  depends_on = [module.namespace["metatron-probes"], kubectl_manifest.namespace_secret_store["metatron-probes"]]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "metatron-tailscale-guest-probe", namespace = local.metatron_probes_ns, labels = local.metatron_probe_labels }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "metatron-tailscale-guest-probe", creationPolicy = "Owner" }
      data            = [{ secretKey = "TS_AUTHKEY", remoteRef = { key = "${local.eso_secret_path_prefix}/${local.metatron_probes_ns}/tailscale-guest-probe", property = "authkey" } }]
    }
  })
}

# Synthetic low-priv OIDC auth profile credentials mounted strictly into `metatron-recording-proxy`
# (NEVER mounted into Kata Kali sandboxes — selected via `X-Metatron-Auth-Profile: user-a|user-b|anon`).
resource "kubernetes_secret_v1" "metatron_recording_proxy_auth" {
  depends_on = [module.namespace["metatron-probes"]]
  metadata {
    name      = "metatron-recording-proxy-auth"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-recording-proxy" })
  }
  type = "Opaque"
  data = {
    client_secret   = var.metatron_proxy_auth_client_secret
    user_a_password = var.metatron_pentest_user_a_password
    user_b_password = var.metatron_pentest_user_b_password
  }
}
