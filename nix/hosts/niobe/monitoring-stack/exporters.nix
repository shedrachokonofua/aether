# Exporters the central collector scrapes on localhost: blackbox (TLS and HTTP
# probes), Proxmox VE and Proxmox Backup Server, pinned as tag@index digest
# (on VM 1003 all three were floating `latest` tags):
#   blackbox-exporter v0.29.1      (VM 1003: 0.28.0)
#   prometheus-pve-exporter 3.12.0 (latest release; same image as VM 1003)
#   pbs-exporter v0.11.0           (latest release; same image as VM 1003)
# Listening on the host network as in the pod (9115, 9221, 10019); not opened
# in the firewall, see default.nix.
{ config, lib, pkgs, facts, ... }:

let
  vm = facts.vm;
  kv = field: ''{{ with secret "kv/data/aether/monitoring-stack" }}{{ .Data.data.${field} }}{{ end }}'';

  waitFor = name: file: pkgs.writeShellScript "wait-for-${name}" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s ${file} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "${file} not rendered by vault-agent" >&2
    exit 1
  '';

  service = {
    Restart = "on-failure";
    RestartSec = "30s";
    TimeoutStartSec = "300s";
  };
in
{
  aether.openbao-agent.templates = {
    # The exporter reads PVE_* when set (pve_exporter/config.py), the same
    # values the playbook wrote to pve.yml.
    "pve-exporter.env" = {
      contents = ''
        PVE_USER=${kv "proxmox_user"}
        PVE_TOKEN_NAME=${kv "proxmox_token_name"}
        PVE_TOKEN_VALUE=${kv "proxmox_token_value"}
        PVE_VERIFY_SSL=false
      '';
      perms = "0400";
      restartServices = [ "pve-exporter.service" ];
    };
    "pbs-exporter.env" = {
      contents = ''
        PBS_ENDPOINT=https://${vm.backup_stack.ip}:8007
        PBS_USERNAME=${kv "pbs_user"}
        PBS_API_TOKEN=${kv "pbs_token_value"}
        PBS_API_TOKEN_NAME=${kv "pbs_token_name"}
        PBS_INSECURE=true
        PBS_LISTEN_ADDRESS=:10019
      '';
      perms = "0400";
      restartServices = [ "pbs-exporter.service" ];
    };
  };

  virtualisation.quadlet.containers.blackbox-exporter = {
    autoStart = true;
    containerConfig = {
      image = "quay.io/prometheus/blackbox-exporter:v0.29.1@sha256:ea1c7aa3ef3f307cd03e85f34abb604478ccb90b567fc690da0cd9776da76b13";
      name = "blackbox-exporter";
      exec = "--config.file=/etc/blackbox_exporter/config.yml";
      volumes = [
        "${../../../../ansible/playbooks/monitoring_stack/blackbox.yml}:/etc/blackbox_exporter/config.yml:ro"
        # tls_connect verifies Aether-CA endpoints against the step-ca root
        # (seeded by cloud-init, kept by step-ca-cert).
        "/etc/ssl/certs/step-ca-root.crt:/etc/blackbox_exporter/step-ca-root.crt:ro"
      ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service;
    unitConfig.Description = "Blackbox exporter";
  };

  virtualisation.quadlet.containers.pve-exporter = {
    autoStart = true;
    containerConfig = {
      image = "docker.io/prompve/prometheus-pve-exporter:3.12.0@sha256:e49466559449074596e762dd09c9a76c9be9b6a1ffacf7bc8ceb827169cb180e";
      name = "pve_exporter";
      environmentFiles = [ "/run/secrets/pve-exporter.env" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service // { ExecStartPre = [ "${waitFor "pve-exporter-env" "/run/secrets/pve-exporter.env"}" ]; };
    unitConfig = {
      Description = "Proxmox VE exporter";
      After = [ "vault-agent.service" ];
      Wants = [ "vault-agent.service" ];
      StartLimitIntervalSec = 0;
    };
  };

  virtualisation.quadlet.containers.pbs-exporter = {
    autoStart = true;
    containerConfig = {
      image = "ghcr.io/natrontech/pbs-exporter:v0.11.0@sha256:e4b2b42174322993500ea7dcaf3d5c733a085a9d5656d7ec2cc9db0e76c75b89";
      name = "pbs_exporter";
      environmentFiles = [ "/run/secrets/pbs-exporter.env" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service // { ExecStartPre = [ "${waitFor "pbs-exporter-env" "/run/secrets/pbs-exporter.env"}" ]; };
    unitConfig = {
      Description = "Proxmox Backup Server exporter";
      After = [ "vault-agent.service" ];
      Wants = [ "vault-agent.service" ];
      StartLimitIntervalSec = 0;
    };
  };
}
