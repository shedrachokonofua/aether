# =============================================================================
# Metatron Daimyo — OCI Helm Release (`org-personal`), Cedar Policies & Kyverno
# =============================================================================
# Mirrors tofu/home/kubernetes/inquest.tf:
#   - `so/metatron` packages Project/metatron, ConfigBundle/metatron-pentest-skills,
#     SandboxClass/metatron-kali, CaMeL Dual-LLM Agents (planner, reader, cve-author,
#     soc-triage), nightly Schedule, and `personal-tasks` sandbox CNPs as an OCI
#     Helm chart (`oci://registry.gitlab.home.shdr.ch/so/metatron/charts/metatron-daimyo`)
#     targeting existing org `personal` (zero NATS JetStream org roll).
#   - `aether` retains cluster/org security policy boundaries: org-`personal` Cedar
#     `Policy` CRs and cluster-scoped Kyverno sandbox hardening ValidatingPolicy.

locals {
  # Phase-2 opt-in gate: flip to `true` once `metatron-kali` digest image,
  # Recording Proxy subcommand, and org-`personal` `svc:metatron` issuer are live.
  metatron_enable_daimyo_pentest = false

  metatron_daimyo_org      = "personal"
  metatron_daimyo_org_ns   = module.namespace["org-personal"].name
  metatron_daimyo_tasks_ns = module.namespace["personal-tasks"].name
  metatron_cr_labels       = merge(local.daimyo_cr_labels, { "app.kubernetes.io/part-of" = "metatron" })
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
    org             = local.metatron_daimyo_org
    daimyoInstance  = local.daimyo_instance
    project         = "metatron"
    tasksNamespace  = local.metatron_daimyo_tasks_ns
    daimyoNamespace = local.daimyo_ns
    metatron = {
      url       = "http://metatron.${local.metatron_ns}.svc.cluster.local:${local.metatron_port}/mcp"
      audience  = "metatron"
      namespace = local.metatron_ns
      port      = local.metatron_port
    }
    recordingProxy = {
      namespace = local.metatron_probes_ns
      port      = 8080
    }
    sandboxClass = {
      name            = "metatron-kali"
      imageRepository = "${local.gitlab_registry_host}/so/metatron/metatron-kali"
    }
  })]
}

# --- Org `personal` Cedar Policies for Metatron -------------------------------

resource "kubectl_manifest" "daimyo_metatron_policies" {
  for_each = local.metatron_enable_daimyo_pentest ? {
    # Permit operator `user:shdrch` and `svc:metatron` to read/resolve unassigned
    # (`assignees.isEmpty()`) and assigned approvals in org `personal`.
    "metatron-approvals" = <<-CEDAR
      permit (
        principal == User::"user:shdrch",
        action in [Action::"approval::read", Action::"approval::resolve"],
        resource is Approval
      )
      when {
        resource.org == "personal" &&
        (resource.assignees.isEmpty() || resource.assignees.contains(principal.name) || principal.groups.containsAny(resource.assignees))
      };

      permit (
        principal == Service::"svc:metatron",
        action in [Action::"approval::read", Action::"approval::resolve"],
        resource is Approval
      )
      when {
        resource.org == "personal" &&
        (resource.assignees.isEmpty() || resource.assignees.contains(principal.name))
      };
    CEDAR

    # Scoped Metatron service grants beyond Daimyo's baseline Service defaults.
    "metatron-service" = <<-CEDAR
      permit (
        principal == Service::"svc:metatron",
        action == Action::"schedule::read",
        resource is Schedule
      )
      when { resource.org == "personal" && resource.project == "metatron" };

      permit (
        principal == Service::"svc:metatron",
        action == Action::"sandbox::create",
        resource == SandboxClass::"metatron-kali"
      )
      when { resource.org == "personal" };

      permit (
        principal == Service::"svc:metatron",
        action in [Action::"sandbox::use", Action::"sandbox::delete"],
        resource is Sandbox
      )
      when { resource.org == "personal" && resource.class == "metatron-kali" && resource.owner == principal.sub };
    CEDAR

    # Sandbox confinement: only `metatron-planner` tasks (`principal.agent_home`)
    # may allocate `metatron-kali` sandboxes, and only the owning task (`principal.name`,
    # matching Daimyo's `baseline-task-sandbox-owner`) may use or delete them.
    "metatron-sandbox-access" = <<-CEDAR
      permit (
        principal is Task,
        action == Action::"sandbox::create",
        resource == SandboxClass::"metatron-kali"
      )
      when {
        resource.org == "personal" &&
        principal.agent_home == "agents/metatron-planner/home/"
      };

      permit (
        principal is Task,
        action in [Action::"sandbox::use", Action::"sandbox::delete"],
        resource is Sandbox
      )
      when {
        resource.org == "personal" &&
        resource.class == "metatron-kali" &&
        resource.owner == principal.name
      };
    CEDAR

    # Event-triggered Metatron agents (`metatron-cve-author`, `metatron-soc-triage`).
    "metatron-triggers" = <<-CEDAR
      permit (
        principal is Service,
        action == Action::"agent::invoke",
        resource is Operation
      )
      when {
        resource.org == "personal" &&
        resource in Project::"metatron" &&
        [
          "trigger:daimyo.personal.ext.metatron-cve",
          "trigger:daimyo.personal.ext.metatron-tcell"
        ].contains(principal.sub)
      };
    CEDAR
  } : {}

  depends_on = [
    kubectl_manifest.daimyo_org,
    helm_release.metatron_daimyo,
  ]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.key
      namespace = local.metatron_daimyo_org_ns
      labels    = local.metatron_cr_labels
    }
    spec = { text = trimspace(each.value) }
  })
}

# --- Cluster-Scoped Kyverno Admission Guardrail (`metatron-kali` sandboxes) ---

resource "kubectl_manifest" "kyverno_metatron_kali_sandbox_hardening" {
  count      = local.metatron_enable_daimyo_pentest ? 1 : 0
  depends_on = [helm_release.kyverno, module.namespace["personal-tasks"]]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1alpha1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "metatron-kali-sandbox-hardening"
      annotations = {
        "policies.kyverno.io/title"       = "Metatron Kali Sandbox Hardening"
        "policies.kyverno.io/category"    = "Metatron Containment"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Enforce Kata runtime, zero hostPath, zero SA token automount, non-root uid, and zero secret mounts on personal-tasks sandbox pods."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      matchConstraints = {
        namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.metatron_daimyo_tasks_ns } }
        objectSelector    = { matchExpressions = [{ key = "daimyo.shdr.ch/sandbox", operator = "Exists" }] }
        resourceRules = [{
          apiGroups = [""], apiVersions = ["v1"], operations = ["CREATE", "UPDATE"], resources = ["pods"], scope = "Namespaced"
        }]
      }
      validations = [
        { expression = "has(object.spec.runtimeClassName) && (object.spec.runtimeClassName == 'kata' || object.spec.runtimeClassName == 'kata-reclaim')", message = "metatron-kali sandboxes must run under Kata (kata or kata-reclaim).", reason = "Forbidden" },
        { expression = "has(object.spec.automountServiceAccountToken) && object.spec.automountServiceAccountToken == false", message = "metatron-kali sandboxes must set automountServiceAccountToken: false.", reason = "Forbidden" },
        { expression = "!has(object.spec.hostNetwork) || object.spec.hostNetwork == false", message = "metatron-kali sandboxes must not use hostNetwork.", reason = "Forbidden" },
        { expression = "!has(object.spec.hostPID) || object.spec.hostPID == false", message = "metatron-kali sandboxes must not use hostPID.", reason = "Forbidden" },
        { expression = "!has(object.spec.hostIPC) || object.spec.hostIPC == false", message = "metatron-kali sandboxes must not use hostIPC.", reason = "Forbidden" },
        { expression = "!has(object.spec.volumes) || object.spec.volumes.all(v, !has(v.hostPath) && !has(v.secret))", message = "metatron-kali sandboxes must not mount hostPath or Kubernetes Secret volumes.", reason = "Forbidden" },
        { expression = "object.spec.containers.all(c, has(c.securityContext) && c.securityContext.allowPrivilegeEscalation == false && c.securityContext.runAsNonRoot == true && (!has(c.securityContext.privileged) || c.securityContext.privileged == false))", message = "All metatron-kali sandbox containers must run non-root with allowPrivilegeEscalation: false and privileged: false.", reason = "Forbidden" },
      ]
    }
  })
}
