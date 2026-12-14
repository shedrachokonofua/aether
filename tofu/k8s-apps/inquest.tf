# =============================================================================
# Inquest v3 — Daimyo-native multi-signal incident triage (sibling repo so/inquest)
# =============================================================================
# Zero pods / zero custom runtime: ships 6 Daimyo CRs in namespace org-personal
# (`Project/inquest`, `ConfigBundle/inquest-skills`, `Agent/inquest-lead`,
# `Agent/inquest-telemetry`, `Agent/inquest-code`, `Workflow/inquest-triage`)
# packaged as an OCI Helm chart published from `so/inquest` main
# (`oci://registry.gitlab.home.shdr.ch/so/inquest/charts`).
#
# Dark behind `inquest_v2_chart_enabled = false` until:
#   1. Daimyo CRDs (Org, Agent, Workflow) + server release with workflow
#      primitives (`0c3b1bda`) are applied.
#   2. `so/inquest` main CI has published `0.1.0-g${local.inquest_v2_release}`.
#   3. OpenBao secrets `kv/orgs/personal/inquest-gitlab-incidents` (`token`)
#      and `kv/orgs/personal/cicada-automation` (`client_secret`) are populated.
# =============================================================================

locals {
  # Cicada v2 cutover: Inquest dispatch is retired by removing its webhook
  # triggers (daimyo.tf inquest_v2_daimyo_webhooks = false); Grafana alerts go
  # to Cicada. The chart and its Cedar policies stay installed and inert
  # because removing them is a delete, which yuba patch mode blocks; drop them
  # in an owner-run reconcile.
  inquest_v2_chart_enabled = true
  # so/inquest main (OCI chart published by chart-publish CI):
  # 583fb382 (pipeline 21213): Release B trial — drop clickstack_describe_source on inquest-lead
  # only (sourcegull + lead prompt unchanged), raise leadMaxTurns/specialistMaxTurns to 30,
  # workflow.swarmTimeout to 18m (3 phases x 6m memberTurnDeadline), resolve.swarmTimeout to 8m.
  # f1e29a7c (pipeline 21232): spring cleaning — drop unused Agent/inquest-planner, deduplicate
  # Helm/CEL helpers, align v3 metadata/docs (zero behavioral change to active swarm/workflow).
  # aaee26b2 (pipeline 21370): wire read-only inquest-kb memory on inquest-lead, open approvals
  # pre-flight (fetch_open_approvals), and deterministic sanitized record_kb (?org=personal).
  # 517841d3: update GitLab paths from so/aether/* to so/aether and so/incidents.
  inquest_v2_release = "517841d38f82aa9fd795d0ca1529075f5f48c1fe"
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

  name             = "inquest"
  namespace        = "org-personal"
  repository       = "oci://${local.gitlab_registry_host}/so/inquest/charts"
  chart            = "inquest"
  version          = "0.1.0-g${local.inquest_v2_release}"
  create_namespace = false
  wait             = true
  atomic           = true
  timeout          = 300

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

# Org `personal`: Daimyo's baseline permits `workflow::start` for Users and
# Schedules (`schedule:<org>/workflow/<wf>/<name>`), intentionally requiring an
# org Policy for event-triggered workflows (`Service::"trigger:<subject>"`).
# Scope strictly to Inquest's three webhook subjects and `Workflow::"inquest-triage"`,
# and allow org users (`user:shdrch`) to read and cancel runs started by those
# triggers (since triggered runs are owned by `trigger:...`, not the user).
resource "kubectl_manifest" "daimyo_inquest_triage_policy" {
  count = local.inquest_v2_chart_enabled ? 1 : 0

  depends_on = [
    kubectl_manifest.daimyo_org,
    helm_release.inquest,
  ]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "inquest-triage-triggers"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = <<-CEDAR
        permit (
          principal is Service,
          action in [Action::"workflow::start", Action::"workflow::read"],
          resource == Workflow::"inquest-triage"
        )
        when {
          resource.org == "personal" &&
          resource in Project::"inquest" &&
          [
            "trigger:daimyo.personal.ext.signal-grafana",
            "trigger:daimyo.personal.ext.signal-turmeric",
            "trigger:daimyo.personal.ext.signal-metatron"
          ].contains(principal.sub)
        };

        permit (
          principal is Service,
          action == Action::"workflow::read",
          resource is WorkflowRun
        )
        when {
          resource.org == "personal" &&
          resource in Workflow::"inquest-triage" &&
          resource.owner == principal.sub
        };

        permit (
          principal is User,
          action in [Action::"workflow::read", Action::"workflow::cancel"],
          resource is WorkflowRun
        )
        when {
          resource.org == "personal" &&
          resource in Workflow::"inquest-triage"
        };

        permit (
          principal is User,
          action in [Action::"swarm::read", Action::"swarm::post", Action::"swarm::close"],
          resource is Swarm
        )
        when {
          resource.org == "personal" &&
          resource in Project::"inquest"
        };
      CEDAR
    }
  })
}

# Org `personal`: least-privilege policy for Inquest v3's workflow service
# identity (`svc:inquest-workflow`, Keycloak client `inquest-workflow`).
# Permits ONLY reading open approvals assigned to `user:shdrch` (so firing runs
# deduplicate against pending high-risk proposals) and writing sanitized
# incident notes into Project `inquest`'s dedicated `inquest-kb` memory store.
# The forbid overrides all baseline Service default permits (agents, tasks,
# sessions, other stores, resolving approvals).
resource "kubectl_manifest" "daimyo_inquest_workflow_policy" {
  count = local.inquest_v2_chart_enabled ? 1 : 0

  depends_on = [
    kubectl_manifest.daimyo_org,
    helm_release.inquest,
  ]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "inquest-workflow"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = <<-CEDAR
        permit (
          principal == Service::"svc:inquest-workflow",
          action == Action::"approval::read",
          resource is Approval
        )
        when {
          resource.org == "personal" &&
          resource.assignees.contains("user:shdrch")
        };

        permit (
          principal == Service::"svc:inquest-workflow",
          action == Action::"memory::write",
          resource is MemoryStore
        )
        when {
          resource.org == "personal" &&
          resource in Project::"inquest" &&
          resource.name == "inquest-kb"
        };

        forbid (principal == Service::"svc:inquest-workflow", action, resource)
        unless {
          (resource is Approval && action == Action::"approval::read" && resource.org == "personal" && resource.assignees.contains("user:shdrch")) ||
          (resource is MemoryStore && action == Action::"memory::write" && resource.org == "personal" && resource in Project::"inquest" && resource.name == "inquest-kb")
        };
      CEDAR
    }
  })
}
