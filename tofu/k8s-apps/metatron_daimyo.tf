# =============================================================================
# Metatron Daimyo — OCI Helm Release (`org-personal`, Cedar & Kyverno Included)
# =============================================================================
# `so/metatron` packages Project/metatron, ConfigBundle/metatron-pentest-skills,
# SandboxClass/metatron-kali, CaMeL Dual-LLM Agents, nightly Schedule, sandbox
# CNPs, org-`personal` Cedar Policies, and Kyverno sandbox hardening inside the
# OCI Helm chart (`charts/metatron-daimyo`).

locals {
  metatron_enable_daimyo_pentest = true
  metatron_daimyo_org            = "personal"
  metatron_daimyo_org_ns         = local.namespaces["org-personal"]
  metatron_daimyo_tasks_ns       = local.namespaces["personal-tasks"]
}

resource "helm_release" "metatron_daimyo" {
  count = local.metatron_enable_daimyo_pentest ? 1 : 0

  depends_on = [
    helm_release.daimyo,
    helm_release.metatron,
    kubectl_manifest.daimyo_org,
    kubectl_manifest.daimyo_agent_crd,
    kubectl_manifest.daimyo_configbundle_crd,
    kubectl_manifest.daimyo_sandboxclass_crd,
    kubectl_manifest.daimyo_schedule_crd,
    kubectl_manifest.daimyo_workflow_crd,
  ]

  name             = "metatron-daimyo"
  namespace        = local.metatron_daimyo_org_ns
  repository       = "oci://${local.gitlab_registry_host}/so/metatron/charts"
  chart            = "metatron-daimyo"
  version          = "0.1.0-g${local.metatron_release}"
  create_namespace = false
  wait             = true
  atomic           = true
  timeout          = 300
  max_history      = 5

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.metatron_release))
      error_message = "metatron_release must be the full commit sha so/metatron CI published an OCI chart for."
    }
  }

  values = [yamlencode({
    org                     = local.metatron_daimyo_org
    daimyoInstance          = local.daimyo_instance
    project                 = "metatron"
    tasksNamespace          = local.metatron_daimyo_tasks_ns
    daimyoNamespace         = local.daimyo_ns
    metatron                = { url = "http://metatron.${local.metatron_ns}.svc.cluster.local:${local.metatron_port}/mcp", audience = "metatron", namespace = local.metatron_ns, port = local.metatron_port }
    sourcegull              = { enabled = true, url = "http://meridian.${local.meridian_namespace}.svc.cluster.local:8080/mcp", audience = "meridian", namespace = local.meridian_namespace, port = 8080 }
    recordingProxy          = { namespace = local.metatron_probes_ns, port = 8081 }
    sandboxClass            = { name = "metatron-kali", image = "${local.gitlab_registry_host}/so/metatron/metatron-kali@${local.metatron_kali_image_digest}", imageRepository = "" }
    swarmSandboxClass       = { enabled = true, name = "metatron-kali-swarm", runtimeClassName = "kata-swarm", image = "${local.gitlab_registry_host}/so/metatron/metatron-kali@${local.metatron_kali_image_digest}", resources = { cpu = "4", memory = "8Gi", workspace = "8Gi", requests = { cpu = "2", memory = "4Gi" } } }
    cedarPolicies           = { enabled = true }
    kyvernoSandboxHardening = { enabled = true }
    daimyoCrdRelease        = local.daimyo_chart_release
  })]
}

# --- Default-deny egress CiliumNetworkPolicies for reserved Metatron namespaces ---
# Closes the unsegmented-to-OpenBao (10.0.2.x:8200) OpenGraph path on both
# `metatron-tasks` and `org-metatron` (Flight-Simulator verified: safe_to_apply=true,
# 12/12 invariants preserved, 0 lost).
resource "kubectl_manifest" "metatron_tasks_default_deny_egress" {

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "metatron-tasks-default-deny-egress"
      namespace = local.namespaces["metatron-tasks"]
      labels    = local.metatron_labels
    }
    spec = {
      endpointSelector = {}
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
              "io.kubernetes.pod.namespace" = local.metatron_probes_ns
              "app.kubernetes.io/name"      = "metatron-recording-proxy"
            }
          }]
          toPorts = [{
            ports = [{ port = "8081", protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.metatron_ns
              "app.kubernetes.io/name"      = "metatron"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{
            ports = [{ port = "80", protocol = "TCP" }]
          }]
        },
      ]
    }
  })
}

resource "kubectl_manifest" "org_metatron_default_deny_egress" {

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "org-metatron-default-deny-egress"
      namespace = local.namespaces["org-metatron"]
      labels    = local.metatron_labels
    }
    spec = {
      endpointSelector = {}
      egress           = [{}]
    }
  })
}
