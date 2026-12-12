# =============================================================================
# Aether Identity Stack (Keycloak + OpenBao)
# =============================================================================
# Standalone OpenTofu root managing Keycloak realms/clients/scopes/users and
# shared OpenBao mounts/policies/auth/PKI (state key: identity.tfstate).
#
# Zero upstream stack dependencies: `core`, `k8s-platform`, `k8s-apps`, and
# `kestra-flows` consume outputs from `identity.tfstate` via
# `data.terraform_remote_state.identity`.

terraform {
  backend "s3" {
    encrypt = true
    region  = var.aws_region
  }

  required_providers {
    sops = {
      source  = "carlpett/sops"
      version = "~> 1.0"
    }

    keycloak = {
      source  = "keycloak/keycloak"
      version = ">= 5.5.0"
    }

    vault = {
      source  = "hashicorp/vault"
      version = ">= 4.0.0"
    }

    random = {
      source  = "hashicorp/random"
      version = ">= 3.0.0"
    }

    http = {
      source  = "hashicorp/http"
      version = ">= 3.0.0"
    }
  }
}

variable "aws_region" {
  type        = string
  description = "AWS region for S3 state backend"
  default     = "us-east-1"
}

# Where the Keycloak provider talks to. Always https://auth.shdr.ch, except
# to rehearse a migration (e.g. TF_VAR_keycloak_url=http://127.0.0.1:18080).
variable "keycloak_url" {
  type        = string
  description = "Keycloak base URL for the keycloak provider"
  default     = "https://auth.shdr.ch"
}

data "sops_file" "secrets" {
  source_file = "../../secrets/secrets.yml"
}

locals {
  vm      = yamldecode(file("../../config/vm.yml"))
  secrets = data.sops_file.secrets.data

  keycloak = {
    admin_username          = data.sops_file.secrets.data["keycloak.bootstrap_admin_user"]
    admin_password          = data.sops_file.secrets.data["keycloak.bootstrap_admin_password"]
    shdrch_email            = data.sops_file.secrets.data["keycloak.shdrch_email"]
    shdrch_initial_password = data.sops_file.secrets.data["keycloak.shdrch_initial_password"]
  }
}

# OpenBao provider (Vault-compatible)
# Requires: task login (token cached in ~/.aether-toolbox/bao/token) or yuba cred helper.
provider "vault" {
  address = "https://bao.home.shdr.ch"
}
