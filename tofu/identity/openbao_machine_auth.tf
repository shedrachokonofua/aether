# OpenBao Machine Authentication and Secrets for Aether Homelab
#
# Enables machines to authenticate using step-ca certificates
# and access secrets from the KV secrets engine.
#
# Architecture:
#   - Auth: Any machine with step-ca cert (*.home.shdr.ch) can authenticate
#   - Secrets: SOPS → Terraform → OpenBao KV → machines at runtime
#   - Namespace: kv/aether/* for homelab secrets
#
# Prerequisites:
#   - OpenBao must be initialized and unsealed
#   - step-ca must be running and reachable
#   - Run: task bao:login
#   - Then: task tofu:apply

# =============================================================================
# step-ca Root Certificate
# =============================================================================

data "http" "step_ca_root" {
  url      = "https://ca.shdr.ch/roots.pem"
  insecure = true # step-ca uses self-signed root
}

# =============================================================================
# Cert Auth Method
# =============================================================================
# Any machine with a step-ca certificate can authenticate.
# Works with NixOS, Fedora, Debian, containers — anything with a cert.

resource "vault_auth_backend" "cert" {
  type        = "cert"
  path        = "cert"
  description = "Machine authentication via step-ca certificates"

  tune {
    default_lease_ttl = "1h"
    max_lease_ttl     = "24h"
  }
}

# =============================================================================
# Legacy `aether-machine` Role (Tightened — ZERO Wildcard kv/data/aether/*)
# =============================================================================
# All 9 NixOS hosts now authenticate via their dedicated per-host cert-auth role
# (`aether-machine-<host>`). Legacy `aether-machine` is retained only as a
# minimal Fleet osquery enroll fallback for trusted VLAN 2 hosts; wildcard
# `kv/data/aether/*` and `*.home.shdr.ch` are retired, and `iot-management-stack`
# (VLAN 3) is explicitly excluded.

resource "vault_cert_auth_backend_role" "aether_machine" {
  backend        = vault_auth_backend.cert.path
  name           = "aether-machine"
  certificate    = data.http.step_ca_root.response_body
  token_policies = [vault_policy.aether_secrets.name]

  # Explicit VLAN 2 hosts only (never `*.home.shdr.ch`, never `iot-management-stack`).
  allowed_common_names = [
    "home-gateway-stack.home.shdr.ch",
    "monitoring-stack.home.shdr.ch",
    "monitoring-stack-nix.home.shdr.ch",
    "keycloak.home.shdr.ch",
    "keycloak-nix.home.shdr.ch",
    "notifications-stack.home.shdr.ch",
    "intrusion-detection-stack.home.shdr.ch",
    "ids-stack.home.shdr.ch",
    "openbao.home.shdr.ch",
    "management-stack.home.shdr.ch",
    "nix-builder.home.shdr.ch",
    "build-stack.home.shdr.ch",
  ]

  token_ttl     = 3600  # 1 hour
  token_max_ttl = 86400 # 24 hours
}

# =============================================================================
# KV Secrets Engine
# =============================================================================

resource "vault_mount" "kv" {
  path        = "kv"
  type        = "kv-v2"
  description = "Key-Value secrets for Aether homelab"
}

# =============================================================================
# Per-Host Machine Auth Roles & Least-Privilege Policies (SG-E1 Phase 1)
# =============================================================================
# Adds strictly scoped per-host cert-auth roles (`<host>`) and policies
# (`aether-machine-<host>`) alongside the legacy `aether-machine` role so live
# NixOS hosts migrate cleanly with zero downtime. Once every NixOS host has
# switched to `aether.openbao-agent.authRole = config.networking.hostName`,
# Phase 2 retires wildcard `kv/data/aether/*` on `aether-secrets`.

locals {
  openbao_machine_hosts = {
    "home-gateway-stack" = {
      allowed_common_names = [
        "home-gateway-stack.home.shdr.ch",
        "home-gateway-stack-nix.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/home-gateway-stack",
        "aether/fleet",
      ]
    }
    "monitoring-stack" = {
      allowed_common_names = [
        "monitoring-stack.home.shdr.ch",
        "monitoring-stack-nix.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/monitoring-stack",
        "aether/monitoring-stack-fleet",
        "aether/monitoring-stack-ntfy",
        "aether/monitoring-stack-probes",
        "aether/argos",
        "aether/fleet",
      ]
    }
    "keycloak" = {
      allowed_common_names = [
        "keycloak.home.shdr.ch",
        "keycloak-nix.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/keycloak",
      ]
    }
    "notifications-stack" = {
      allowed_common_names = [
        "notifications-stack.home.shdr.ch",
        "notifications-stack-nix.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/notifications-stack",
        "aether/notifications-stack-ntfy",
        "aether/fleet",
      ]
    }
    "intrusion-detection-stack" = {
      allowed_common_names = [
        "intrusion-detection-stack.home.shdr.ch",
        "ids-stack.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/fleet",
      ]
    }
    "openbao" = {
      allowed_common_names = [
        "openbao.home.shdr.ch",
        "bao.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/fleet",
      ]
    }
    "management-stack" = {
      allowed_common_names = ["management-stack.home.shdr.ch"]
      exact_kv_paths = [
        "aether/management-stack",
        "aether/fleet",
      ]
    }
    "nix-builder" = {
      allowed_common_names = ["nix-builder.home.shdr.ch"]
      exact_kv_paths = [
        "aether/fleet",
      ]
    }
    # Always-on Build VM (VM 1048, 10.0.2.18). Per-host policy grants read on
    # kv/data/aether/hosts/build-stack/*, covering:
    #   - aether/hosts/build-stack/sbomnix          (managed by tofu/home/build_stack.tf)
    #   - aether/hosts/build-stack/runner-mr        (cutover: light_token, medium_token, heavy_token)
    #   - aether/hosts/build-stack/runner-protected (cutover: token)
    "build-stack" = {
      allowed_common_names = ["build-stack.home.shdr.ch"]
      exact_kv_paths = [
        "aether/fleet",
      ]
    }
    # VLAN 3 (IoT): strictly isolated to its own secrets + Fleet osquery enroll.
    "iot-management-stack" = {
      allowed_common_names = [
        "iot-management-stack.home.shdr.ch",
        "iot-management-stack-nix.home.shdr.ch",
      ]
      exact_kv_paths = [
        "aether/iot-management-stack",
        "aether/fleet",
      ]
    }
  }
}

resource "vault_policy" "aether_machine_host" {
  for_each = local.openbao_machine_hosts

  name = "aether-machine-${each.key}"
  policy = join("\n", concat(
    [
      "# Per-host secret subtree for ${each.key}",
      "path \"kv/data/aether/hosts/${each.key}/*\" {",
      "  capabilities = [\"read\"]",
      "}",
      "path \"kv/metadata/aether/hosts/${each.key}/*\" {",
      "  capabilities = [\"list\"]",
      "}",
    ],
    flatten([
      for p in each.value.exact_kv_paths : [
        "path \"kv/data/${p}\" {",
        "  capabilities = [\"read\"]",
        "}",
      ]
    ])
  ))
}

resource "vault_cert_auth_backend_role" "aether_machine_host" {
  for_each = local.openbao_machine_hosts

  backend              = vault_auth_backend.cert.path
  name                 = each.key
  certificate          = data.http.step_ca_root.response_body
  token_policies       = [vault_policy.aether_machine_host[each.key].name]
  allowed_common_names = each.value.allowed_common_names

  token_ttl     = 3600  # 1 hour
  token_max_ttl = 86400 # 24 hours
}

# Policy for legacy minimal fallback (wildcard kv/data/aether/* retired)
resource "vault_policy" "aether_secrets" {
  name   = "aether-secrets"
  policy = <<-EOT
    # Minimal shared fallback (osquery Fleet enroll secret only).
    # Wildcard kv/data/aether/* retired in favor of per-host aether-machine-<host> policies.
    path "kv/data/aether/fleet" {
      capabilities = ["read"]
    }
  EOT
}

# =============================================================================
# Outputs
# =============================================================================

output "cert_auth_path" {
  description = "Path to cert auth backend"
  value       = vault_auth_backend.cert.path
}

output "cert_auth_role" {
  description = "Name of the legacy cert auth role for Aether machines"
  value       = vault_cert_auth_backend_role.aether_machine.name
}

output "cert_auth_host_roles" {
  description = "Per-host cert auth role names"
  value       = { for k, r in vault_cert_auth_backend_role.aether_machine_host : k => r.name }
}

output "kv_mount_path" {
  description = "Path to KV secrets engine"
  value       = vault_mount.kv.path
}

output "step_ca_root_cert" {
  description = "step-ca root certificate (PEM format)"
  value       = data.http.step_ca_root.response_body
  sensitive   = true
}
