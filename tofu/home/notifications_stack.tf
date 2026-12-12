# Notifications stack on NixOS. It replaced the Fedora guest (VM 1016) on
# 2026-12-04 and took over its address. The resources keep their build-time
# names (`notifications_stack_nix`); the seed snippet and machine certificate
# keep the build-time host name and are never re-read after first boot.
#
# Config: nix/hosts/niobe/notifications-stack. Deploy: task configure:notifications-stack.
# The machine certificate is seeded through cloud-init and used by vault-agent
# to read kv/aether/notifications-stack.

variable "notifications_ses_smtp_username" {
  type      = string
  sensitive = true
}

variable "notifications_ses_smtp_password" {
  type      = string
  sensitive = true
}

variable "notification_email" {
  type = string
}

resource "vault_kv_secret_v2" "notifications_stack" {
  mount = var.openbao_kv_mount_path
  name  = "aether/notifications-stack"

  data_json = jsonencode({
    ses_smtp_username   = var.notifications_ses_smtp_username
    ses_smtp_password   = var.notifications_ses_smtp_password
    matrix_bot_user     = var.secrets["matrix.aether_bot_user"]
    matrix_bot_password = var.secrets["matrix.aether_bot_password"]
    notification_email  = var.notification_email
  })
}

module "notifications_stack_nix_cloud_config" {
  source = "./modules/nixos_cloud_config"

  name = "notifications-stack-nix"
  # The build address and the live one. Changing either re-requests the seed
  # certificate for nothing.
  ip_addresses         = ["10.0.2.14", local.vm.notifications_stack.ip]
  node_name            = local.vm.notifications_stack.node
  # Shared storage, so the VM can start on any node (it is an HA resource).
  datastore_id = "cephfs"
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "notifications_stack_nix" {
  vm_id       = local.vm.notifications_stack.id
  name        = local.vm.notifications_stack.name
  node_name   = local.vm.notifications_stack.node
  description = "Notifications Stack (NixOS) - ntfy, Apprise, SES relay"

  stop_on_destroy = true

  cpu {
    cores = local.vm.notifications_stack.cores
    # A portable CPU model: HA may start this VM on any node of the group.
    type = "x86-64-v2-AES"
  }

  memory {
    dedicated = local.vm.notifications_stack.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 2
  }

  disk {
    datastore_id = "ceph-vm-disks"
    file_id      = local.nixos_vm_image
    size         = local.vm.notifications_stack.disk_gb
    interface    = "virtio0"
  }

  initialization {
    datastore_id = "ceph-vm-disks"

    ip_config {
      ipv4 {
        address = "${local.vm.notifications_stack.ip}/24"
        gateway = local.vm.notifications_stack.gateway
      }
    }

    dns {
      servers = [local.vm.notifications_stack.gateway]
    }

    user_data_file_id = module.notifications_stack_nix_cloud_config.file_id
  }

  lifecycle {
    ignore_changes = [disk[0].file_id, node_name]
  }
}

resource "proxmox_virtual_environment_haresource" "notifications_stack" {
  resource_id  = "vm:${proxmox_virtual_environment_vm.notifications_stack_nix.vm_id}"
  state        = "started"
  group        = proxmox_virtual_environment_hagroup.ceph_workloads.group
  max_restart  = 3
  max_relocate = 2
}
