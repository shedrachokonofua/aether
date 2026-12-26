# Legacy NixOS remote builder (VM 1033, 10.0.2.12).
# Retained intact and stopped (prevent_destroy = true) during cutover to
# build-stack (tofu/home/build_stack.tf, VM 1048, 10.0.2.18). Do NOT destroy until
# build-stack passes Workstream B/C pilot cutover and all callers flip off 10.0.2.12.
#
# Scoped ClickHouse credential for nix-builder's daily metatron-sbomnix timer.
# Written under kv/aether/hosts/nix-builder/sbomnix so the nix-builder machine
# policy (openbao_machine_auth.tf) never needs access to kv/aether/monitoring-stack.
resource "vault_kv_secret_v2" "nix_builder_sbomnix" {
  mount = var.openbao_kv_mount_path
  name  = "aether/hosts/nix-builder/sbomnix"

  data_json = jsonencode({
    clickhouse_password = random_password.metatron_clickhouse_password.result
  })
}

# Scoped per-host ClickHouse credentials for daily metatron-podman-trivy timers
# across the 5 Podman Quadlet NixOS VMs (uses existing per-host cert-auth subtrees).
resource "vault_kv_secret_v2" "podman_trivy_clickhouse" {
  for_each = toset([
    "home-gateway-stack",
    "monitoring-stack",
    "notifications-stack",
    "intrusion-detection-stack",
    "iot-management-stack",
  ])

  mount = var.openbao_kv_mount_path
  name  = "aether/hosts/${each.key}/podman-trivy"

  data_json = jsonencode({
    clickhouse_password = random_password.metatron_clickhouse_password.result
  })
}

# Generic NixOS remote builder. Build closures here, then copy them to the
# destination VM so production services never compete with Nix evaluation.
module "nix_builder_cloud_config" {
  source = "./modules/nixos_cloud_config"

  name                 = local.vm.nix_builder.name
  ip_addresses         = [local.vm.nix_builder.ip]
  node_name            = local.vm.nix_builder.node
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "nix_builder" {
  vm_id       = local.vm.nix_builder.id
  name        = local.vm.nix_builder.name
  node_name   = local.vm.nix_builder.node
  description = "Generic NixOS remote builder"

  stop_on_destroy = true
  on_boot         = false
  started         = false

  cpu {
    cores = local.vm.nix_builder.cores
    type  = "host"
    units = 512
  }

  memory {
    dedicated = local.vm.nix_builder.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = local.vm.nix_builder.vlan
  }

  disk {
    datastore_id = "local-lvm"
    file_id      = local.nixos_vm_image
    size         = local.vm.nix_builder.disk_gb
    interface    = "virtio0"
    discard      = "on"
    iothread     = true
    # Host-local disk: QEMU io_uring leaks host kernel memory on vectored reads
    # (see the aio note in talos_cluster.tf); native AIO does not.
    aio = "native"
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${local.vm.nix_builder.ip}/24"
        gateway = local.vm.nix_builder.gateway
      }
    }

    dns {
      servers = [local.vm.nix_builder.gateway]
    }

    user_data_file_id = module.nix_builder_cloud_config.file_id
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [disk[0].file_id, initialization[0].user_data_file_id]
  }
}
