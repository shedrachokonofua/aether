# Bastion LXC — break-glass admin host on INFRA (VLAN 2, 10.0.2.10).
# Cert-only SSH (via the lab SSH CA). The browser terminal (termix behind
# oauth2-proxy at bastion.home.shdr.ch) was retired on 2026-12-05.
#
# Stay deliberately separate from anything running on k8s so this still works
# when the cluster is on fire.
{ config, lib, pkgs, modulesPath, facts, ... }:

{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
  ];

  networking.hostName = "bastion";

  # Keep .home.shdr.ch on the lab split-DNS path. Public resolvers return the
  # external Cloudflare address for OTLP, where the internal collector TLS
  # policy correctly rejects the connection.
  networking.nameservers = [
    facts.vm.bastion.gateway
    facts.vm.adguard.ip
    facts.vm.adguard_secondary.ip
  ];

  # step-ca cert is bootstrapped at LXC provisioning time (Ansible pct push);
  # this module just keeps it renewed.
  aether.step-ca-cert.enable = true;

  # Lab toolchain — mirrors the dev shell so admin work on this box matches
  # what `nix develop` gives us on the laptop.
  environment.systemPackages = with pkgs; [
    opentofu
    ansible
    python3Packages.ansible-pylibssh
    sops
    age
    openbao
    step-cli
    awscli2
    rclone
    kubectl
    talosctl
    cilium-cli
    istioctl
    kubernetes-helm
    glab
    podman
    git
    jq
    yq-go
    curl
    unzip
    openssh
    direnv
    nix-direnv
    tmux
    ripgrep
    fd
    bat
    eza
    htop
    btop
    go-task
  ];

  programs.bash.interactiveShellInit = ''
    eval "$(${pkgs.direnv}/bin/direnv hook bash)"
  '';

  # Firewall: SSH only.
  networking.firewall.allowedTCPPorts = [ 22 ];

  # The collector's heap grows without bound on this LXC (806 MiB after 42
  # days, 2026-11-14). Bound it so it gets restarted instead of starving the
  # break-glass host.
  systemd.services.opentelemetry-collector = {
    environment.GOMEMLIMIT = "256MiB";
    serviceConfig.MemoryMax = "384M";
  };
}
