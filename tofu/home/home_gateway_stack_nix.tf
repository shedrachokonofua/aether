# Home gateway stack on NixOS, drafted beside the Fedora guest (VM 1002 on
# oracle). Not applied yet.
#
# Config: nix/hosts/trinity/home-gateway-stack. Deploy: task configure:home-gateway-stack-nix.
# The machine certificate is seeded through cloud-init and used by vault-agent
# to read kv/aether/home-gateway-stack.
#
# Differences from VM 1002, on purpose:
# - Ceph disk and snippet, a portable CPU model and an HA resource: the guest
#   every home service is reached through no longer depends on one node.
#   x86-64-v3 rather than x86-64-v2-AES: MongoDB 5+ (UniFi's database) needs
#   AVX, and every node of the ceph-workloads group has AVX2 (checked
#   2026-12-04: niobe, trinity, smith, neo).
# - trinity, not oracle: oracle had 2 GB of memory free, and is not in the
#   ceph-workloads HA group.
# - No VLAN trunk. VM 1002 has `trunks=2;3;4;5;6;7`, but no VLAN interface
#   exists in that guest; only eth0 (untagged VLAN 2).

resource "vault_kv_secret_v2" "home_gateway_stack" {
  mount = vault_mount.kv.path
  name  = "aether/home-gateway-stack"

  # The same sources the playbooks read: tf outputs cloudflare_caddy_home_token
  # and keycloak_oauth2_proxy_client_secret, SOPS secrets.turmeric.edge.*,
  # secrets.oauth2_proxy.cookie_secret and secrets.unifi.telemetry_*.
  # The ProtonVPN (WireGuard) keys are not here; see the NixOS config.
  data_json = jsonencode({
    cloudflare_dns_token       = var.home_gateway_cloudflare_dns_token
    turmeric_orion_project     = var.secrets["turmeric.edge.orion.project"]
    turmeric_orion_credential  = var.secrets["turmeric.edge.orion.credential"]
    turmeric_cicada_project    = var.secrets["turmeric.edge.cicada.project"]
    turmeric_cicada_credential = var.secrets["turmeric.edge.cicada.credential"]
    oauth2_proxy_client_secret = keycloak_openid_client.oauth2_proxy.client_secret
    oauth2_proxy_cookie_secret = var.secrets["oauth2_proxy.cookie_secret"]
    unifi_telemetry_user       = var.secrets["unifi.telemetry_user"]
    unifi_telemetry_password   = var.secrets["unifi.telemetry_password"]
  })
}

module "home_gateway_stack_nix_cloud_config" {
  source = "./modules/nixos_cloud_config"

  name = local.vm.home_gateway_stack_nix.name
  # Both addresses: the build address and the one it takes over at the switch.
  ip_addresses = [local.vm.home_gateway_stack_nix.ip, local.vm.home_gateway_stack.ip]
  node_name    = local.vm.home_gateway_stack_nix.node
  # Shared storage, so the VM can start on any node (it is an HA resource).
  datastore_id         = "cephfs"
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "home_gateway_stack_nix" {
  vm_id       = local.vm.home_gateway_stack_nix.id
  name        = local.vm.home_gateway_stack_nix.name
  node_name   = local.vm.home_gateway_stack_nix.node
  description = "Home Gateway Stack (NixOS) - Caddy, Tailscale nodes, UniFi, rotating proxy"

  stop_on_destroy = true

  cpu {
    cores = local.vm.home_gateway_stack_nix.cores
    # Portable across the HA group, with the AVX MongoDB needs.
    type = "x86-64-v3"
  }

  memory {
    dedicated = local.vm.home_gateway_stack_nix.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 2
  }

  disk {
    datastore_id = "ceph-vm-disks"
    file_id      = local.nixos_vm_image
    size         = local.vm.home_gateway_stack_nix.disk_gb
    interface    = "virtio0"
  }

  initialization {
    datastore_id = "ceph-vm-disks"

    ip_config {
      ipv4 {
        # The switch sets this to local.vm.home_gateway_stack.ip.
        address = "${local.vm.home_gateway_stack_nix.ip}/24"
        gateway = local.vm.home_gateway_stack_nix.gateway
      }
    }

    dns {
      servers = [local.vm.home_gateway_stack_nix.gateway]
    }

    user_data_file_id = module.home_gateway_stack_nix_cloud_config.file_id
  }

  lifecycle {
    # A plan must never remove the guest every home service is reached through.
    prevent_destroy = true
    ignore_changes  = [disk[0].file_id, initialization[0].user_data_file_id, node_name]
  }
}

resource "proxmox_virtual_environment_haresource" "home_gateway_stack" {
  resource_id  = "vm:${proxmox_virtual_environment_vm.home_gateway_stack_nix.vm_id}"
  state        = "started"
  group        = proxmox_virtual_environment_hagroup.ceph_workloads.group
  max_restart  = 3
  max_relocate = 2
}
