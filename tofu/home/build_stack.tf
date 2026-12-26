# =============================================================================
# Build VM (NixOS 26.11) — Always-On Successor to nix-builder (VM 1033)
# =============================================================================
# Side-by-side blue/green replacement for nix-builder (VM 1033, 10.0.2.12) on
# neo (local-lvm / Samsung 9100 PRO 2TB). VM 1033 stays intact and stopped
# (prevent_destroy = true) until build-stack is verified live.
#
# Before applying:
#   1. Confirm neo has >= 26 GiB MemAvailable and >= 500 GB free on local-lvm.
#      (Preflight snapshot: local-lvm has 787.46 GiB free; MemAvailable is only
#      14.73 GiB today with 2.5/8.0 GiB swap, and all 3 talos-neo disks are
#      99.13%-99.99% thin-allocated. Boot build-stack strictly AFTER talos-oracle
#      [1047] + talos-neo shrink!)
#   2. Apply tofu/identity first so the OpenBao `build-stack` cert-auth role and
#      `aether-machine-build-stack` policy exist.
#   3. After first boot + `task configure:build-stack`, create the GitLab runner
#      authentication tokens (glrt-...) and populate OpenBao (NEVER in git):
#        - kv/aether/hosts/build-stack/runner-mr
#            keys: light_token, medium_token, heavy_token
#            GitLab: access_level=not_protected, run_untagged=false
#            tags:   build-stack-light | build-stack-medium | build-stack-heavy
#        - kv/aether/hosts/build-stack/runner-protected
#            keys: token
#            GitLab: access_level=ref_protected, locked=true, run_untagged=false
#            tags:   build-stack-protected
#
# Note: disk uses aio = "native" (avoids QEMU io_uring host kernel leak) and
# discard = "on" (paired with services.fstrim.enable = true inside NixOS to
# return freed blocks to Proxmox thin pool).

# Scoped ClickHouse credential for build-stack's daily metatron-sbomnix timer.
# Written under kv/aether/hosts/build-stack/sbomnix so the build-stack machine policy
# (tofu/identity/openbao_machine_auth.tf) never needs kv/aether/monitoring-stack.
resource "vault_kv_secret_v2" "build_stack_sbomnix" {
  mount = var.openbao_kv_mount_path
  name  = "aether/hosts/build-stack/sbomnix"

  data_json = jsonencode({
    clickhouse_password = random_password.metatron_clickhouse_password.result
  })
}

# Scoped read-only ClickHouse credential for build-stack's adaptive slot
# controller (neo CPU PSI + talos-neo etcd WAL fsync histograms only).
# Readable via the existing aether-machine-build-stack policy
# (kv/data/aether/hosts/build-stack/*).
resource "vault_kv_secret_v2" "build_stack_metrics_reader" {
  mount = var.openbao_kv_mount_path
  name  = "aether/hosts/build-stack/metrics-reader"

  data_json = jsonencode({
    clickhouse_password = random_password.build_stack_metrics_reader.result
  })
}

module "build_stack_cloud_config" {
  source = "./modules/nixos_cloud_config"

  name                 = local.vm.build_stack.name
  ip_addresses         = [local.vm.build_stack.ip]
  node_name            = local.vm.build_stack.node
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "build_stack" {
  vm_id       = local.vm.build_stack.id
  name        = local.vm.build_stack.name
  node_name   = local.vm.build_stack.node
  description = "Always-on NixOS 26.11 Build VM (Dagger MR/protected, sccache, GitLab Runner, Nix, sbomnix)"

  stop_on_destroy = true
  on_boot         = true
  started         = true

  cpu {
    cores = local.vm.build_stack.cores
    type  = "host"
    # Strictly lower than Proxmox default 1024 used by talos-neo so builds
    # never starve etcd/control-plane or GPU workloads under contention.
    units = local.vm.build_stack.cpu_units
  }

  memory {
    dedicated = local.vm.build_stack.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = local.vm.build_stack.vlan
  }

  disk {
    datastore_id = local.vm.build_stack.disk_datastore
    file_id      = local.nixos_vm_image
    size         = local.vm.build_stack.disk_gb
    interface    = "virtio0"
    discard      = "on"
    iothread     = true
    # Host-local disk: QEMU io_uring leaks host kernel memory on vectored reads
    # (see talos_cluster.tf); native AIO does not.
    aio = "native"
    # Ephemeral build/cache disk (Nix store, rootless Docker, Dagger, cargo,
    # sccache); all config and tokens live in git + OpenBao. Excluding it
    # prevents nightly vzdump from fleecing ~464 GiB of dirty blocks onto
    # ceph-vm-disks (2.6-5.5ms -> 81-235ms Ceph latency stall; 2026-12-26).
    backup = false
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${local.vm.build_stack.ip}/24"
        gateway = local.vm.build_stack.gateway
      }
    }

    dns {
      servers = [local.vm.build_stack.gateway]
    }

    user_data_file_id = module.build_stack_cloud_config.file_id
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [disk[0].file_id, initialization[0].user_data_file_id]
  }
}
