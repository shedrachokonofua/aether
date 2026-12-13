data "sops_file" "secrets" {
  source_file = "../secrets/secrets.yml"
}

data "local_file" "authorized_keys" {
  filename = "../config/authorized_keys"
}

locals {
  vm = yamldecode(file("../config/vm.yml"))

  base_authorized_keys = [
    for key in split("\n", trimspace(data.local_file.authorized_keys.content))
    : key
    if key != "" && !startswith(key, "#")
  ]

  authorized_keys = local.base_authorized_keys

  aws = {
    notification_email = data.sops_file.secrets.data["aws_notification_email"]
  }

  cloudflare = {
    account_id = data.sops_file.secrets.data["cloudflare.account_id"]
    api_token  = data.sops_file.secrets.data["cloudflare.dns_api_key"]
    # Can only create and manage API tokens (API Tokens Write). Used by the
    # cloudflare.token_admin provider alias and nothing else.
    token_admin = data.sops_file.secrets.data["cloudflare.admin_key"]
  }

  cloudflare_seven30 = {
    account_id = data.sops_file.secrets.data["seven30.cloudflare_account_id"]
  }

  google = {
    project_id         = data.sops_file.secrets.data["google.project_id"]
    billing_account_id = data.sops_file.secrets.data["google.billing_account_id"]
  }

  oci = {
    tenancy_ocid = try(data.sops_file.secrets.data["oci.tenancy_ocid"], "")
  }

  litellm_google_maps_api_key = try(
    module.google[0].litellm_google_maps_api_key,
    ""
  )
  litellm_gemini_decision_api_key = try(
    module.google[0].litellm_gemini_decision_api_key,
    ""
  )
  litellm_google_maps_enabled = local.google.project_id != ""

  home = {
    proxmox = {
      endpoint = data.sops_file.secrets.data["proxmox.cluster_endpoint"]
      username = data.sops_file.secrets.data["proxmox.cluster_username"]
      password = data.sops_file.secrets.data["proxmox.cluster_password"]
    }
    router_password  = data.sops_file.secrets.data["router_password"]
    desktop_password = data.sops_file.secrets.data["desktop_password"]
    keycloak = {
      admin_username          = data.sops_file.secrets.data["keycloak.bootstrap_admin_user"]
      admin_password          = data.sops_file.secrets.data["keycloak.bootstrap_admin_password"]
      shdrch_email            = data.sops_file.secrets.data["keycloak.shdrch_email"]
      shdrch_initial_password = data.sops_file.secrets.data["keycloak.shdrch_initial_password"]
    }
  }

  tailscale = {
    tailnet_name        = data.sops_file.secrets.data["tailscale_tailnet_name"]
    user                = data.sops_file.secrets.data["tailscale_user"]
    oauth_client_id     = data.sops_file.secrets.data["tailscale_oauth_client_id"]
    oauth_client_secret = data.sops_file.secrets.data["tailscale_oauth_client_secret"]
  }
}

variable "identity_state_bucket" {
  type        = string
  description = "Optional override for the S3 bucket holding identity.tfstate (defaults to aether-bootstrap-tofu-<account-id>)"
  default     = ""
}

variable "aws_region" {
  type        = string
  description = "AWS region to deploy to"
  default     = "us-east-1"
}

variable "projects_root" {
  type        = string
  description = "Parent directory containing sibling repos (daimyo, pop, turmeric); empty auto-detects from repo layout"
  default     = ""
}
