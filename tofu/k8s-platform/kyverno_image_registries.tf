# =============================================================================
# Kyverno image registry allow-list (Deny since 2026-12-06)
# =============================================================================
# Rejects every Pod whose image comes from a registry outside the allow-list.
# Enforced 2026-12-06 after the policy reports were clean (0 failures; the two
# scaled-to-0 karakeep-chrome ReplicaSets from gcr.io were deleted first). A
# new registry has to be added here before a workload can pull from it.
#
# The list is the inventory of the live cluster on 2026-12-04 (every container
# of every Pod, 431 Pods). A reference with no registry host is docker.io.
# The three registries only the vc-seven30 vcluster workloads pull from are
# allowed in that namespace only.

locals {
  image_registry_allowlist = [
    "docker.io",
    "ghcr.io",
    "quay.io",
    "registry.k8s.io",
    "registry.gitlab.home.shdr.ch", # first-party images (so/*)
    "registry.gitlab.com",          # GitLab runner and agent upstream images
    "registry.istio.io",
    "nvcr.io",
    "mirror.gcr.io",
    "lscr.io",
    "reg.kyverno.io",
    "dock.mau.dev",
    "us-docker.pkg.dev", # goldilocks / vpa
    "mcr.microsoft.com",
    "cr.step.sm",
    "docker.hyperdx.io",
  ]

  # Tenant vcluster (vc-seven30): registries used by its workloads and nothing else.
  image_registry_tenant_extra = {
    "vc-seven30" = [
      "xpkg.crossplane.io",
      "xpkg.upbound.io",
      "docker.getoutline.com",
    ]
  }
}

resource "kubectl_manifest" "kyverno_image_registry_allowlist" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "image-registry-allowlist"
      annotations = {
        "policies.kyverno.io/title"       = "Image Registry Allow-list"
        "policies.kyverno.io/category"    = "Supply Chain"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Audit pods whose images come from a registry that is not on the allow-list (tofu/home/kubernetes/kyverno_image_registries.tf)."
      }
    }
    spec = {
      failurePolicy     = "Ignore"
      validationActions = ["Deny"]
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = true }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "images"
          expression = "object.spec.containers.map(c, c.image) + (has(object.spec.initContainers) ? object.spec.initContainers.map(c, c.image) : []) + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers.map(c, c.image) : [])"
        },
        {
          name       = "registries"
          expression = "variables.images.map(i, (i.split('/').size() > 1 && (i.split('/')[0].contains('.') || i.split('/')[0].contains(':') || i.split('/')[0] == 'localhost')) ? i.split('/')[0] : 'docker.io')"
        },
        {
          name       = "allowed"
          expression = "${jsonencode(local.image_registry_allowlist)} + (object.metadata.namespace in ${jsonencode(local.image_registry_tenant_extra)} ? ${jsonencode(local.image_registry_tenant_extra)}[object.metadata.namespace] : [])"
        },
      ]
      validations = [{
        expression        = "variables.registries.all(r, r in variables.allowed)"
        messageExpression = "'Image registry not on the allow-list: ' + variables.registries.filter(r, !(r in variables.allowed)).join(', ')"
        reason            = "Forbidden"
      }]
    }
  })
}
