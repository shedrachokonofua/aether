# =============================================================================
# Daimyo dev namespace — access + shared aether-nats mTLS identity
# =============================================================================
# The dev services (Postgres, RustFS S3) live in the daimyo repo under
# deploy/dev/k8s and are applied by scripts/dev-native.sh from the Coder
# workspace. NATS is consolidated onto shared `aether-nats` (`events` namespace,
# `DAIMYO_DEV` account) via an auto-rotated 24h `step-ca` client certificate
# (`daimyo-dev-nats-tls`), which `scripts/dev-native.sh env` reads using the
# workspace pod's ServiceAccount (`default` in namespace `coder`).
#
# Production (namespace daimyo-system, its CNPG cluster, its NATS accounts, its
# buckets) is unrelated and not referenced here.

locals {
  daimyo_dev_ns = module.namespace["daimyo-dev"].name
  daimyo_dev_labels = {
    app                          = "daimyo-dev"
    "app.kubernetes.io/managed-by" = "opentofu"
    "app.kubernetes.io/part-of"    = "daimyo"
  }
}

resource "kubernetes_secret_v1" "daimyo_dev_step_ca_provisioner" {
  depends_on = [module.namespace["daimyo-dev"]]

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.daimyo_dev_ns
    labels    = local.daimyo_dev_labels
  }

  data = {
    password = var.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "daimyo_dev_step_issuer" {
  depends_on = [
    helm_release.step_issuer,
    kubernetes_secret_v1.daimyo_dev_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.daimyo_dev_ns
      labels    = local.daimyo_dev_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.daimyo_dev_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.daimyo_dev_ns
        }
      }
    }
  })
}

resource "kubectl_manifest" "daimyo_dev_nats_cert" {
  depends_on = [kubectl_manifest.daimyo_dev_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "daimyo-dev-nats-tls"
      namespace = local.daimyo_dev_ns
      labels    = local.daimyo_dev_labels
    }
    spec = {
      secretName  = "daimyo-dev-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "daimyo-dev-nats-client"
      uris       = [local.events_nats_daimyo_dev_client_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "kubernetes_role_v1" "daimyo_dev_workspace" {
  depends_on = [module.namespace["daimyo-dev"]]

  metadata {
    name      = "daimyo-dev-workspace"
    namespace = module.namespace["daimyo-dev"].name
    labels    = { app = "daimyo-dev" }
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "services", "endpoints", "configmaps", "secrets", "persistentvolumeclaims"]
    verbs      = ["create", "delete", "get", "list", "patch", "update", "watch"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create", "get"]
  }

  rule {
    api_groups = [""]
    resources  = ["events"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["statefulsets", "deployments"]
    verbs      = ["create", "delete", "get", "list", "patch", "update", "watch"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "delete", "get", "list", "patch", "update", "watch"]
  }
}

resource "kubernetes_role_binding_v1" "daimyo_dev_workspace" {
  metadata {
    name      = "daimyo-dev-workspace"
    namespace = module.namespace["daimyo-dev"].name
    labels    = { app = "daimyo-dev" }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.daimyo_dev_workspace.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "default"
    namespace = "coder"
  }
}
