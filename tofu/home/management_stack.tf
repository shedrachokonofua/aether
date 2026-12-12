# =============================================================================
# Management Stack — Bell-Network Apply Runner & Harmonia Host-Closure Mirror
# =============================================================================
# Dual-homed NixOS VM on `niobe` (NOT `oracle`, which hosts the VyOS router),
# backed by host-local storage (`local-lvm`, native AIO) so applies and
# rollbacks never depend on Ceph, Kubernetes, or VyOS being healthy:
#   - eth0 (untagged vmbr0, Bell Gigahub 192.168.2.241): default route; reaches
#     all 5 Proxmox nodes, VyOS (.231), PBS (.233), step-ca (.235), and both
#     AdGuards (.236/.237).
#   - eth1 (vmbr0 VLAN 2, 10.0.2.15): L2-adjacent to OpenBao (10.0.2.9),
#     ClickHouse (10.0.2.3), and home-gateway-stack (10.0.2.2).
#
# Config: nix/hosts/management-stack/ (flat host folder, D9).
# Security (R8 & zero standing creds):
#   - Protected GitLab runner (`tags = ["bell"]`, `main` only, manual Play).
#   - Runner holds NO standing apply credentials; jobs exchange GitLab CI
#     `id_token` for a short-lived OpenBao token via role `aether-bell-apply`,
#     bound strictly to exact `project_path = "so/aether"`,
#     `ref_protected = "true"`, and `user_login = "shdrch"`.

module "management_stack_cloud_config" {
  source = "./modules/nixos_cloud_config"

  name = local.vm.management_stack.name
  ip_addresses = [
    local.vm.management_stack.ip.gigahub,
    local.vm.management_stack.ip.vyos,
  ]
  node_name            = local.vm.management_stack.node
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "management_stack" {
  vm_id       = local.vm.management_stack.id
  name        = local.vm.management_stack.name
  node_name   = local.vm.management_stack.node
  description = "Management Stack (NixOS) - Bell-network apply runner & Harmonia host-closure mirror"

  stop_on_destroy = true
  on_boot         = true
  started         = true

  cpu {
    cores = local.vm.management_stack.cores
    type  = "host"
  }

  memory {
    dedicated = local.vm.management_stack.memory
  }

  # eth0: Bell Gigahub segment (untagged vmbr0) — default route & PVE/VyOS/AdGuard L2
  network_device {
    bridge = "vmbr0"
  }

  # eth1: INFRA VLAN 2 — L2-adjacent to OpenBao, ClickHouse, home-gateway-stack
  network_device {
    bridge  = "vmbr0"
    vlan_id = local.vm.management_stack.vlan
  }

  # Host-local disk on niobe: zero Ceph dependency during recovery/upgrades.
  # Native AIO avoids the QEMU io_uring host kernel memory leak on local disks.
  disk {
    datastore_id = local.vm.management_stack.disk_datastore
    file_id      = local.nixos_vm_image
    size         = local.vm.management_stack.disk_gb
    interface    = "virtio0"
    discard      = "on"
    iothread     = true
    aio          = "native"
  }

  initialization {
    datastore_id = local.vm.management_stack.disk_datastore

    # eth0: Bell Gigahub (owns default gateway)
    ip_config {
      ipv4 {
        address = "${local.vm.management_stack.ip.gigahub}/24"
        gateway = local.vm.management_stack.gateway.gigahub
      }
    }

    # eth1: INFRA VLAN 2 (no default gateway; internal routes managed in NixOS)
    ip_config {
      ipv4 {
        address = "${local.vm.management_stack.ip.vyos}/24"
      }
    }

    # Both AdGuards sit on 192.168.2.0/24 — directly reachable even when VyOS is down.
    dns {
      servers = [
        local.vm.adguard.ip,
        local.vm.adguard_secondary.ip,
      ]
    }

    user_data_file_id = module.management_stack_cloud_config.file_id
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [disk[0].file_id, initialization[0].user_data_file_id]
  }
}
# OpenBao Bell-apply JWT auth & policy live in tofu/identity/openbao_management_stack.tf.
