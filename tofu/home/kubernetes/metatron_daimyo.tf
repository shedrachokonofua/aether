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
    recordingProxy          = { namespace = local.metatron_probes_ns, port = 8081 }
    sandboxClass            = { name = "metatron-kali", image = "${local.gitlab_registry_host}/so/metatron/metatron-kali@${local.metatron_kali_image_digest}", imageRepository = "" }
    cedarPolicies           = { enabled = true }
    kyvernoSandboxHardening = { enabled = true }
  })]
}
