# Management stack — dual-homed Bell-network apply runner & local Harmonia
# NixOS host-closure mirror (D9, C8, C11, R8).
#
# Flat host layout (`nix/hosts/management-stack/`); placement lives in
# `config/vm.yml` and `tofu/home/management_stack.tf` (niobe, local-lvm disk).
#
# Dual-homed legs:
#   - eth0 / ens18 (Bell Gigahub 192.168.2.241/24): sole default route via
#     192.168.2.1; direct L2 to Proxmox (192.168.2.201-205), VyOS (.231),
#     PBS (.233), step-ca (.235), and both AdGuards (.236, .237).
#   - eth1 / ens19 (INFRA VLAN 2 10.0.2.15/24): direct L2 to OpenBao (10.0.2.9),
#     ClickHouse (10.0.2.3), and home-gateway-stack (10.0.2.2), plus static
#     route 10.0.0.0/16 via 10.0.2.1 so GitLab (10.0.3.7) & k8s (10.0.3.x) are
#     reachable when VyOS is up without ever sending default/PVE/router traffic
#     through VyOS.
#
# Trust & credential boundaries:
#   - Protected GitLab runner (`tags = ["management-stack"]`, `main` only).
#   - ZERO standing apply credentials on disk: every apply job exchanges its
#     GitLab OIDC `id_token` with OpenBao `auth/jwt-gitlab/login` role
#     `aether-yuba-apply` (bound to exact `project_path=so/aether`,
#     `ref_protected=true`, `user_login=shdrch`) and with AWS IAM Roles
#     Anywhere via `step-ca` short-lived certs.
#   - Only the GitLab runner auth token and Harmonia cache signing key are
#     rendered into tmpfs `/run/secrets/` by vault-agent from
#     `kv/data/aether/management-stack`.
#
# Binary cache boundary (C8):
#   - `attic` and `ncps` stay in Kubernetes for dev/CI/Daimyo speed.
#   - Local `harmonia` here mirrors ONLY the ~10-15 built NixOS host closures
#     (last 2 generations per host) so DNS/identity hosts can pull or roll back
#     even while Kubernetes or VyOS is mid-upgrade.
{ config, lib, pkgs, facts, yubaPkg, opentofuUnstable, ... }:

let
  vm = facts.vm.management_stack;
  ports = vm.ports;
  secret = field: ''{{ with secret "kv/data/aether/management-stack" }}{{ .Data.data.${field} }}{{ end }}'';

  # Explicit bounded list of NixOS host closures mirrored onto local harmonia
  # (C8: host closures ONLY — never dev shells or CI build intermediates).
  mirroredHosts = [
    "adguard"
    "adguard-secondary"
    "bastion"
    "ids-stack"
    "notifications-stack"
    "seaweedfs"
    "nix-builder" # CUTOVER: remove after VM 1033 retires.
    "build-stack"
    "management-stack"
    "metatron-vantage"
    "morpheus"
    "network-file-server"
    "iot-management-stack"
    "step-ca"
    "openbao"
    "keycloak"
    "home-gateway-stack"
    "monitoring-stack"
  ];

  # Mirror script pulls only the pinned host-closure pointers from Attic
  # (k8s private binary cache) and retains at most 2 GC roots per host
  # (`current` + `previous`) for router-down/k8s-down rollback.
  harmoniaMirrorScript = pkgs.writeShellApplication {
    name = "harmonia-host-closure-mirror";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.nix
    ];
    text = ''
      set -euo pipefail

      POINTER_BASE="''${HARMONIA_POINTER_BASE_URL:-https://attic.home.shdr.ch/aether/pointers}"
      CACHE_URL="''${HARMONIA_UPSTREAM_CACHE_URL:-https://attic.home.shdr.ch/aether}"
      GCROOT_DIR="/nix/var/nix/gcroots/per-user/root/harmonia-mirror"
      HOST_LIST="/etc/management-stack/mirrored-hosts.txt"

      mkdir -p "$GCROOT_DIR"

      synced=0
      skipped=0

      while IFS= read -r host; do
        [ -n "$host" ] || continue
        case "$host" in \#*) continue ;; esac

        for channel in nixos-stable nixos-canary; do
          pointer_url="$POINTER_BASE/$channel/$host"
          store_path="$(curl -fsS --max-time 15 "$pointer_url" 2>/dev/null | tr -d '[:space:]' || true)"

          case "$store_path" in
            /nix/store/*)
              ;;
            *)
              skipped=$((skipped + 1))
              continue
              ;;
          esac

          current_link="$GCROOT_DIR/$host-$channel-current"
          prev_link="$GCROOT_DIR/$host-$channel-previous"

          if [ -L "$current_link" ] && [ "$(readlink -f "$current_link" || true)" = "$store_path" ]; then
            continue
          fi

          echo "Mirroring $host ($channel): $store_path"
          if nix copy --from "$CACHE_URL" --no-check-sigs "$store_path"; then
            if [ -L "$current_link" ]; then
              ln -sfn "$(readlink "$current_link")" "$prev_link"
            fi
            ln -sfn "$store_path" "$current_link"
            synced=$((synced + 1))
          else
            echo "WARN: failed to mirror $host ($channel) from $CACHE_URL" >&2
          fi
        done
      done < "$HOST_LIST"

      echo "harmonia-host-closure-mirror complete: synced=$synced skipped=$skipped"
    '';
  };
in
{
  imports = [
    ../../modules/vm-hardware.nix
    ../../modules/vm-common.nix
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
    ../../modules/openbao-agent.nix
  ];

  networking.hostName = vm.name;
  systemd.services.cloud-init-hostname.enable = false;
  services.cloud-init.settings.preserve_hostname = true;
  # VM 1045 has no serial device attached; silence /dev/ttyS0 getty respawn noise.
  systemd.services."serial-getty@ttyS0".enable = false;

  # Installed at 25.11; host runs NixOS 26.11 via nixos.lib.nixosSystem in flake.nix.
  system.stateVersion = "25.11";

  # --- Dual-homed deterministic networking (Gigahub + VLAN 2) ----------------
  # Manage both NICs explicitly via systemd-networkd so the default route
  # ALWAYS stays on the Bell Gigahub leg (eth0/ens18) and never points at VyOS.
  services.cloud-init.network.enable = lib.mkForce false;
  networking.useDHCP = false;
  networking.useNetworkd = true;

  # Reach both AdGuards directly over Bell Gigahub L2 (works when VyOS is down).
  networking.nameservers = [
    facts.vm.adguard.ip
    facts.vm.adguard_secondary.ip
  ];
  services.resolved.fallbackDns = [
    facts.vm.adguard.ip
    facts.vm.adguard_secondary.ip
  ];

  # Prefix 05-/06- so declarative NixOS units sort ahead of cloud-init's
  # 10-cloud-init-eth*.network files in /etc/systemd/network/.
  systemd.network.networks = {
    "05-gigahub" = {
      matchConfig.Name = "en* eth0";
      matchConfig.Property = "ID_PATH=pci-0000:00:12.0";
      address = [ "${vm.ip.gigahub}/24" ];
      routes = [
        {
          Destination = "0.0.0.0/0";
          Gateway = vm.gateway.gigahub;
          Metric = 100;
        }
      ];
      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = false;
      };
    };

    "06-infra-vlan2" = {
      matchConfig.Name = "en* eth1";
      matchConfig.Property = "ID_PATH=pci-0000:00:13.0";
      address = [ "${vm.ip.vyos}/24" ];
      routes = [
        # Reach internal VLANs (GitLab 10.0.3.7, Talos 10.0.3.x) via VyOS when
        # VyOS is healthy; direct VLAN 2 L2 (OpenBao 10.0.2.9, ClickHouse
        # 10.0.2.3, gateway 10.0.2.2) needs no router hop.
        {
          Destination = "10.0.0.0/16";
          Gateway = vm.gateway.vyos;
          Metric = 200;
        }
      ];
      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = false;
      };
    };
  };

  # --- Machine cert & OpenBao agent (runner auth token + harmonia key only) --
  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };

  aether.openbao-agent = {
    enable = true;
    templates."gitlab-runner-management-stack.env" = {
      # Modern GitLab runner authentication token (glrt-...) created with:
      #   tags: ["management-stack"], access_level: ref_protected, locked: true, run_untagged: false
      # Holds ZERO apply credentials; CI jobs authenticate to OpenBao & AWS via id_token.
      contents = ''
        CI_SERVER_URL=https://gitlab.home.shdr.ch
        CI_SERVER_TOKEN=${secret "gitlab_runner_token"}
      '';
      perms = "0400";
      restartServices = [ "gitlab-runner.service" ];
    };
    templates."harmonia-signing-key" = {
      contents = secret "harmonia_signing_key";
      perms = "0400";
      noNewline = true;
      restartServices = [ "harmonia.service" ];
    };
  };

  # Local OpenTofu provider filesystem mirror for fast offline/CI init on management-stack.
  environment.etc."yuba/tofu-mirror.tfrc".text = ''
    provider_installation {
      filesystem_mirror {
        path    = "/var/cache/yuba/providers"
        include = ["registry.opentofu.org/*/*", "registry.terraform.io/*/*"]
      }
      direct {
        exclude = []
      }
    }
  '';

  # --- Protected Management-Stack GitLab Runner (main only) ------------------
  services.gitlab-runner = {
    enable = true;
    settings = {
      # One apply pipeline at a time across the estate.
      concurrent = 1;
      check_interval = 10;
    };
    extraPackages = with pkgs; [
      ansible
      aws-signing-helper
      awscli2
      babashka
      bash
      coreutils
      curl
      gawk
      git
      gnutar
      go-task
      jq
      nix
      openbao
      openssh
      opentofuUnstable
      python3
      sops
      step-cli
      yq-go
      yubaPkg
    ];
    services.management-stack = {
      authenticationTokenConfigFile = "/run/secrets/gitlab-runner-management-stack.env";
      executor = "shell";
      limit = 1;
      environmentVariables = {
        # Point jobs at L2-adjacent OpenBao (no router hop needed) and explicit
        # yuba apply role. Jobs exchange GitLab OIDC id_tokens per run.
        VAULT_ADDR = "https://${facts.vm.openbao.ip}:${toString facts.vm.openbao.ports.https}";
        VAULT_CACERT = "/etc/ssl/certs/step-ca-root.crt";
        AETHER_OPENBAO_JWT_ROLE = "aether-yuba-apply";
        TF_CLI_CONFIG_FILE = "/etc/yuba/tofu-mirror.tfrc";
        AETHER_HARMONIA_LOCAL_URL = "http://127.0.0.1:${toString ports.harmonia}";
      };
    };
  };

  # Static unprivileged user so /var/lib/gitlab-runner is NOT mounted `noexec`
  # under /var/lib/private (DynamicUser=true blocks executing scripts/yuba-cred
  # and .terraform/providers/* binaries inside the build directory).
  users.users.gitlab-runner = {
    isSystemUser = true;
    group = "gitlab-runner";
    home = "/var/lib/gitlab-runner";
  };
  users.groups.gitlab-runner = {};

  systemd.services.gitlab-runner = {
    after = [ "vault-agent.service" "network-online.target" ];
    wants = [ "vault-agent.service" "network-online.target" ];
    unitConfig.ConditionPathExists = "/run/secrets/gitlab-runner-management-stack.env";
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "gitlab-runner";
      Group = "gitlab-runner";
    };
  };

  # --- yuba Remote Runner (isolated SSH + DynamicUser systemd units) ---------
  # Zero standing credentials: clients ship short-lived plan credentials over
  # SSH ForceCommand (`yuba runner ssh`), review the redacted plan, and only
  # send apply credentials after approval. Each run executes in an isolated
  # `yuba-run@<id>.service` unit with PrivateTmp noswap tmpfs and SO_PEERCRED
  # verification on its Unix control socket.
  services.yuba-runner = {
    enable = true;
    package = yubaPkg;
    opentofuPackage = opentofuUnstable;
    authorizedPrincipals = [ "admin" ];
    memoryMax = "3G";
    extraPackages = with pkgs; [
      ansible
      awscli2
      curl
      jq
      openbao
      python3
      sops
      step-cli
      yq-go
    ];
  };

  # --- Local Harmonia Binary Cache (host-closures-only mirror, C8) -----------
  services.harmonia = {
    enable = true;
    signKeyPaths = [ "/run/secrets/harmonia-signing-key" ];
    settings = {
      # Serve on both Bell Gigahub (192.168.2.241) and VLAN 2 (10.0.2.15).
      bind = "0.0.0.0:${toString ports.harmonia}";
      priority = 30;
      workers = 2;
      max_connection_rate = 128;
    };
  };

  systemd.services.harmonia = {
    after = [ "vault-agent.service" "nix-daemon.socket" ];
    wants = [ "vault-agent.service" ];
    unitConfig.ConditionPathExists = "/run/secrets/harmonia-signing-key";
  };

  # Hourly sync timer: pulls ONLY the ~10-15 built NixOS host closures.
  systemd.services.harmonia-host-closure-mirror = {
    description = "Mirror built NixOS host closures from Attic onto local Harmonia cache";
    after = [ "network-online.target" "nix-daemon.socket" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${harmoniaMirrorScript}/bin/harmonia-host-closure-mirror";
      Nice = 15;
      CPUQuota = "50%";
      MemoryMax = "1G";
    };
  };

  systemd.timers.harmonia-host-closure-mirror = {
    description = "Hourly sync of NixOS host closures to local Harmonia mirror";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5m";
      OnCalendar = "hourly";
      RandomizedDelaySec = "5m";
      Persistent = true;
    };
  };

  # --- Nix settings & bounded GC (keep store scoped to mirrored closures) ----
  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" ];
      auto-optimise-store = true;
      substituters = [
        "https://attic.home.shdr.ch/aether"
        "https://nix-cache.home.shdr.ch"
        "https://cache.nixos.org"
      ];
    };
    gc = {
      automatic = true;
      dates = "daily";
      # Unreferenced paths drop quickly; mirrored host closures stay pinned via
      # /nix/var/nix/gcroots/per-user/root/harmonia-mirror/*.
      options = "--delete-older-than 7d";
    };
  };

  environment.etc."management-stack/mirrored-hosts.txt".text =
    lib.concatStringsSep "\n" mirroredHosts + "\n";

  environment.etc."management-stack/README".text = ''
    management-stack — Bell-network apply runner & Harmonia host-closure mirror.
    Gigahub IP: ${vm.ip.gigahub} (default route via ${vm.gateway.gigahub})
    VLAN 2 IP:  ${vm.ip.vyos} (L2-adjacent to OpenBao ${facts.vm.openbao.ip} & ClickHouse ${facts.vm.monitoring_stack.ip})
    Harmonia:   http://${vm.ip.gigahub}:${toString ports.harmonia} / http://${vm.ip.vyos}:${toString ports.harmonia}
    Runner:     tags=[management-stack], protected=true (main only), zero standing creds.
  '';

  # Staging directory for detached systemd apply units (router/PVE upgrades
  # that outlive GitLab connectivity while VyOS reboots).
  systemd.tmpfiles.rules = [
    "d /var/lib/management-stack 0750 root wheel -"
    "d /var/lib/management-stack/apply-runs 0750 root wheel -"
    "d /var/cache/yuba/providers 0755 root root -"
    "d /nix/var/nix/gcroots/per-user/root/harmonia-mirror 0755 root root -"
  ];

  environment.systemPackages = with pkgs; [
    aws-signing-helper
    awscli2
    curl
    gawk
    git
    go-task
    harmoniaMirrorScript
    jq
    openbao
    opentofuUnstable
    python3
    sops
    step-cli
    yq-go
    yubaPkg
  ];

  # Firewall: SSH (base.nix) + Harmonia binary cache port 5000 on internal nets.
  networking.firewall.allowedTCPPorts = [ ports.harmonia ];
}
