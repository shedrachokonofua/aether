# =============================================================================
# Standalone Kubernetes Root Stack (extracted from tofu/home/talos_cluster.tf)
# =============================================================================
# Backend key: kubernetes.tfstate in the shared S3 remote backend.
# Reads core cluster/OIDC/Vault interface outputs from terraform.tfstate via
# terraform_remote_state so core infrastructure (Proxmox, Talos, cloud, DNS)
# stays decoupled from Kubernetes platform and application churn.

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
    local = {
      source  = "hashicorp/local"
      version = ">= 2.5.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.0.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

data "sops_file" "secrets" {
  source_file = "../../secrets/secrets.yml"
}

data "terraform_remote_state" "core" {
  backend = "s3"
  config = {
    bucket = var.core_state_bucket != "" ? var.core_state_bucket : "aether-bootstrap-tofu-${data.aws_caller_identity.current.account_id}"
    key    = var.core_state_key
    region = var.aws_region
  }
}

locals {
  core_cfg_raw = data.terraform_remote_state.core.outputs.kubernetes_config
  core_cfg = {
    cluster_name                      = nonsensitive(local.core_cfg_raw.cluster_name)
    workload_vip                      = nonsensitive(local.core_cfg_raw.workload_vip)
    vcluster_vip                      = nonsensitive(local.core_cfg_raw.vcluster_vip)
    oidc_issuer_url                   = nonsensitive(local.core_cfg_raw.oidc_issuer_url)
    oidc_client_id                    = nonsensitive(local.core_cfg_raw.oidc_client_id)
    gateway_api_version               = nonsensitive(local.core_cfg_raw.gateway_api_version)
    kubernetes_host                   = nonsensitive(local.core_cfg_raw.kubernetes_host)
    kubernetes_provider_host          = nonsensitive(local.core_cfg_raw.kubernetes_provider_host)
    kubernetes_ca_certificate         = nonsensitive(local.core_cfg_raw.kubernetes_ca_certificate)
    openbao_kv_mount_path             = nonsensitive(local.core_cfg_raw.openbao_kv_mount_path)
    kubernetes_service_account_issuer = nonsensitive(local.core_cfg_raw.kubernetes_service_account_issuer)
    operator_oidc_subject             = nonsensitive(local.core_cfg_raw.operator_oidc_subject)
    assay_allowed_email               = nonsensitive(local.core_cfg_raw.assay_allowed_email)
    litellm_mcp_url                   = nonsensitive(local.core_cfg_raw.litellm_mcp_url)
    litellm_google_maps_enabled       = nonsensitive(local.core_cfg_raw.litellm_google_maps_enabled)
    nfs_server_ip                     = nonsensitive(local.core_cfg_raw.nfs_server_ip)
    rotating_proxy_addr               = nonsensitive(local.core_cfg_raw.rotating_proxy_addr)
    synthetic_probe_off_k8s_targets   = nonsensitive(local.core_cfg_raw.synthetic_probe_off_k8s_targets)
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
  }
  core_sec = data.terraform_remote_state.core.outputs.kubernetes_secrets
  secrets  = data.sops_file.secrets.data
}

provider "vault" {
  address = "https://bao.home.shdr.ch"
}

provider "grafana" {
  url  = "https://grafana.home.shdr.ch"
  auth = "admin:${local.secrets["grafana_password"]}"
}

provider "kubernetes" {
  host                   = local.core_cfg.kubernetes_provider_host
  client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
  client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
  cluster_ca_certificate = try(base64decode(local.core_cfg.kubernetes_ca_certificate), null)
}

provider "helm" {
  kubernetes = {
    host                   = local.core_cfg.kubernetes_provider_host
    client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
    client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
    cluster_ca_certificate = try(base64decode(local.core_cfg.kubernetes_ca_certificate), null)
  }
}

provider "kubectl" {
  host                   = local.core_cfg.kubernetes_provider_host
  client_certificate     = try(base64decode(local.core_sec.kubernetes_client_certificate), null)
  client_key             = try(base64decode(local.core_sec.kubernetes_client_key), null)
  cluster_ca_certificate = try(base64decode(local.core_cfg.kubernetes_ca_certificate), null)
  load_config_file       = false
}

module "kubernetes" {
  source = "../home/kubernetes"

  cluster_name                        = local.core_cfg.cluster_name
  workload_vip                        = local.core_cfg.workload_vip
  vcluster_vip                        = local.core_cfg.vcluster_vip
  oidc_issuer_url                     = local.core_cfg.oidc_issuer_url
  oidc_client_id                      = local.core_cfg.oidc_client_id
  gateway_api_version                 = local.core_cfg.gateway_api_version
  kubeconfig_raw                      = local.core_sec.kubeconfig_raw
  kubernetes_host                     = local.core_cfg.kubernetes_host
  kubernetes_ca_certificate           = local.core_cfg.kubernetes_ca_certificate
  openbao_kv_mount_path               = local.core_cfg.openbao_kv_mount_path
  secrets                             = local.secrets
  projects_root                       = var.projects_root
  kubernetes_service_account_issuer   = local.core_cfg.kubernetes_service_account_issuer
  operator_oidc_subject               = local.core_cfg.operator_oidc_subject
  assay_oauth_client_secret           = local.core_sec.assay_oauth_client_secret
  assay_allowed_email                 = local.core_cfg.assay_allowed_email
  openwebui_oauth_client_secret       = local.core_sec.openwebui_oauth_client_secret
  litellm_mcp_exchange_client_secret  = local.core_sec.litellm_mcp_exchange_client_secret
  meridian_exchange_client_secret     = local.core_sec.meridian_exchange_client_secret
  immich_oauth_client_secret          = local.core_sec.immich_oauth_client_secret
  nextcloud_oauth_client_secret       = local.core_sec.nextcloud_oauth_client_secret
  coder_oauth_client_secret           = local.core_sec.coder_oauth_client_secret
  orion_oauth_client_secret           = local.core_sec.orion_oauth_client_secret
  deskplane_oauth_client_secret       = local.core_sec.deskplane_oauth_client_secret
  deskplane_mcp_auth_token            = local.core_sec.deskplane_mcp_auth_token
  orion_ntfy_topic                    = local.core_sec.orion_ntfy_topic
  orion_feed_ingest_token             = local.core_sec.orion_feed_ingest_token
  karakeep_oauth_client_secret        = local.core_sec.karakeep_oauth_client_secret
  memos_oauth_client_secret           = local.core_sec.memos_oauth_client_secret
  turmeric_oauth_client_secret        = local.core_sec.turmeric_oauth_client_secret
  snapotter_oauth_client_secret       = local.core_sec.snapotter_oauth_client_secret
  nextexplorer_oauth_client_secret    = local.core_sec.nextexplorer_oauth_client_secret
  miniflux_oauth_client_secret        = local.core_sec.miniflux_oauth_client_secret
  matrix_oauth_client_secret          = local.core_sec.matrix_oauth_client_secret
  grafana_oauth_client_secret         = local.core_sec.grafana_oauth_client_secret
  sourcegull_oauth_client_secret      = local.core_sec.sourcegull_oauth_client_secret
  pharos_oauth_client_secret          = local.core_sec.pharos_oauth_client_secret
  metatron_oauth_client_secret        = local.core_sec.metatron_oauth_client_secret
  metatron_clickhouse_password        = local.core_sec.metatron_clickhouse_password
  metatron_proxy_auth_client_secret   = local.core_sec.metatron_proxy_auth_client_secret
  metatron_pentest_user_a_password    = local.core_sec.metatron_pentest_user_a_password
  metatron_pentest_user_b_password    = local.core_sec.metatron_pentest_user_b_password
  morpheus_in_par_url                 = local.core_sec.morpheus_in_par_url
  morpheus_out_par_url                = local.core_sec.morpheus_out_par_url
  cloud_audit_tailscale_client_id     = local.core_sec.cloud_audit_tailscale_client_id
  cloud_audit_tailscale_client_secret = local.core_sec.cloud_audit_tailscale_client_secret
  litellm_mcp_url                     = local.core_cfg.litellm_mcp_url
  litellm_google_maps_api_key         = local.core_sec.litellm_google_maps_api_key
  litellm_google_maps_enabled         = local.core_cfg.litellm_google_maps_enabled
  nfs_server_ip                       = local.core_cfg.nfs_server_ip
  rotating_proxy_addr                 = local.core_cfg.rotating_proxy_addr
  cloud_audit                         = local.core_cfg.cloud_audit
}

# Blackbox HTTP probe list rendered by vault-agent on monitoring-stack.
# Lives here so core/home has zero back-edges into module.kubernetes.
resource "vault_kv_secret_v2" "monitoring_stack_probes" {
  mount = local.core_cfg.openbao_kv_mount_path
  name  = "aether/monitoring-stack-probes"

  data_json = jsonencode({
    http_targets = jsonencode([
      for target in distinct(concat(module.kubernetes.synthetic_probe_targets, local.core_cfg.synthetic_probe_off_k8s_targets)) : {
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
