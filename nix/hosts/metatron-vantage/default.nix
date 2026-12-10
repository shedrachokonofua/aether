# Metatron Vantage — lightweight internal LAN active security & PQC vantage
# (10.0.2.13 on `neo`, unprivileged Proxmox LXC 1036).
#
# Flat host layout (`nix/hosts/metatron-vantage/`); placement lives in
# `config/vm.yml` (`estate_scanner` slot -> cut over in place once parity &
# fixture canary pass — see `docs/metatron-estate-scanner-cutover.md`).
#
# Replaces the legacy Babashka/Kestra `estate-scanner` (`aether-scan.bb` +
# sequential `/24` Kestra DAG that took 4h18m/day) with the static Rust
# `metatron-vantage` binary:
#   - Parallel `/24` VLAN sweeps with per-VLAN rate ceilings (4h18m -> <90m)
#   - Active PQ TLS KEX / SSH KEX / OIDC JWKS probes -> `metatron.crypto_posture`
#   - Pinned Nuclei L7 validation + controlled localhost HTTP canary fixture
#   - Lockout-safe `legba` default/banned credential auditing (<15 MiB RAM)
#   - Unprivileged LXC with CAP_NET_RAW only (never privileged)
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  vm = facts.vm.estate_scanner;
  stateDir = "/var/lib/metatron-vantage";
  runsDir = "${stateDir}/runs";
  artifactsDir = "${stateDir}/artifacts";
  templatesDir = "${stateDir}/nuclei-templates";
  nucleiHomeDir = "${stateDir}/nuclei-home";

  nucleiTemplatesRevision = "v10.4.5";
  nucleiTemplates = pkgs.fetchFromGitHub {
    owner = "projectdiscovery";
    repo = "nuclei-templates";
    rev = nucleiTemplatesRevision;
    hash = "sha256-6czf84bHyvHIT9rA2HUYqQe7lgODl4uRMP/8QepV3AU=";
  };

  naabuWrapped = pkgs.symlinkJoin {
    name = "naabu-metatron";
    paths = [ pkgs.naabu ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/naabu \
        --add-flags "-no-stdin" \
        --add-flags "-duc"
    '';
  };

  httpxWrapped = pkgs.symlinkJoin {
    name = "httpx-metatron";
    paths = [ pkgs.httpx ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/httpx \
        --add-flags "-no-stdin" \
        --add-flags "-duc"
    '';
  };

  # Nuclei 3.11+ blocks on open stdin without -no-stdin, defaults -auth=true
  # (PDCP prompt), and embeds Google IPv6 DNS unless pinned to lab resolvers.
  nucleiWrapped = pkgs.symlinkJoin {
    name = "nuclei-metatron";
    paths = [ pkgs.nuclei ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/nuclei \
        --set HOME ${nucleiHomeDir} \
        --add-flags "-no-stdin" \
        --add-flags "-duc" \
        --add-flags "-disable-update-check" \
        --add-flags "-auth=false" \
        --add-flags "-r" \
        --add-flags "/etc/metatron-vantage/resolvers.txt"
    '';
  };

  canaryHttpServer = pkgs.writeShellApplication {
    name = "metatron-vantage-fixture-http";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec ${pkgs.python3}/bin/python3 ${./fixture-http.py}
    '';
  };

  vantageConfig = pkgs.writeText "metatron-vantage.toml" ''
    # Rendered by NixOS (nix/hosts/metatron-vantage/default.nix).
    [vantage]
    name = "lan-home"
    mode = "internal"
    source_ip = "${vm.ip}"
    listen = "0.0.0.0:8090"
    mac_key_file = "/etc/metatron-vantage/scan-mac-key"
    sweep_interval_secs = 3600
    state_dir = "${stateDir}"
    runs_dir = "${runsDir}"
    artifacts_dir = "${artifactsDir}"
    control_plane_url = "https://metatron.home.shdr.ch"

    [clickhouse]
    url = "http://${facts.vm.monitoring_stack.ip}:${toString facts.vm.monitoring_stack.ports.clickhouse}"
    user = "estate_scan"
    password_file = "/etc/metatron-vantage/clickhouse-password"
    estate_scan_db = "estate_scan"
    metatron_db = "metatron"

    [tools]
    naabu = "${naabuWrapped}/bin/naabu"
    nmap = "${pkgs.nmap}/bin/nmap"
    httpx = "${httpxWrapped}/bin/httpx"
    nuclei = "${nucleiWrapped}/bin/nuclei"
    ssh_audit = "${pkgs.ssh-audit}/bin/ssh-audit"
    legba = "${pkgs.legba}/bin/legba"
    openssl = "${pkgs.openssl}/bin/openssl"

    [sweeps]
    # Parallelize client & server /24 sweeps to cut daily runtime 4h18m -> <90m.
    max_parallel_cidrs = 5
    default_ports = "top-100"
    server_full_tcp_rate = 100
    server_full_tcp_concurrency = 25

    [sweeps.cidrs]
    cidr-infra = { cidr = "10.0.2.0/24", max_rate_pps = 100, concurrency = 25 }
    cidr-services = { cidr = "10.0.3.0/24", max_rate_pps = 100, concurrency = 25 }
    cidr-personal = { cidr = "10.0.4.0/24", max_rate_pps = 25, concurrency = 10 }
    cidr-media = { cidr = "10.0.5.0/24", max_rate_pps = 15, concurrency = 10 }
    cidr-guest = { cidr = "10.0.7.0/24", max_rate_pps = 15, concurrency = 10 }
    iot = { cidr = "10.0.6.0/24", max_rate_pps = 5, concurrency = 5 }
    gigahub = { cidr = "192.168.2.0/24", max_rate_pps = 5, concurrency = 5 }

    [pqc_probes]
    # Feeds CycloneDX 1.7 CBOM active_probe layer in metatron.crypto_posture.
    enabled = true
    tls_kex_groups = ["X25519MLKEM768", "MLKEM1024", "x25519", "secp256r1"]
    ssh_kex_expected = ["mlkem768x25519-sha256", "sntrup761x25519-sha512@openssh.com"]
    jwks_endpoints = [
      "https://auth.shdr.ch/realms/aether/protocol/openid-connect/certs",
      "https://auth.shdr.ch/realms/seven30/protocol/openid-connect/certs",
      "https://oidc.k8s.home.shdr.ch/openid/v1/jwks",
    ]

    [nuclei]
    templates_dir = "${templatesDir}/current"
    templates_revision = "${nucleiTemplatesRevision}"
    resolvers_file = "/etc/metatron-vantage/resolvers.txt"
    fixture_canary_url = "http://127.0.0.1:18080/"
    fixture_templates_dir = "/etc/metatron-vantage/nuclei-fixtures"
    exclude_tags = ["dos", "fuzz", "intrusive"]
    exclude_templates = ["http/cves/2019/CVE-2019-11248.yaml"]
    validate_timeout_seconds = 14400

    [legba]
    # Lockout-safe default/banned credential verification only.
    enabled = true
    lockout_safe = true
    max_attempts_per_target = 1
    concurrency = 4
    plugins = ["ssh", "http", "postgres", "redis", "mqtt"]
    banned_credentials_file = "/etc/metatron-vantage/banned-creds.txt"
  '';
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../modules/base.nix
  ];

  # Target NixOS 26.11 release (switched from nixpkgs to nixos input in
  # flake.nix once nixos-drafts-2611 merges).
  system.stateVersion = "25.11";

  networking.hostName = lib.mkOverride 10 "metatron-vantage";

  # Allow Metatron Core (Talos pods 10.244.0.0/16 & nodes 10.0.3.0/24 + VLAN 2 infra)
  # to invoke authenticated /v1/probe & /healthz on port 8090.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s 10.0.2.0/24 --dport 8090 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 10.0.3.0/24 --dport 8090 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 10.244.0.0/16 --dport 8090 -j nixos-fw-accept
  '';
  networking.firewall.extraStopCommands = ''
    iptables -D nixos-fw -p tcp -s 10.0.2.0/24 --dport 8090 -j nixos-fw-accept || true
    iptables -D nixos-fw -p tcp -s 10.0.3.0/24 --dport 8090 -j nixos-fw-accept || true
    iptables -D nixos-fw -p tcp -s 10.244.0.0/16 --dport 8090 -j nixos-fw-accept || true
  '';

  # Pin lab DNS strictly so public DoH/1.1.1.1 never returns Cloudflare tunnel
  # IPs for *.home.shdr.ch.
  networking.nameservers = [
    vm.gateway
    facts.vm.adguard.ip
    facts.vm.adguard_secondary.ip
  ];
  services.resolved.fallbackDns = [
    vm.gateway
    facts.vm.adguard.ip
    facts.vm.adguard_secondary.ip
  ];

  environment.systemPackages = [
    naabuWrapped
    httpxWrapped
    nucleiWrapped
    canaryHttpServer
    pkgs.nmap
    pkgs.ssh-audit
    pkgs.legba
    pkgs.openssl
    pkgs.curl
    pkgs.jq
    pkgs.yq-go
  ];

  users.groups.metatron-vantage = { };
  users.users.metatron-vantage = {
    isSystemUser = true;
    group = "metatron-vantage";
    home = stateDir;
    createHome = true;
    description = "Metatron internal LAN active vantage daemon";
  };
  users.users.aether.extraGroups = [ "metatron-vantage" ];

  # Controlled localhost HTTP canary (proves Nuclei pipeline executes and writes
  # fixture_canary == 1 on every run, matching estate-scanner parity gate).
  systemd.services.metatron-vantage-fixture-http = {
    description = "Controlled Nuclei-positive HTTP canary for metatron-vantage";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "simple";
      User = "metatron-vantage";
      Group = "metatron-vantage";
      ExecStart = "${canaryHttpServer}/bin/metatron-vantage-fixture-http";
      Restart = "on-failure";
      RestartSec = 2;
      Environment = [
        "METATRON_FIXTURE_BIND=127.0.0.1"
        "METATRON_FIXTURE_PORT=18080"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  # Static Rust metatron-vantage daemon (pinned release from so/metatron
  # deployed to /usr/local/bin/metatron-vantage).
  systemd.services.metatron-vantage = {
    description = "Metatron LAN Active Vantage (parallel /24 sweeps, PQ probes, Nuclei, legba)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "metatron-vantage-fixture-http.service" ];
    wants = [ "network-online.target" "metatron-vantage-fixture-http.service" ];
    unitConfig.ConditionPathExists = "/usr/local/bin/metatron-vantage";
    serviceConfig = {
      Type = "simple";
      User = "metatron-vantage";
      Group = "metatron-vantage";
      Slice = "metatron-vantage.slice";
      ExecStart = "/usr/local/bin/metatron-vantage serve --config /etc/metatron-vantage/vantage.toml";
      Restart = "on-failure";
      RestartSec = "10s";
      # Unprivileged LXC raw-socket capability for naabu/nmap SYN sweeps only.
      AmbientCapabilities = [ "CAP_NET_RAW" ];
      CapabilityBoundingSet = [ "CAP_NET_RAW" ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ stateDir ];
      ReadOnlyPaths = [ "/etc/metatron-vantage" ];
    };
  };

  systemd.slices.metatron-vantage = {
    sliceConfig = {
      CPUWeight = 25;
      IOWeight = 25;
      MemoryMax = "3500M";
    };
  };

  environment.etc = {
    "metatron-vantage/vantage.toml".source = vantageConfig;
    "metatron-vantage/resolvers.txt".text = ''
      ${vm.gateway}
      ${facts.vm.adguard.ip}
      ${facts.vm.adguard_secondary.ip}
    '';
    "metatron-vantage/nuclei-config.yaml".text = ''
      auth: false
      dashboard: false
      disable-update-check: true
      no-interactsh: true
      silent: false
    '';
    "metatron-vantage/nuclei-templates-revision".text = "${nucleiTemplatesRevision}\n";
    "metatron-vantage/nuclei-fixtures/metatron-vantage-canary.yaml".source =
      ./nuclei-fixtures/metatron-vantage-canary.yaml;
    "metatron-vantage/banned-creds.txt".text = ''
      # Lockout-safe default/banned credential pairs checked by legba (1 attempt/host).
      admin:admin
      admin:password
      root:root
      ubnt:ubnt
    '';
    "metatron-vantage/README".text = ''
      Metatron internal LAN vantage (10.0.2.13 on neo, LXC 1036).
      Config: /etc/metatron-vantage/vantage.toml
      Binary: /usr/local/bin/metatron-vantage (pinned release from so/metatron)
      ClickHouse password: /etc/metatron-vantage/clickhouse-password (Ansible/SOPS)
      Cutover runbook: docs/metatron-estate-scanner-cutover.md
    '';
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0770 metatron-vantage metatron-vantage -"
    "d ${runsDir} 0770 metatron-vantage metatron-vantage -"
    "d ${artifactsDir} 0770 metatron-vantage metatron-vantage -"
    "d ${templatesDir} 0750 root metatron-vantage -"
    "d ${nucleiHomeDir} 0750 metatron-vantage metatron-vantage -"
    "d ${nucleiHomeDir}/.config 0750 metatron-vantage metatron-vantage -"
    "d ${nucleiHomeDir}/.config/nuclei 0750 metatron-vantage metatron-vantage -"
  ];

  system.activationScripts.metatron-vantage-templates = {
    deps = [ "etc" ];
    text = ''
      mkdir -p ${templatesDir}
      ln -sfn ${nucleiTemplates} ${templatesDir}/${nucleiTemplatesRevision}
      ln -sfn ${templatesDir}/${nucleiTemplatesRevision} ${templatesDir}/current
      printf '%s\n' '${nucleiTemplatesRevision}' > ${templatesDir}/REVISION
      chown -R root:metatron-vantage ${templatesDir} || true
      install -d -m 0750 -o metatron-vantage -g metatron-vantage ${nucleiHomeDir}/.config/nuclei
      printf '%s\n' '{"nuclei-templates-directory":"${templatesDir}/current"}' \
        > ${nucleiHomeDir}/.config/nuclei/.templates-config.json
      ln -sfn /etc/metatron-vantage/nuclei-config.yaml \
        ${nucleiHomeDir}/.config/nuclei/config.yaml
      chown -R metatron-vantage:metatron-vantage ${nucleiHomeDir}
    '';
  };
}
