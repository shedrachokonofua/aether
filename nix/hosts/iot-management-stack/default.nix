# IoT management stack (NixOS): Home Assistant, Z-Wave JS UI, Matter server
# and an OpenThread border router.
#
# DRAFT, not created yet. Built to replace the Fedora guest of the same name
# (VM 1009, rootful podman quadlets in two host-network pods) and to run
# beside it on a spare address until the switch.
#
# All four stay containers, pinned as tag@index digest. Brought current on
# 2026-12-05 from the Fedora guest's versions (Home Assistant 2026.4.4, Z-Wave
# JS UI 11.16.1, python-matter-server 8.1.0): Home Assistant 2026.11.3, Z-Wave
# JS UI 11.27.1, python-matter-server 8.1.2. Home Assistant 2026.11 needs
# zwave-js-server schema 51 (Z-Wave JS UI >= 11.24.2): Z-Wave JS UI must be
# running 11.27.1 before Home Assistant moves. Neither state directory
# survives a downgrade (HA's device registry storage went to major 3).
#
# Radios (config/vm.yml `usb`, see tofu/home/iot_management_stack.tf):
# - Z-Wave stick (CP2102N, serial 3275...d703) -> /dev/zwave -> zwavejs-ui
# - SLZB-07 Thread RCP (serial 2e0e...153e)    -> /dev/threadrcp -> otbr
# - Intel AX200 Bluetooth (8087:0029)          -> hci0 -> bluez -> D-Bus
# zwavejs-ui and otbr are started by udev when their stick appears and stop
# when it goes, so the guest boots clean with no radio attached and the
# Z-Wave stick can be hot-plugged at the switch.
#
# State (moved from the Fedora guest with every container stopped):
#   /home/aether/homeassistant/config -> /var/lib/homeassistant   (107M)
#   /home/aether/zwavejs              -> /var/lib/zwavejs          (13M)
#   /home/aether/matter-server        -> /var/lib/matter-server   (1.2M)
#   /var/lib/otbr                     -> /var/lib/otbr              (8K)
#
# Secrets Flow:
# - SOPS -> Terraform -> OpenBao kv/aether/iot-management-stack
#   -> vault-agent -> /run/secrets/
{ config, lib, pkgs, facts, ... }:

let
  svc = facts.vm.iot_management_stack;
  ports = svc.ports;
  # Backquotes, not double quotes: the Z-Wave settings pass through toJSON,
  # which would escape them inside the template action.
  secret = field: "{{ with secret `kv/data/aether/iot-management-stack` }}{{ .Data.data.${field} }}{{ end }}";

  zwaveSerial = "32753a4f5dbcea11987e94e368aed703";
  threadSerial = "2e0e5e02db18f0119fc76a7db887153e";

  # The stack's own port for the Z-Wave JS websocket server; Home Assistant's
  # zwave_js entry points at ws://<address>:3000.
  zwaveServerPort = 3000;

  # Written by vault-agent, copied into the store directory before each start
  # (the playbook rewrote the same file on every run). Changes made in the
  # Z-Wave JS UI settings page last until the next restart.
  zwaveSettings = {
    gateway = {
      type = "ws";
      plugins = [ ];
      authEnabled = false;
      payloadType = 0;
      nodeNames = true;
      hassDiscovery = true;
      discoveryPrefix = "homeassistant";
      logEnabled = true;
      logLevel = "info";
      logToFile = false;
      values = [ ];
      jobs = [ ];
      disableChangelog = false;
      notifyNewVersions = false;
      port = zwaveServerPort;
      host = "0.0.0.0";
      versions = { app = "11.2.1"; driver = "15.12.0"; server = "3.2.1"; };
    };
    zwave = {
      enabled = true;
      port = "/dev/zwave";
      allowBootloaderOnly = false;
      commandsTimeout = 30;
      logLevel = "debug";
      rf = {
        maxLongRangePowerlevel = "auto";
        autoPowerlevels = true;
        txPower.powerlevel = "auto";
        region = 1;
      };
      securityKeys = {
        S2_Unauthenticated = secret "zwave_s2_unauthenticated_key";
        S2_Authenticated = secret "zwave_s2_authenticated_key";
        S2_AccessControl = secret "zwave_s2_access_control_key";
        S0_Legacy = secret "zwave_s0_legacy_key";
      };
      securityKeysLongRange = {
        S2_Authenticated = secret "zwave_s2_authenticated_long_range_key";
      };
      deviceConfigPriorityDir = "/usr/src/app/store/config";
      logEnabled = true;
      logToFile = false;
      maxFiles = 7;
      serverEnabled = true;
      serverServiceDiscoveryDisabled = false;
      enableSoftReset = true;
      disableOptimisticValueUpdate = false;
      enableStatistics = false;
      serverPort = zwaveServerPort;
      maxNodeEventsQueueSize = 100;
      higherReportsTimeout = false;
      disableControllerRecovery = false;
      disableWatchdog = false;
    };
    ui = {
      colorScheme = "system";
      navTabs = false;
      compactMode = false;
      streamerMode = false;
    };
  };

  # vault-agent renders after it starts, so a stick that is already plugged in
  # at boot can start the unit before its secrets exist. Wait for them, then
  # write the settings file; a miss fails the start and systemd retries.
  zwavePreStart = pkgs.writeShellScript "zwavejs-pre-start" ''
    for _ in $(${pkgs.coreutils}/bin/seq 30); do
      [ -s /run/secrets/zwavejs.env ] && [ -s /run/secrets/zwavejs-settings.json ] && break
      ${pkgs.coreutils}/bin/sleep 2
    done
    exec ${pkgs.coreutils}/bin/install -m 0600 /run/secrets/zwavejs-settings.json /var/lib/zwavejs/settings.json
  '';

  containerService = {
    Restart = "always";
    RestartSec = "10";
  };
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
  networking.hostName = "iot-management-stack";
  aether.metatron-podman-trivy.enable = true;
  systemd.services.cloud-init-hostname.enable = false;
  # Without this, cloud-init itself puts the seed's name back at every boot
  # (seen after the 26.11 reboot: telemetry reported the host as "...-nix").
  services.cloud-init.settings.preserve_hostname = true;

  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };
  aether.osquery-agent.enable = true;

  time.timeZone = "America/Toronto";

  aether.openbao-agent = {
    enable = true;
    templates."zwavejs.env" = {
      contents = ''
        SESSION_SECRET=${secret "zwave_session_secret"}
      '';
      perms = "0400";
    };
    # No restart hook on these two: restarting a unit bound to an absent stick
    # fails, and the keys belong to the Z-Wave network and do not rotate.
    templates."zwavejs-settings.json" = {
      contents = builtins.toJSON zwaveSettings;
      perms = "0400";
    };
    templates."ha-telemetry-token" = {
      contents = secret "ha_telemetry_token";
      noNewline = true;
      perms = "0440";
      group = "otel-secrets";
      restartServices = [ "opentelemetry-collector.service" ];
    };
  };

  # --- Radios ---------------------------------------------------------------
  # Both sticks are CP210x bridges with the same USB id (10c4:ea60); only the
  # serial tells them apart. TAG systemd gives each symlink a device unit the
  # container binds to.
  services.udev.extraRules = ''
    SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", ATTRS{serial}=="${zwaveSerial}", SYMLINK+="zwave", TAG+="systemd", ENV{SYSTEMD_WANTS}+="zwavejs-ui.service"
    SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", ATTRS{serial}=="${threadSerial}", SYMLINK+="threadrcp", TAG+="systemd", ENV{SYSTEMD_WANTS}+="otbr.service"
  '';

  # BlueZ on the system bus; Home Assistant and the Matter server reach it
  # through /run/dbus (as root, which D-Bus EXTERNAL auth needs). Idle until an
  # adapter is passed through.
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };

  # --- Network ----------------------------------------------------------------
  # What the Fedora guest set for the border router (60-otbr-*.conf).
  boot.kernelModules = [ "tun" ];
  boot.kernel.sysctl = {
    "net.ipv4.conf.all.forwarding" = true; # ip_forward; NixOS defaults this key to off
    "net.ipv6.conf.all.forwarding" = true;
    "net.ipv6.conf.eth0.accept_ra" = 2;
    "net.ipv6.conf.eth0.accept_ra_rt_info_max_plen" = 64;
  };

  # The Fedora guest had no packet filter at all. Here TCP is limited to the
  # service ports. UDP above 1023 stays open: every container is on the host
  # network and discovery (mDNS 5353, SSDP 1900, LIFX 56700, Matter 5540,
  # go2rtc WebRTC) is answered by unicast replies to broadcast or multicast
  # queries, which connection tracking does not match to the query.
  networking.firewall = {
    allowedTCPPorts = [
      ports.home_assistant
      ports.zwavejs
      ports.matter_server
      zwaveServerPort
      18555 # go2rtc WebRTC (Home Assistant)
    ];
    # Parity with the Fedora guest, which filtered nothing: Home Assistant
    # integrations open their own listeners (callbacks, bridges, streams) and
    # the set is not known in advance. Ports below 1024 stay closed apart from
    # SSH; the zone firewall on the router decides what other VLANs may reach.
    allowedTCPPortRanges = [ { from = 1024; to = 65535; } ];
    allowedUDPPortRanges = [ { from = 1024; to = 65535; } ];
    trustedInterfaces = [ "wpan0" ];
    checkReversePath = "loose";
  };

  # --- State ------------------------------------------------------------------
  systemd.tmpfiles.rules = [
    "d /var/lib/homeassistant 0755 root root -"
    "d /var/lib/zwavejs 0755 root root -"
    "d /var/lib/matter-server 0755 root root -"
    "d /var/lib/otbr 0755 root root -"
  ];

  virtualisation.podman.enable = true;

  # --- Home Assistant ---------------------------------------------------------
  virtualisation.quadlet.containers.homeassistant = {
    autoStart = true;
    containerConfig = {
      image = "ghcr.io/home-assistant/home-assistant:2026.11.3@sha256:24e541ddae5818bf8eb27898b9ba00d0c344a655aa5097e9e9bd4b19356be847";
      volumes = [
        "/var/lib/homeassistant:/config"
        # Declarative, as under the playbook; everything else in /config is state.
        "${./configuration.yaml}:/config/configuration.yaml:ro"
        "/run/dbus:/run/dbus:ro"
      ];
      environments.TZ = "America/Toronto";
      podmanArgs = [
        "--network=host"
        # Bluetooth adapter management (rfkill, scanning, recovery).
        "--cap-add=NET_ADMIN"
        "--cap-add=NET_RAW"
      ];
    };
    serviceConfig = containerService;
    unitConfig = {
      Description = "Home Assistant";
      After = [ "dbus.service" "bluetooth.service" ];
    };
  };

  # --- Z-Wave JS UI -----------------------------------------------------------
  virtualisation.quadlet.containers.zwavejs-ui = {
    autoStart = false; # started by udev when the stick appears
    containerConfig = {
      # zwave-js 15.32.4, zwave-js-server 3.12.0 (schema up to 52)
      image = "docker.io/zwavejs/zwave-js-ui:11.27.1@sha256:c4c3e29af722a16cfd36fae01df83083fffa47e41c17236fa55ea257d6d3f3ec";
      volumes = [
        "/var/lib/zwavejs:/usr/src/app/store"
        "/dev/zwave:/dev/zwave"
      ];
      environmentFiles = [ "/run/secrets/zwavejs.env" ];
      podmanArgs = [
        "--network=host"
        "--privileged"
        "--tty"
      ];
    };
    serviceConfig = containerService // {
      ExecStartPre = [ "${zwavePreStart}" ];
    };
    unitConfig = {
      Description = "Z-Wave JS UI";
      After = [ "vault-agent.service" "dev-zwave.device" ];
      Wants = [ "vault-agent.service" ];
      BindsTo = [ "dev-zwave.device" ];
    };
  };

  # --- Matter server ----------------------------------------------------------
  virtualisation.quadlet.containers.matter-server = {
    autoStart = true;
    containerConfig = {
      # python-matter-server 8.1.2, the last release (the project moved to
      # matter-js/ and is archived; its successor is matterjs-server, a
      # separate migration). Schema 11, which Home Assistant's client accepts.
      image = "ghcr.io/matter-js/python-matter-server:8.1.2@sha256:6827e352011e2d8c2bde771e446fcf72acc49150ef66bad978816bac1762aad3";
      exec = "--storage-path /data --paa-root-cert-dir /data/credentials --port ${toString ports.matter_server}";
      volumes = [
        "/var/lib/matter-server:/data"
        "/run/dbus:/run/dbus:ro"
      ];
      podmanArgs = [
        "--network=host"
        # Bluetooth adapter management during commissioning.
        "--cap-add=NET_ADMIN"
        "--cap-add=NET_RAW"
      ];
    };
    serviceConfig = containerService;
    unitConfig = {
      Description = "Matter server";
      After = [ "dbus.service" "bluetooth.service" ];
    };
  };

  # --- OpenThread border router -----------------------------------------------
  # Not running on the Fedora guest: the SLZB-07 never reached it (see the
  # tofu file). Carried over as the playbook declared it, with the interface
  # name corrected (the quadlet said ens18; the interface is eth0). It only
  # starts once the stick is passed through.
  virtualisation.quadlet.containers.otbr = {
    autoStart = false; # started by udev when the stick appears
    containerConfig = {
      image = "docker.io/openthread/border-router@sha256:636550ac5a5854a01c57dd4f0acafba9a2fc2317ee775acc753f3c6b47b7dcb1";
      volumes = [
        "/var/lib/otbr:/data"
        "/run/current-system/kernel-modules/lib/modules:/lib/modules:ro"
      ];
      environments = {
        OT_RCP_DEVICE = "spinel+hdlc+uart:///dev/zigbee?uart-baudrate=460800";
        OT_INFRA_IF = "eth0";
        OT_THREAD_IF = "wpan0";
        # 5 = notice. 7 (debug, copied from the Fedora guest, where the border
        # router never ran) wrote about 80 lines a minute of spinel frames.
        OT_LOG_LEVEL = "5";
        WEB_GUI = "1";
        REST_API = "1";
        BACKBONE_ROUTER = "0";
        OTBR_DOCKER_SKIP_FIREWALL = "1";
        OTBR_DOCKER_SKIP_NAT64 = "1";
      };
      podmanArgs = [
        "--network=host"
        "--privileged"
        "--device=/dev/threadrcp:/dev/zigbee"
        "--device=/dev/net/tun:/dev/net/tun"
      ];
    };
    serviceConfig = containerService;
    unitConfig = {
      Description = "OpenThread border router";
      After = [ "dev-threadrcp.device" ];
      BindsTo = [ "dev-threadrcp.device" ];
    };
  };

  # --- Telemetry --------------------------------------------------------------
  users.groups.otel-secrets = { };
  # The collector refuses to start until vault-agent has rendered the scrape
  # token. On first boot it lost that race five times and hit the start limit,
  # after which vault-agent's own restart of it was refused too.
  systemd.services.opentelemetry-collector = {
    after = [ "vault-agent.service" ];
    wants = [ "vault-agent.service" ];
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      SupplementaryGroups = [ "otel-secrets" ];
      RestartSec = lib.mkForce "10";
    };
  };

  aether.otel-agent.prometheusScrapeConfigs = [
    {
      job_name = "homeassistant";
      scrape_interval = "30s";
      metrics_path = "/api/prometheus";
      bearer_token_file = "/run/secrets/ha-telemetry-token";
      targets = [ "localhost:${toString ports.home_assistant}" ];
    }
  ];
}
