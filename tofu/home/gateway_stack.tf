# The Fedora home gateway (VM 1002 on oracle) was replaced by the NixOS guest in
# home_gateway_stack_nix.tf on 2026-12-05. These blocks drop it from state
# without destroying it: the stopped VM stays as the way back until it is
# deleted by hand after a PBS backup.
removed {
  from = proxmox_virtual_environment_vm.gateway_stack
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.gateway_stack_console_password
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.gateway_stack_user
  lifecycle {
    destroy = false
  }
}
