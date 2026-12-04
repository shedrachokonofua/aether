# Keycloak on NixOS: secrets for the container being built beside the Fedora
# one (CT 1041 at 10.0.2.17 until it takes over 10.0.2.8; config/vm.yml
# keycloak.nixos_build). The container itself is created by
# ansible/playbooks/keycloak/provision_nixos_lxc.yml; its machine certificate
# lets vault-agent read kv/aether/keycloak.
#
# Config: nix/hosts/oracle/keycloak. Deploy: task configure:keycloak-nixos.

# The local PostgreSQL role's password. Only Keycloak on the same container
# uses it (PostgreSQL listens on loopback only).
resource "random_password" "keycloak_db" {
  length  = 40
  special = false
}

resource "vault_kv_secret_v2" "keycloak" {
  mount = vault_mount.kv.path
  name  = "aether/keycloak"

  data_json = jsonencode({
    db_password = random_password.keycloak_db.result
    # The master realm admin the keycloak provider signs in as. It lives in
    # the database; these are only for recovery (kc.sh bootstrap-admin).
    bootstrap_admin_user     = var.secrets["keycloak.bootstrap_admin_user"]
    bootstrap_admin_password = var.secrets["keycloak.bootstrap_admin_password"]
  })
}
