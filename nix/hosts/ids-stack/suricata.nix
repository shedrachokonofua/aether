# Suricata network IDS
#
# Reads the same mirrored trunk traffic as Zeek (ens19, promiscuous; see
# zeek.nix). EVE JSON is written to /var/log/suricata and shipped by the OTel
# agent with log.source=suricata. The monitoring stack routes that source to
# the ClickHouse `suricata` database; nothing downstream depends on which host
# the events come from.
#
# History: Suricata ran on this VM until 2026-01-09, then on the VyOS router
# (`set service suricata`) to make room for Wazuh. Wazuh left in 2026-11, and
# VyOS dropped its Suricata service with the scutum line (Stream 2026.11,
# installed on the router on 2026-12-05), so it is back here.
#
# Estate scanner (docs/exploration/estate-scanning.md): do not add a blanket
# suppress/exclude for `facts.vm.estate_scanner.ip`. Expected failed
# authorized probes aggregate into ClickHouse estate_scan.probe_aggregates;
# retain successful, unexpected, off-schedule, and out-of-scope scanner
# traffic.
{ config, lib, pkgs, facts, ... }:

let
  cfg = config.services.suricata;
  suricataPkg = cfg.package;
  suricataUpdatePython = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);

  metricsPort = facts.vm.ids_stack.ports.suricata_metrics;

  # Inventory-derived addresses (zero hardcoded host/VLAN IPs):
  # - home-gateway-stack (Caddy) & GitLab from config/vm.yml
  # - K8s Gateway VIP from tofu/home/talos_cluster.tf (`talos_workload_vip`)
  # - Sunshine/Steam GPU game nodes from config/vm.yml (`gpu_input = true`)
  # - Personal VLAN subnet from ansible/playbooks/home_router/configure_router.yml
  homeGatewayIp = facts.vm.home_gateway_stack.ip;
  gitlabIp = facts.vm.gitlab.ip;
  gitlabRegistryPort = facts.vm.gitlab.ports.gitlab_registry;
  k8sGatewayVip = facts.k8s.workload_vip;
  caddyHttpBackends = [ gitlabIp k8sGatewayVip ];
  # Proxmox Ceph OSD nodes (ansible/inventory/hosts.yml: niobe, trinity, smith,
  # neo; oracle .203 carries no Ceph OSDs).
  cephOsdIps = [
    "192.168.2.201"
    "192.168.2.202"
    "192.168.2.204"
    "192.168.2.205"
  ];
  # Capture-layer BPF exclusion for high-volume binary Ceph OSD storage blocks
  # (TCP 6800-7300 on Proxmox OSD nodes) and Caddy <-> GitLab Registry (TCP 5050).
  # ens19 mirrors VyOS eth1 (an 802.1Q VLAN trunk carrying both untagged and
  # VLAN-tagged frames), so the exclusion must match both layouts; libpcap's
  # `vlan` primitive only shifts offsets for the second clause.
  bpfExcludeExpr =
    "(((${lib.concatMapStringsSep " or " (ip: "host ${ip}") cephOsdIps}) and tcp portrange 6800-7300)"
    + " or (host ${homeGatewayIp} and host ${gitlabIp} and tcp port ${toString gitlabRegistryPort}))";
  ens19BpfFilter = "not ${bpfExcludeExpr} and not (vlan and ${bpfExcludeExpr})";
  gameServerIps = map (vm: vm.ip) (
    builtins.filter (vm: builtins.isAttrs vm && (vm.gpu_input or false)) (
      builtins.attrValues facts.vm
    )
  );
  personalVlanCidr = facts.network.vlans.personal;

  # Exact (src=Caddy, dst=[GitLab, K8s Gateway VIP]) flowbit scoping for the
  # four post-TLS reverse-proxy cleartext credential SIDs.
  #
  # Why NOT `suppress ... track by_dst` in threshold.conf:
  # Suricata `suppress` supports only `by_src`, `by_dst`, or `by_either` (never
  # `by_both`), so `by_dst` to GitLab / K8s Gateway VIP would create a blind
  # spot if any compromised LAN host or rogue pod sent plaintext Basic Auth /
  # pass= / pwd= / pin= directly to those backends.
  #
  # Why NOT a `pass` rule on `homeGatewayIp -> caddyHttpBackends`:
  # A `pass` rule short-circuits the entire detection engine on matched flows,
  # blinding SQLi, RCE, CVE, and webshell rules on every proxied application.
  #
  # Future hardening: Caddy currently proxies internal HTTP to GitLab
  # (ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2) and Cilium's
  # `default/main-gateway` (tofu/home/kubernetes/gateway.tf exposes HTTP :80
  # listeners only; external TLS terminates 100% at Caddy). Encrypting those
  # internal Caddy->upstream hops (step-ca mTLS / Gateway HTTPS listeners) is
  # a separate future change; until then, this exact (src, dst) flowbit scope
  # closes the by_dst blind spot without disturbing Caddy upstreams.
  caddyBackendFlowbit = "aether.caddy_http_backend";
  caddyCleartextSids = [
    2006380 # ET INFO Outgoing Basic Auth Base64 HTTP Password detected unencrypted
    2012887 # ET INFO HTTP POST contains pass= in cleartext
    2012888 # ET INFO Http Client Body contains pwd= in cleartext
    2035089 # ET INFO Http Client Body contains pin= in cleartext
  ];

  # Local rule merged into suricata.rules by suricata-update (`--local`).
  # `alert tcp ... flow:to_server` runs in DetectRulePacketRules strictly
  # before DetectRunTx evaluates HTTP transactions, setting the flowbit only
  # on client->server connections initiated by home-gateway-stack to GitLab or
  # the K8s Gateway VIP (never on reverse-direction flows or other LAN hosts).
  # `flowbits:isnotset` guarantees the setter fires once per flow instead of
  # evaluating on every packet (~16.4M hits/hr noise collapse, SG-M4).
  localRules = pkgs.writeText "aether-local.rules" ''
    alert tcp ${homeGatewayIp} any -> [${lib.concatStringsSep "," caddyHttpBackends}] any (msg:"Aether internal reverse-proxy to HTTP backend flow marker"; flow:to_server; flowbits:isnotset,${caddyBackendFlowbit}; flowbits:set,${caddyBackendFlowbit}; flowbits:noalert; sid:9000001; rev:2;)
  '';

  # Rule modifications applied by suricata-update (`--modify-conf`) to ONLY
  # the four ET INFO cleartext-credential rules above. Upstream rule bodies,
  # revisions, and canonical SIDs stay intact; coverage matrix:
  # - Caddy -> GitLab / K8s Gateway VIP: flowbit set -> silent
  # - Caddy -> WAN or any other LAN host: flowbit unset -> ALERTS
  # - Any other LAN host / rogue pod -> GitLab / K8s Gateway VIP: flowbit unset -> ALERTS
  # - All exploit/CVE rules on Caddy -> backends: untouched -> ALERTS
  modifyConf = pkgs.writeText "suricata-modify.conf" (
    lib.concatMapStringsSep "\n"
      (sid: ''${toString sid} "sid:${toString sid};" "flowbits:isnotset,${caddyBackendFlowbit}; sid:${toString sid};"'')
      caddyCleartextSids
    + "\n"
  );

  disableConf = pkgs.writeText "suricata-disable.conf" (lib.concatStringsSep "\n" cfg.disabledRules);
  dropConf = pkgs.writeText "suricata-drop.conf" (lib.concatStringsSep "\n" cfg.dropRules);
  filterFiles = [ disableConf dropConf modifyConf localRules ];
  filterStamp = "${cfg.settings."default-rule-path"}/.aether-filters-rev";
  filterRev = "${disableConf}:${dropConf}:${modifyConf}:${localRules}";

  # Host- and subnet-scoped suppressions calibrated against live ClickHouse
  # suricata.alert + suricata.http evidence on 2026-12-08 (14d / 24h windows).
  # Rules stay globally enabled so WAN and out-of-scope LAN traffic still
  # alerts; suricata-exporter tracks suppressed hits via
  # suricata_alerts_suppressed_total. Never suppress estate_scanner.
  #
  # Intentionally NOT suppressed here:
  # - SID 2100498 (GPL ATTACK_RESPONSE id check returned root) and Heartbleed
  #   2018377/2018378/2018373 on unencrypted Ceph OSD storage blocks (TCP
  #   6800-7300): excluded strictly by host+port at the AF_PACKET BPF layer on
  #   ens19 above instead of IP-level suppression, so real HTTP/management
  #   responses on those Proxmox hosts remain fully inspected.
  thresholdFile = pkgs.writeText "suricata-threshold.conf" ''
    # 1. RFC1918 UPnP/SSDP discovery (UDP :1900 to VLAN gateways: home-gateway-stack
    #    Tailscale port-mapping discovery and personal LAN hosts;
    #    measured 2026-12-08: 5,418 hits/14d, 1,834/24h, 0 WAN hits).
    #    Uses Suricata's HOME_NET variable so SID 2019102 stays active for
    #    external/WAN sources without hardcoding private CIDRs.
    suppress gen_id 1, sig_id 2019102, track by_src, ip $HOME_NET

    # 2. Apache 2.4.0 -> 2.4.55 HTTP Smuggling M1-M5 (CVE-2023-25690) on
    #    Caddy -> GitLab (facts.vm.gitlab.ip) CI job trace streams
    #    (PATCH /api/v4/jobs/<id>/trace; measured 2026-12-08: 1,169 hits/14d,
    #    943/24h across M1/M2/M4/M5, 100% to GitLab; M3 2056425 included for
    #    the same family). GitLab runs NGINX + Go Workhorse (no Apache). Scoped
    #    strictly by_dst to GitLab so Nextcloud behind the K8s Gateway VIP
    #    (Apache) retains full CVE-2023-25690 coverage.
    ${lib.concatMapStringsSep "\n"
      (sid: "suppress gen_id 1, sig_id ${toString sid}, track by_dst, ip ${gitlabIp}")
      [ 2056423 2056424 2056425 2056426 2056427 ]}

    # 3. PHP php2shell Chunked/Multipart Request without Content-Length
    #    (CVE-2026-109618) on Caddy -> GitLab (facts.vm.gitlab.ip) CI
    #    artifact uploads (POST /api/v4/jobs/<id>/artifacts; measured 2026-12-08:
    #    2,335 hits/14d, 1,388/24h, 99.8% of 14d and 100% of 72h). GitLab runs
    #    Ruby/Go/NGINX (no PHP). Scoped strictly by_dst to GitLab so Nextcloud
    #    behind the K8s Gateway VIP (PHP) retains full CVE-2026-109618 coverage.
    ${lib.concatMapStringsSep "\n"
      (sid: "suppress gen_id 1, sig_id ${toString sid}, track by_dst, ip ${gitlabIp}")
      [ 2072551 2072553 ]}

    # 4. ET USER_AGENTS Steam HTTP Client User-Agent (policy/AUP alert;
    #    measured 2026-12-08: 52 hits/14d, 25/24h, 100% from Sunshine/Steam
    #    game-server pod fetching clientconfig.akamai.steamstatic.com).
    #    Scoped to GPU game nodes (config/vm.yml `gpu_input = true`) and
    #    Personal VLAN (configure_router.yml PERSONAL); IoT/infra hosts still alert.
    ${lib.concatMapStringsSep "\n"
      (src: "suppress gen_id 1, sig_id 2028651, track by_src, ip ${src}")
      (gameServerIps ++ [ personalVlanCidr ])}

    # 5. Sev-3 informational and engine-event noise rate limits (SG-M4):
    #    Cap at 1 alert per source IP per 300s rather than suppressing outright
    #    so anomalies stay visible without flooding suricata.alert.
    #    - 2221010: SURICATA HTTP unable to match response to request
    #    - 2221034: SURICATA HTTP Request unrecognized authorization method
    #    - 2016149 / 2016150: ET INFO STUN Binding Request / Response
    #    - 2210054: SURICATA STREAM excessive retransmissions
    #    - 2013504: ET POLICY GNU/Linux APT User-Agent Outbound
    ${lib.concatMapStringsSep "\n"
      (sid: "event_filter gen_id 1, sig_id ${toString sid}, type limit, track by_src, count 1, seconds 300")
      [ 2221010 2221034 2016149 2016150 2210054 2013504 ]}
  '';
  # The start gate of suricata.service. The engine loads the rules once, in the
  # engine start: a separate `suricata -T` plus that start does not fit in the
  # 180 s that Yuba allows `switch-to-configuration` (docs/yuba.md). A normal
  # start skips bad rules and bad threshold lines and keeps running, so this
  # script rejects what `-T` would have rejected. Do not use
  # --init-errors-fatal instead: it also applies to live rule reloads and can
  # end the running engine. Runs as root for `journalctl --sync` and to remove
  # the filter stamp.
  suricataReady = pkgs.writeShellScript "suricata-ready" ''
    set -euo pipefail
    fail() {
      echo "suricata readiness: $*" >&2
      exit 1
    }

    # The socket accepts connections before the engine answers, and a socket
    # file can outlive its engine. Only a reply counts.
    deadline=$((SECONDS + 120))
    while :; do
      reply=$(${pkgs.coreutils}/bin/timeout 5 ${suricataPkg}/bin/suricatasc \
        -c ruleset-stats ${cfg.settings.unix-command.filename}) || true
      [ -n "$reply" ] && break
      [ -n "''${MAINPID:-}" ] && [ -d "/proc/$MAINPID" ] \
        || fail "the engine exited before its command socket answered"
      ((SECONDS < deadline)) || fail "no answer on the command socket within 120 s"
      ${pkgs.coreutils}/bin/sleep 1
    done

    ${pkgs.jq}/bin/jq -e '.return == "OK" and (.message | type == "array" and length > 0
      and all(.[]; (.rules_loaded | type == "number") and (.rules_failed | type == "number")))' \
      <<<"$reply" >/dev/null || fail "unusable reply to ruleset-stats: $reply"

    problem=
    ${pkgs.jq}/bin/jq -e 'all(.message[]; .rules_loaded > 0 and .rules_failed == 0)' \
      <<<"$reply" >/dev/null || problem="rules did not load: $reply"

    # A bad threshold line only shows in the engine log of this start.
    ${pkgs.systemd}/bin/journalctl --sync
    log=$(${pkgs.systemd}/bin/journalctl --quiet --output=cat "_SYSTEMD_INVOCATION_ID=$INVOCATION_ID")
    [[ $log == *"This is Suricata version"* ]] || fail "the journal has no engine log for this start"
    if errors=$(${pkgs.gnugrep}/bin/grep 'E: threshold-config: ' <<<"$log"); then
      problem="$problem threshold file rejected: $errors"
    fi

    if [ -n "$problem" ]; then
      # The next suricata-rules-sync run must fetch and filter the rules again.
      ${pkgs.coreutils}/bin/rm -f ${filterStamp}
      fail "$problem"
    fi
  '';

in
{
  # The settings below were checked against 8.0.7 (stream, flow, HTTP parser;
  # see the comments on each). A flake change that moves the engine fails
  # here.
  assertions = [{
    assertion = config.services.suricata.package.version == "8.0.8";
    message = "Suricata is ${config.services.suricata.package.version}; ids-stack settings are checked against 8.0.8";
  }];

  services.suricata = {
    enable = true;

    # ET Open only: the rule set the router loaded (`update suricata` on VyOS
    # is suricata-update with its default source). The module's default list
    # adds eight more sources; the alert rules and the severity soak were
    # tuned against ET Open.
    enabledSources = [ "et/open" ];

    # Suricata's own event rules for parsers that stay off (the default for
    # both, here and on the router). A rule for a disabled parser cannot be
    # loaded, and the unit's start-up test (`suricata -T`) treats that as
    # fatal: with the eight Modbus rules left in, the service never started.
    # Both parsers are still off by default in 8.0.8 and both groups still
    # fail `-T` there; 8.0's new event groups (ldap, mdns, pgsql, pop3,
    # snmp, websocket, bittorrent) load, and its suricata-update does not
    # fetch them anyway.
    disabledRules = [
      "group:dnp3-events.rules"
      "group:modbus-events.rules"
      # Engine-event rules new in 8.0 that only add noise on this mirror
      # (measured 2026-12-05 in the first 15 minutes on 8.0.8): HTTP response
      # and request header repetition (192 and 27 alerts a minute, ordinary
      # web traffic) and unknown ethertype (52 a minute, frames the mirror
      # carries that are not IP). Every other 8.0 event rule stays on.
      "2221036"
      "2221035"
      "2200121"
      # Progress MOVEit File Transfer Stage 4 (CVE-2023-34362, Windows IIS/.NET):
      # Aether runs no MOVEit, and OpenWebUI's chat-folders API
      # (GET /api/v1/folders/ and /api/v1/folders/shared on openwebui.home.shdr.ch
      # and ai.shdr.ch) trips this rule (measured 2026-12-08: 92 hits/24h).
      "2046195"
    ];

    settings = {
      # HOME_NET keeps the module default (10/8, 172.16/12, 192.168/16), the
      # same three ranges the router declared.
      threshold-file = "${thresholdFile}";

      af-packet = [
        {
          interface = "ens19";
          cluster-id = 99;
          # cluster_qm (PACKET_FANOUT_QM) pins each NIC RX queue to its worker
          # thread, eliminating cross-thread TCP flow splits (398k
          # tcp_packets_on_wrong_thread under cluster_flow, SG-M4).
          cluster-type = "cluster_qm";
          defrag = true;
          tpacket-v3 = true;
          # Room for bursts on the mirror (the router playbook set the same).
          ring-size = 16384;
          # The mirror copies same-host VM frames before their offloaded TCP
          # checksums exist (measured for Zeek on 2026-09-14, see zeek.nix).
          # With validation on, those packets are dropped without a trace.
          checksum-checks = false;
          bpf-filter = ens19BpfFilter;
        }
      ];

      # The stock suricata.yaml's values for stream, flow and HTTP parsing.
      # The module builds the config from these settings alone, so whatever
      # is left out falls back to the engine's built-in value, and several of
      # those are not the stock ones (src/stream-tcp.c, src/stream-tcp.h,
      # src/app-layer-htp.h, src/flow-private.h; the same in 7.0.10 and
      # 8.0.7): reassembly depth is unlimited instead of 1 MiB, HTTP bodies
      # are inspected up to 4 KiB instead of 100 KiB, TCP flows time out
      # after 300 s instead of 600 s, and TCP urgent data is handled inline
      # instead of out-of-band.
      # Without the depth, the first 30 minutes here (2026-12-05) reassembled
      # every large download in full: 44,000 segments were refused at the
      # reassembly memory cap, 4% of packets were dropped at capture, and 23
      # flows produced 400,000 stream-event alerts.
      stream = {
        memcap = "256mb";
        # See checksum-checks above.
        checksum-validation = false;
        reassembly = {
          memcap = "512mb";
          depth = "1mb";
          toserver-chunk-size = 2560;
          toclient-chunk-size = 2560;
          randomize-chunk-size = true;
          # Stock since 8.0 (commented out in 7.0's file). The built-in
          # default, inline, leaves the CVE-2024-55629 evasion open; 8.0.8
          # fixes that default (#8990), 8.0.7 needs it set.
          urgent = {
            policy = "oob";
            oob-limit-policy = "drop";
          };
        };
      };
      flow = {
        memcap = "128mb";
        hash-size = 65536;
        prealloc = 10000;
        emergency-recovery = 30;
      };
      flow-timeouts = {
        default = {
          new = 30;
          established = 300;
          closed = 0;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-closed = 0;
          emergency-bypassed = 50;
        };
        tcp = {
          new = 60;
          established = 600;
          closed = 60;
          bypassed = 100;
          emergency-new = 5;
          emergency-established = 100;
          emergency-closed = 10;
          emergency-bypassed = 50;
        };
        udp = {
          new = 30;
          established = 300;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-bypassed = 50;
        };
        icmp = {
          new = 30;
          established = 300;
          bypassed = 100;
          emergency-new = 10;
          emergency-established = 100;
          emergency-bypassed = 50;
        };
      };
      app-layer.protocols.http = {
        enabled = "yes";
        # 8.0 replaced the libhtp C library with a Rust port built into
        # Suricata; the configuration keeps the libhtp.* names and keys
        # (src/app-layer-htp.c in 8.0.7).
        libhtp.default-config = {
          personality = "IDS";
          request-body-limit = "100kb";
          response-body-limit = "100kb";
          request-body-minimal-inspect-size = "32kb";
          request-body-inspect-window = "4kb";
          response-body-minimal-inspect-size = "40kb";
          response-body-inspect-window = "16kb";
          response-body-decompress-layer-limit = 2;
          http-body-inline = "auto";
          double-decode-path = false;
          double-decode-query = false;
        };
      };

      # The ClickHouse tls view reads ja3/ja3s.
      app-layer.protocols.tls = {
        enabled = "yes";
        ja3-fingerprints = "yes";
      };

      outputs = [
        {
          eve-log = {
            enabled = true;
            filetype = "regular";
            # Match Zeek's CommunityID::seed = 0 (metatron.zeek) so alert and
            # TLS rows join 1:1 with zeek.conn on community_id.
            community-id = true;
            community-id-seed = 0;
            # One file an hour; suricata-log-cleanup below removes old ones.
            filename = "eve-%Y-%m-%d-%H.json";
            rotate-interval = "hour";
            # The event types the typed ClickHouse tables and dashboards
            # consume. Keep flow for the pipeline stall check and
            # alert/anomaly/drop for security evidence. Do not enable netflow:
            # it duplicates flow records. dns uses 8.0's default format,
            # version 3 (queries[] instead of a top-level rrname; responses
            # logged from the responder's side); the ClickHouse dns view
            # reads both layouts.
            types = [
              { alert.tagged-packets = true; }
              "anomaly"
              "drop"
              "flow"
              "dns"
              { http.extended = true; }
              { tls.extended = true; }
            ];
          };
        }
      ];
    };
  };

  # Upstream nixpkgs 26.11 `services.suricata` only exposes `disabledRules` and
  # `dropRules` (no `modifyRules` or `localRules` option). Extend the
  # suricata-update command to pass `--modify-conf` and `--local` atomically so
  # the flowbit setter (sid:9000001) and the four `flowbits:isnotset` checks
  # always land in /var/lib/suricata/rules/suricata.rules together.
  systemd.services.suricata-update.script = lib.mkForce ''
    ${lib.concatMapStringsSep "\n" (
      src: "${suricataUpdatePython.interpreter} ${suricataPkg}/bin/suricata-update enable-source ${src}"
    ) cfg.enabledSources}
    ${suricataUpdatePython.interpreter} ${suricataPkg}/bin/suricata-update update-sources
    ${suricataUpdatePython.interpreter} ${suricataPkg}/bin/suricata-update update \
      --suricata-conf ${cfg.configFile} --no-test \
      --disable-conf ${disableConf} \
      --drop-conf ${dropConf} \
      --modify-conf ${modifyConf} \
      --local ${localRules} \
      && ${pkgs.coreutils}/bin/printf '%s\n' ${lib.escapeShellArg filterRev} > ${filterStamp}
  '';

  # Re-run suricata-update on live `nixos-rebuild switch` whenever our
  # declarative rule filters change (suricata-update.service has
  # RemainAfterExit=false so its 24h timer keeps firing, which means
  # switch-to-configuration would otherwise leave suricata.rules stale until
  # the next daily tick). On fresh boot, suricata-update already wrote
  # `filterStamp`, so this exits immediately without a duplicate fetch.
  systemd.services.suricata-rules-sync = {
    description = "Re-apply declarative Suricata rule filters on config change";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "suricata-update.service" ];
    before = [ "suricata.service" ];
    restartTriggers = filterFiles;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "suricata-rules-sync" ''
        set -euo pipefail
        if [ "$(${pkgs.coreutils}/bin/cat ${filterStamp} 2>/dev/null || true)" = ${lib.escapeShellArg filterRev} ]; then
          exit 0
        fi
        ${pkgs.systemd}/bin/systemctl start suricata-update.service
      '';
    };
  };

  # Capture starts once the mirror interface is up and promiscuous. The start
  # job ends only when suricataReady accepts the engine, so a switch that leaves
  # no working IDS fails and Yuba rolls it back.
  systemd.services.suricata = {
    after = [ "zeek-interface-setup.service" ];
    # suricata-rules-sync must be in the same transaction for its `before` to
    # order the two restarts of a filter change.
    wants = [ "zeek-interface-setup.service" "suricata-rules-sync.service" ];
    restartTriggers = filterFiles;
    serviceConfig = {
      ExecStartPre = lib.mkForce [ ]; # upstream's `suricata -T`; see suricataReady
      ExecStartPost = "+${suricataReady}";
      # Applies to each start step: it must outlast the 120 s readiness limit so
      # the script reports the failure itself.
      TimeoutStartSec = 150;
    };
  };

  # EVE JSON to the monitoring stack. Same record shape the router's collector
  # sent: json_parser puts the EVE fields into log attributes, nested objects
  # arrive in ClickHouse as JSON strings.
  aether.otel-agent.jsonFilelogs.suricata = {
    include = [ "/var/log/suricata/eve-*.json" ];
    timestampField = "timestamp";
    timestampLayoutType = "gotime";
    timestampLayout = "2006-01-02T15:04:05.000000-0700";
    resourceAttributes."log.source" = "suricata";
    # Wait while the pipeline refuses data; the EVE files are the buffer.
    retryOnFailure = { enabled = true; max_elapsed_time = 0; };
  };

  # Engine counters (capture drops, alert rate, rules loaded) as metrics. The
  # router's exporter used to publish these as vyos_suricata_*; Suricata itself
  # only offers them on its command socket.
  systemd.services.suricata-exporter =
    let
      captureInterface = (builtins.head config.services.suricata.settings.af-packet).interface;
    in
    {
      description = "Suricata counters as Prometheus metrics";
      wantedBy = [ "multi-user.target" ];
      after = [ "suricata.service" ];
      serviceConfig = {
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "${./suricata-exporter.py}"
          "--socket ${config.services.suricata.settings.unix-command.filename}"
          "--interface ${lib.escapeShellArg captureInterface}"
          "--listen-address 0.0.0.0"
          "--listen-port ${toString metricsPort}"
        ];
        # The command socket is mode 0660, owned by Suricata's user.
        User = config.services.suricata.settings.run-as.user;
        Group = config.services.suricata.settings.run-as.group;
        Restart = "always";
        RestartSec = 5;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        # AF_NETLINK reads per-queue packet counts via netdev qstats (no capability needed).
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_NETLINK" ];
        MemoryMax = "64M";
      };
    };
  aether.otel-agent.prometheusScrapeConfigs = [
    { job_name = "suricata"; scrape_interval = "30s"; targets = [ "127.0.0.1:${toString metricsPort}" ]; }
  ];

  # Allow management-stack (VLAN 2) to scrape Suricata metrics while keeping
  # the port closed to the rest of the network. Uses extraCommands because
  # ids-stack runs the default iptables firewall backend (extraInputRules only
  # applies when networking.nftables.enable = true).
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s ${facts.vm.management_stack.ip.vyos} --dport ${toString metricsPort} -j nixos-fw-accept
  '';
  networking.firewall.extraStopCommands = ''
    iptables -D nixos-fw -p tcp -s ${facts.vm.management_stack.ip.vyos} --dport ${toString metricsPort} -j nixos-fw-accept || true
  '';

  # The OTel agent ingests within seconds; a day of files is the buffer for a
  # collector outage.
  systemd.services.suricata-log-cleanup = {
    description = "Clean up old Suricata EVE files";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.findutils}/bin/find /var/log/suricata -name 'eve-*.json' -mmin +1440 -delete";
    };
  };
  systemd.timers.suricata-log-cleanup = {
    description = "Timer for Suricata EVE cleanup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };
}
