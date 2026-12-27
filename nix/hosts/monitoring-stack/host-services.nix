# Host services from the Ansible roles otel_journal_forwarder, qss_exporter,
# gigahub_exporter and the argos task file. Same pinned release files (same
# SHA-256 as the roles), same configuration, same unit hardening.
#
# None of them starts while rehearsing: the forwarder would pull the Proxmox
# journals a second time (and cannot get its client certificate under the
# build host name), the two exporters log in to the rack switch and the Bell
# GigaHub, and Argos stays disabled anyway.
{ config, lib, pkgs, facts, ... }:

let
  rehearsal = config.aether.monitoring-stack.rehearsal;
  gigahubObs = config.aether.monitoring-stack.gigahubObservations;
  vm = facts.vm;
  ports = vm.monitoring_stack.ports;
  live = lib.optional (!rehearsal) "multi-user.target";

  release = { name, project, version, sha256 }: pkgs.stdenvNoCC.mkDerivation {
    pname = name;
    inherit version;
    src = pkgs.fetchurl {
      url = "https://gitlab.home.shdr.ch/api/v4/projects/${project}/packages/generic/${name}/${version}/${name}-linux-amd64";
      inherit sha256;
    };
    dontUnpack = true;
    installPhase = "install -Dm0755 $src $out/bin/${name}";
  };

  forwarder = release {
    name = "otel-journal-gatewayd-forwarder";
    project = "shdrch%2Fotel-journal-gatewayd-forwarder";
    version = "v0.2.0";
    sha256 = "3cd626773dbedf0541d7db7f7220a2606f90af468344224f0dfc666fb20574ce";
  };
  qssExporter = release {
    name = "qss-exporter";
    project = "so%2Fqss-exporter";
    version = "v0.1.0";
    sha256 = "e79eb206d89c737a66e6a2138ed57b8aab0d7ba6039025835d349adc1cb68d45";
  };
  gigahubExporter = release {
    name = "gigahub-exporter";
    project = "so%2Fgigahub-exporter";
    version = "v0.2.0";
    sha256 = "cbaa009c35b90e721e7f696f1d633861b58f62e5f9e1a33c9cfcc4eaa23f2114";
  };

  # The role's unit hardening, shared by the three.
  hardening = rw: {
    Type = "notify";
    Restart = "on-failure";
    RestartSec = "5";
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
    RestrictNamespaces = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    ReadWritePaths = [ rw ];
  };

  # --- Journal forwarder ------------------------------------------------------
  tlsDir = "/run/otel-journal-gatewayd-forwarder-tls";
  # Proxmox sources: the inventory `machines` group; cloud sources: the
  # playbook's journal_forwarder_cloud_sources (routed WireGuard, no TLS).
  proxmox = [
    { name = "niobe"; ip = "192.168.2.201"; }
    { name = "trinity"; ip = "192.168.2.202"; }
    { name = "oracle"; ip = "192.168.2.203"; }
    { name = "smith"; ip = "192.168.2.204"; }
    { name = "neo"; ip = "192.168.2.205"; }
  ];
  cloud = [
    { name = "link"; url = "http://10.1.0.10:19531"; }
    { name = "vigilant"; url = "http://10.2.0.10:19531"; }
    { name = "rama"; url = "http://10.3.0.10:19531"; }
  ];
  forwarderConfig = pkgs.writeText "otel-journal-gatewayd-forwarder.toml" ''
    otlp_endpoint = "http://127.0.0.1:${toString ports.otel_http}"
    poll_interval = "5s"
    batch_size = 500
    max_field_bytes = 8192
    cursor_dir = "/var/lib/otel-journal-gatewayd-forwarder"

    [tls]
    ca_cert = "/etc/ssl/certs/step-ca-root.crt"
    client_cert = "${tlsDir}/client.crt"
    client_key = "${tlsDir}/client.key"
    ${lib.concatMapStrings (s: ''

    [[sources]]
    name = "${s.name}"
    url = "https://${s.ip}:19531"
    labels = { instance_type = "proxmox_host" }
    '') proxmox}${lib.concatMapStrings (s: ''

    [[sources]]
    name = "${s.name}"
    url = "${s.url}"
    tls = {}
    labels = { instance_type = "vps" }
    '') cloud}
  '';

  # A second vault-agent: the journal-forwarder cert-auth role only accepts
  # CN monitoring-stack.home.shdr.ch and grants nothing but
  # pki-journal-client/issue/forwarder; the shared agent uses aether-machine.
  journalAgentConfig = pkgs.writeText "vault-agent-journal.hcl" ''
    pid_file = "/run/vault-agent-journal/vault-agent.pid"

    vault {
      address = "${facts.infra.openbao_internal_url}"
      ca_cert = "/etc/ssl/certs/step-ca-root.crt"
      client_cert = "/etc/ssl/certs/machine.crt"
      client_key = "/etc/ssl/private/machine.key"
    }

    auto_auth {
      method "cert" {
        mount_path = "auth/cert"
        config = {
          name = "journal-forwarder"
          client_cert = "/etc/ssl/certs/machine.crt"
          client_key = "/etc/ssl/private/machine.key"
        }
      }
      sink "file" {
        config = {
          path = "/run/vault-agent-journal/token"
          mode = 0600
        }
      }
    }

    template {
      destination = "${tlsDir}/.forwarder-cert.sentinel"
      perms = "0640"
      contents = <<EOT
    {{ with secret "pki-journal-client/issue/forwarder" "common_name=otel-journal-gatewayd-forwarder" "ttl=72h" "private_key_format=pkcs8" }}
    {{ .Data.certificate }}
    {{ printf "%s\n" .Data.certificate | writeToFile "${tlsDir}/client.crt" "root" "ojgf" "0640" }}{{ printf "%s\n" .Data.private_key | writeToFile "${tlsDir}/client.key" "root" "ojgf" "0640" }}{{ end }}
    EOT
      exec {
        command = ["${pkgs.systemd}/bin/systemctl", "try-restart", "otel-journal-gatewayd-forwarder.service"]
      }
    }
  '';

  # --- QSS and GigaHub exporters ----------------------------------------------
  qssConfig = pkgs.writeText "qss-exporter.toml" ''
    [server]
    listen = "127.0.0.1:9344"
    shutdown_timeout = "15s"

    [switch]
    instance = "rack-switch"
    url = "https://192.168.2.221"
    username_file = "/run/secrets/qss-username"
    password_file = "/run/secrets/qss-password"
    tls_insecure = true
    request_timeout = "10s"
    max_in_flight = 1
    min_request_spacing = "200ms"
    state_directory = "/var/lib/qss-exporter"

    [observations]
    enabled = true
    directory = "/var/lib/qss-exporter/observations"

    ${lib.concatMapStrings (c: ''
    [collectors.${c}]
    enabled = true
    '') [ "device_info" "sensor" "port_stats" "port_status" "ddm" "cable" "fec" "lacp" "lldp" "mac_fdb" ]}
    # The switch's own event log, the only record of why it restarted. Shipped
    # by extraLogPipelines.qss_syslog (default.nix) into otel.otel_logs.
    [collectors.syslog]
    enabled = true
    directory = "/var/lib/qss-exporter/syslog"
  '';

  gigahubConfig = pkgs.writeText "gigahub-exporter.toml" ''
    [server]
    listen = "127.0.0.1:9343"
    state_directory = "/var/lib/gigahub-exporter"

    [device]
    address = "192.168.2.1"
    ${lib.optionalString gigahubObs ''instance = "gigahub"''}
    # http since 2026-12-06: the GigaHub rejects the admin login over HTTPS
    # (likely a Bell firmware change around 2026-10-03, when this exporter's
    # logins started failing) while the same credentials work over HTTP. The
    # login crosses the GigaHub LAN unencrypted; that LAN is MGMT, watched by
    # the new-device alert.
    scheme = "http"

    [auth]
    method = "sha512"
    username_file = "/run/secrets/gigahub-username"
    password_file = "/run/secrets/gigahub-password"

    ${lib.optionalString gigahubObs ''
    [observations]
    enabled = true
    directory = "/var/lib/gigahub-exporter/observations"
    ''}

    ${lib.concatMapStrings (c: ''
    [collectors.${c}]
    enabled = true

    '') [ "device_info" "optical" "gpon" ]}[collectors.ethernet]
    enabled = true
    handoff_interface = "eth4"

    [collectors.hosts]
    enabled = true

    [collectors.selfview]
    enabled = true
  '';

  # --- Argos ------------------------------------------------------------------
  # Staged and disabled, as under the playbook (argos_service_enabled: false).
  # The pinned GitLab job artifact answers 404 without a GitLab session
  # (checked 2026-12-04), so the build cannot fetch it; the switch copies the
  # installed binary from VM 1003 to argosBinary and the unit checks its
  # SHA-256 before every start. It is a glibc binary, run through the loader.
  argosVersion = "857c94e60d71ae90d70f05a21b570fcdf0bc89e9";
  argosSha256 = "dfd105d156e4c1cfe68dd07bcfafe7bed7be857a2a27a75da13a6a13c09819df";
  argosBinary = "/var/lib/argos-release/argos";
  argosBaseline = pkgs.runCommand "argos-baseline.json" { nativeBuildInputs = [ pkgs.babashka ]; } ''
    bb ${../../../ansible/playbooks/monitoring_stack/argos/render-baseline.bb} \
      ${../../../ansible/playbooks/monitoring_stack/argos/baseline.edn} $out
  '';
  argosEnv = pkgs.writeText "argos.env" ''
    ARGOS_CLICKHOUSE_URL=http://127.0.0.1:${toString ports.clickhouse}
    ARGOS_CLICKHOUSE_USER=argos
    ARGOS_BASELINE_PATH=${argosBaseline}
    ARGOS_STATE_DIRECTORY=/var/lib/argos
    ARGOS_SUPERVISOR_TICK_SECONDS=60
    ARGOS_EVALUATION_INTERVAL_SECONDS=3600
    ARGOS_INGEST_SETTLE_SECONDS=300
    ARGOS_FEATURE_LOOKBACK_SECONDS=86400
    ARGOS_ZEEK_RETENTION_SECONDS=1209600
    ARGOS_MAX_CATCHUP_CYCLES=12
    ARGOS_MAX_CHANGED_PAIRS_PER_PAGE=5000
    ARGOS_MAX_CHANGED_PAIRS_PER_CYCLE=250000
    ARGOS_BOOTSTRAP_START=2026-07-01T00:00:00Z
    ARGOS_OTLP_ENDPOINT=http://127.0.0.1:${toString ports.otel_grpc}
    ARGOS_QUERY_TIMEOUT_SECONDS=60
  '';
  argosRun = pkgs.writeShellScript "argos" ''
    echo "${argosSha256}  ${argosBinary}" | ${pkgs.coreutils}/bin/sha256sum -c --quiet - || exit 1
    exec ${pkgs.glibc}/lib/ld-linux-x86-64.so.2 ${argosBinary} "$@"
  '';
  # `argos check` with the deployment's settings (the playbook's read-only
  # validation step). Run as root: reads the password from /run/secrets.
  argosCheck = pkgs.writeShellScriptBin "argos-check" ''
    set -a; . ${argosEnv}; set +a
    export ARGOS_CLICKHOUSE_PASSWORD_FILE=/run/secrets/argos-clickhouse-password
    ${argosRun} check baseline ${argosBaseline} && exec ${argosRun} check
  '';

  secret = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} }}{{ end }}'';
  waitFor = file: pkgs.writeShellScript "wait-for-${baseNameOf file}" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s ${file} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "${file} not present" >&2
    exit 1
  '';
in
{
  users.users = {
    ojgf = { isSystemUser = true; group = "ojgf"; home = "/var/lib/otel-journal-gatewayd-forwarder"; };
    qss-exporter = { isSystemUser = true; group = "qss-exporter"; };
    gigahub-exporter = { isSystemUser = true; group = "gigahub-exporter"; };
  };
  users.groups = { ojgf = { }; qss-exporter = { }; gigahub-exporter = { }; };

  aether.openbao-agent.templates = {
    # The role wrote these without a trailing newline.
    "qss-username" = { contents = secret "monitoring-stack" "qss_username"; noNewline = true; perms = "0400"; user = "qss-exporter"; restartServices = [ "qss-exporter.service" ]; };
    "qss-password" = { contents = secret "monitoring-stack" "qss_password"; noNewline = true; perms = "0400"; user = "qss-exporter"; restartServices = [ "qss-exporter.service" ]; };
    "gigahub-username" = { contents = secret "monitoring-stack" "gigahub_username"; noNewline = true; perms = "0400"; user = "gigahub-exporter"; };
    "gigahub-password" = { contents = secret "monitoring-stack" "gigahub_password"; noNewline = true; perms = "0400"; user = "gigahub-exporter"; };
    # The playbook wrote it with a trailing newline.
    "argos-clickhouse-password" = { contents = secret "argos" "clickhouse_password"; perms = "0400"; };
  };

  systemd.tmpfiles.rules = [
    "d ${tlsDir} 0750 root ojgf -"
    "d /run/vault-agent-journal 0700 root root -"
    "d /var/lib/argos-release 0755 root root -"
  ];

  systemd.services.vault-agent-journal = {
    description = "OpenBao Agent - journal forwarder client certificate";
    wantedBy = live;
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.glibc.getent ];
    serviceConfig = {
      ExecStart = "${pkgs.openbao}/bin/bao agent -config=${journalAgentConfig}";
      Restart = "on-failure";
      RestartSec = "5";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ tlsDir "/run/vault-agent-journal" ];
    };
  };

  systemd.services.otel-journal-gatewayd-forwarder = {
    description = "OTel journal-gatewayd forwarder";
    documentation = [ "https://gitlab.home.shdr.ch/shdrch/otel-journal-gatewayd-forwarder" ];
    wantedBy = live;
    after = [ "network-online.target" "vault-agent-journal.service" "otel-central.service" ];
    wants = [ "network-online.target" "vault-agent-journal.service" ];
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = hardening "/var/lib/otel-journal-gatewayd-forwarder" // {
      User = "ojgf";
      Group = "ojgf";
      ExecStartPre = [ "${waitFor "${tlsDir}/client.key"}" ];
      ExecStart = "${forwarder}/bin/otel-journal-gatewayd-forwarder --config ${forwarderConfig} --metrics 127.0.0.1:9091";
      StateDirectory = "otel-journal-gatewayd-forwarder";
    };
  };

  systemd.services.qss-exporter = {
    description = "QSS exporter (QNAP QSW-M3216R Prometheus exporter)";
    documentation = [ "https://gitlab.home.shdr.ch/so/qss-exporter" ];
    wantedBy = live;
    after = [ "network-online.target" "vault-agent.service" ];
    wants = [ "network-online.target" "vault-agent.service" ];
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = hardening "/var/lib/qss-exporter" // {
      User = "qss-exporter";
      Group = "qss-exporter";
      ExecStartPre = [ "+${waitFor "/run/secrets/qss-password"}" ];
      ExecStart = "${qssExporter}/bin/qss-exporter --config ${qssConfig}";
      WatchdogSec = "90";
      StateDirectory = "qss-exporter";
      StateDirectoryMode = "0700";
    };
  };

  # Started at boot again since 2026-12-06: its logins failed from about
  # 2026-10-03 because the GigaHub stopped accepting the admin login over
  # HTTPS (device.scheme is now http, see gigahub-exporter.toml above); it was
  # stopped by hand on 2026-12-03 after the failures piled up. `gigahub-exporter
  # check` passed every step over HTTP before it was re-enabled.
  systemd.services.gigahub-exporter = {
    description = "Prometheus exporter for the Bell GigaHub (Sagemcom F@st 5690)";
    wantedBy = [ "multi-user.target" ];
    documentation = [ "https://gitlab.home.shdr.ch/so/gigahub-exporter" ];
    after = [ "network-online.target" "vault-agent.service" ];
    wants = [ "network-online.target" "vault-agent.service" ];
    # No WatchdogSec: the exporter never sends WATCHDOG=1 (role template).
    serviceConfig = hardening "/var/lib/gigahub-exporter" // {
      User = "gigahub-exporter";
      Group = "gigahub-exporter";
      ExecStart = "${gigahubExporter}/bin/gigahub-exporter --config ${gigahubConfig}";
      StateDirectory = "gigahub-exporter";
      StateDirectoryMode = "0700";
    };
  };

  # templates/argos.service.j2. Not enabled (no wantedBy), as under the
  # playbook; `argos-check` is the playbook's validation.
  systemd.services.argos = {
    description = "Argos incremental security detector";
    documentation = [ "https://gitlab.home.shdr.ch/so/argos/-/blob/${argosVersion}/docs/OPERATIONS.md" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment.ARGOS_DEPLOYMENT_VERSION = argosVersion;
    serviceConfig = {
      Type = "notify";
      NotifyAccess = "main";
      DynamicUser = true;
      StateDirectory = "argos";
      WorkingDirectory = "/var/lib/argos";
      EnvironmentFile = "${argosEnv}";
      LoadCredential = "clickhouse-password:/run/secrets/argos-clickhouse-password";
      ExecStart = "${pkgs.bash}/bin/bash -c 'export ARGOS_CLICKHOUSE_PASSWORD_FILE=\"$CREDENTIALS_DIRECTORY/clickhouse-password\"; exec ${argosRun}'";
      Restart = "on-failure";
      RestartSec = "30s";
      TimeoutStartSec = "90s";
      TimeoutStopSec = "120s";
      WatchdogSec = "180s";
      UMask = "0077";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectControlGroups = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectKernelLogs = true;
      ProtectClock = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
    };
  };

  environment.systemPackages = [ argosCheck ];
}
