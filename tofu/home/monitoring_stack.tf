# The Fedora monitoring VM (1003) was replaced by the NixOS guest in
# monitoring_stack_nix.tf. Its telemetry disk now belongs to VM 1044. These
# blocks drop the old VM from state without destroying it; it stays, stopped
# and without its data disk, as the way back until deleted by hand.
removed {
  from = proxmox_virtual_environment_vm.monitoring_stack
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.monitoring_stack_console_password
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.monitoring_stack_user
  lifecycle {
    destroy = false
  }
}

resource "vault_kv_secret_v2" "fleet" {
  mount = var.openbao_kv_mount_path
  name  = "aether/fleet"

  data_json = jsonencode({
    enroll_secret = var.secrets["fleet.enroll_secret"]
  })
}

# The existing aether-machine cert policy already grants the monitoring VM read
# access to kv/data/aether/*. The Ansible bridge renders this only to the
# root-owned systemd credential source; it never becomes an environment value.
resource "vault_kv_secret_v2" "argos" {
  mount = var.openbao_kv_mount_path
  name  = "aether/argos"

  data_json = jsonencode({
    clickhouse_password = var.secrets["argos.clickhouse_password"]
  })
}
