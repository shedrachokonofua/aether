# Metatron Tailscale PQ Hybrid (v1.106.4+) + Dual `ip netns` + SNAT-Off +
# Dedicated libpcap Zeek L3 TUN (`tailscale0`, DLT_RAW) NixOS Module.
#
# Designed for direct import by `home-gateway-stack` on NixOS (branch
# `gateway-nixos`: `nix/hosts/trinity/home-gateway-stack/default.nix`).
#
# Replaces the legacy host-netns `tailscale-netfilter-guard` workaround by
# isolating `tailscale` (`tailscale0`, co-founder shared) in `ip netns ts-shared`
# and `tailscale-admin` (`tsadmin0`, admin subnet router) in `ip netns ts-admin`.
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.aether.home-gateway-tailscale-pq;

  podman = "${config.virtualisation.podman.package}/bin/podman";
  ip = "${pkgs.iproute2}/bin/ip";
  nft = "${pkgs.nftables}/bin/nft";
  sysctl = "${pkgs.procps}/bin/sysctl";

  zeekContext = pkgs.runCommand "aether-zeek-tailscale-context" { } ''
    mkdir -p $out
    cp ${../hosts/oracle/ids-stack/zeek.Dockerfile} $out/Dockerfile
  '';
  zeekImage = "localhost/aether-zeek:${builtins.substring 0 12 (builtins.baseNameOf zeekContext)}";

  netnsSetup = pkgs.writeShellScript "tailscale-netns-setup" ''
    set -euo pipefail

    SHARED_TS_IP="${cfg.sharedTailscaleIp}"

    ensure_netns() {
      local ns="$1"
      ${ip} netns list | ${pkgs.gawk}/bin/awk '{print $1}' | ${pkgs.gnugrep}/bin/grep -qx "$ns" || ${ip} netns add "$ns"
      ${ip} netns exec "$ns" ${ip} link set lo up
      ${ip} netns exec "$ns" ${sysctl} -qw net.ipv4.ip_forward=1
      ${ip} netns exec "$ns" ${sysctl} -qw net.ipv6.conf.all.forwarding=1
      ${ip} netns exec "$ns" ${sysctl} -qw net.ipv4.conf.all.rp_filter=2
      ${ip} netns exec "$ns" ${sysctl} -qw net.ipv4.conf.default.rp_filter=2
    }

    ensure_veth() {
      local ns="$1" h_if="$2" n_if="$3" h_ip="$4" n_ip="$5"
      if ! ${ip} link show "$h_if" >/dev/null 2>&1; then
        ${ip} link add "$h_if" type veth peer name "$n_if"
      fi
      if ${ip} link show "$n_if" >/dev/null 2>&1; then
        ${ip} link set "$n_if" netns "$ns"
      fi
      ${ip} addr replace "''${h_ip}/30" dev "$h_if"
      ${ip} link set "$h_if" up
      ${sysctl} -qw "net.ipv4.conf.''${h_if}.rp_filter=2"

      ${ip} netns exec "$ns" ${ip} addr replace "''${n_ip}/30" dev "$n_if"
      ${ip} netns exec "$ns" ${ip} link set "$n_if" up
      ${ip} netns exec "$ns" ${ip} route replace default via "$h_ip" dev "$n_if"
    }

    ensure_netns ts-shared
    ensure_netns ts-admin

    ensure_veth ts-shared veth-tssh-h veth-tssh-n 169.254.251.1 169.254.251.2
    ensure_veth ts-admin  veth-tsadm-h veth-tsadm-n 169.254.252.1 169.254.252.2

    # Keep shared Tailscale IP on a host dummy device so Caddy's shared-only
    # bind + 403 catch-all keep working identically with zero Caddyfile changes.
    if ! ${ip} link show dummy-tssh >/dev/null 2>&1; then
      ${ip} link add dummy-tssh type dummy
    fi
    ${ip} addr replace "''${SHARED_TS_IP}/32" dev dummy-tssh
    ${ip} link set dummy-tssh up

    # SNAT-off return route in host netns -> ts-admin (paired with VyOS static route 100.64.0.0/10 -> 10.0.2.2)
    ${ip} route replace 100.64.0.0/10 via 169.254.252.2 dev veth-tsadm-h

    # Policy route table 201 returns conntrack-marked shared peer replies to ts-shared
    ${ip} route replace default via 169.254.251.2 dev veth-tssh-h table 201
    ${ip} rule del pref 201 fwmark 0x101 lookup 201 2>/dev/null || true
    ${ip} rule add pref 201 fwmark 0x101 lookup 201

    ${nft} -f - <<EOF
    table inet tailscale_netns
    delete table inet tailscale_netns
    table inet tailscale_netns {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "veth-tssh-h" ip daddr 169.254.251.1 tcp dport 443 dnat to ''${SHARED_TS_IP}:443
      }
      chain mangle_prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "veth-tssh-h" ct state new ct mark set 0x101
      }
      chain mangle_output {
        type route hook output priority mangle; policy accept;
        ct mark 0x101 meta mark set ct mark
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr { 169.254.251.2, 169.254.252.2 } oifname != { "veth-tssh-h", "veth-tsadm-h" } masquerade
      }
    }
    EOF

    ${ip} netns exec ts-shared ${nft} -f - <<EOF
    table inet ts_shared_caddy
    delete table inet ts_shared_caddy
    table inet ts_shared_caddy {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "tailscale0" ip daddr ''${SHARED_TS_IP} tcp dport 443 dnat to 169.254.251.1:443
      }
      chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "tailscale0" oifname "veth-tssh-n" ip daddr 169.254.251.1 tcp dport 443 accept
        iifname "veth-tssh-n" oifname "tailscale0" ct state established,related accept
      }
    }
    EOF

    ${ip} netns exec ts-admin ${nft} -f - <<EOF
    table inet ts_admin_fwd
    delete table inet ts_admin_fwd
    table inet ts_admin_fwd {
      chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "tsadmin0" oifname "veth-tsadm-n" accept
        iifname "veth-tsadm-n" oifname "tsadmin0" ct state established,related accept
      }
    }
    EOF
  '';
in
{
  options.aether.home-gateway-tailscale-pq = {
    enable = mkEnableOption "Tailscale v1.106.4+ PQ hybrid dual-netns gateway + SNAT-off + Zeek L3 TUN";

    tailscaleImage = mkOption {
      type = types.str;
      default = "docker.io/tailscale/tailscale:v1.106.4";
      description = "Tailscale container image (>= v1.106.4 for native ML-KEM-768 hybrid-pq).";
    };

    sharedTailscaleIp = mkOption {
      type = types.str;
      default = "100.76.131.97";
      description = "Tailscale IPv4 address of the shared co-founder gateway (`tailscale0`).";
    };

    adminRoutes = mkOption {
      type = types.str;
      default = "10.0.0.0/8,192.168.0.0/16";
      description = "Subnets advertised by the admin subnet router (`tsadmin0`) with SNAT disabled.";
    };

    enableZeekTunSensor = mkOption {
      type = types.bool;
      default = true;
      description = "Run a dedicated libpcap Zeek worker on L3 TUN tailscale0 (DLT_RAW) inside ts-shared.";
    };
  };

  config = mkIf cfg.enable {
    boot.kernel.sysctl = {
      "net.ipv4.conf.all.forwarding" = true;
      "net.ipv6.conf.all.forwarding" = true;
      "net.ipv4.ip_nonlocal_bind" = true;
      "net.ipv4.conf.all.rp_filter" = 2;
      "net.ipv4.conf.default.rp_filter" = 2;
    };

    systemd.tmpfiles.rules = [
      "d /run/netns 0755 root root -"
      "d /run/tailscale-shared 0755 root root -"
      "d /run/tailscale-admin 0755 root root -"
      "d /var/lib/tailscale 0700 root root -"
      "d /var/lib/tailscale-admin 0700 root root -"
      "d /var/lib/zeek-tailscale 0755 root root -"
      "d /var/lib/zeek-tailscale/logs 0755 root root -"
      "d /var/lib/zeek-tailscale/spool 0755 root root -"
    ];

    environment.etc."zeek-tailscale/metatron.zeek" = mkIf cfg.enableZeekTunSensor {
      source = ../hosts/oracle/ids-stack/metatron.zeek;
      mode = "0444";
    };

    systemd.services.tailscale-netns = {
      description = "Configure isolated ip netns (ts-shared & ts-admin) for dual Tailscale PQ gateways";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      before = [ "tailscale.service" "tailscale-admin.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${netnsSetup}";
      };
    };

    virtualisation.quadlet.containers.tailscale = {
      autoStart = true;
      containerConfig = {
        image = cfg.tailscaleImage;
        environments = {
          TS_AUTH_ONCE = "true";
          TS_USERSPACE = "false";
          TS_ACCEPT_DNS = "false";
          TS_ROUTES = "";
          TS_HOSTNAME = "aether-home-gateway";
          TS_EXTRA_ARGS = "--advertise-tags=tag:home-gateway --netfilter-mode=on";
          TS_SOCKET = "/var/run/tailscale-shared/tailscaled.sock";
          TS_STATE_DIR = "/var/lib/tailscale";
        };
        volumes = [
          "/var/lib/tailscale:/var/lib/tailscale"
          "/run/tailscale-shared:/var/run/tailscale-shared"
        ];
        devices = [ "/dev/net/tun:/dev/net/tun" ];
        addCapabilities = [ "NET_ADMIN" "NET_RAW" ];
        podmanArgs = [ "--network=ns:/run/netns/ts-shared" ];
      };
      serviceConfig = {
        Restart = "always";
        RestartSec = "10";
      };
      unitConfig = {
        Description = "Tailscale shared node (v1.106.4+ hybrid-pq, ts-shared netns)";
        After = [ "tailscale-netns.service" "network-online.target" ];
        Requires = [ "tailscale-netns.service" ];
        ConditionPathExists = "/var/lib/tailscale/tailscaled.state";
      };
    };

    virtualisation.quadlet.containers.tailscale-admin = {
      autoStart = true;
      containerConfig = {
        image = cfg.tailscaleImage;
        environments = {
          TS_AUTH_ONCE = "true";
          TS_USERSPACE = "false";
          TS_ACCEPT_DNS = "false";
          TS_ROUTES = cfg.adminRoutes;
          TS_HOSTNAME = "aether-admin-gateway";
          TS_EXTRA_ARGS = "--advertise-tags=tag:admin-gateway --snat-subnet-routes=false";
          TS_TAILSCALED_EXTRA_ARGS = "--tun=tsadmin0 --port=41642";
          TS_SOCKET = "/var/run/tailscale-admin/tailscaled.sock";
          TS_STATE_DIR = "/var/lib/tailscale-admin";
        };
        volumes = [
          "/var/lib/tailscale-admin:/var/lib/tailscale-admin"
          "/run/tailscale-admin:/var/run/tailscale-admin"
        ];
        devices = [ "/dev/net/tun:/dev/net/tun" ];
        addCapabilities = [ "NET_ADMIN" "NET_RAW" ];
        podmanArgs = [ "--network=ns:/run/netns/ts-admin" ];
      };
      serviceConfig = {
        Restart = "always";
        RestartSec = "10";
      };
      unitConfig = {
        Description = "Tailscale admin subnet router (v1.106.4+ hybrid-pq, SNAT off, ts-admin netns)";
        After = [ "tailscale-netns.service" "network-online.target" ];
        Requires = [ "tailscale-netns.service" ];
        ConditionPathExists = "/var/lib/tailscale-admin/tailscaled.state";
      };
    };

    # --- Dedicated libpcap Zeek worker on L3 TUN tailscale0 (DLT_RAW) ---
    systemd.services.zeek-tailscale-image = mkIf cfg.enableZeekTunSensor {
      description = "Build Metatron 10-package Zeek image for tailscale0 L3 TUN capture";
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
      script = ''
        ${podman} image exists ${zeekImage} || ${podman} build --pull=missing -t ${zeekImage} ${zeekContext}
      '';
    };

    virtualisation.quadlet.containers.zeek-tailscale0 = mkIf cfg.enableZeekTunSensor {
      autoStart = true;
      containerConfig = {
        image = zeekImage;
        pull = "never";
        volumes = [
          "/var/lib/zeek-tailscale/logs:/logs:Z"
          "/var/lib/zeek-tailscale/spool:/var/spool/zeek:Z"
          "/etc/zeek-tailscale/metatron.zeek:/usr/local/zeek/share/zeek/site/metatron.zeek:ro,Z"
        ];
        exec = "zeek -C -i tailscale0 local metatron.zeek LogAscii::use_json=T Log::default_rotation_interval=1day Pcap::snaplen=65535";
        podmanArgs = [
          "--network=ns:/run/netns/ts-shared"
          "--cap-add=NET_ADMIN"
          "--cap-add=NET_RAW"
          "--workdir=/logs"
          "--env=ZEEK_INTERFACE=tailscale0"
        ];
      };
      serviceConfig = {
        Restart = "always";
        RestartSec = "10";
        MemoryMax = "1G";
        CPUQuota = "50%";
      };
      unitConfig = {
        Description = "Metatron Zeek libpcap L3 TUN sensor on tailscale0 (DLT_RAW)";
        After = [ "zeek-tailscale-image.service" "tailscale-netns.service" "tailscale.service" ];
        Requires = [ "zeek-tailscale-image.service" "tailscale-netns.service" ];
        Wants = [ "tailscale.service" ];
      };
    };

    aether.otel-agent.jsonFilelogs = mkIf cfg.enableZeekTunSensor {
      zeek_tailscale = {
        include = [ "/var/lib/zeek-tailscale/logs/*.log" "/var/lib/zeek-tailscale/logs/**/*.log" ];
        exclude = [ "/var/lib/zeek-tailscale/logs/stats.log" ];
        timestampField = "ts";
        resourceAttributes = {
          "log.source" = "zeek";
          "zeek.sensor" = "home-gateway-tailscale0";
        };
      };
    };

    systemd.services.zeek-tailscale-cleanup = mkIf cfg.enableZeekTunSensor {
      description = "Clean up old Zeek tailscale0 logs";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.findutils}/bin/find /var/lib/zeek-tailscale/logs -name '*.log' -mtime +1 -delete";
      };
    };
    systemd.timers.zeek-tailscale-cleanup = mkIf cfg.enableZeekTunSensor {
      description = "Hourly cleanup for Zeek tailscale0 logs";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true;
      };
    };
  };
}
