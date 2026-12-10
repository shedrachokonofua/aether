# =============================================================================
# GitLab Runner - Kubernetes Image Build Pool
# =============================================================================
# Dedicated runner for container image builds that should move off the VM-based
# Podman runner first. The instance runner itself must be created in GitLab with:
#   - run untagged jobs: enabled (lint/test/e2e that need nested privileged pods)
#   - tag list: buildah (optional explicit tag for image-build jobs)
# Executor config sets privileged=true so untagged e2e can `podman run --privileged`
# (systemd-in-container). Do not rely on a separate `privileged`-tagged runner.
# This release only consumes the runner authentication token.

locals {
  gitlab_runner_namespace       = "gitlab-runner"
  gitlab_runner_release_name    = "gitlab-runner-k8s"
  gitlab_runner_secret_name     = "gitlab-runner-k8s-auth"
  gitlab_runner_auth_token      = var.secrets["gitlab.runner_k8s_token"]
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
