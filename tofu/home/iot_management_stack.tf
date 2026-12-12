# IoT management stack on NixOS (VM 1039), live since 2026-12-04.
#
# Config: nix/hosts/niobe/iot-management-stack. Deploy: task configure:iot-management-stack.
# The machine certificate is seeded through cloud-init and used by vault-agent
# to read kv/aether/iot-management-stack.
#
# USB: VM 1009 asks Proxmox for `host=10c4:ea60`. niobe has two devices with
# that id (the Z-Wave stick on port 3-2 and the SLZB-07 Thread stick on port
# 3-1) and QEMU hands over one of them, so the Thread stick never reached the
# guest and its border router never started. This guest takes its devices from
# config/vm.yml `usb`, by port for those two.

resource "vault_kv_secret_v2" "iot_management_stack" {
  mount = var.openbao_kv_mount_path
  name  = "aether/iot-management-stack"

  # The same SOPS entries the playbook reads (secrets.zwave.*,
  # secrets.homeassistant.telemetry_token).
  data_json = jsonencode({
    zwave_session_secret                  = var.secrets["zwave.session_secret"]
    zwave_s2_unauthenticated_key          = var.secrets["zwave.s2_unauthenticated_key"]
    zwave_s2_authenticated_key            = var.secrets["zwave.s2_authenticated_key"]
    zwave_s2_access_control_key           = var.secrets["zwave.s2_access_control_key"]
    zwave_s0_legacy_key                   = var.secrets["zwave.s0_legacy_key"]
    zwave_s2_authenticated_long_range_key = var.secrets["zwave.s2_authenticated_long_range_key"]
    ha_telemetry_token                    = var.secrets["homeassistant.telemetry_token"]
  })
}

module "iot_management_stack_nix_cloud_config" {
  source = "./modules/nixos_cloud_config"

  # The seed keeps the build-time name and addresses; changing them would
  # only re-request a certificate that is never re-read.
  name = "iot-management-stack-nix"
  # Both addresses: the build address and the one it takes over at the switch.
  ip_addresses         = ["10.0.3.10", local.vm.iot_management_stack.ip]
  node_name            = local.vm.iot_management_stack.node
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "iot_management_stack_nix" {
  # The bpg provider (0.71) reboots the VM after a hardware change, and the
  # plan does not say so: adding the Thread and Bluetooth sticks (2026-12-05)
  # restarted Home Assistant for about 20 s although QEMU hot-plugs USB.
  # Treat any change to this block as a Home Assistant restart.

  vm_id       = local.vm.iot_management_stack.id
  name        = local.vm.iot_management_stack.name
  node_name   = local.vm.iot_management_stack.node
  description = "IoT Management Stack (NixOS) - Home Assistant, Z-Wave JS UI, Matter, OpenThread"

  stop_on_destroy = true

  cpu {
    cores = local.vm.iot_management_stack.cores
    type  = "host"
  }

  memory {
    dedicated = local.vm.iot_management_stack.memory
  }

  # VLAN 3 like VM 1009: the router's mDNS repeater joins VLANs 3-6, which is
  # how Home Assistant finds devices on the other VLANs. VM 1009 also has
  # `trunks=3;4;5;6;7`, but no VLAN interface exists in the guest; not carried
  # over.
  network_device {
    bridge  = "vmbr0"
    vlan_id = 3
  }

  disk {
    datastore_id = "ceph-vm-disks"
    file_id      = local.nixos_vm_image
    size         = local.vm.iot_management_stack.disk_gb
    interface    = "virtio0"
  }

  dynamic "usb" {
    for_each = local.vm.iot_management_stack.usb
    content {
      host = usb.value
    }
  }

  initialization {
    datastore_id = "ceph-vm-disks"

    ip_config {
      ipv4 {
        address = "${local.vm.iot_management_stack.ip}/24"
        gateway = local.vm.iot_management_stack.gateway
      }
    }

    dns {
      servers = [local.vm.iot_management_stack.gateway]
    }

    user_data_file_id = module.iot_management_stack_nix_cloud_config.file_id
  }

  lifecycle {
    # A plan must never remove the guest that holds the house's state.
    prevent_destroy = true
    ignore_changes  = [disk[0].file_id, initialization[0].user_data_file_id, node_name]
  }
}
