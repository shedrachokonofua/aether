# =============================================================================
# OpenBao Kubernetes Auth for Aether ESO
# =============================================================================
# External Secrets Operator authenticates with namespace-local service account
# tokens. Each namespace gets an OpenBao role and policy scoped to only its own
# kv/aether/kubernetes/<namespace> subtree.

locals {
  openbao_kubernetes_auth_path = "kubernetes-aether"
  eso_secret_path_prefix       = "aether/kubernetes"
}

resource "vault_auth_backend" "kubernetes_aether" {
  type        = "kubernetes"
  path        = local.openbao_kubernetes_auth_path
  description = "Aether Kubernetes service-account auth for External Secrets Operator"

  tune {
    default_lease_ttl = "1h"
    max_lease_ttl     = "4h"
  }
}

resource "vault_kubernetes_auth_backend_config" "aether" {
  backend = vault_auth_backend.kubernetes_aether.path

  # Use the API VIP and the cluster's actual projected-token issuer; a
  # bootstrap node URL or the legacy default issuer breaks workload login.
  kubernetes_host        = local.kubernetes_host
  kubernetes_ca_cert     = base64decode(local.kubernetes_ca_certificate)
  issuer                 = local.kubernetes_service_account_issuer
  disable_iss_validation = false

  token_reviewer_jwt = kubernetes_secret_v1.openbao_kubernetes_token_reviewer.data["token"]
}

resource "vault_policy" "kubernetes_namespace_external_secrets" {
  for_each = local.namespace_contract_specs

  name = "aether-k8s-${each.key}-external-secrets"

  policy = <<-EOT
    path "${local.openbao_kv_mount_path}/data/${local.eso_secret_path_prefix}/${each.key}/*" {
      capabilities = ["read"]
    }

    path "${local.openbao_kv_mount_path}/metadata/${local.eso_secret_path_prefix}/${each.key}/*" {
      capabilities = ["read", "list"]
    }
  EOT
}

# Grafana tenant automation owns this token. It is intentionally separate from
# Assay's application-secret prefix so no other namespace can read it.
resource "vault_policy" "assay_grafana_reader" {
  name = "aether-k8s-assay-grafana-reader"

  policy = <<-EOT
    path "${local.openbao_kv_mount_path}/data/assay/grafana" {
      capabilities = ["read"]
    }

    path "${local.openbao_kv_mount_path}/data/assay/grafana-alerting" {
      capabilities = ["read"]
    }
  EOT
}
resource "vault_policy" "pop_function_secrets" {
  name   = "aether-k8s-pop-function-secrets"
  policy = <<-EOT
    path "${local.openbao_kv_mount_path}/data/pop/*" {
      capabilities = ["read"]
    }

    path "${local.openbao_kv_mount_path}/metadata/pop/*" {
      capabilities = ["read", "list"]
    }
  EOT
}


resource "vault_kubernetes_auth_backend_role" "namespace_external_secrets" {
  for_each = local.namespace_contract_specs

  backend   = vault_auth_backend.kubernetes_aether.path
  role_name = "aether-k8s-${each.key}-external-secrets"

  bound_service_account_names      = [local.external_secrets_reader_service_account_name]
  bound_service_account_namespaces = [module.namespace[each.key].name]
  audience                         = local.openbao_external_secrets_audience

  token_policies = concat(
    [vault_policy.kubernetes_namespace_external_secrets[each.key].name],
    each.key == "assay" ? [vault_policy.assay_grafana_reader.name] : [],
    each.key == "pop" ? [vault_policy.pop_function_secrets.name] : [],
  )
  token_ttl     = 3600
  token_max_ttl = 14400
}
