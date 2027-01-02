# =============================================================================
# External Secrets Operator
# =============================================================================
# Installs ESO only. SecretStores and ExternalSecrets are declared separately so
# each namespace can be migrated deliberately from Terraform-managed Secrets.

locals {
  external_secrets_namespace                   = module.namespace["external-secrets"].name
  external_secrets_chart_version               = "2.11.0"
  external_secrets_reader_service_account_name = "external-secrets-reader"
  openbao_token_reviewer_service_account_name  = "openbao-token-reviewer"
  openbao_external_secrets_audience            = "https://bao.home.shdr.ch"
}

resource "helm_release" "external_secrets" {
  depends_on = [
    module.namespace["external-secrets"],
    # Ensure per-namespace resourceNames-scoped TokenRequest RoleBindings exist
    # before Helm removes cluster-wide serviceaccounts/token create from the
    # controller ClusterRole.
    kubernetes_role_binding_v1.external_secrets_token_creator,
  ]

  name       = "external-secrets"
  repository = "https://charts.external-secrets.io"
  chart      = "external-secrets"
  namespace  = local.external_secrets_namespace
  version    = local.external_secrets_chart_version

  create_namespace = false
  wait             = true
  timeout          = 600

  values = [yamlencode({
    installCRDs = true

    # Aether uses per-namespace SecretStores + ExternalSecrets only (zero
    # ClusterSecretStore / ClusterExternalSecret / PushSecret / ClusterGenerator
    # CRs). Disabling these unused controllers drops cluster-wide
    # `namespaces: [update, patch]` and cluster-wide `externalsecrets` /
    # `pushsecrets` write verbs from `external-secrets-controller` while keeping
    # all CRDs installed (no destructive CRD removal).
    processClusterExternalSecret = false
    processClusterStore          = false
    processPushSecret            = false
    processClusterPushSecret     = false
    processClusterGenerator      = false

    # Remove cluster-wide `serviceaccounts/token` create (prevents arbitrary SA
    # impersonation across namespaces). Scoped per-namespace Role/RoleBindings
    # below grant `create` strictly on resourceName `external-secrets-reader`.
    # Note: cluster-wide `secrets` verbs remain required by ESO 2.11.0 because
    # `scopedRBAC` supports only a single `scopedNamespace`, whereas Aether
    # reconciles SecretStores across all 109 contract namespaces.
    rbac = {
      serviceAccountTokenCreate = false
    }

    serviceMonitor = {
      enabled = false
    }

    # Default --store-requeue-interval=5m re-validates all 112 per-namespace
    # SecretStores ~6x/30m (~668 status PATCH/30m cluster-wide; 241/30m = 5.4%
    # on one apiserver). 1h matches ExternalSecret refreshInterval (~56/30m,
    # -92%) while keeping watch-driven spec reconciles and ExternalSecret
    # refreshes immediate.
    extraArgs = {
      "store-requeue-interval" = "1h"
    }

    resources = {
      requests = {
        cpu    = "50m"
        memory = "128Mi"
      }
      limits = {
        cpu    = "500m"
        memory = "512Mi"
      }
    }

    webhook = {
      resources = {
        requests = {
          cpu    = "25m"
          memory = "64Mi"
        }
        limits = {
          cpu    = "250m"
          memory = "256Mi"
        }
      }
    }

    certController = {
      resources = {
        requests = {
          cpu    = "25m"
          memory = "64Mi"
        }
        limits = {
          cpu    = "250m"
          memory = "256Mi"
        }
      }
    }
  })]
}

resource "kubernetes_service_account_v1" "openbao_kubernetes_token_reviewer" {
  depends_on = [module.namespace["external-secrets"]]

  metadata {
    name      = local.openbao_token_reviewer_service_account_name
    namespace = local.external_secrets_namespace
  }
}

resource "kubernetes_secret_v1" "openbao_kubernetes_token_reviewer" {
  depends_on = [kubernetes_service_account_v1.openbao_kubernetes_token_reviewer]

  metadata {
    name      = "${local.openbao_token_reviewer_service_account_name}-token"
    namespace = local.external_secrets_namespace
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account_v1.openbao_kubernetes_token_reviewer.metadata[0].name
    }
  }

  type = "kubernetes.io/service-account-token"
}

resource "kubernetes_cluster_role_binding_v1" "openbao_kubernetes_token_reviewer" {
  metadata {
    name = "openbao-token-reviewer"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:auth-delegator"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.openbao_kubernetes_token_reviewer.metadata[0].name
    namespace = local.external_secrets_namespace
  }
}

resource "kubernetes_service_account_v1" "external_secrets_reader" {
  for_each = local.namespace_contract_specs

  depends_on = [module.namespace]

  metadata {
    name      = local.external_secrets_reader_service_account_name
    namespace = module.namespace[each.key].name
    labels = {
      "app.kubernetes.io/name"       = "external-secrets-reader"
      "app.kubernetes.io/managed-by" = "OpenTofu"
    }
  }

  lifecycle {
    # Kyverno attaches DockerHub pull secrets by namespace label. Own the
    # service account identity here, but leave registry credentials to Kyverno.
    ignore_changes = [image_pull_secret]
  }
}

# Per-namespace TokenRequest RBAC replacing cluster-wide `serviceaccounts/token`
# create on `external-secrets-controller`. Restricts ESO to minting projected
# OpenBao auth tokens ONLY for `external-secrets-reader` in each namespace.
resource "kubernetes_role_v1" "external_secrets_token_creator" {
  for_each = local.namespace_contract_specs

  depends_on = [kubernetes_service_account_v1.external_secrets_reader]

  metadata {
    name      = "external-secrets-token-creator"
    namespace = module.namespace[each.key].name
    labels = {
      "app.kubernetes.io/name"       = "external-secrets"
      "app.kubernetes.io/managed-by" = "OpenTofu"
    }
  }

  rule {
    api_groups     = [""]
    resources      = ["serviceaccounts/token"]
    resource_names = [local.external_secrets_reader_service_account_name]
    verbs          = ["create"]
  }
}

resource "kubernetes_role_binding_v1" "external_secrets_token_creator" {
  for_each = local.namespace_contract_specs

  depends_on = [kubernetes_role_v1.external_secrets_token_creator]

  metadata {
    name      = "external-secrets-token-creator"
    namespace = module.namespace[each.key].name
    labels = {
      "app.kubernetes.io/name"       = "external-secrets"
      "app.kubernetes.io/managed-by" = "OpenTofu"
    }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.external_secrets_token_creator[each.key].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "external-secrets"
    namespace = local.external_secrets_namespace
  }
}

resource "kubectl_manifest" "namespace_secret_store" {
  for_each = local.namespace_contract_specs

  depends_on = [
    helm_release.external_secrets,
    kubernetes_service_account_v1.external_secrets_reader,
    vault_kubernetes_auth_backend_config.aether,
    vault_kubernetes_auth_backend_role.namespace_external_secrets,
  ]

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "SecretStore"
    metadata = {
      name      = "openbao"
      namespace = module.namespace[each.key].name
      labels = {
        "app.kubernetes.io/name"       = "openbao"
        "app.kubernetes.io/managed-by" = "OpenTofu"
      }
    }
    spec = {
      provider = {
        vault = {
          server  = "https://bao.home.shdr.ch"
          path    = local.openbao_kv_mount_path
          version = "v2"
          auth = {
            kubernetes = {
              mountPath = vault_auth_backend.kubernetes_aether.path
              role      = vault_kubernetes_auth_backend_role.namespace_external_secrets[each.key].role_name
              serviceAccountRef = {
                name = kubernetes_service_account_v1.external_secrets_reader[each.key].metadata[0].name
                audiences = [
                  local.openbao_external_secrets_audience,
                ]
              }
            }
          }
        }
      }
    }
  })
}
