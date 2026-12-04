# Notifications stack on NixOS, built beside the Fedora guest (VM 1016).
#
# Config: nix/hosts/niobe/notifications-stack. Deploy: task configure:notifications-stack-nix.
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
  mount = vault_mount.kv.path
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

  name = local.vm.notifications_stack_nix.name
  # Both addresses: the build address and the one it takes over at the switch.
  ip_addresses         = [local.vm.notifications_stack_nix.ip, local.vm.notifications_stack.ip]
  node_name            = local.vm.notifications_stack_nix.node
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "notifications_stack_nix" {
  vm_id       = local.vm.notifications_stack_nix.id
  name        = local.vm.notifications_stack_nix.name
  node_name   = local.vm.notifications_stack_nix.node
  description = "Notifications Stack (NixOS) - ntfy, Apprise, SES relay"

  stop_on_destroy = true

  cpu {
    cores = local.vm.notifications_stack_nix.cores
    type  = "host"
  }

  memory {
    dedicated = local.vm.notifications_stack_nix.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 2
  }

  disk {
    datastore_id = "ceph-vm-disks"
    file_id      = local.nixos_vm_image
    size         = local.vm.notifications_stack_nix.disk_gb
    interface    = "virtio0"
  }

  initialization {
    datastore_id = "ceph-vm-disks"

    ip_config {
      ipv4 {
        address = "${local.vm.notifications_stack_nix.ip}/24"
        gateway = local.vm.notifications_stack_nix.gateway
      }
    }

    dns {
      servers = [local.vm.notifications_stack_nix.gateway]
    }

    user_data_file_id = module.notifications_stack_nix_cloud_config.file_id
  }

  lifecycle {
    ignore_changes = [disk[0].file_id, initialization[0].user_data_file_id, node_name]
  }
}
