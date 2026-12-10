# Look up the home gateway device to get its stable Tailscale IP
data "tailscale_device" "home_gateway" {
  hostname = "aether-home-gateway"
  wait_for = "30s"
}

data "tailscale_device" "admin_gateway" {
  hostname = "aether-admin-gateway"
  wait_for = "30s"
}

# The NixOS home gateway reads the shared node's address from config/vm.yml
# (Nix cannot read tf outputs); it must stay the address the tailnet has.
check "home_gateway_tailscale_ip" {
  assert {
    condition     = contains(data.tailscale_device.home_gateway.addresses, local.vm.home_gateway_stack.tailscale_ip)
    error_message = "config/vm.yml home_gateway_stack.tailscale_ip is not an address of aether-home-gateway."
  }
}

locals {
  tailscale_admin_sources = [
    "group:admin",
    "autogroup:owner",
    "autogroup:admin",
  ]
}

resource "tailscale_acl" "tailnet_acl" {
  acl = jsonencode({
    groups : {
      "group:admin" : [local.tailscale.user],
    },
    tagOwners : {
      "tag:home-gateway" : local.tailscale_admin_sources,
      "tag:admin-gateway" : local.tailscale_admin_sources,
      # vigil P3 synthetic-event probe (2026-07-22): lets us tag a test device
      # and watch tailscale.state emit device.tagged + acl.changed. Remove with
      # the probe cleanup.
      "tag:vigil-probe" : local.tailscale_admin_sources,
      # Metatron ephemeral Kata guest-isolation & PQ WireGuard probe (same ACL as co-founders).
      "tag:metatron-guest" : local.tailscale_admin_sources,
    },
    acls : [
      // Admin can access own infrastructure and own devices only
      {
        action : "accept",
        src : local.tailscale_admin_sources,
        dst : [
          "tag:home-gateway:*",
          "tag:admin-gateway:*",
          "autogroup:self:*",
          "10.0.0.0/8:*",
          "192.168.0.0/16:*",
        ],
      },
      // Shared users (co-founders via node sharing) & Metatron active guest probe: HTTPS, DNS, GitLab SSH
      {
        action : "accept",
        src : ["autogroup:shared", "tag:metatron-guest"],
        dst : ["tag:home-gateway:443,53,2222"],
      },
      // Home gateway can access internal networks
      {
        action : "accept",
        src : ["tag:home-gateway", "tag:admin-gateway"],
        dst : [
          "10.0.0.0/8:*",
          "192.168.0.0/16:*",
        ],
      },
    ],
    autoApprovers : {
      // Auto-approve subnet routes from the admin-only gateway
      routes : {
        "10.0.0.0/8" : ["tag:admin-gateway"],
        "192.168.0.0/16" : ["tag:admin-gateway"],
      },
    },
  })
}

resource "tailscale_dns_split_nameservers" "home_shdr_ch" {
  domain      = "home.shdr.ch"
  nameservers = [local.vm.router.ip.vyos]
}

resource "tailscale_dns_split_nameservers" "k8s_seven30_xyz" {
  domain      = "k8s.seven30.xyz"
  nameservers = [local.vm.router.ip.vyos]
}

resource "tailscale_dns_split_nameservers" "mars_seven30_xyz" {
  domain      = "mars.seven30.xyz"
  nameservers = [local.vm.router.ip.vyos]
}

resource "tailscale_dns_split_nameservers" "arpa_attain_ing" {
  domain      = "arpa.attain.ing"
  nameservers = [local.vm.router.ip.vyos]
}

# One client per gateway node. Each can only mint auth keys for its own tag,
# and the node uses it once, for its first login (TS_AUTH_ONCE in
# ansible/playbooks/home_gateway_stack/tailscale/site.yml). A replacement is
# created before the old client is deleted.
resource "tailscale_oauth_client" "admin_gateway_oauth_client" {
  description = "Admin gateway Tailscale OAuth client"
  scopes      = ["auth_keys"]
  tags        = ["tag:admin-gateway"]

  lifecycle {
    create_before_destroy = true
  }
}

# The node shared with co-founders.
resource "tailscale_oauth_client" "home_gateway_oauth_client" {
  description = "Home gateway shared node Tailscale OAuth client"
  scopes      = ["auth_keys"]
  tags        = ["tag:home-gateway"]

  lifecycle {
    create_before_destroy = true
  }
}

# Metatron ephemeral Kata Tailscale guest-isolation probe (`tag:metatron-guest`).
resource "tailscale_oauth_client" "metatron_guest_probe" {
  description = "Metatron guest-isolation Tailscale probe"
  scopes      = ["auth_keys"]
  tags        = ["tag:metatron-guest"]
  depends_on  = [tailscale_acl.tailnet_acl]

  lifecycle {
    create_before_destroy = true
  }
}

# vigil cloud-audit forwarder — read-only tailnet state (devices, ACL, keys),
# the configuration audit log (tailscale.config_audit) and network flow logs
# (tailscale.flow_logs). Scopes verified against https://tailscale.com/kb/1623/
# and the API's OpenAPI spec (logging endpoints, 2026-12-05).
#
# Scope changes update the client in place (provider 0.30: no RequiresReplace
# on scopes; PUT /keys/{id} keeps the secret), so the id/secret in Bao
# kv/aether/cloud-audit do not change. If a provider upgrade ever replaces the
# client instead, the same apply writes the new secret to Bao
# (tofu/home/openbao_cloud_audit.tf) and vigil picks it up on its next loop
# iteration (it re-reads Bao every iteration).
resource "tailscale_oauth_client" "cloud_audit" {
  description = "cloud-audit vigil read-only OAuth client"
  scopes = [
    "devices:core:read",
    "policy_file:read",
    "auth_keys:read",
    "logs:configuration:read",
    "logs:network:read",
  ]

  lifecycle {
    create_before_destroy = true
  }
}

# Network flow logs (Premium, since 2026-12-05). Only the field set here is
# sent: the provider PATCHes fields present in the plan and reads the rest
# back. Destroying this resource does NOT switch logging off (the provider's
# delete is a no-op); turn it off by setting false and applying. Needs the
# tofu client's `logs:network` scope (it has `all`).
#
# Exit-node destination logging is not here: Tailscale only offers it in the
# admin console (Logs -> Network flow logs -> Logging actions), it needs log
# streaming configured first and a sales contract (docs/tailscale.md).
# 2026-12-05: the API first answered "networkFlowLoggingOn: feature not
# available"; the owner then enabled network flow logs in the admin console
# (Logs -> Network flow logs), after which tofu manages the setting.
locals {
  tailscale_network_flow_logging = true
}

resource "tailscale_tailnet_settings" "this" {
  count                   = local.tailscale_network_flow_logging ? 1 : 0
  network_flow_logging_on = true
}
