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

    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.4"
    }

    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.20"
    }

    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }

    oci = {
      source  = "oracle/oci"
      version = "~> 9.0"
    }

    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }

    http = {
      source  = "hashicorp/http"
      version = ">= 3.0.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

data "terraform_remote_state" "identity" {
  backend = "s3"
  config = {
    bucket = var.identity_state_bucket != "" ? var.identity_state_bucket : "aether-bootstrap-tofu-${data.aws_caller_identity.current.account_id}"
    key    = "identity.tfstate"
    region = var.aws_region
  }
}

locals {
  identity_cfg = data.terraform_remote_state.identity.outputs.identity_config
  identity_sec = data.terraform_remote_state.identity.outputs.identity_secrets
}

module "aws" {
  source                    = "./aws"
  aws_region                = var.aws_region
  aws_notification_email    = local.aws.notification_email
  keycloak_shdrch_sub       = local.identity_cfg.keycloak_shdrch_user_id
  keycloak_cloud_audit_sub  = local.identity_cfg.cloud_audit_sub
  keycloak_s3_jetstream_sub = local.identity_cfg.s3_jetstream_sub
}

module "google" {
  count                    = local.google.project_id != "" ? 1 : 0
  source                   = "./google"
  project_id               = local.google.project_id
  keycloak_shdrch_email    = local.home.keycloak.shdrch_email
  keycloak_cloud_audit_sub = local.identity_cfg.cloud_audit_sub
  billing_account_id       = local.google.billing_account_id
}

provider "google" {
  project               = local.google.project_id != "" ? local.google.project_id : null
  user_project_override = true
}

# OCI uses keyless session-token auth (profile oci-aether from `oci session
# authenticate` now, `task login` UPST later). Configured lazily; when the oci
# module is count=0 (no tenancy set) this provider is never initialized.
provider "oci" {
  auth                = "SecurityToken"
  config_file_profile = "oci-aether"
  region              = "ca-toronto-1"
}

# Gated on secrets["oci.tenancy_ocid"]: inert until the tenancy OCID is added to
# SOPS, exactly like module.google gates on project_id.
module "oci" {
  count                    = local.oci.tenancy_ocid != "" ? 1 : 0
  source                   = "./oci"
  tenancy_ocid             = local.oci.tenancy_ocid
  keycloak_shdrch_sub      = local.identity_cfg.keycloak_shdrch_user_id
  keycloak_cloud_audit_sub = local.identity_cfg.cloud_audit_sub
  notification_email       = local.aws.notification_email
}

provider "cloudflare" {
  api_token = local.cloudflare.api_token
}

provider "cloudflare" {
  alias     = "seven30"
  api_token = local.cloudflare.api_token
}

# Creates API tokens and can do nothing else (see cloudflare_caddy_tokens.tf).
provider "cloudflare" {
  alias     = "token_admin"
  api_token = local.cloudflare.token_admin
}

variable "talos_ebpf_profiling_ready" {
  type        = bool
  default     = true
  description = "Allow symbol access for the all-node OTel profiler only after the private receiver is verified."
}

module "home" {
  talos_ebpf_profiling_ready          = var.talos_ebpf_profiling_ready
  notifications_ses_smtp_username     = module.aws.ses_smtp_username
  notifications_ses_smtp_password     = module.aws.ses_smtp_password
  notification_email                  = local.aws.notification_email
  source                              = "./home"
  secrets                             = data.sops_file.secrets.data
  authorized_keys                     = local.authorized_keys
  proxmox_endpoint                    = local.home.proxmox.endpoint
  proxmox_username                    = local.home.proxmox.username
  proxmox_password                    = local.home.proxmox.password
  router_password                     = local.home.router_password
  desktop_password                    = local.home.desktop_password
  keycloak_shdrch_email               = local.home.keycloak.shdrch_email
  openbao_kv_mount_path               = local.identity_cfg.kv_mount_path
  operator_oidc_subject               = local.identity_cfg.keycloak_shdrch_user_id
  keycloak_oauth2_proxy_client_secret = local.identity_sec.oauth2_proxy_client_secret
  litellm_google_maps_api_key         = local.litellm_google_maps_api_key
  litellm_gemini_decision_api_key     = local.litellm_gemini_decision_api_key
  litellm_google_maps_enabled         = local.litellm_google_maps_enabled

  # The home gateway's own DNS-01 token (cloudflare_caddy_tokens.tf) -> Bao
  # kv/aether/home-gateway-stack for the NixOS guest.
  home_gateway_cloudflare_dns_token = cloudflare_api_token.caddy_home.value

  # cloud-audit (vigil): provider-generated tokens -> Bao kv/aether/cloud-audit
  cloud_audit_tailscale_client_id     = tailscale_oauth_client.cloud_audit.id
  cloud_audit_tailscale_client_secret = tailscale_oauth_client.cloud_audit.key
  # Its own read-only token, minted in tofu/cloudflare_cloud_audit.tf.
  cloud_audit_cloudflare_api_token             = cloudflare_api_token.cloud_audit.value
  cloud_audit_oci_token_exchange_client_id     = try(module.oci[0].tokenexchange_client_id, "")
  cloud_audit_oci_token_exchange_client_secret = try(module.oci[0].tokenexchange_client_secret, "")

  # cloud-audit (vigil): runtime config -> kubernetes/cloud_audit.tf
  cloud_audit_aws_role_arn          = module.aws.cloud_audit_role_arn
  cloud_audit_aws_region            = var.aws_region
  cloud_audit_gcp_wif_provider      = try(module.google[0].cloud_audit_wif_provider, "")
  cloud_audit_gcp_service_account   = try(module.google[0].cloud_audit_service_account_email, "")
  cloud_audit_gcp_project_id        = local.google.project_id
  cloud_audit_oci_domain_url        = try(module.oci[0].domain_url, "")
  cloud_audit_oci_tenancy_ocid      = local.oci.tenancy_ocid
  cloud_audit_tailnet               = local.tailscale.tailnet_name
  cloud_audit_cloudflare_account_id = local.cloudflare.account_id
  # Metatron morpheus OCI WAN vantage PAR URLs (write-only In, list+read Out)
  morpheus_in_par_url  = try(module.oci[0].morpheus_in_par_url, "")
  morpheus_out_par_url = try(module.oci[0].morpheus_out_par_url, "")

  # Metatron ephemeral Tailscale guest-isolation probe OAuth secret -> OpenBao
  metatron_tailscale_guest_oauth_secret = tailscale_oauth_client.metatron_guest_probe.key

  # aether-edge-telemetry per-account scoped CF API tokens -> OpenBao kv/aether/edge-telemetry
  edge_telemetry_tokens = local.edge_telemetry_tokens

  projects_root = var.projects_root
}

provider "tailscale" {
  tailnet             = local.tailscale.tailnet_name
  oauth_client_id     = local.tailscale.oauth_client_id
  oauth_client_secret = local.tailscale.oauth_client_secret
}
