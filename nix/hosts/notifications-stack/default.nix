# Notifications stack (NixOS): ntfy, Apprise API and the SES mail relay.
#
# Replaced the Fedora guest of the same name (VM 1016, rootless podman pods)
# on 2026-12-04. ntfy and Postfix run as native
# services; Apprise API has no NixOS module and stays a container, pinned by
# digest.
#
# State: none worth moving. ntfy keeps a 12-hour message cache and Postfix a
# mail queue; both start empty here.
#
# Secrets Flow:
# - SOPS / tofu outputs -> Terraform -> OpenBao kv/aether/notifications-stack
#   -> vault-agent -> /run/secrets/
{ config, lib, pkgs, facts, ... }:

let
  svc = facts.vm.notifications_stack;
  ports = svc.ports;
  secret = field: ''{{ with secret "kv/data/aether/notifications-stack" }}{{ .Data.data.${field} }}{{ end }}'';
  ntfySecret = field: ''{{ with secret "kv/data/aether/notifications-stack-ntfy" }}{{ .Data.data.${field} }}{{ end }}'';
in
{
  imports = [
    ../../modules/vm-hardware.nix
    ../../modules/vm-common.nix
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
    ../../modules/openbao-agent.nix
    ../../modules/osquery-agent.nix
    ../../modules/metatron-podman-trivy.nix
  ];

  # The cloud-init seed still carries the build-time name.
  networking.hostName = "notifications-stack";
  aether.metatron-podman-trivy.enable = true;
  systemd.services.cloud-init-hostname.enable = false;
  # Without this, cloud-init itself puts the seed's name back at every boot
  # (seen after the 26.11 reboot: telemetry reported the host as "...-nix").
  services.cloud-init.settings.preserve_hostname = true;

  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };
  # Allow protected so/aether main CI (yuba-apply on management-stack) to
  # activate this host via short-lived step-ca SSH user certs.
  aether.base.additionalPrincipals = [ "gitlab-ci/so/aether/main" ];
  aether.osquery-agent.enable = true;

  aether.openbao-agent = {
    enable = true;
    templates."postfix-sasl" = {
      # texthash: needs no postmap, so the file can live on tmpfs as rendered.
      contents = ''
        [email-smtp.us-east-1.amazonaws.com]:587 ${secret "ses_smtp_username"}:${secret "ses_smtp_password"}
      '';
      perms = "0400";
      restartServices = [ "postfix.service" ];
    };
    templates."apprise.yml" = {
      contents = ''
        version: 1

        urls:
          - "ntfy://${ntfySecret "ntfy_apprise_token"}@127.0.0.1:${toString ports.ntfy}/alerts?auth=token&rto=10":
              tag: alerts

          - "ntfy://${ntfySecret "ntfy_apprise_token"}@127.0.0.1:${toString ports.ntfy}/system?auth=token&rto=10":
              tag: system

          - "ntfy://${ntfySecret "ntfy_apprise_token"}@127.0.0.1:${toString ports.ntfy}/security?auth=token&rto=10":
              tag: security-feed

          - "matrixs://${secret "matrix_bot_user"}:${secret "matrix_bot_password"}@matrix.home.shdr.ch/%23alerts?rto=10":
              tag: chat

          - "mailto://127.0.0.1:${toString ports.smtp}?from=notifications@shdr.ch&to=${secret "notification_email"}":
              tag: email

        groups:
          - critical: alerts, system, chat, email
          - standard: alerts, chat
          - quiet: chat
          - push: alerts
          - security: security-feed, chat
      '';
      perms = "0444"; # read by the container's own user; /run/secrets is root-owned tmpfs
      restartServices = [ "apprise.service" ];
    };
    templates."ntfy.env" = {
      contents = ''
        NTFY_AUTH_USERS=${ntfySecret "ntfy_auth_users"}
        NTFY_AUTH_TOKENS=${ntfySecret "ntfy_auth_tokens"}
        NTFY_AUTH_ACCESS=${ntfySecret "ntfy_auth_access"}
      '';
      perms = "0400";
      restartServices = [ "ntfy-sh.service" ];
    };
  };

  # --- ntfy ---------------------------------------------------------------
  services.ntfy-sh = {
    enable = true;
    settings = {
      base-url = "http://${svc.ip}:${toString ports.ntfy}";
      listen-http = ":${toString ports.ntfy}";
      cache-file = "/var/lib/ntfy-sh/cache.db";
      cache-duration = "12h";
      auth-file = "/var/lib/ntfy-sh/user.db";
      auth-default-access = "deny-all";
      attachment-cache-dir = "/var/lib/ntfy-sh/attachments";
      attachment-total-size-limit = "5G";
      attachment-file-size-limit = "100M";
      attachment-expiry-duration = "168h";
      behind-proxy = true;
      metrics-listen-http = ":${toString ports.ntfy_metrics}";
      # Slow shared storage writes can trigger "database is locked" errors.
      # WAL lets reads continue during a write and stays set in the database
      # file even if these lines are removed. busy_timeout and synchronous are
      # not guaranteed on all pooled connections.
      cache-startup-queries = "pragma busy_timeout = 10000; pragma journal_mode = WAL; pragma synchronous = normal;";
      auth-startup-queries = "pragma busy_timeout = 10000; pragma journal_mode = WAL; pragma synchronous = normal;";
    };
  };
  systemd.services.ntfy-sh = {
    after = [ "vault-agent.service" ];
    wants = [ "vault-agent.service" ];
    serviceConfig.EnvironmentFile = "/run/secrets/ntfy.env";
    unitConfig.ConditionPathExists = "/run/secrets/ntfy.env";
  };

  # --- Postfix relay to SES -------------------------------------------------
  services.postfix = {
    enable = true;
    settings.main = {
      myhostname = "mail.home.shdr.ch";
      mydestination = "";
      inet_interfaces = "all";
      mynetworks = [
        "127.0.0.0/8"
        "10.0.0.0/8"
        "192.168.2.0/24"
        "172.16.0.0/12"
        "169.254.0.0/16"
      ];
      relayhost = [ "[email-smtp.us-east-1.amazonaws.com]:587" ];
      smtp_sasl_auth_enable = true;
      smtp_sasl_password_maps = "texthash:/run/secrets/postfix-sasl";
      smtp_sasl_security_options = "noanonymous";
      smtp_tls_security_level = "encrypt";
      # Only our own domains may be used as sender (ALLOWED_SENDER_DOMAINS on
      # the old relay).
      smtpd_sender_restrictions = [
        "check_sender_access inline:{shdr.ch=OK, home.shdr.ch=OK}"
        "reject"
      ];
      smtpd_relay_restrictions = [ "permit_mynetworks" "reject" ];
    };
  };
  systemd.services.postfix = {
    after = [ "vault-agent.service" ];
    wants = [ "vault-agent.service" ];
  };

  services.prometheus.exporters.postfix = {
    enable = true;
    port = ports.postfix_metrics;
    systemd.enable = true;
  };

  # --- Apprise API ----------------------------------------------------------
  virtualisation.podman.enable = true;
  virtualisation.quadlet.containers.apprise = {
    autoStart = true;
    containerConfig = {
      # apprise-api 2.2.0 (apprise library 2.3.0), the latest release.
      image = "docker.io/caronc/apprise:2.2.0@sha256:8a7654c329ce3821848b8052ba915bcf5a3e02dd3ce817c8fa1427fb60bdeae7";
      volumes = [ "/run/secrets/apprise.yml:/config/aether.yml:ro" ];
      environments = {
        APPRISE_STATEFUL_MODE = "simple";
        APPRISE_CONFIG_LOCK = "no";
        APPRISE_RECURSION_DEPTH = "1";
        APPRISE_ATTACH_SIZE = "10485760";
        APPRISE_BODY_SIZE = "65536";
      };
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = {
      Restart = "always";
      RestartSec = "10";
    };
    unitConfig = {
      Description = "Apprise API gateway";
      After = [ "vault-agent.service" "ntfy-sh.service" ];
      Wants = [ "vault-agent.service" ];
      ConditionPathExists = "/run/secrets/apprise.yml";
    };
  };

  networking.firewall.allowedTCPPorts = [
    ports.ntfy
    ports.smtp
    ports.apprise
  ];

  aether.otel-agent.prometheusScrapeConfigs = [
    { job_name = "ntfy"; targets = [ "localhost:${toString ports.ntfy_metrics}" ]; }
    { job_name = "postfix"; targets = [ "localhost:${toString ports.postfix_metrics}" ]; }
  ];

  # Container CPU, memory, block and network I/O for the apprise container
  # (container.* in the VM Monitoring dashboard), as the Fedora agent shipped
  # until 2026-12-04. The collector joins group podman, which is root-equivalent
  # here, as on home-gateway-stack.
  aether.otel-agent.podmanStats.endpoint = "unix:///run/podman/podman.sock";
}
