# Monitoring stack on NixOS, drafted beside the Fedora guest (VM 1003).
# Not applied yet.
#
# Config: nix/hosts/niobe/monitoring-stack. Deploy: task configure:monitoring-stack-nix.
# The machine certificate is seeded through cloud-init and used by vault-agent
# to read kv/aether/monitoring-stack, kv/aether/monitoring-stack-fleet,
# kv/aether/monitoring-stack-probes and kv/aether/argos.
#
# Built with the root disk only and an empty ClickHouse. VM 1003's data disk
# (local-fast, 2 TiB, ~640 GB of ClickHouse) is NOT declared here yet: it is
# moved at the switch with `qm disk move 1003 virtio1 --target-vmid 1044
# --target-disk virtio1` (an LVM rename; Proxmox refuses it while VM 1003
# runs) and only then recorded below. See the runbook in the migration notes.
#
# Placement: everything this guest needs to boot is on niobe-local storage
# (root and cloud-init on local-lvm, seed snippet on `local`, data on
# local-fast), as for VM 1003. The telemetry store must come up while Ceph is
# degraded, because it is what shows the degradation. Not an HA resource: its
# data disk cannot leave niobe.

resource "random_password" "metatron_clickhouse_password" {
  length  = 32
  special = false
}

# The profile receiver may only write private samples.
resource "random_password" "otel_profiles_writer" {
  length  = 32
  special = false
}

# Read-only ClickHouse credential for build-stack's adaptive slot controller
# (10.0.2.18 -> :8123; neo CPU PSI + talos-neo etcd WAL fsync metrics only).
resource "random_password" "build_stack_metrics_reader" {
  length  = 32
  special = false
}

resource "vault_kv_secret_v2" "monitoring_stack" {
  mount = var.openbao_kv_mount_path
  name  = "aether/monitoring-stack"

  # The same SOPS entries ansible/playbooks/monitoring_stack reads. A
  # *_previous entry exists only during a password rotation (see
  # clickhouse-access/otel-access.sql.j2); empty means "none".
  data_json = jsonencode(merge(
    {
      clickhouse_profiles_writer_password            = random_password.otel_profiles_writer.result
      clickhouse_build_stack_metrics_reader_password = random_password.build_stack_metrics_reader.result
      clickhouse_password                            = var.secrets["clickhouse.password"]
      clickhouse_grafana_readonly_password           = var.secrets["clickhouse.grafana_readonly_password"]
      clickhouse_grafana_readonly_password_prev      = lookup(var.secrets, "clickhouse.grafana_readonly_password_previous", "")
      clickhouse_hyperdx_password                    = var.secrets["clickhouse.hyperdx_password"]
      clickhouse_hyperdx_password_prev               = lookup(var.secrets, "clickhouse.hyperdx_password_previous", "")
      clickhouse_agent_reader_password               = var.secrets["clickhouse.agent_reader_password"]
      clickhouse_agent_reader_password_prev          = lookup(var.secrets, "clickhouse.agent_reader_password_previous", "")
      estate_scan_clickhouse_password                = var.secrets["estate_scan.clickhouse_password"]
      metatron_clickhouse_password                   = random_password.metatron_clickhouse_password.result
      tailscale_cloud_audit_client_id                = var.cloud_audit_tailscale_client_id
      tailscale_cloud_audit_client_secret            = var.cloud_audit_tailscale_client_secret
      ipinfo_lite_token                              = lookup(var.secrets, "metatron.ipinfo_lite_token", "")
      proxmox_user                                   = var.secrets["proxmox.cluster_username"]
      proxmox_token_name                             = var.secrets["proxmox.monitoring_token_id"]
      proxmox_token_value                            = var.secrets["proxmox.monitoring_secret"]
      pbs_user                                       = var.secrets["pbs.monitoring_user"]
      pbs_token_name                                 = var.secrets["pbs.monitoring_token_id"]
      pbs_token_value                                = var.secrets["pbs.monitoring_secret"]
      qss_username                                   = var.secrets["qss.rack_switch.admin_user"]
      qss_password                                   = var.secrets["qss.rack_switch.admin_password"]
      gigahub_username                               = var.secrets["gigahub.admin_username"]
      gigahub_password                               = var.secrets["gigahub.admin_password"]
    },
    {
      for tenant in yamldecode(file("${path.module}/../../config/tenants.yml")).tenants :
      "clickhouse_tenant_password_${tenant.name}" => var.secrets["clickhouse.tenant_passwords.${tenant.name}"]
    },
  ))
}

# Fleet on its own path so dropping Fleet removes one resource and one import.
resource "vault_kv_secret_v2" "monitoring_stack_fleet" {
  mount = var.openbao_kv_mount_path
  name  = "aether/monitoring-stack-fleet"

  data_json = jsonencode({
    mysql_root_password = var.secrets["fleet.mysql_root_password"]
    mysql_password      = var.secrets["fleet.mysql_password"]
    server_private_key  = var.secrets["fleet.server_private_key"]
    admin_email         = var.secrets["fleet.admin_email"]
    admin_name          = lookup(var.secrets, "fleet.admin_name", "Admin")
    admin_password      = var.secrets["fleet.admin_password"]
    enroll_secret       = var.secrets["fleet.enroll_secret"]
  })
}

# Note: vault_kv_secret_v2.monitoring_stack_probes (aether/monitoring-stack-probes)
# now lives in tofu/kubernetes/main.tf so core/home has zero back-edges into
# Kubernetes namespace contracts.

module "monitoring_stack_nix_cloud_config" {
  source = "./modules/nixos_cloud_config"

  # Build-time name and addresses: the seed is read once.
  name         = "monitoring-stack-nix"
  ip_addresses = ["10.0.2.19", local.vm.monitoring_stack.ip]
  node_name    = local.vm.monitoring_stack.node
  # niobe-local, like VM 1003's snippet: no Ceph dependency at boot.
  datastore_id         = "local"
  provisioner_password = var.secrets["step_ca.provisioner_password"]
}

resource "proxmox_virtual_environment_vm" "monitoring_stack_nix" {
  vm_id       = local.vm.monitoring_stack.id
  name        = local.vm.monitoring_stack.name
  node_name   = local.vm.monitoring_stack.node
  description = "Monitoring Stack (NixOS) - ClickHouse, central OTel Collector, exporters, Fleet"

  stop_on_destroy = true
  # Proxmox itself refuses to remove this VM or its disks while set. With
  # prevent_destroy below, two independent locks stand between a plan and the
  # telemetry disk once it is attached.
  protection = true

  cpu {
    cores = local.vm.monitoring_stack.cores
    # Not an HA resource (its data disk is niobe-local), so no portable model needed.
    type = "host"
  }

  memory {
    dedicated = local.vm.monitoring_stack.memory
  }

  network_device {
    bridge      = "vmbr0"
    vlan_id     = 2
    mac_address = local.vm.monitoring_stack.mac
  }

  disk {
    datastore_id = "local-lvm"
    file_id      = local.nixos_vm_image
    size         = local.vm.monitoring_stack.disk_gb
    interface    = "virtio0"
    iothread     = true
    aio          = "native"
    discard      = "on"
  }

  # The telemetry disk, moved from VM 1003 with `qm disk move` (an LVM
  # rename) at the switch on 2026-12-05. bpg 0.71 plans this block as a new
  # disk instead of reading the attached one, so `disk` is in ignore_changes
  # below: tofu records the layout and never touches either disk.
  #
  # aio = native on both disks: QEMU's io_uring backend leaks host kernel
  # memory on vectored reads through host-local disks (see talos_cluster.tf).
  # On 2026-12-18 niobe reached 14 GiB of unreclaimable slab and the host
  # OOM-killed talos-niobe twice. Because `disk` is ignored, a change here must
  # also be made with `qm set 1044` and a full stop/start of the VM.
  disk {
    datastore_id      = "local-fast"
    path_in_datastore = "vm-1044-disk-0"
    interface         = "virtio1"
    size              = local.vm.monitoring_stack.telemetry_archive_disk_gb
    file_format       = "raw"
    iothread          = true
    aio               = "native"
    discard           = "on"
  }

  initialization {
    datastore_id = "local-lvm"

    ip_config {
      ipv4 {
        address = "${local.vm.monitoring_stack.ip}/24"
        gateway = local.vm.monitoring_stack.gateway
      }
    }

    dns {
      servers = [local.vm.monitoring_stack.gateway]
    }

    user_data_file_id = module.monitoring_stack_nix_cloud_config.file_id
  }

  lifecycle {
    # Replacing this VM would destroy every disk it owns, the telemetry disk
    # included once it is reassigned here. user_data_file_id is ignored
    # because a change of it plans a replacement.
    prevent_destroy = true
    ignore_changes  = [disk, initialization[0].user_data_file_id]
  }
}
