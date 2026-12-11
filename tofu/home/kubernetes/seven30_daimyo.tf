# Seven30 org-level Daimyo Policy CRs. The Org CR itself stays in daimyo.tf
# (kubectl_manifest.daimyo_org["seven30"]).

# An earlier uncommitted draft also declared the Org here, so state tracked
# the same Org CR at two addresses. Drop the duplicate from state without
# deleting the CR.
removed {
  from = kubectl_manifest.daimyo_seven30_org

  lifecycle {
    destroy = false
  }
}

# Seven30 org-level Daimyo policies (host cluster org-seven30 namespace).
# Lets any seven30/* GitLab CI repository create its own Daimyo Project,
# publish ConfigBundles, apply Agents/Workflows, and post attestations
# without hardcoding individual projects in aether.
resource "kubectl_manifest" "daimyo_seven30_ci_policy" {
  depends_on = [module.namespace["org-seven30"]]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "seven30-ci-deploy"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = <<-CEDAR
        permit (
          principal is Service,
          action == Action::"project::create",
          resource is Project
        ) when { principal.name like "ci:seven30/*" };

        permit (
          principal is Service,
          action in [Action::"bundle::create", Action::"bundle::update"],
          resource is Bundle
        ) when { principal.name like "ci:seven30/*" };

        permit (
          principal is Service,
          action in [Action::"agent::create", Action::"agent::update"],
          resource is Agent
        ) when { principal.name like "ci:seven30/*" };

        permit (
          principal is Service,
          action in [Action::"workflow::create", Action::"workflow::update"],
          resource is Workflow
        ) when { principal.name like "ci:seven30/*" };

        permit (
          principal is Service,
          action == Action::"attestation::write",
          resource is Org
        ) when { principal.name like "ci:seven30/*" };
      CEDAR
    }
  })
}

# Allows foundry-web's Keycloak service account (`foundry-service` in realms/seven30,
# authenticated as User::"user:service-account-foundry-service") to start/read/cancel
# Seven30 Studio workflows and tasks (Foundry, Naming, Marrow, Ivy) in org-seven30.
resource "kubectl_manifest" "daimyo_seven30_foundry_service_policy" {
  depends_on = [module.namespace["org-seven30"]]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "seven30-foundry-service"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = <<-CEDAR
        permit (
          principal == User::"user:service-account-foundry-service",
          action in [
            Action::"workflow::start",
            Action::"workflow::read",
            Action::"workflow::cancel",
            Action::"agent::invoke",
            Action::"agent::read",
            Action::"task::read",
            Action::"task::cancel",
            Action::"artifact::read"
          ],
          resource
        );
      CEDAR
    }
  })
}

# Default-deny egress CNP for CRD-only namespace `org-seven30` (0 workloads;
# mirrors `org_metatron_default_deny_egress` in metatron_daimyo.tf and severs
# the unsegmented graph edge to OpenBao:8200 — verified SAFE 12/12 invariants).
resource "kubectl_manifest" "org_seven30_default_deny_egress" {
  depends_on = [module.namespace["org-seven30"], helm_release.cilium]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "org-seven30-default-deny-egress"
      namespace = module.namespace["org-seven30"].name
      labels    = local.daimyo_cr_labels
    }
    spec = {
      endpointSelector = {}
      egress           = [{}]
    }
  })
}
