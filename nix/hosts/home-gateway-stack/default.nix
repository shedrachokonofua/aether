# Home gateway stack (NixOS): the LAN and tailnet front door.
#
# DRAFT, not created yet. Built to replace the Fedora guest of the same name
# (VM 1002 on oracle, rootful and rootless podman quadlets) and to run beside
# it on a spare address (config/vm.yml `home_gateway_stack_nix`) until the
# switch, when it takes over 10.0.2.2.
#
# What runs here:
# - Caddy (container, built locally: Turmeric's module needs a newer Go than
#   nixpkgs has) with oauth2-proxy (container) for pdf.shdr.ch/helios.shdr.ch.
#   The Caddyfile is the Ansible template, rendered at build time.
# - Two Tailscale nodes (containers, the Fedora guest's image): the node shared
#   with co-founders (`tailscale`, aether-home-gateway, no netfilter) and the
#   admin subnet router (`tailscale-admin`, aether-admin-gateway, owns ts-*).
# - dnsmasq (native): split DNS for peer tailnets on the shared node's address.
# - GitLab SSH forward (native socat) on the shared node's address.
# - UniFi Network Application + MongoDB + unpoller (containers).
# - Rotating SOCKS5 proxy: HAProxy + ten WireProxy clients (containers).
# - Tailnet flow log (nftables, log only) for aether.tailnet_gateway_flows.
#
# Every container is pinned as tag@digest (the multi-arch index digest),
# brought current on 2026-12-05 from the versions the Fedora guest ran:
# Tailscale 1.104.7, oauth2-proxy 7.15.6, UniFi 10.6.109 (the last
# self-hosted line; 11.0 moves to PostgreSQL and UniFi OS Server) on MongoDB
# 8.0.38 (UniFi 10.6 requires MongoDB < 8.1), unpoller 5.12.0, HAProxy 3.2
# LTS. Caddy is built locally from digest-pinned base images (see
# caddy.Dockerfile); unpoller and HAProxy have modules or packages but stay
# in their images (see the notes at each).
#
# State (moved from the Fedora guest with the owning services stopped; the
# units that need it do not start until it is there):
#   /var/lib/tailscale, /var/lib/tailscale-admin      node identities (28K, 20K)
#   /home/aether/caddy/data   -> /var/lib/caddy/data  ACME account + 69 certs
#   /home/aether/unifi-db/data -> /var/lib/unifi-db   MongoDB (437M)
#   /home/aether/unifi-network-application/data -> /var/lib/unifi (4M + logs)
#   /home/aether/rotating-proxy/wireproxy-configs -> /var/lib/rotating-proxy
#     (not read any more, see Secrets Flow)
#
# Secrets Flow:
# - SOPS / tofu outputs -> Terraform -> OpenBao kv/aether/home-gateway-stack
#   -> vault-agent -> /run/secrets/
# - The WireProxy (ProtonVPN WireGuard) client files come the same way since
#   2026-12-05: /run/secrets/wireproxy-<server>.conf. The hand-placed copies in
#   /var/lib/rotating-proxy are no longer read; they hold the keys that were
#   replaced that day.
{ config, lib, pkgs, facts, ... }:

let
  svc = facts.vm.home_gateway_stack;
  ports = svc.ports;

  # The LAN address Caddy serves on. The build address until the switch; the
  # commit that makes the switch sets it to svc.ip (10.0.2.2).
  lanIp = svc.ip;

  # The shared Tailscale node's address. It comes with the node's state.
  tsIp = svc.tailscale_ip;

  secret = field: ''{{ with secret "kv/data/aether/home-gateway-stack" }}{{ .Data.data.${field} }}{{ end }}'';

  podman = "${config.virtualisation.podman.package}/bin/podman";
  systemctl = "${pkgs.systemd}/bin/systemctl";
  jq = "${pkgs.jq}/bin/jq";

  # A unit that reads a file vault-agent renders must wait for it: on first
  # boot vault-agent renders after the unit is started. A miss fails the start
  # and systemd tries again.
  waitForFile = path: pkgs.writeShellScript "wait-for-${baseNameOf path}" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s ${path} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "${path} was not rendered within 120 s" >&2
    exit 1
  '';

  containerService = {
    Restart = "always";
    RestartSec = "10";
  };
  # No start limit: a unit that loses a race at boot must keep trying.
  noStartLimit = { StartLimitIntervalSec = 0; };

  # --- Caddy ------------------------------------------------------------------
  # Opt-in OpenTelemetry tracing for Caddy application routes.
  # Caddy runs in the host network namespace (--network=host below), so the
  # host's aether.otel-agent OTLP/gRPC receiver on 127.0.0.1:4317 is directly
  # Central collector redaction is live on monitoring-stack and
  # http.handlers.tracing is built into caddyImage; enable home-gateway tracing.
  caddyTracingEnabled = true;

  # Note: Pop-hosted apps (e.g. `metatron`) get Turmeric injected directly by
  # `pop-origin` via first-class Pop project domains + `[analytics]` rather than
  # duplicate Caddy edge injection.
  turmericApps = [
    "orion"
    "cicada"
    "pharos"
    "deskplane"
    "helios"
    "assay"
    "meridian"
    "minos"
    "mnemo"
  ];

  caddyfile = pkgs.runCommand "home-gateway-Caddyfile"
    {
      nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.jinja2 ])) ];
      # The template's inputs. Values only the running guest may know are
      # Caddy environment placeholders, filled from /run/secrets/caddy.env.
      vars = builtins.toJSON {
        vm = facts.vm;
        caddy_lan_ip = lanIp;
        caddy_tracing_enabled = caddyTracingEnabled;
        tf_outputs = {
          home_gateway_tailscale_ip.value = tsIp;
          cloudflare_caddy_home_token.value = "{$CADDY_CLOUDFLARE_TOKEN}";
        };
        secrets.turmeric.edge = lib.genAttrs turmericApps (app:
          let upper = lib.toUpper app; in {
            project = "{$TURMERIC_${upper}_PROJECT}";
            credential = "{$TURMERIC_${upper}_CREDENTIAL}";
          }
        );
      };
      passAsFile = [ "vars" ];
    }
    ''
      python3 ${./render-caddyfile.py} \
        ${../../../ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2} \
        "$varsPath" "$out"
    '';

  turmericEdgeCaddy = pkgs.fetchgit {
    url = "https://gitlab.home.shdr.ch/so/turmeric.git";
    # edge/caddy as built into the Fedora guest's image (identical files).
    rev = "26a88863b0f398db33d001992a772d7b3ed94cd8";
    sparseCheckout = [ "edge/caddy" ];
    hash = "sha256-1nuqIztJraFAMuHR21fpDOqqbX/NLiO24kZMEpSz7/s=";
  };

  caddyContext = pkgs.runCommand "aether-caddy-context" { } ''
    mkdir -p $out
    cp ${./caddy.Dockerfile} $out/Dockerfile
    cp -r ${turmericEdgeCaddy}/edge/caddy $out/turmeric-edge-caddy
  '';
  # A new tag whenever the recipe changes; otherwise the image built once is
  # reused and a boot needs no network.
  caddyImage = "localhost/aether-caddy:${builtins.substring 0 12 (builtins.baseNameOf caddyContext)}";

  # --- Tailscale ----------------------------------------------------------------
  tailscaleImage = "docker.io/tailscale/tailscale:v1.104.7@sha256:72c1e19e0aedca96b8533bbb0b4368564410ff20b17e53b804eb6c1f04a31be4";
  sharedCli = "${podman} exec tailscale tailscale --socket=/tmp/tailscaled.sock";
  # NixOS 26.11's kernel (6.18) has no legacy iptables modules, so both
  # nodes run tailscale's nftables backend (in the host network namespace)
  # and the checks read it with the host's nft. Seen at the 2026-12-05 switch:
  # the admin router could not start with TS_DEBUG_FIREWALL_MODE=iptables.
  nft = "${pkgs.nftables}/bin/nft";
  grep = "${pkgs.gnugrep}/bin/grep";
  # tailscale writes interface matches as wildcards ("tsadmin0*").
  sharedAcceptOk = "${nft} list chain ip filter ts-input 2>/dev/null | ${grep} -qE 'iifname \"tailscale0\\*?\".*accept'";
  sharedAcceptAdd = "${nft} insert rule ip filter ts-input iifname \"tailscale0\" counter accept";

  # The two rules the admin router must have; both disappear whenever the
  # shared node's tailscaled starts (docs/tailscale.md, "Restart order").
  adminChainsOk = pkgs.writeShellScript "tailscale-admin-chains-ok" ''
    ${nft} list chain ip filter ts-input 2>/dev/null | ${grep} -qE 'iifname "tsadmin0\*?".*accept' &&
      ${nft} list chain ip nat ts-postrouting 2>/dev/null | ${grep} -qi masquerade
  '';

  # ExecStartPost of the shared node: the unit is not "started" until its
  # tailscaled is Running, so the admin router (ordered after it) builds its
  # chains after the shared node has removed them, not before.
  sharedReady = pkgs.writeShellScript "tailscale-shared-ready" ''
    set -u
    state=unknown
    for _ in $(${pkgs.coreutils}/bin/seq 30); do
      state=$(${sharedCli} status --json 2>/dev/null | ${jq} -r '.BackendState // "unknown"')
      [ "$state" = Running ] && break
      ${pkgs.coreutils}/bin/sleep 2
    done
    if [ "$state" != Running ]; then
      echo "TSGUARD: shared node is $state after 60 s; the admin router starts anyway"
      exit 0
    fi
    # The shared node must leave netfilter alone and carry its tag. Both live
    # in its saved settings. If not, stop it here: running, it would rewrite
    # the admin router's chains.
    prefs=$(${sharedCli} debug prefs)
    if [ "$(echo "$prefs" | ${jq} -r .NetfilterMode)" != 0 ] ||
       ! echo "$prefs" | ${jq} -e '.AdvertiseTags | index("tag:home-gateway")' >/dev/null; then
      echo "TSGUARD: FATAL: the shared node manages netfilter or lacks tag:home-gateway; stopping it to protect the admin router" >&2
      exit 1
    fi
    ${pkgs.coreutils}/bin/sleep 3
    # A restart of the shared node alone removed the admin router's chains;
    # restart the admin router after it (the job waits for this unit).
    if ${systemctl} is-active --quiet tailscale-admin.service; then
      echo "TSGUARD: shared node restarted; restarting the admin router to rebuild its chains"
      ${systemctl} restart --no-block tailscale-admin.service
    fi
  '';

  # ExecStartPost of the admin router: started means its chains exist and the
  # shared node's interface is accepted. Otherwise the start fails (and
  # systemd restarts it).
  adminReady = pkgs.writeShellScript "tailscale-admin-ready" ''
    set -u
    for _ in $(${pkgs.coreutils}/bin/seq 30); do
      if ${adminChainsOk}; then
        ${sharedAcceptOk} || ${sharedAcceptAdd}
        echo "TSGUARD: admin router chains in place, tailscale0 accepted"
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "TSGUARD: FATAL: admin router has no ts-input accept for tsadmin0 or no MASQUERADE after 60 s" >&2
    exit 1
  '';

  # Every 20 s: whatever removed them, bring the rules back and say so.
  # Exits non-zero (a failed unit, shipped to ClickHouse) whenever it had to
  # repair something.
  netfilterGuard = pkgs.writeShellScript "tailscale-netfilter-guard" ''
    set -u
    ${systemctl} is-active --quiet tailscale-admin.service || exit 0
    if ! ${adminChainsOk}; then
      stamp=/run/tailscale-netfilter-guard.last
      now=$(${pkgs.coreutils}/bin/date +%s)
      last=$(${pkgs.coreutils}/bin/cat "$stamp" 2>/dev/null || echo 0)
      if [ $((now - last)) -lt 120 ]; then
        echo "TSGUARD: ts-* chains missing; admin router restarted $((now - last)) s ago, not again yet" >&2
        exit 1
      fi
      echo "$now" > "$stamp"
      echo "TSGUARD: ts-* chains missing: restarting the admin router" >&2
      ${systemctl} restart tailscale-admin.service
      exit 1
    fi
    if ! ${sharedAcceptOk}; then
      ${sharedAcceptAdd}
      echo "TSGUARD: tailscale0 accept was missing; re-inserted" >&2
      exit 1
    fi
  '';

  tailscaleContainer = { name, stateDir, env, extraVolumes ? [ ], after ? [ ], wants ? [ ], post }: {
    autoStart = true;
    containerConfig = {
      image = tailscaleImage;
      environments = {
        # Saved state only: no auth key is given, so a node without state
        # waits for a manual login instead of joining the tailnet as a new
        # device (docs/tailscale.md). The settings below are what the Fedora
        # guest passes; at a start with saved state containerboot applies only
        # TS_ROUTES, TS_HOSTNAME and TS_ACCEPT_DNS (`tailscale set`).
        TS_AUTH_ONCE = "true";
        TS_USERSPACE = "false";
        TS_ACCEPT_DNS = "false";
        TS_STATE_DIR = stateDir;
        # Both nodes write the same backend, the one the guard reads (nft).
        TS_DEBUG_FIREWALL_MODE = "nftables";
      } // env;
      volumes = [ "${stateDir}:${stateDir}" ] ++ extraVolumes;
      devices = [ "/dev/net/tun:/dev/net/tun" ];
      addCapabilities = [ "NET_ADMIN" "NET_RAW" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService // {
      ExecStartPost = [ "${post}" ];
      TimeoutStartSec = "180";
    };
    unitConfig = noStartLimit // {
      Description = "Tailscale node ${name}";
      After = [ "network-online.target" "tailnet-flow-log.service" ] ++ after;
      Wants = [ "network-online.target" ] ++ wants;
      # Moved from the Fedora guest, never regenerated.
      ConditionPathExists = "${stateDir}/tailscaled.state";
    };
  };

  # --- Rotating proxy -----------------------------------------------------------
  protonvpnServers = [
    { name = "ca_toronto_1"; port = 1081; }
    { name = "ca_toronto_2"; port = 1082; }
    { name = "ca_toronto_3"; port = 1083; }
    { name = "us_seattle_1"; port = 1084; }
    { name = "us_chicago_1"; port = 1085; }
    { name = "us_ny_1"; port = 1086; }
    { name = "us_ny_2"; port = 1087; }
    { name = "ca_vancouver_1"; port = 1088; }
    { name = "ca_montreal_1"; port = 1089; }
    { name = "ca_montreal_2"; port = 1090; }
  ];

  # ansible/playbooks/home_gateway_stack/rotating-proxy/haproxy.cfg.j2
  haproxyCfg = pkgs.writeText "haproxy.cfg" ''
    # HAProxy config for rotating SOCKS5 proxy
    # TCP load balancer across wireproxy backends

    global
        log stdout format raw local0 info
        maxconn 4096

    defaults
        mode tcp
        log global
        option tcplog
        option dontlognull
        retries 3
        option redispatch
        timeout connect 5s
        timeout client 30s
        timeout server 30s

    # Stats and Prometheus metrics endpoint
    frontend stats
        bind *:8404
        mode http
        http-request use-service prometheus-exporter if { path /metrics }
        stats enable
        stats uri /stats
        stats refresh 10s

    # SOCKS5 proxy frontend
    frontend socks5_frontend
        bind *:1080
        default_backend wireproxy_backends

    # Wireproxy backend pool
    backend wireproxy_backends
        balance random
        option tcp-check
    ${lib.concatMapStrings (s: "    server ${s.name} 127.0.0.1:${toString s.port} check inter 10s fall 2 rise 2\n") protonvpnServers}'';

  # The upstream image (ghcr.io/whyvl/wireproxy) is gone from the registry:
  # the Fedora guest only had it cached, and the 2026-12-05 switch could not
  # pull it. The image is now built here from the NixOS package and loaded
  # into podman, so no registry is involved.
  wireproxyImageArchive = pkgs.dockerTools.buildLayeredImage {
    name = "localhost/wireproxy";
    tag = "nix-${pkgs.wireproxy.version}";
    contents = [ pkgs.wireproxy pkgs.cacert ];
    config.Entrypoint = [ "${pkgs.wireproxy}/bin/wireproxy" ];
  };
  wireproxyImage = "localhost/wireproxy:nix-${pkgs.wireproxy.version}";

  # The uplink is PPPoE: the largest packet that leaves unfragmented is 1492
  # bytes, and bigger ones are dropped without an ICMP reply (measured from
  # this guest on 2026-12-05). With the default tunnel MTU (1420 + 80 bytes of
  # WireGuard and UDP/IP) the handshakes passed and no data did. Each tunnel
  # therefore runs with its MTU set below the path limit.
  wireproxyMtu = 1380;

  # One client file per server, rendered by vault-agent. A new key in SOPS
  # reaches the tunnel through tofu and a restart of only that tunnel.
  wireproxyTemplates = lib.listToAttrs (map (s: lib.nameValuePair "wireproxy-${s.name}.conf" {
    contents = ''
      # WireProxy config for ${s.name}: WireGuard tunnel to a SOCKS5 proxy.
      # Rendered by vault-agent from kv/aether/home-gateway-stack.

      [Interface]
      MTU = ${toString wireproxyMtu}
      PrivateKey = ${secret "protonvpn_${s.name}_private_key"}
      Address = ${secret "protonvpn_interface_address"}
      DNS = ${secret "protonvpn_dns"}

      [Peer]
      PublicKey = ${secret "protonvpn_${s.name}_public_key"}
      AllowedIPs = 0.0.0.0/0
      Endpoint = ${secret "protonvpn_${s.name}_endpoint"}
      PersistentKeepalive = 25

      [Socks5]
      BindAddress = 0.0.0.0:${toString s.port}
    '';
    perms = "0400";
    restartServices = [ "wireproxy-${s.name}.service" ];
  }) protonvpnServers);

  wireproxyContainers = lib.listToAttrs (map (s: lib.nameValuePair "wireproxy-${s.name}" {
    autoStart = true;
    containerConfig = {
      image = wireproxyImage;
      pull = "never";
      pod = config.virtualisation.quadlet.pods.rotating-proxy.ref;
      addCapabilities = [ "NET_ADMIN" ];
      volumes = [ "/run/secrets/wireproxy-${s.name}.conf:/etc/wireproxy/config:ro" ];
      exec = "-c /etc/wireproxy/config";
    };
    serviceConfig = containerService // {
      ExecStartPre = [ "${waitForFile "/run/secrets/wireproxy-${s.name}.conf"}" ];
    };
    unitConfig = noStartLimit // {
      Description = "WireProxy ${s.name} (SOCKS5 on ${toString s.port})";
      After = [ "wireproxy-image.service" "vault-agent.service" ];
      Requires = [ "wireproxy-image.service" ];
      Wants = [ "vault-agent.service" ];
    };
  }) protonvpnServers);

  # --- Telemetry ------------------------------------------------------------------
  containerUnits = [
    "caddy" "oauth2-proxy" "tailscale" "tailscale-admin"
    "unifi-db" "unifi-network-application" "unpoller" "haproxy"
  ] ++ map (s: "wireproxy-${s.name}") protonvpnServers;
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
    # Ten WireProxy clients, one per ProtonVPN server (below, in the let),
    # and the client file vault-agent renders for each.
    { virtualisation.quadlet.containers = wireproxyContainers; }
    { aether.openbao-agent.templates = wireproxyTemplates; }
  ];

  # The host name comes from the cloud-init seed (`home-gateway-stack-nix`)
  # until the switch; pin it here in the commit that takes over the address.
  # ServiceName in ClickHouse is this name (alert home-gateway-logs-stale).

  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };
  aether.osquery-agent.enable = true;

  time.timeZone = "America/Toronto";

  # Keep the SSH host keys when cloud-init sees a new instance id (the switch
  # changes the address, and with it the id). The Fedora guest's keys are
  # moved here at the switch so clients keep trusting 10.0.2.2.
  services.cloud-init.settings.ssh_deletekeys = false;
  # The cloud-init seed carries the build-time name; without these cloud-init
  # puts it back at every boot (seen on notifications-stack).
  networking.hostName = "home-gateway-stack";
  aether.metatron-podman-trivy.enable = true;
  systemd.services.cloud-init-hostname.enable = false;
  services.cloud-init.settings.preserve_hostname = true;

  aether.openbao-agent = {
    enable = true;
    templates."caddy.env" = {
      contents = ''
        CADDY_CLOUDFLARE_TOKEN=${secret "cloudflare_dns_token"}
        ${lib.concatMapStringsSep "\n" (app:
          let upper = lib.toUpper app; in
          "TURMERIC_${upper}_PROJECT=${secret "turmeric_${app}_project"}\nTURMERIC_${upper}_CREDENTIAL=${secret "turmeric_${app}_credential"}"
        ) turmericApps}
      '';
      perms = "0400";
      restartServices = [ "caddy.service" ];
    };
    templates."oauth2-proxy.env" = {
      contents = ''
        OAUTH2_PROXY_CLIENT_SECRET=${secret "oauth2_proxy_client_secret"}
        OAUTH2_PROXY_COOKIE_SECRET=${secret "oauth2_proxy_cookie_secret"}
      '';
      perms = "0400";
      restartServices = [ "oauth2-proxy.service" ];
    };
    templates."unpoller.env" = {
      contents = ''
        UP_UNIFI_DEFAULT_USER=${secret "unifi_telemetry_user"}
        UP_UNIFI_DEFAULT_PASS=${secret "unifi_telemetry_password"}
      '';
      perms = "0400";
      restartServices = [ "unpoller.service" ];
    };
  };

  # --- Network ------------------------------------------------------------------
  boot.kernel.sysctl = {
    # Subnet routing for the admin node.
    "net.ipv4.conf.all.forwarding" = true;
    "net.ipv6.conf.all.forwarding" = true;
    # Caddy, dnsmasq and the GitLab forward bind the shared node's address,
    # which tailscale0 only holds once that node is up (the 2026-10-03 power
    # outage: every bind failed and Caddy served nothing, LAN included).
    "net.ipv4.ip_nonlocal_bind" = true;
  };

  networking.firewall = {
    # Tailscale filters by ACL before a packet reaches its interface, and the
    # admin router's ts-input chain does the rest (the Fedora guest had no
    # packet filter at all).
    trustedInterfaces = [ "tailscale0" "tsadmin0" ];
    # Strict reverse-path checks drop subnet-routed tailnet traffic; the
    # Fedora guest ran with rp_filter 0 (all) / 2 (eth0).
    checkReversePath = "loose";
    # The tailnet flow log already writes a kernel line per new tailnet
    # connection; refused LAN probes would add their own to the same stream.
    logRefusedConnections = false;
    allowedTCPPorts = [
      ports.caddy
      ports.caddy_https
      ports.caddy_public_tls # link's TLS hop (VyOS admits only link)
      ports.caddy_iot
      ports.rotating_proxy
      # UniFi: admin UI, device inform, guest portal (https, http), speed test
      ports.unifi_admin
      8080
      8843
      8880
      6789
    ];
    allowedUDPPorts = [
      ports.caddy_https # HTTP/3
      ports.caddy_iot # HTTP/3
      41641 # shared node (fixed here; it was random on Fedora)
      41642 # admin router
      # UniFi: STUN, device discovery, SSDP, remote syslog
      3478
      10001
      1900
      5514
    ];
  };

  # The address moves at the switch; tell the router and the LAN at once
  # instead of waiting for their ARP entries to age out.
  systemd.services.gratuitous-arp = {
    description = "Announce the LAN address";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "-${pkgs.iputils}/bin/arping -U -c 3 -I eth0 ${lanIp}";
    };
  };

  # --- Tailnet flow log -----------------------------------------------------------
  # ansible/playbooks/home_gateway_stack/tailnet-flow-log. One log-only rule in
  # its own nftables table: a kernel line per new connection from the tailnet,
  # parsed into aether.tailnet_gateway_flows. The admin router rewrites the
  # source (SNAT), so this is the only place the 100.x address is seen.
  # tailscaled never touches this table.
  systemd.services.tailnet-flow-log = {
    description = "Log new connections arriving from the tailnet";
    after = [ "network-pre.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.nftables}/bin/nft -f ${pkgs.writeText "tsflow.nft" ''
        table inet tsflow
        delete table inet tsflow
        table inet tsflow {
          chain prerouting {
            type filter hook prerouting priority mangle; policy accept;
            iifname { "tsadmin0", "tailscale0" } ct state new log prefix "TSFLOW " level info
          }
        }
      ''}";
      ExecStop = "${pkgs.nftables}/bin/nft delete table inet tsflow";
    };
  };

  # --- State ------------------------------------------------------------------------
  systemd.tmpfiles.rules = [
    "d /var/lib/tailscale 0700 root root -"
    "d /var/lib/tailscale-admin 0700 root root -"
    "d /run/tailscale-admin 0755 root root -"
    "d /var/lib/caddy 0700 root root -"
    "d /var/lib/caddy/data 0700 root root -"
    "d /var/lib/caddy/config 0700 root root -"
    # The linuxserver image runs UniFi as PUID/PGID 1000.
    "d /var/lib/unifi 0755 1000 1000 -"
    # The mongo image runs mongod as uid/gid 999.
    "d /var/lib/unifi-db 0700 999 999 -"
  ];

  virtualisation.podman.enable = true;

  # --- Tailscale ---------------------------------------------------------------------
  # Boot order, correct by construction (docs/tailscale.md, "Restart order"):
  #  1. tailscale.service (shared node) is started only once its tailscaled is
  #     Running and has dropped the ts-* chains it removes at every start;
  #  2. tailscale-admin.service starts after that, and is started only once its
  #     ts-* chains exist and tailscale0 is accepted;
  #  3. a restart of the shared node alone restarts the admin router after it;
  #  4. tailscale-netfilter-guard checks both rules every 20 s and fails
  #     loudly (TSGUARD lines, a failed unit) whenever it has to repair them.
  virtualisation.quadlet.containers.tailscale = tailscaleContainer {
    name = "aether-home-gateway (shared)";
    stateDir = "/var/lib/tailscale";
    env = {
      TS_ROUTES = "";
      TS_HOSTNAME = "aether-home-gateway";
      # Applied only at a first login; the saved settings already hold them.
      TS_EXTRA_ARGS = "--advertise-tags=tag:home-gateway --netfilter-mode=off";
      # A fixed port the firewall can open (random on the Fedora guest).
      TS_TAILSCALED_EXTRA_ARGS = "--port=41641";
    };
    post = sharedReady;
  };

  virtualisation.quadlet.containers.tailscale-admin = tailscaleContainer {
    name = "aether-admin-gateway (subnet router)";
    stateDir = "/var/lib/tailscale-admin";
    env = {
      TS_ROUTES = "10.0.0.0/8,192.168.0.0/16";
      TS_HOSTNAME = "aether-admin-gateway";
      TS_EXTRA_ARGS = "--advertise-tags=tag:admin-gateway";
      TS_TAILSCALED_EXTRA_ARGS = "--tun=tsadmin0 --port=41642";
      TS_SOCKET = "/var/run/tailscale-admin/tailscaled.sock";
    };
    # Wants, not Requires: the admin router must come up even if the shared
    # node cannot.
    after = [ "tailscale.service" ];
    wants = [ "tailscale.service" ];
    extraVolumes = [ "/run/tailscale-admin:/var/run/tailscale-admin" ];
    post = adminReady;
  };

  systemd.services.tailscale-netfilter-guard = {
    description = "Keep the admin router's ts-* chains and the accept for tailscale0";
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "240";
      ExecStart = "${netfilterGuard}";
    };
  };
  systemd.timers.tailscale-netfilter-guard = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitActiveSec = "20s";
      AccuracySec = "5s";
    };
  };

  # --- Split DNS for peer tailnets (dnsmasq) --------------------------------------------
  # ansible/playbooks/home_gateway_stack/dnsmasq/dnsmasq.conf.j2. Authoritative
  # only on the shared node's address; NXDOMAIN for everything else.
  # nixos-26.11's dnsmasq (2.93: fixes CVE-2026-2291; the 2.92 address/server
  # precedence change does not matter with no-resolv and address= only).
  services.dnsmasq = {
    enable = true;
    # The guest itself keeps resolving through the router.
    resolveLocalQueries = false;
    settings = {
      listen-address = tsIp;
      bind-dynamic = true;
      port = 53;
      no-resolv = true;
      no-hosts = true;
      address = [
        "/home.shdr.ch/${tsIp}"
        "/k8s.seven30.xyz/${tsIp}"
        "/mars.seven30.xyz/${tsIp}"
      ];
      log-queries = true;
      log-facility = "-";
    };
  };
  systemd.services.dnsmasq = {
    after = [ "tailscale.service" ];
    wants = [ "tailscale.service" ];
  };

  # --- GitLab SSH for the shared node ---------------------------------------------------
  systemd.services.gitlab-ssh-forward = {
    description = "GitLab SSH on the shared Tailscale address";
    after = [ "network-online.target" "tailscale.service" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:2222,bind=${tsIp},fork,reuseaddr TCP:${facts.vm.gitlab.ip}:2222";
      DynamicUser = true;
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  # --- Caddy -------------------------------------------------------------------------------
  # A copy, not a store link: /etc/caddy is mounted into the container. The
  # container unit does not change with the Caddyfile, so a Caddyfile change
  # is applied by caddy-reload (open connections kept; Caddy keeps the old
  # config if the new one does not load), as caddy/reload.yml did.
  environment.etc."caddy/Caddyfile" = {
    source = caddyfile;
    mode = "0444";
  };

  systemd.services.wireproxy-image = {
    description = "Load the wireproxy image built from the NixOS package";
    path = [ config.virtualisation.podman.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      podman image exists ${wireproxyImage} || podman load -i ${wireproxyImageArchive}
    '';
  };

  systemd.services.caddy-image = {
    description = "Build the Caddy image when its recipe changes";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ config.virtualisation.podman.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "30min";
      Restart = "on-failure";
      RestartSec = "30";
    };
    unitConfig = noStartLimit;
    script = ''
      podman image exists ${caddyImage} || podman build --pull=missing -t ${caddyImage} ${caddyContext}
    '';
  };

  virtualisation.quadlet.containers.caddy = {
    autoStart = true;
    containerConfig = {
      image = caddyImage;
      pull = "never";
      environmentFiles = [ "/run/secrets/caddy.env" ];
      # Caddy runs with --network=host below, so 127.0.0.1:4317 reaches the
      # local aether.otel-agent OTLP/gRPC receiver directly. Retain incoming
      # W3C traceparent/tracestate (parentbased_always_on) for internal callers
      # and public-edge (:9444) links; do not propagate arbitrary unfiltered
      # baggage (OTEL_PROPAGATORS = "tracecontext").
      environments = lib.optionalAttrs caddyTracingEnabled {
        OTEL_SERVICE_NAME = "caddy-home-gateway";
        OTEL_RESOURCE_ATTRIBUTES = "service.namespace=gateway,deployment.environment.name=home";
        OTEL_EXPORTER_OTLP_PROTOCOL = "grpc";
        OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:4317";
        OTEL_EXPORTER_OTLP_INSECURE = "true";
        OTEL_TRACES_SAMPLER = "parentbased_always_on";
        OTEL_PROPAGATORS = "tracecontext";
      };
      volumes = [
        "/etc/caddy:/etc/caddy:ro"
        "/var/lib/caddy/data:/data"
        "/var/lib/caddy/config:/config"
      ];
      addCapabilities = [ "NET_ADMIN" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService // {
      ExecStartPre = [ "${waitForFile "/run/secrets/caddy.env"}" ];
    };
    unitConfig = noStartLimit // {
      Description = "Caddy (home gateway)";
      After = [ "caddy-image.service" "vault-agent.service" "network-online.target" ];
      Requires = [ "caddy-image.service" ];
      # Never start without the certificate store copied from the old gateway:
      # an empty store makes Caddy order a new certificate for every site
      # (it ordered 19 on the build guest on 2026-12-05 before being stopped).
      ConditionPathExists = "/var/lib/caddy/data/caddy/acme";
      Wants = [ "vault-agent.service" "network-online.target" ]
        ++ lib.optional caddyTracingEnabled "opentelemetry-collector.service";
    };
  };

  systemd.services.caddy-reload = {
    description = "Apply a Caddyfile change without restarting Caddy";
    after = [ "caddy.service" ];
    requisite = [ "caddy.service" ];
    wantedBy = [ "multi-user.target" ];
    restartTriggers = [ caddyfile ];
    path = [ config.virtualisation.podman.package pkgs.curl ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      for _ in $(seq 30); do
        curl -fsS -o /dev/null http://127.0.0.1:2019/config/ && break
        sleep 2
      done
      ${lib.optionalString caddyTracingEnabled ''
      podman exec caddy caddy list-modules | ${grep} -qx 'http.handlers.tracing' || {
        echo "caddy image lacks http.handlers.tracing; rebuild before enabling caddyTracingEnabled" >&2
        exit 1
      }
      ''}
      podman exec caddy caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile
      podman exec caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile
    '';
  };

  # --- oauth2-proxy (pdf/helios + internal admin UIs without built-in auth) --------------------
  virtualisation.quadlet.containers.oauth2-proxy = {
    autoStart = true;
    containerConfig = {
      image = "quay.io/oauth2-proxy/oauth2-proxy:v7.15.6@sha256:c3415e8660af553f5e18f5d90db050614c02493c0ac6260ac59442f6d9b12048";
      environmentFiles = [ "/run/secrets/oauth2-proxy.env" ];
      environments = {
        # Loopback only: Caddy is the one client.
        OAUTH2_PROXY_HTTP_ADDRESS = "127.0.0.1:${toString ports.oauth2_proxy}";
        OAUTH2_PROXY_PROVIDER = "keycloak-oidc";
        OAUTH2_PROXY_OIDC_ISSUER_URL = "${facts.infra.keycloak_url}/realms/${facts.infra.keycloak_realm}";
        OAUTH2_PROXY_CLIENT_ID = "oauth2-proxy";
        OAUTH2_PROXY_ALLOWED_ROLES = "admin";
        OAUTH2_PROXY_COOKIE_SECURE = "true";
        OAUTH2_PROXY_COOKIE_DOMAINS = ".shdr.ch";
        OAUTH2_PROXY_WHITELIST_DOMAINS = ".shdr.ch";
        OAUTH2_PROXY_EMAIL_DOMAINS = "*";
        OAUTH2_PROXY_REVERSE_PROXY = "true";
        OAUTH2_PROXY_SET_XAUTHREQUEST = "true";
        OAUTH2_PROXY_PASS_ACCESS_TOKEN = "true";
        OAUTH2_PROXY_SKIP_PROVIDER_BUTTON = "true";
      };
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService // {
      ExecStartPre = [ "${waitForFile "/run/secrets/oauth2-proxy.env"}" ];
    };
    unitConfig = noStartLimit // {
      Description = "oauth2-proxy for Caddy forward_auth";
      After = [ "vault-agent.service" "caddy.service" ];
      Wants = [ "vault-agent.service" ];
    };
  };

  # --- UniFi Network Application -----------------------------------------------------------
  # Host network: the controller must see the gateway's own address, the one
  # its adopted AP informs to (http://10.0.2.2:8080/inform, no override). The
  # rootless pod on Fedora saw it through pasta; a bridge would hide it.
  virtualisation.quadlet.containers.unifi-db = {
    autoStart = true;
    containerConfig = {
      image = "docker.io/library/mongo:8.0.38@sha256:9441accde1ef1963cd2c03f8b375d0e68fd0eec1ee087fb5735a4a688023e4f4";
      # Loopback only (the pod kept 27017 private; the host network does not).
      exec = "--bind_ip 127.0.0.1";
      environments = {
        MONGO_INITDB_ROOT_USERNAME = "unifi";
        MONGO_INITDB_ROOT_PASSWORD = "unifi";
        MONGO_USER = "unifi";
        MONGO_PASS = "unifi";
        MONGO_DBNAME = "unifi";
        MONGO_AUTHSOURCE = "admin";
      };
      volumes = [
        "/var/lib/unifi-db:/data/db"
        # Runs only against an empty data directory.
        "${../../../ansible/playbooks/home_gateway_stack/unifi/init-mongo.sh}:/docker-entrypoint-initdb.d/init-mongo.sh:ro"
      ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService;
    unitConfig = noStartLimit // {
      Description = "MongoDB for UniFi";
      # Moved from the Fedora guest; never started empty by accident.
      ConditionPathExists = "/var/lib/unifi-db/WiredTiger";
    };
  };

  virtualisation.quadlet.containers.unifi-network-application = {
    autoStart = true;
    containerConfig = {
      image = "lscr.io/linuxserver/unifi-network-application:10.6.109-ls157@sha256:f513921ea25fc33a2a56f28a8d2111aeeba3dac1ab5e4eb72827b8d81351c988";
      environments = {
        PUID = "1000";
        PGID = "1000";
        TZ = "Etc/UTC";
        MONGO_USER = "unifi";
        MONGO_PASS = "unifi";
        MONGO_HOST = "localhost";
        MONGO_PORT = "27017";
        MONGO_DBNAME = "unifi";
        MONGO_AUTHSOURCE = "admin";
        MONGO_TLS = "false";
        MEM_LIMIT = "1024";
        MEM_STARTUP = "1024";
      };
      volumes = [ "/var/lib/unifi:/config" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService;
    unitConfig = noStartLimit // {
      Description = "UniFi Network Application";
      After = [ "unifi-db.service" ];
      Requires = [ "unifi-db.service" ];
      ConditionPathExists = "/var/lib/unifi/data/system.properties";
    };
  };

  # unpoller, kept in its image (not the nixpkgs exporter module)
  # because the module puts the controller user in the store and its Loki
  # settings would need rework; this keeps the Fedora guest's env as is.
  virtualisation.quadlet.containers.unpoller = {
    autoStart = true;
    containerConfig = {
      image = "ghcr.io/unpoller/unpoller:v5.12.0@sha256:ff716175e63256e8af7782919e6f7ca0dbf2872080f91825c09149ec12e5bce2";
      environmentFiles = [ "/run/secrets/unpoller.env" ];
      environments = {
        UP_INFLUXDB_DISABLE = "true";
        UP_PROMETHEUS_HTTP_LISTEN = "127.0.0.1:9130";
        UP_PROMETHEUS_REPORT_ERRORS = "false";
        UP_UNIFI_DEFAULT_URL = "https://localhost:${toString ports.unifi_admin}";
        UP_UNIFI_DEFAULT_SAVE_DPI = "true";
        UP_POLLER_DEBUG = "false";
        UP_POLLER_QUIET = "false";
        # UniFi events into ClickHouse through the collector's Loki receiver.
        UP_LOKI_URL = "http://${facts.vm.monitoring_stack.ip}:${toString facts.vm.monitoring_stack.ports.loki_push}";
        UP_LOKI_INTERVAL = "2m";
        UP_LOKI_TIMEOUT = "10s";
        UP_LOKI_VERIFY_SSL = "false";
      };
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = containerService // {
      ExecStartPre = [ "${waitForFile "/run/secrets/unpoller.env"}" ];
    };
    unitConfig = noStartLimit // {
      Description = "unpoller (UniFi metrics and events)";
      After = [ "unifi-network-application.service" "vault-agent.service" ];
      Wants = [ "vault-agent.service" ];
      ConditionPathExists = "/var/lib/unifi/data/system.properties";
    };
  };

  # --- Rotating SOCKS5 proxy ---------------------------------------------------------------
  # One pod, like the Fedora guest: SOCKS5 on 1080 for the LAN and the
  # cluster (tofu/home/talos_cluster.tf), HAProxy stats/metrics on loopback.
  # HAProxy 3.2 LTS in the official image (built with USE_PROMEX=1, the
  # Prometheus exporter below), not nixpkgs' build. 3.1 reached end of life in
  # 2026-Q1.
  virtualisation.quadlet.pods.rotating-proxy = {
    podConfig.publishPorts = [
      "${toString ports.rotating_proxy}:1080"
      "127.0.0.1:${toString ports.rotating_proxy_metrics}:8404"
    ];
  };

  virtualisation.quadlet.containers.haproxy = {
    autoStart = true;
    containerConfig = {
      image = "docker.io/library/haproxy:3.2.28@sha256:1333a4043a1ede2a5573958dc4cd640248c14f67d046b4db25b7d089ab0dc30f";
      pod = config.virtualisation.quadlet.pods.rotating-proxy.ref;
      volumes = [ "${haproxyCfg}:/usr/local/etc/haproxy/haproxy.cfg:ro" ];
    };
    serviceConfig = containerService;
    unitConfig = noStartLimit // { Description = "HAProxy for the rotating SOCKS5 proxy"; };
  };

  # --- Telemetry ---------------------------------------------------------------------
  # What the Fedora agent shipped (ansible/inventory/hosts.yml): every
  # container's log, the Tailscale units, the kernel's TSFLOW lines, with the
  # same attributes; sshd and sudo stay out while the host-log rollout is on
  # hold.
  aether.otel-agent = {
    journald = {
      flattenEntries = true;
      units = map (u: "${u}.service") containerUnits ++ [
        "tailscale-netfilter-guard.service"
        "caddy-image.service"
        "caddy-reload.service"
        "vault-agent.service"
        "systemd-journald.service"
        "systemd-logind.service"
        "systemd-networkd.service"
        "opentelemetry-collector.service"
      ];
      matches = [ { SYSLOG_IDENTIFIER = "kernel"; } ];
    };
    podmanStats.endpoint = "unix:///run/podman/podman.sock";
    prometheusScrapeConfigs = [
      { job_name = "caddy"; targets = [ "localhost:2019" ]; }
      { job_name = "unifi"; scrape_interval = "30s"; targets = [ "localhost:9130" ]; }
      { job_name = "rotating-proxy"; targets = [ "localhost:${toString ports.rotating_proxy_metrics}" ]; }
    ];
  };
}
