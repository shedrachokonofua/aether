# =============================================================================
# Aether Kubernetes Applications Stack
# =============================================================================
# Standalone OpenTofu root managing all user-facing & domain Kubernetes
# workloads (AI/LLM, Daimyo, Orion, Metatron, Pop, Turmeric, Media, Nextcloud,
# Immich, Matrix, etc.) plus SeaweedFS S3 identity rendering and app DB backups.
#
# State key: k8s-apps.tfstate
# Upstream stacks: identity (identity.tfstate), core (terraform.tfstate),
#                  k8s-platform (k8s-platform.tfstate)
# Runner: management-stack (OCI charts from registry.gitlab.home.shdr.ch;
#                           SeaweedFS configs stored in OpenBao KV)

terraform {
  backend "s3" {
    encrypt = true
    region  = var.aws_region
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    sops = {
      source  = "carlpett/sops"
      version = "~> 1.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "1.19.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = ">= 5.0.0"
    }
    http = {
      source  = "hashicorp/http"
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

data "terraform_remote_state" "k8s_platform" {
  backend = "s3"
  config = {
    bucket = var.state_bucket != "" ? var.state_bucket : "aether-bootstrap-tofu-${data.aws_caller_identity.current.account_id}"
    key    = "k8s-platform.tfstate"
    region = var.aws_region
  }
}

locals {
  id_cfg       = data.terraform_remote_state.identity.outputs.identity_config
  id_sec       = data.terraform_remote_state.identity.outputs.identity_secrets
  core_cfg_raw = data.terraform_remote_state.core.outputs.kubernetes_config
  core_sec     = data.terraform_remote_state.core.outputs.kubernetes_secrets
  platform_cfg = data.terraform_remote_state.k8s_platform.outputs.platform_config
  platform_sec = data.terraform_remote_state.k8s_platform.outputs.platform_secrets

  # Non-sensitive cluster/core interface values
  cluster_name                = nonsensitive(local.core_cfg_raw.cluster_name)
  oidc_issuer_url             = nonsensitive(local.core_cfg_raw.oidc_issuer_url)
  oidc_client_id              = nonsensitive(local.core_cfg_raw.oidc_client_id)
  kubernetes_provider_host    = nonsensitive(local.core_cfg_raw.kubernetes_provider_host)
  kubernetes_ca_certificate   = nonsensitive(local.core_cfg_raw.kubernetes_ca_certificate)
  assay_allowed_email         = nonsensitive(local.core_cfg_raw.assay_allowed_email)
  litellm_mcp_url             = nonsensitive(local.core_cfg_raw.litellm_mcp_url)
  litellm_google_maps_enabled = nonsensitive(local.core_cfg_raw.litellm_google_maps_enabled)
  nfs_server_ip               = nonsensitive(local.core_cfg_raw.nfs_server_ip)
  rotating_proxy_addr         = nonsensitive(local.core_cfg_raw.rotating_proxy_addr)

  # Identity interface values
  openbao_kv_mount_path = local.id_cfg.kv_mount_path
  operator_oidc_subject = local.id_cfg.keycloak_shdrch_user_id
  foundry_cicada_sa_sub = local.id_cfg.foundry_cicada_sa_sub
  metatron_sa_sub       = local.id_cfg.metatron_sa_sub

  # Sensitive inputs from identity + core + SOPS
  secrets                                    = data.sops_file.secrets.data
  assay_oauth_client_secret                  = local.id_sec.assay_oauth_client_secret
  openwebui_oauth_client_secret              = local.id_sec.openwebui_oauth_client_secret
  litellm_mcp_exchange_client_secret         = local.id_sec.litellm_mcp_exchange_client_secret
  meridian_exchange_client_secret            = local.id_sec.meridian_exchange_client_secret
  immich_oauth_client_secret                 = local.id_sec.immich_oauth_client_secret
  nextcloud_oauth_client_secret              = local.id_sec.nextcloud_oauth_client_secret
  coder_oauth_client_secret                  = local.id_sec.coder_oauth_client_secret
  orion_oauth_client_secret                  = local.id_sec.orion_oauth_client_secret
  deskplane_oauth_client_secret              = local.id_sec.deskplane_oauth_client_secret
  deskplane_mcp_auth_token                   = local.id_sec.deskplane_mcp_auth_token
  orion_ntfy_topic                           = local.id_sec.orion_ntfy_topic
  orion_feed_ingest_token                    = local.id_sec.orion_feed_ingest_token
  karakeep_oauth_client_secret               = local.id_sec.karakeep_oauth_client_secret
  memos_oauth_client_secret                  = local.id_sec.memos_oauth_client_secret
  turmeric_oauth_client_secret               = local.id_sec.turmeric_oauth_client_secret
  snapotter_oauth_client_secret              = local.id_sec.snapotter_oauth_client_secret
  nextexplorer_oauth_client_secret           = local.id_sec.nextexplorer_oauth_client_secret
  miniflux_oauth_client_secret               = local.id_sec.miniflux_oauth_client_secret
  matrix_oauth_client_secret                 = local.id_sec.matrix_oauth_client_secret
  sourcegull_oauth_client_secret             = local.id_sec.sourcegull_oauth_client_secret
  pharos_oauth_client_secret                 = local.id_sec.pharos_oauth_client_secret
  delphi_oauth_client_secret                 = local.id_sec.delphi_oauth_client_secret
  metatron_oauth_client_secret               = local.id_sec.metatron_oauth_client_secret
  cicada_pop_publisher_aether_client_secret  = local.id_sec.cicada_pop_publisher_aether_client_secret
  cicada_pop_publisher_seven30_client_secret = local.id_sec.cicada_pop_publisher_seven30_client_secret
  metatron_proxy_auth_client_secret          = local.id_sec.metatron_proxy_auth_client_secret
  metatron_pentest_user_a_password           = local.id_sec.metatron_pentest_user_a_password
  metatron_pentest_user_b_password           = local.id_sec.metatron_pentest_user_b_password
  metatron_clickhouse_password               = local.core_sec.metatron_clickhouse_password
  morpheus_in_par_url                        = local.core_sec.morpheus_in_par_url
  morpheus_out_par_url                       = local.core_sec.morpheus_out_par_url
  cloud_audit_tailscale_client_id            = local.core_sec.cloud_audit_tailscale_client_id
  cloud_audit_tailscale_client_secret        = local.core_sec.cloud_audit_tailscale_client_secret
  litellm_google_maps_api_key                = local.core_sec.litellm_google_maps_api_key
  litellm_gemini_decision_api_key            = try(local.core_sec.litellm_gemini_decision_api_key, data.terraform_remote_state.core.outputs.google_gemini_decision_litellm_api_key)

  # Platform-owned coordinates (from k8s-platform.tfstate)
  namespaces                        = local.platform_cfg.namespaces
  aether_priority_classes           = local.platform_cfg.aether_priority_classes
  attic_bucket                      = local.platform_cfg.attic_bucket
  attic_port                        = local.platform_cfg.attic_port
  ceph_fsid                         = local.secrets["ceph.fsid"]
  cephfs_name                       = local.platform_cfg.cephfs_name
  cnpg_namespace                    = local.platform_cfg.cnpg_namespace
  cnpg_node_maintenance             = local.platform_cfg.cnpg_node_maintenance
  cnpg_smart_shutdown_timeout       = local.platform_cfg.cnpg_smart_shutdown_timeout
  cnpg_storage_class                = local.platform_cfg.cnpg_storage_class
  cnpg_barman_plugin_name           = local.platform_cfg.cnpg_barman_plugin_name
  db_backup_bucket                  = local.platform_cfg.db_backup_bucket
  db_backup_s3_endpoint             = local.platform_cfg.db_backup_s3_endpoint
  db_backup_pg_image                = local.platform_cfg.db_backup_pg_image
  db_backup_namespaces              = toset(local.platform_cfg.db_backup_namespaces)
  db_backup_s3_secret_names         = local.platform_cfg.db_backup_s3_secret_names
  eso_secret_path_prefix            = local.platform_cfg.eso_secret_path_prefix
  events_ns                         = local.platform_cfg.events_ns
  events_nats_url                   = local.platform_cfg.events_nats_url
  events_nats_daimyo_default_uri    = local.platform_cfg.events_nats_daimyo_default_uri
  events_nats_daimyo_dev_client_uri = local.platform_cfg.events_nats_daimyo_dev_client_uri
  events_nats_daimyo_org_uris       = local.platform_cfg.events_nats_daimyo_org_uris
  events_nats_turmeric_api_uri      = local.platform_cfg.events_nats_turmeric_api_uri
  events_nats_turmeric_ingest_uri   = local.platform_cfg.events_nats_turmeric_ingest_uri
  events_nats_turmeric_worker_uri   = local.platform_cfg.events_nats_turmeric_worker_uri
  events_nats_delphi_server_uri     = local.platform_cfg.events_nats_delphi_server_uri
  events_nats_cicada_events_uri     = local.platform_cfg.events_nats_cicada_events_uri
  events_nats_cicada_org_uris       = local.platform_cfg.events_nats_cicada_org_uris
  events_nats_metatron_personal_uri = local.platform_cfg.events_nats_metatron_personal_uri
  events_nats_orion_personal_uri    = local.platform_cfg.events_nats_orion_personal_uri
  events_nats_pop_live_personal_uri = local.platform_cfg.events_nats_pop_live_personal_uri
  cicada_grafana_webhook_secret     = local.platform_sec.cicada_grafana_webhook_secret
  gpu_node_selector                 = local.platform_cfg.gpu_node_selector
  gpu_neo_node_selector             = local.platform_cfg.gpu_neo_node_selector
  grafana_host                      = local.platform_cfg.grafana_host
  machine_bootstrap_kid             = local.platform_cfg.machine_bootstrap_kid
  ncps_bucket                       = local.platform_cfg.ncps_bucket
  ncps_port                         = local.platform_cfg.ncps_port
  nix_cache_namespace               = local.platform_cfg.nix_cache_namespace
  openbao_external_secrets_audience = local.platform_cfg.openbao_external_secrets_audience
  pop_registry_host                 = local.platform_cfg.pop_registry_host
  step_ca_root_pem                  = local.platform_cfg.step_ca_root_pem
  step_ca_url                       = local.platform_cfg.step_ca_url
  temporal_cnpg_cluster             = local.platform_cfg.temporal_cnpg_cluster
  temporal_pg_user                  = local.platform_cfg.temporal_pg_user
  temporal_pg_db                    = local.platform_cfg.temporal_pg_db
  temporal_pg_port                  = local.platform_cfg.temporal_pg_port
  vcluster_namespace                = local.platform_cfg.vcluster_namespace
  wasmcloud_registry_host           = local.platform_cfg.wasmcloud_registry_host

  # Shared cluster helpers
  cilium_gateway_service = "cilium-gateway-main-gateway.default.svc.cluster.local"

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
