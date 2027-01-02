# =============================================================================
# Metatron Probes — Boundary Secrets, Egress Policies & Kubescape Operator
# =============================================================================
# Workloads, HTTPRoutes (`oast.home.shdr.ch`), Kyverno Kata CVE-2026-50540
# guard, Recording Proxy, and probe CronJobs are rendered by `helm_release.metatron`.
# This file retains probe boundary secrets, namespace-wide egress isolation
# policies, and upstream `helm_release.kubescape`.

locals {
  metatron_enable_kubescape          = true
  metatron_enable_active_probes      = true
  metatron_oast_host                 = "oast.home.shdr.ch"
  metatron_oast_vip                  = "10.0.3.29"
  metatron_kubescape_ns              = local.namespaces["kubescape"]
  metatron_otlp_logs_url             = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/logs"
  metatron_probe_labels              = { "app.kubernetes.io/part-of" = "metatron", "app.kubernetes.io/managed-by" = "opentofu" }
  metatron_assumed_breach_namespaces = { "pop" = local.namespaces["pop"], "vc-seven30" = local.vcluster_namespace, "metatron-probes" = local.metatron_probes_ns }
  metatron_openbao_ip                = yamldecode(file("${path.module}/../../config/vm.yml")).openbao.ip
  metatron_proxmox_niobe_ip          = yamldecode(file("${path.module}/../../ansible/inventory/hosts.yml")).all.children.home.children.machines.hosts.niobe.ansible_host
}

# --- 1. Interactsh OAST Auth Secret -------------------------------------------

resource "random_password" "metatron_interactsh_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "metatron_interactsh_auth" {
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
  count = local.metatron_enable_kubescape ? 1 : 0

  name        = "kubescape"
  repository  = "https://kubescape.github.io/helm-charts/"
  chart       = "kubescape-operator"
  namespace   = local.metatron_kubescape_ns
  version     = "1.43.0"
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    clusterName       = local.cluster_name
    excludeNamespaces = "kubescape,kube-system,kube-public,kube-node-lease,kubeconfig,gmp-system,gmp-public,gitlab-runner"
    # Stop profiling ephemeral Trivy scan Jobs (2,728 of 4,608 ContainerProfiles on 2026-12-26)
    # while keeping VEX reachability on persistent trivy-operator and trivy-server pods.
    excludeLabels = { "app.kubernetes.io/managed-by" = ["trivy-operator"] }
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
    persistence    = { storageClass = local.platform_cfg.storage_class_ceph_rbd, accessMode = "ReadWriteOnce", size = { backingStorage = "10Gi", kubevuln = "5Gi" } }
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
    # kubevuln unpacks large images in /tmp, so /tmp is a Ceph volume that lives as long as the pod.
    # maxSBOMSize matches the storage server's default limit for one sbomsyfts object
    # (chart 1.42.0 values.yaml, storage.kindQueues: 100,000,000 bytes).
    # These limits are not tested under load. The chart also gives both size limits to node-agent.
    kubevuln = { gomemlimitPercentage = 0.8, resources = { requests = { cpu = "50m", memory = "256Mi" }, limits = { cpu = "2", memory = "4Gi" } }, tmpDirPersistence = { enabled = true, ephemeral = true, storageClassName = local.platform_cfg.storage_class_ceph_rbd, accessModes = ["ReadWriteOnce"], size = "50Gi" }, config = { maxImageSize = 21474836480, maxSBOMSize = 100000000, scanTimeout = "20m" } }
    storage = {
      gomemlimitPercentage = 0.8, resources = { requests = { cpu = "100m", memory = "400Mi" }, limits = { cpu = "1500m", memory = "1500Mi" } }
      # Drop computed virtual lists (generatednetworkpolicies, configurationscansummaries,
      # vulnerabilitysummaries). generatednetworkpolicies scans every ContainerProfile per
      # request (>60s), stalling kube-controller-manager's metadataInformer and freezing
      # ResourceQuota cluster-wide. Chart 1.43.0 also defaults VEX maxObjectSize to 10 MB.
      disableVirtualCRDs = true
      # storage v0.0.451 needed one disk write for each 4 KiB, so large results passed the 34s
      # create limit. Rollback: remove this override to return to the chart 1.43.0 default
      # (v0.0.451). Remove it at chart 1.44.0 or later, which uses v0.0.470 by default.
      image = { tag = "v0.0.470@sha256:5b2be7741e3bbf0f418f9caf01d1db11440ba51e37b60a75bee06267514678f5" }
    }
  })]
}

# --- 3. Active Probe Secrets (Phase-2/3 gated) --------------------------------

resource "kubernetes_secret_v1" "metatron_assumed_breach_registry" {
  for_each = local.metatron_enable_active_probes ? local.metatron_assumed_breach_namespaces : {}
  metadata {
    name      = "metatron-assumed-breach-registry"
    namespace = each.value
    labels    = local.metatron_probe_labels
  }
  type = "kubernetes.io/dockerconfigjson"
  data = { ".dockerconfigjson" = local.metatron_dockerconfigjson }
}

resource "kubectl_manifest" "metatron_tailscale_guest_probe_secret" {
  count = local.metatron_enable_active_probes ? 1 : 0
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
  metadata {
    name      = "metatron-recording-proxy-auth"
    namespace = local.metatron_probes_ns
    labels    = merge(local.metatron_probe_labels, { "app.kubernetes.io/name" = "metatron-recording-proxy" })
  }
  type = "Opaque"
  data = {
    client_secret   = local.metatron_proxy_auth_client_secret
    user_a_password = local.metatron_pentest_user_a_password
    user_b_password = local.metatron_pentest_user_b_password
  }
}

# --- 4. Namespace-Wide Egress Isolation & Targeted Denies --------------------
# Native NetworkPolicy activates egress default-deny for every pod in
# `metatron-probes` (including unlabeled pods) while leaving ingress unchanged.
# Explicit allows from matching policies (aether-cluster-baseline DNS and API
# access for Kyverno dry-runs, Recording Proxy, Interactsh, guest probe) remain
# unioned; the separate CiliumNetworkPolicy egressDeny objects below win over
# every allow (Cilium 1.19+ forbids mixing toCIDR and toEndpoints in one policy).

resource "kubernetes_network_policy_v1" "metatron_probes_default_deny_egress" {
  metadata {
    name      = "metatron-probes-default-deny-egress"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_probe_labels
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]
  }
}

# Narrowly override Recording Proxy's 10.0.2.0/24:8200 grant for OpenBao and
# add an explicit deny for Proxmox (`niobe`), resolving both hosts from repo
# inventory/config. Other Recording Proxy targets stay allowed.
resource "kubectl_manifest" "metatron_probes_deny_infra_cidr" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "metatron-probes-deny-infra-cidr"
      namespace = local.metatron_probes_ns
      labels    = local.metatron_probe_labels
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egressDeny = [
        {
          toCIDR = ["${local.metatron_openbao_ip}/32"]
          toPorts = [{
            ports = [{ port = "8200", protocol = "TCP" }]
          }]
        },
        {
          toCIDR = ["${local.metatron_proxmox_niobe_ip}/32"]
          toPorts = [{
            ports = [{ port = "8006", protocol = "TCP" }]
          }]
        },
      ]
    }
  })
}

# Deny shared `daimyo-system`/`daimyo-pg` on TCP 5432 without affecting
# Recording Proxy's active `metatron`/`metatron-cnpg` database on port 5432.
resource "kubectl_manifest" "metatron_probes_deny_daimyo_pg" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "metatron-probes-deny-daimyo-pg"
      namespace = local.metatron_probes_ns
      labels    = local.metatron_probe_labels
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egressDeny = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "cnpg.io/cluster"             = "daimyo-pg"
            }
          }]
          toPorts = [{
            ports = [{ port = "5432", protocol = "TCP" }]
          }]
        },
      ]
    }
  })
}
