# IDS Stack VM configuration
#
# Zeek and Suricata both read the traffic the VyOS router mirrors to ens19
# (mirror bridge). A second Zeek sensor reads ens20, the rack switch's mirror
# of the GigaHub uplink (zeek.nix). Zeek runs as a container (zeek.nix, logs in
# /var/lib/zeek/logs); Suricata runs as a NixOS service (suricata.nix, EVE in
# /var/log/suricata).
#
# Secrets Flow:
# - App secrets: SOPS -> Terraform -> OpenBao -> vault-agent -> /run/secrets/
{ config, lib, pkgs, modulesPath, facts, ... }:

{
  imports = [
    ../../modules/vm-hardware.nix  # Boot/filesystem for nixos-rebuild
    ../../modules/vm-common.nix    # cloud-init, qemu-guest
    ../../modules/base.nix         # SSH CA, OTEL, common packages
    ../../modules/step-ca-cert.nix # Certificate auto-renewal (for machine auth)
    ../../modules/openbao-agent.nix # Secrets from OpenBao
    ../../modules/osquery-agent.nix # Fleet-managed osquery endpoint
    ../../modules/metatron-canaries.nix # sshesame SSH canary + passive Responder -A
    ../../modules/metatron-podman-trivy.nix # Daily Podman container Trivy CVE & SBOM publisher
    ./zeek.nix                         # Zeek network monitor (10-package Metatron stack)
    ./suricata.nix                     # Suricata network IDS
  ];

  # Metatron zero-FP lateral-movement & poisoning canaries:
  # - sshesame listens strictly on the VLAN 2 LAN IP TCP 2222 (real sshd stays on 22)
  # - Responder runs strictly with -A (analyze-only, NEVER answering/poisoning)
  aether.metatron-podman-trivy = {
    enable = true;
    targetName = "ids-stack";
  };
  aether.metatron-canaries = {
    sshesame = {
      enable = true;
      listenAddress = "${facts.vm.ids_stack.ip}:2222";
      metricsAddress = "127.0.0.1:9442";
      openFirewall = true;
    };
    responderAnalyze = {
      enable = true;
      interface = "eth0";
    };
  };

  # step-ca certificate auto-renewal (used for machine auth to OpenBao).
  # Deploy this host with `task configure:ids-stack`; its closure is built on
  # nix-builder so Nix evaluation/build I/O cannot starve the live IDS services.
  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };
  # Allow protected so/aether main CI (yuba-apply on management-stack) to
  # activate this host via short-lived step-ca SSH user certs.
  aether.base.additionalPrincipals = [ "gitlab-ci/so/aether/main" ];
  
  # OpenBao agent for secrets management (osquery enroll secret)
  aether.openbao-agent = {
    enable = true;
    authRole = "intrusion-detection-stack";
  };
  aether.osquery-agent.enable = true;

  # Firewall - SSH (base.nix), sshesame canary (metatron-canaries.nix), and
  # Suricata metrics from management-stack (suricata.nix).
  networking.hostName = facts.vm.ids_stack.name;
  networking.firewall.enable = true;

  # Bring up ens19 (mirror interface) without IP - just for promiscuous capture
  networking.interfaces.ens19 = {
    useDHCP = false;
  };
  systemd.network.networks."40-ens19" = {
    matchConfig.Name = "ens19";
    linkConfig.RequiredForOnline = "no";
    networkConfig.LinkLocalAddressing = "no";
  };

  # ens20: rack switch mirror (vmbr_span), capture only, like ens19
  networking.interfaces.ens20 = {
    useDHCP = false;
  };
  systemd.network.networks."40-ens20" = {
    matchConfig.Name = "ens20";
    linkConfig.RequiredForOnline = "no";
    networkConfig.LinkLocalAddressing = "no";
  };

  # OTEL agent - collect logs (jsonFilelogs defined in zeek.nix)
  aether.otel-agent.filelog.patterns = [
    "/var/log/*.log"
  ];

  # Enable Podman for quadlet containers
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
  };

  # Useful tools for IDS analysis
  environment.systemPackages = with pkgs; [
    tcpdump
    tshark
  ];
}
