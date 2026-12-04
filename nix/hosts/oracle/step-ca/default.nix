# step-ca (NixOS LXC on oracle): the root of trust.
#
# Issues the X.509 machine certificates every guest uses to log in to OpenBao,
# the SSH user and host certificates the whole estate trusts, and the
# certificates cert-manager's step-issuer asks for.
#
# Identity is the point. The root and intermediate certificates, the SSH CA
# keys, the provisioners (ca.json) and the badger database of issued and
# revoked certificates are the ones the Fedora guest had, at the same address
# and port; clients pin the root fingerprint and the URL.
#
# Where things live, and why none of it comes from OpenBao:
# - OpenBao's TLS certificate and its AWS KMS auto-unseal (IAM Roles Anywhere)
#   both use certificates this CA issued, and every vault-agent logs in with
#   one. If the CA's own password came from OpenBao, a cold start of the estate
#   could not begin. So the secrets are plain root-only files on this guest's
#   disk, as they were on the Fedora guest. Nothing on this guest runs
#   vault-agent, and it has no machine certificate of its own.
# - /etc/step-ca/secrets (0700 root, state, not in the repo and not in the Nix
#   store). Online, step-ca needs exactly these four:
#     intermediate_ca_key  signs X.509 certificates
#     ssh_user_ca_key      signs SSH user certificates
#     ssh_host_ca_key      signs SSH host certificates
#     password.txt         decrypts the keys above
#   root_ca_key is NOT needed: the CA only reads root_ca.crt. The root key is
#   used only to issue a new intermediate (about once a decade), so it can be
#   moved offline and simply be absent here. intermediate_ca_key.old and
#   provisioner-password.txt (a client-side password for `step ca provisioner
#   add` and the JWK token flow) are not read by the running CA either.
# - systemd LoadCredential hands the four files to the service by path, so the
#   service user never owns or reads the directory itself.
# - /var/lib/step-ca/db: the badger database (state).
# - Public material is in the repo (certs/, templates/, ca.json) and appears
#   under /etc/step-ca like on the Fedora guest, so `cat
#   /etc/step-ca/certs/ssh_user_ca_key.pub` (Taskfile, flake comments, the
#   ssh_ca_trust role) keeps working.
#
# Network: eth0 only, on the GigaHub LAN so the CA answers when the router is
# down. The route to the VLANs and the DNS server are the router's GigaHub leg,
# exactly as on the Fedora guest.
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  vm = facts.vm.step_ca_nixos or facts.vm.step_ca;
  home = "/etc/step-ca";
  secrets = "${home}/secrets";
  creds = "/run/credentials/step-ca.service";

  # The Fedora guest's ca.json, unchanged except for the paths set below.
  caJson = builtins.fromJSON (builtins.readFile ./ca.json);

  keycloakDiscovery = "https://auth.shdr.ch/realms/aether/.well-known/openid-configuration";
  gitlabDiscovery = "https://gitlab.home.shdr.ch/.well-known/openid-configuration";
  issuersUp = pkgs.writeShellScript "step-ca-issuers-up" ''
    ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 5 ${keycloakDiscovery} &&
      ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 5 ${gitlabDiscovery}
  '';

  # The OIDC provisioners (keycloak, toolbox, gitlab-ci) fetch their discovery
  # documents once at startup and stay disabled until restart if the issuer is
  # unreachable (2026-10-03 power outage). Wait up to 10 minutes, then start
  # regardless so X.509 issuance is never blocked, and leave a marker so
  # step-ca-oidc-recover restarts the CA when the issuers appear later.
  waitIssuers = pkgs.writeShellScript "step-ca-wait-issuers" ''
    marker=/run/step-ca/oidc-degraded
    rm -f "$marker"
    ${pkgs.coreutils}/bin/timeout 600 ${pkgs.runtimeShell} -c 'until ${issuersUp}; do sleep 10; done' \
      || touch "$marker"
    exit 0
  '';
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../../modules/base.nix
  ];

  networking.hostName = lib.mkOverride 10 vm.name;
  networking.nameservers = [ facts.vm.router.ip.gigahub ];
  networking.search = [ "shdr.ch" ];
  services.resolved.settings.Resolve.FallbackDNS = [ ];

  # The CA reaches itself by name without DNS; the certificate names ca.shdr.ch.
  networking.hosts."127.0.0.1" = [ "ca.shdr.ch" ];

  # Proxmox writes eth0.network (address and default gateway on the GigaHub
  # LAN); the route to the VLANs through the router's GigaHub leg is the
  # systemd/network drop-in under environment.etc below.
  # Break-glass: when the CA is down nobody can get an SSH certificate from
  # it, so the operator keys that were on the Fedora guest stay valid here.
  users.users.root.openssh.authorizedKeys.keys = facts.ssh_authorized_keys;

  # --- step-ca --------------------------------------------------------------
  # nixos-26.11 packages 0.30.2 and step-cli 0.31.0, the versions the Fedora
  # guest runs (2026-12-04). Never older, and no upgrade as part of the move:
  # a release update that changes either fails the build here.
  assertions = [
    { assertion = pkgs.step-ca.version == "0.30.2"; message = "step-ca is ${pkgs.step-ca.version}, the Fedora guest runs 0.30.2"; }
    { assertion = pkgs.step-cli.version == "0.31.0"; message = "step-cli is ${pkgs.step-cli.version}, the Fedora guest runs 0.31.0"; }
  ];
  services.step-ca = {
    enable = true;
    package = pkgs.step-ca;
    openFirewall = true;
    address = "";
    port = vm.ports.https;
    intermediatePasswordFile = "${secrets}/password.txt";
    settings = caJson // {
      root = "${home}/certs/root_ca.crt";
      crt = "${home}/certs/intermediate_ca.crt";
      key = "${creds}/intermediate_ca_key";
      ssh = {
        hostKey = "${creds}/ssh_host_ca_key";
        userKey = "${creds}/ssh_user_ca_key";
      };
      db = caJson.db // { dataSource = "/var/lib/step-ca/db"; };
    };
  };

  systemd.services.step-ca = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # ssh templates in ca.json are relative to the step path.
    environment.STEPPATH = home;
    serviceConfig = {
      # A static user (declared by the module) so the database copied from the
      # Fedora guest keeps one owner.
      DynamicUser = lib.mkForce false;
      WorkingDirectory = lib.mkForce home;
      LoadCredential = lib.mkForce [
        "intermediate_password:${secrets}/password.txt"
        "intermediate_ca_key:${secrets}/intermediate_ca_key"
        "ssh_host_ca_key:${secrets}/ssh_host_ca_key"
        "ssh_user_ca_key:${secrets}/ssh_user_ca_key"
      ];
      RuntimeDirectory = "step-ca";
      RuntimeDirectoryPreserve = "yes";
      ExecStartPre = "${waitIssuers}";
      TimeoutStartSec = 660;
      Restart = "on-failure";
      RestartSec = 10;
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
    };
  };

  systemd.services.step-ca-oidc-recover = {
    description = "Restart step-ca once its OIDC issuers are reachable after a degraded start";
    after = [ "step-ca.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.systemd ];
    serviceConfig = {
      Type = "simple";
      Restart = "always";
      RestartSec = 30;
    };
    script = ''
      marker=/run/step-ca/oidc-degraded
      while true; do
        if [ -e "$marker" ] && ${issuersUp}; then
          rm -f "$marker"
          systemctl restart step-ca.service
        fi
        sleep 30
      done
    '';
  };

  # --- Files that appear under /etc/step-ca ---------------------------------
  environment.etc =
    (lib.mapAttrs' (name: _: lib.nameValuePair "step-ca/certs/${name}" { source = ./certs + "/${name}"; })
      (builtins.readDir ./certs))
    // (lib.mapAttrs' (name: _: lib.nameValuePair "step-ca/templates/ssh/${name}" { source = ./templates/ssh + "/${name}"; })
      (builtins.readDir ./templates/ssh))
    // {
      "systemd/network/eth0.network.d/10-vyos-route.conf".text = ''
        [Route]
        Destination=10.0.0.0/8
        Gateway=${facts.vm.router.ip.gigahub}
      '';
      "step-ca/config/ca.json".source = config.environment.etc."smallstep/ca.json".source;
      "step-ca/config/defaults.json".text = builtins.toJSON {
        ca-url = "https://ca.shdr.ch";
        root = "${home}/certs/root_ca.crt";
        fingerprint = "0f905ab355cd4378d09a36797e8ced5b75aa424bcbbe6387d5e4bb15d3b4fedf";
      };
    };

  systemd.tmpfiles.rules = [
    "d ${secrets} 0700 root root -"
  ];

  # `task backup:step-ca` (Ansible) needs Python on the target.
  environment.systemPackages = [ pkgs.step-cli pkgs.python3 ];
}
