# =============================================================================
# Inquest v2 — Daimyo-native multi-signal incident triage (sibling repo so/inquest)
# =============================================================================
# Zero pods / zero custom runtime: ships 4 Daimyo CRs in namespace org-personal
# (`Project/inquest`, `ConfigBundle/inquest-skills`, `Agent/inquest-planner`,
# `Workflow/inquest-triage`) packaged as an OCI Helm chart published from
# `so/inquest` main (`oci://registry.gitlab.home.shdr.ch/so/inquest/charts`).
#
# Dark behind `inquest_v2_chart_enabled = false` until:
#   1. Daimyo CRDs (Org, Agent, Workflow) + server release with workflow
#      primitives (`0c3b1bda`) are applied.
#   2. `so/inquest` main CI has published `0.1.0-g${local.inquest_v2_release}`.
#   3. OpenBao secrets `kv/orgs/personal/inquest-gitlab-incidents` (`token`)
#      and `kv/orgs/personal/cicada-automation` (`client_secret`) are populated.
# =============================================================================

locals {
  inquest_v2_chart_enabled = false
  # so/inquest main (OCI chart published by chart-publish CI job #20790):
  inquest_v2_release = "0eb8b6f6f5578fab1962d305dda06aaf0d40c893"
}

resource "helm_release" "inquest" {
  count = local.inquest_v2_chart_enabled ? 1 : 0

  depends_on = [
    helm_release.daimyo,
    helm_release.meridian,
    kubernetes_deployment_v1.mcp_k8s_ro,
    kubernetes_manifest.cicada_ingress,
    kubectl_manifest.daimyo_org,
  ]

  name                = "inquest"
  namespace           = "org-personal"
  repository          = "oci://${local.gitlab_registry_host}/so/inquest/charts"
  chart               = "inquest"
  version             = "0.1.0-g${local.inquest_v2_release}"
  repository_username = var.secrets["gitlab.registry_pull_user"]
  repository_password = var.secrets["gitlab.registry_pull_token"]
  create_namespace    = false
  wait                = true
  atomic              = true
  timeout             = 300

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.inquest_v2_release))
      error_message = "inquest_v2_release must be the full commit sha so/inquest CI published an OCI chart for."
    }
  }

  values = [yamlencode({
    org            = "personal"
    daimyoInstance = local.daimyo_instance
    meridian = {
      url = "${local.meridian_url}/mcp"
    }
    cicada = {
      baseUrl = "http://cicada.${local.cicada_ns}.svc.cluster.local:${local.cicada_port}"
    }
  })]
}
