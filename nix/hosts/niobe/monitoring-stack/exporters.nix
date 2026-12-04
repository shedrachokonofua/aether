# Exporters the central collector scrapes on localhost: blackbox (TLS and HTTP
# probes), Proxmox VE and Proxmox Backup Server. The images VM 1003 runs, by
# digest; on VM 1003 all three were floating `latest` tags.
#   blackbox-exporter 0.28.0      image ID 2bb660d6acaa (nixos-25.11: 0.27.0)
#   prometheus-pve-exporter 3.12.0 image ID 2a9f969eee5f (nixos-25.11: 3.5.5)
#   pbs-exporter v0.11.0          image ID 2236fc1e06ba (not packaged)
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
      image = "quay.io/prometheus/blackbox-exporter@sha256:43027b43fb785b7c5adc53bd3b5dbc1a258270a2e8aff24f477b45c4e38dac68";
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
      image = "docker.io/prompve/prometheus-pve-exporter@sha256:3541b1f79fdf73200f73ce4863658ae7094a417e6827bd6ea90425c89d61ac12";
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
      image = "ghcr.io/natrontech/pbs-exporter@sha256:0ff553085cf06426e2c2ec964b626e9e2802b9c145a89f97be5bd4cde5473369";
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
