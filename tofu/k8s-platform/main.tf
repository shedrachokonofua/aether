# =============================================================================
# Aether Kubernetes Platform Stack
# =============================================================================
# Standalone OpenTofu root managing Kubernetes cluster plumbing:
#   Cilium, Istio Ambient, Gateway API, cert-manager + step-issuer, Ceph/NFS CSI,
#   CNPG operator, Kyverno, Tetragon, Trivy, External Secrets, OpenBao k8s auth,
#   Grafana, OTel Collectors, HyperDX, NATS, Temporal, Kestra, GitLab Runner,
#   Nix Cache, vCluster, WasmCloud, aether-k8s-roller, cloud-audit, namespaces.
#
# State key: k8s-platform.tfstate
# Upstream stacks: identity (identity.tfstate), core (terraform.tfstate)
# Runner: management-stack (zero local filesystem side effects)

terraform {
  backend "s3" {
    encrypt = true
    region  = var.aws_region
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    sops = {
      source  = "carlpett/sops"
      version = "~> 1.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.0.1"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.1.1"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "1.18.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = ">= 5.0.0"
    }
    grafana = {
      source  = "grafana/grafana"
      version = "4.49.0"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.0.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.0.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6.0"
    }
  }
}

variable "aws_region" {
  type        = string
  description = "AWS region for S3 state backend"
  default     = "us-east-1"
}

variable "state_bucket" {
  type        = string
  description = "Optional override for the S3 bucket holding upstream states (defaults to aether-bootstrap-tofu-<account-id>)"
  default     = ""
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

data "sops_file" "secrets" {
  source_file = "../../secrets/secrets.yml"
}

data "terraform_remote_state" "identity" {
  backend = "s3"
  config = {
    bucket = var.state_bucket != "" ? var.state_bucket : "aether-bootstrap-tofu-${data.aws_caller_identity.current.account_id}"
    key    = "identity.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "core" {
  backend = "s3"
  config = {
    bucket = var.state_bucket != "" ? var.state_bucket : "aether-bootstrap-tofu-${data.aws_caller_identity.current.account_id}"
    key    = "terraform.tfstate"
    region = var.aws_region
  }
}

locals {
  id_cfg       = data.terraform_remote_state.identity.outputs.identity_config
  id_sec       = data.terraform_remote_state.identity.outputs.identity_secrets
  core_cfg_raw = data.terraform_remote_state.core.outputs.kubernetes_config
  core_sec     = data.terraform_remote_state.core.outputs.kubernetes_secrets

  # Non-sensitive cluster/core interface values unwrapped from core outputs
  cluster_name                      = nonsensitive(local.core_cfg_raw.cluster_name)
  workload_vip                      = nonsensitive(local.core_cfg_raw.workload_vip)
  vcluster_vip                      = nonsensitive(local.core_cfg_raw.vcluster_vip)
  oidc_issuer_url                   = nonsensitive(local.core_cfg_raw.oidc_issuer_url)
  oidc_client_id                    = nonsensitive(local.core_cfg_raw.oidc_client_id)
  gateway_api_version               = nonsensitive(local.core_cfg_raw.gateway_api_version)
  kubernetes_host                   = nonsensitive(local.core_cfg_raw.kubernetes_host)
  kubernetes_provider_host          = nonsensitive(local.core_cfg_raw.kubernetes_provider_host)
  kubernetes_ca_certificate         = nonsensitive(local.core_cfg_raw.kubernetes_ca_certificate)
  kubernetes_service_account_issuer = nonsensitive(local.core_cfg_raw.kubernetes_service_account_issuer)
  nfs_server_ip                     = nonsensitive(local.core_cfg_raw.nfs_server_ip)
  synthetic_probe_off_k8s_targets   = nonsensitive(local.core_cfg_raw.synthetic_probe_off_k8s_targets)
  openbao_kv_mount_path             = local.id_cfg.kv_mount_path

  cloud_audit = {
    aws_role_arn          = nonsensitive(local.core_cfg_raw.cloud_audit.aws_role_arn)
    aws_region            = nonsensitive(local.core_cfg_raw.cloud_audit.aws_region)
    gcp_wif_provider      = nonsensitive(local.core_cfg_raw.cloud_audit.gcp_wif_provider)
    gcp_service_account   = nonsensitive(local.core_cfg_raw.cloud_audit.gcp_service_account)
    gcp_project_id        = nonsensitive(local.core_cfg_raw.cloud_audit.gcp_project_id)
    oci_domain_url        = nonsensitive(local.core_cfg_raw.cloud_audit.oci_domain_url)
    oci_tenancy_ocid      = nonsensitive(local.core_cfg_raw.cloud_audit.oci_tenancy_ocid)
    tailnet               = nonsensitive(local.core_cfg_raw.cloud_audit.tailnet)
    cloudflare_account_id = nonsensitive(local.core_cfg_raw.cloud_audit.cloudflare_account_id)
  }

  # Sensitive inputs
  kubeconfig_raw              = local.core_sec.kubeconfig_raw
  grafana_oauth_client_secret = local.id_sec.grafana_oauth_client_secret
  secrets                     = data.sops_file.secrets.data

  # Shared cluster helpers
  cilium_gateway_service = "cilium-gateway-main-gateway.default.svc.cluster.local"

  # Shared placement rule for components kept out of the 4GB Pi pool.
  off_arm_pool = {
    nodeAffinity = {
      requiredDuringSchedulingIgnoredDuringExecution = {
        nodeSelectorTerms = [{
          matchExpressions = [{
            key      = "aether.sh/node-pool"
            operator = "NotIn"
            values   = ["arm"]
          }]
        }]
      }
    }
  }
}

provider "vault" {
  address = "https://bao.home.shdr.ch"
}

provider "grafana" {
  url  = "https://grafana.home.shdr.ch"
  auth = "admin:${local.secrets["grafana_password"]}"
}

provider "kubernetes" {
  host                   = local.kubernetes_provider_host
  client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
  client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
  cluster_ca_certificate = try(base64decode(local.kubernetes_ca_certificate), null)
}

provider "helm" {
  kubernetes = {
    host                   = local.kubernetes_provider_host
    client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
    client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
    cluster_ca_certificate = try(base64decode(local.kubernetes_ca_certificate), null)
  }
  registries = [{
    url      = "oci://registry.gitlab.home.shdr.ch"
    username = local.secrets["gitlab.registry_pull_user"]
    password = local.secrets["gitlab.registry_pull_token"]
  }]
}

provider "kubectl" {
  host                   = local.kubernetes_provider_host
  client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
  client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
  cluster_ca_certificate = try(base64decode(local.kubernetes_ca_certificate), null)
  load_config_file       = false
}

# Blackbox HTTP probe list rendered by vault-agent on monitoring-stack.
# Derived solely from namespace_contracts.tf + core's off-k8s targets.
resource "vault_kv_secret_v2" "monitoring_stack_probes" {
  mount = local.openbao_kv_mount_path
  name  = "aether/monitoring-stack-probes"

  data_json = jsonencode({
    http_targets = jsonencode([
      for target in distinct(concat(local.synthetic_probe_targets, local.synthetic_probe_off_k8s_targets)) : {
        targets = [target.url]
        labels = {
          probe_namespace   = target.namespace
          probe_exposure    = target.exposure
          probe_criticality = target.criticality
          probe_hostname    = target.hostname
        }
      }
    ])
  })
}
