# =============================================================================
# GitLab Runner - Kubernetes CI Pool (Unprivileged + Rootless BuildKit)
# =============================================================================
# Kubernetes executor for all GitLab CI workloads. Container image builds talk
# over mTLS to the rootless `buildkitd` StatefulSet (`buildkit_rootless.tf`),
# hardware-accelerated KVM jobs opt into `devic.es/kvm: 1` via the
# `gitlab-runner-kvm-device` Kyverno MutatingPolicy, and Daimyo conformance
# runs unprivileged against the isolated `daimyo-conformance` Kata namespace.
# Executor runs with `privileged = false`.
# This release only consumes the runner authentication token.

locals {
  gitlab_runner_namespace       = "gitlab-runner"
  gitlab_runner_release_name    = "gitlab-runner-k8s"
  gitlab_runner_secret_name     = "gitlab-runner-k8s-auth"
  gitlab_runner_auth_token      = local.secrets["gitlab.runner_k8s_token"]
  gitlab_runner_service_account = "gitlab-runner-k8s"
}


resource "kubernetes_secret_v1" "gitlab_runner_auth" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = local.gitlab_runner_secret_name
    namespace = module.namespace["gitlab-runner"].name
  }

  data = {
    "runner-token"              = local.gitlab_runner_auth_token
    "runner-registration-token" = ""
  }
}

resource "helm_release" "gitlab_runner" {
  depends_on = [
    kubernetes_secret_v1.gitlab_runner_auth,
    kubernetes_priority_class_v1.aether_batch,
    kubectl_manifest.buildkit_client_cert,
    kubectl_manifest.buildkitd_statefulset,
  ]

  name             = local.gitlab_runner_release_name
  repository       = "https://charts.gitlab.io"
  chart            = "gitlab-runner"
  namespace        = module.namespace["gitlab-runner"].name
  create_namespace = false
  version          = "0.79.1"
  wait             = true
  timeout          = 300

  values = [templatefile("${path.module}/gitlab_runner.values.yaml.tftpl", {
    gitlab_url           = "https://gitlab.home.shdr.ch/"
    namespace            = module.namespace["gitlab-runner"].name
    runner_secret_name   = kubernetes_secret_v1.gitlab_runner_auth.metadata[0].name
    service_account_name = local.gitlab_runner_service_account
    runner_app_label     = local.gitlab_runner_release_name
    priority_class_name  = local.aether_priority_classes.batch
  })]
}

# Inject `devic.es/kvm: 1` (from generic-device-plugin) into the `build`
# container of gitlab-runner job pods that explicitly request it via
# `KUBERNETES_POD_ANNOTATIONS_*: "ci.aether.shdr.ch/kvm=true"`. Lets
# hardware-accelerated CI jobs (e.g. deskplane Android AVD snapshot baking)
# run unprivileged without host-wide `privileged = true`.
resource "kubectl_manifest" "gitlab_runner_kvm_device" {
  depends_on = [helm_release.kyverno, module.namespace["gitlab-runner"]]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "gitlab-runner-kvm-device"
      annotations = {
        "policies.kyverno.io/title"       = "GitLab Runner KVM Device Injection"
        "policies.kyverno.io/category"    = "CI"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Attach devic.es/kvm=1 to the build container of gitlab-runner pods annotated ci.aether.shdr.ch/kvm=true."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = false }
      }
      matchConstraints = {
        namespaceSelector = {
          matchLabels = {
            "kubernetes.io/metadata.name" = module.namespace["gitlab-runner"].name
          }
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [
        {
          name       = "kvm-requested"
          expression = "has(object.metadata.annotations) && \"ci.aether.shdr.ch/kvm\" in object.metadata.annotations && object.metadata.annotations[\"ci.aether.shdr.ch/kvm\"] == \"true\""
        },
        {
          name       = "build-container-first"
          expression = "object.spec.containers.size() > 0 && object.spec.containers[0].name == \"build\""
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            (!has(object.spec.containers[0].resources) ? [
              JSONPatch{op: "add", path: "/spec/containers/0/resources", value: {}}
            ] : []) +
            (!has(object.spec.containers[0].resources) || !has(object.spec.containers[0].resources.requests) ? [
              JSONPatch{op: "add", path: "/spec/containers/0/resources/requests", value: {}}
            ] : []) +
            (!has(object.spec.containers[0].resources) || !has(object.spec.containers[0].resources.limits) ? [
              JSONPatch{op: "add", path: "/spec/containers/0/resources/limits", value: {}}
            ] : []) + [
              JSONPatch{op: "add", path: "/spec/containers/0/resources/requests/devic.es~1kvm", value: "1"},
              JSONPatch{op: "add", path: "/spec/containers/0/resources/limits/devic.es~1kvm", value: "1"}
            ]
          EOT
        }
      }]
    }
  })
}
