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
  metatron_daimyo_org_ns         = module.namespace["org-personal"].name
  metatron_daimyo_tasks_ns       = module.namespace["personal-tasks"].name
}

resource "helm_release" "metatron_daimyo" {
  count = local.metatron_enable_daimyo_pentest ? 1 : 0

  depends_on = [
    helm_release.daimyo,
    helm_release.metatron,
    helm_release.kyverno,
    kubectl_manifest.daimyo_org,
    kubectl_manifest.daimyo_agent_crd,
    kubectl_manifest.daimyo_configbundle_crd,
    kubectl_manifest.daimyo_sandboxclass_crd,
    kubectl_manifest.daimyo_schedule_crd,
    kubectl_manifest.daimyo_workflow_crd,
  ]

  name                = "metatron-daimyo"
  namespace           = local.metatron_daimyo_org_ns
  repository          = "oci://${local.gitlab_registry_host}/so/metatron/charts"
  chart               = "metatron-daimyo"
  version             = "0.1.0-g${local.metatron_release}"
  repository_username = var.secrets["gitlab.registry_pull_user"]
  repository_password = var.secrets["gitlab.registry_pull_token"]
  create_namespace    = false
  wait                = true
  atomic              = true
  timeout             = 300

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
    cedarPolicies           = { enabled = true }
    kyvernoSandboxHardening = { enabled = true }
  })]
}

# --- Default-deny egress CiliumNetworkPolicies for reserved Metatron namespaces ---
# Closes the unsegmented-to-OpenBao (10.0.2.x:8200) OpenGraph path on both
# `metatron-tasks` and `org-metatron` (Flight-Simulator verified: safe_to_apply=true,
# 12/12 invariants preserved, 0 lost).
resource "kubectl_manifest" "metatron_tasks_default_deny_egress" {
  depends_on = [module.namespace["metatron-tasks"], helm_release.cilium]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "metatron-tasks-default-deny-egress"
      namespace = module.namespace["metatron-tasks"].name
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
  depends_on = [module.namespace["org-metatron"], helm_release.cilium]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "org-metatron-default-deny-egress"
      namespace = module.namespace["org-metatron"].name
      labels    = local.metatron_labels
    }
    spec = {
      endpointSelector = {}
      egress           = [{}]
    }
  })
}
