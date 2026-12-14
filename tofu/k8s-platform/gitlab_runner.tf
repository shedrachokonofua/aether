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
  version          = "0.95.2"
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

# Reap orphaned terminal GitLab Runner job pods (Failed/Succeeded). When a
# gitlab-runner manager rolls or restarts while a job is in flight, its job pod
# eventually terminates (e.g. DeadlineExceeded) and is never deleted by any
# controller; kubelet retains the pod's repo emptyDir (up to ~14.5 GiB per
# daimyo build) and pins its container images until the Pod object is deleted.
# Scoped strictly to gitlab-runner namespace pods carrying job.runner.gitlab.com/pod.
resource "kubernetes_role_v1" "kyverno_gitlab_runner_pod_cleanup" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = "kyverno-gitlab-runner-pod-cleanup"
    namespace = module.namespace["gitlab-runner"].name
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "watch", "delete"]
  }
}

resource "kubernetes_role_binding_v1" "kyverno_gitlab_runner_pod_cleanup" {
  depends_on = [helm_release.kyverno, kubernetes_role_v1.kyverno_gitlab_runner_pod_cleanup]

  metadata {
    name      = "kyverno-gitlab-runner-pod-cleanup"
    namespace = module.namespace["gitlab-runner"].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.kyverno_gitlab_runner_pod_cleanup.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "kyverno-cleanup-controller"
    namespace = helm_release.kyverno.namespace
  }
}

resource "kubectl_manifest" "gitlab_runner_orphan_pod_cleanup" {
  depends_on = [
    helm_release.kyverno,
    kubernetes_role_binding_v1.kyverno_gitlab_runner_pod_cleanup,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "NamespacedDeletingPolicy"
    metadata = {
      name      = "gitlab-runner-orphan-pod-cleanup"
      namespace = module.namespace["gitlab-runner"].name
      annotations = {
        "policies.kyverno.io/title"       = "GitLab Runner Orphan Pod Cleanup"
        "policies.kyverno.io/category"    = "CI"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Delete terminated (Failed/Succeeded) GitLab Runner job pods older than 15m so orphaned pods release emptyDir ephemeral storage and unpin container images."
      }
    }
    spec = {
      schedule = "*/15 * * * *"
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          resources   = ["pods"]
        }]
      }
      conditions = [
        {
          name       = "is-gitlab-runner-job-pod"
          expression = "has(object.metadata.labels) && \"job.runner.gitlab.com/pod\" in object.metadata.labels"
        },
        {
          name       = "is-terminal-phase"
          expression = "has(object.status.phase) && object.status.phase in [\"Failed\", \"Succeeded\"]"
        },
        {
          name       = "older-than-15m"
          expression = "time.now() - timestamp(object.metadata.creationTimestamp) > duration(\"15m\") && (!has(object.status.conditions) || object.status.conditions.all(c, c.type != \"Ready\" || (c.status == \"False\" && has(c.lastTransitionTime) && time.now() - timestamp(c.lastTransitionTime) > duration(\"15m\"))))"
        },
      ]
    }
  })
}
