# OpenBao (NixOS LXC on oracle).
#
# Replaces the Fedora LXC 1026 (v2.4.4 from the release tarball, Ansible
# playbooks/openbao). Same version (2.4.4, the build from the flake's 25.11
# `nixpkgs` pin, on the 26.11 module; 26.11 itself has 2.7.3), same Raft
# data, same node id and cluster address, same AWS KMS key.
#
# What this guest holds that nothing else can fetch for it:
#
# - Raft state in /var/lib/openbao/raft (copied from the old node, see
#   ansible/playbooks/openbao/migrate_raft_data.yml).
# - The machine certificate /etc/ssl/certs/machine.crt + /etc/ssl/private/
#   machine.key, CN bao.home.shdr.ch. It is three things at once: the TLS
#   certificate of the listener, the client certificate of vault-agent, and
#   the credential that IAM Roles Anywhere exchanges for AWS credentials to
#   reach the KMS key that unseals OpenBao. No static AWS key exists anywhere.
# - /var/lib/openbao-bootstrap/provisioner-password: the step-ca provisioner
#   password, the same one the Fedora guest keeps in /etc/openbao.d/step. It
#   lets the guest mint a new certificate by itself when the old one has
#   expired (a 24 hour certificate cannot be renewed once expired), so a
#   reboot after a long outage still unseals with nobody present. Both files
#   are placed by provision_nixos_lxc.yml while the old node still serves.
#
# Boot order: openbao-cert-ensure (certificate valid?) -> step-ca-cert-renew,
# openbao (ExecStartPre copies the certificate where the openbao user can read
# it; the KMS seal gets its credentials from openbao-aws-credentials) ->
# vault-agent (cert auth against this very server) -> osqueryd.
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  cfg = config.aether.openbao;
  vm = facts.vm.openbao_next;
  # KMS seal identifiers; kept out of config/vm.yml (see the file).
  aws = builtins.fromJSON (builtins.readFile ../../../../config/openbao-aws.json);

  # The address this server advertises to its own Raft cluster. The stored
  # Raft configuration names openbao-1 at final_ip:8201, so that is what a
  # real node announces. The rehearsal copy announces the build address and
  # is cut off from the live node's cluster port.
  clusterIp = if cfg.rehearsal then vm.ip else vm.final_ip;
  apiAddr = if cfg.rehearsal then "https://${vm.ip}:${toString vm.ports.https}" else facts.infra.openbao_url;

  certName = "bao.home.shdr.ch";
  certSans = [ certName "openbao.home.shdr.ch" "openbao" vm.final_ip vm.ip "localhost" "127.0.0.1" ];

  crt = "/etc/ssl/certs/machine.crt";
  key = "/etc/ssl/private/machine.key";
  caRoot = "/etc/ssl/certs/step-ca-root.crt";
  provisionerPassword = "/var/lib/openbao-bootstrap/provisioner-password";
  tlsDir = "/run/openbao/tls";
  auditLog = "/var/log/openbao/audit.log";

  step = "${pkgs.step-cli}/bin/step";

  # Keeps the machine certificate valid before anything needs it. step-ca
  # refuses to renew an expired certificate, so after a long outage (or a
  # first boot from a stale seed) the only way back is a new certificate from
  # the provisioner. Exit codes of `step certificate needs-renewal`: 0 = needs
  # renewal (expired with --expires-in 0s), 1 = still valid, 2 = error.
  certEnsure = pkgs.writeShellScript "openbao-cert-ensure" ''
    set -u
    if [ -s ${crt} ] && [ -s ${key} ]; then
      ${step} certificate needs-renewal ${crt} --expires-in 0s
      if [ $? -eq 1 ]; then
        echo "machine certificate valid, nothing to do"
        exit 0
      fi
    fi
    if [ ! -s ${provisionerPassword} ]; then
      echo "machine certificate missing or expired and ${provisionerPassword} is absent" >&2
      exit 1
    fi
    set -e
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    ${step} ca certificate ${certName} "$work/machine.crt" "$work/machine.key" \
      --ca-url=${facts.infra.step_ca_internal_url} --root=${caRoot} \
      ${lib.concatMapStringsSep " " (s: "--san=${s}") certSans} \
      --provisioner=machine-bootstrap \
      --provisioner-password-file=${provisionerPassword} --force
    install -d -m 0755 /etc/ssl/certs
    install -d -m 0700 /etc/ssl/private
    install -m 0600 "$work/machine.key" ${key}
    install -m 0644 "$work/machine.crt" ${crt}
    echo "issued a new machine certificate"
  '';

  # Copies the certificate where the openbao user can read it and splits the
  # bundle for the signing helper (leaf, and the intermediates it must send).
  # Runs as root before every start and before every reload, so a renewed
  # certificate reaches both the listener and the credential process.
  tlsSync = pkgs.writeShellScript "openbao-tls-sync" ''
    set -eu
    install -d -m 0700 -o openbao -g openbao ${tlsDir}
    tmp=$(mktemp -d ${tlsDir}/.sync.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    ${pkgs.gawk}/bin/awk -v leaf="$tmp/leaf.crt" -v chain="$tmp/chain.crt" \
      '/-----BEGIN CERTIFICATE-----/ { n++ } n == 1 { print > leaf } n > 1 { print > chain }' ${crt}
    if [ ! -s "$tmp/leaf.crt" ] || [ ! -s "$tmp/chain.crt" ]; then
      echo "${crt} must hold the leaf and the intermediate" >&2
      exit 1
    fi
    cp ${crt} "$tmp/tls.crt"
    cp ${key} "$tmp/tls.key"
    chown openbao:openbao "$tmp"/*
    chmod 0600 "$tmp"/*
    mv -f "$tmp"/leaf.crt "$tmp"/chain.crt "$tmp"/tls.crt "$tmp"/tls.key ${tlsDir}/
  '';

  # The KMS seal's credential chain is: environment, shared credentials file,
  # web identity, then the SDK's "remote" provider (container credentials URL,
  # else instance metadata at 169.254.169.254). It does not run
  # `credential_process`, and it does not honour a relocated metadata endpoint:
  # both failed with "NoCredentialProviders" on the rehearsal guest
  # (2026-12-04) while the signing helper itself returned credentials.
  # So a socket-activated unit answers the container-credentials URL on
  # loopback: each request runs the helper with the machine certificate, and
  # the SDK asks again before the session expires. Nothing is stored.
  awsCredsPort = 9911;
  awsCredsServe = pkgs.writeShellScript "openbao-aws-credentials" ''
    set -eu
    # Read the request head; the path is not used (one answer, loopback only).
    while IFS= read -r line; do
      line=''${line%$'\r'}
      [ -z "$line" ] && break
    done
    d=$(${pkgs.coreutils}/bin/mktemp -d /run/openbao-aws/req.XXXXXX)
    trap '${pkgs.coreutils}/bin/rm -rf "$d"' EXIT
    ${pkgs.gawk}/bin/awk -v leaf="$d/leaf.crt" -v chain="$d/chain.crt" \
      '/-----BEGIN CERTIFICATE-----/ { n++ } n == 1 { print > leaf } n > 1 { print > chain }' ${crt}
    if body=$(${pkgs.aws-signing-helper}/bin/aws_signing_helper credential-process \
        --certificate "$d/leaf.crt" --private-key ${key} --intermediates "$d/chain.crt" \
        --trust-anchor-arn ${aws.trust_anchor_arn} --profile-arn ${aws.profile_arn} --role-arn ${aws.role_arn} 2>/dev/null \
        | ${pkgs.jq}/bin/jq -ce '{AccessKeyId, SecretAccessKey, Token: .SessionToken, Expiration}'); then
      printf 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' "''${#body}" "$body"
    else
      printf 'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
    fi
  '';
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../../modules/base.nix
    ../../../modules/step-ca-cert.nix
    ../../../modules/openbao-agent.nix
    ../../../modules/osquery-agent.nix
  ];

  options.aether.openbao = {
    rehearsal = lib.mkEnableOption ''
      rehearsal build: the server advertises the build address instead of the
      live cluster address, and outgoing traffic to the live node's cluster
      port is rejected, so a copy of the Raft data cannot reach the live
      cluster
    '';
    shipAudit = lib.mkEnableOption "shipping the audit log to ClickHouse through the OTel agent (about 440 MB a day)";
  };

  config = {
    # Exactly the release the Fedora guest runs: no older, and no upgrade as
    # part of the move. A flake update that moves the pin fails here.
    assertions = [{
      assertion = config.services.openbao.package.version == "2.4.4";
      message = "OpenBao is ${config.services.openbao.package.version}, the Fedora guest runs 2.4.4";
    }];

    # The rehearsal build has its own name so that Fleet and the OTel agent do
    # not mix it up with the Fedora guest, which is still called "openbao".
    networking.hostName = lib.mkOverride 10 (if cfg.rehearsal then "openbao-next" else "openbao");
    networking.nameservers = [
      vm.gateway
      facts.vm.adguard.ip
      facts.vm.adguard_secondary.ip
    ];

    # --- Accounts --------------------------------------------------------------
    # uid/gid 996 as on the Fedora guest, so the copied Raft files keep their
    # owner.
    users.groups.openbao.gid = 996;
    users.users.openbao = {
      isSystemUser = true;
      uid = 996;
      group = "openbao";
      home = "/var/lib/openbao";
    };

    # --- OpenBao ---------------------------------------------------------------
    services.openbao = {
      enable = true;
      settings = {
        ui = true;
        log_level = "info";
        log_format = "json";

        storage.raft = {
          path = "/var/lib/openbao/raft";
          node_id = "openbao-1";
        };

        listener.tcp = {
          type = "tcp";
          address = "0.0.0.0:${toString vm.ports.https}";
          cluster_address = "0.0.0.0:${toString vm.ports.cluster}";
          tls_cert_file = "${tlsDir}/tls.crt";
          tls_key_file = "${tlsDir}/tls.key";
          tls_client_ca_file = caRoot;
          tls_min_version = "tls12";
        };

        cluster_addr = "https://${clusterIp}:${toString vm.ports.cluster}";
        api_addr = apiAddr;

        seal.awskms = {
          region = aws.region;
          kms_key_id = aws.kms_key_id;
        };

        telemetry = {
          disable_hostname = true;
          prometheus_retention_time = "30s";
        };

        # Declared here because OpenBao refuses audit devices created through
        # the API (since 2.3.2). Applied at start and on SIGHUP. One JSON line
        # per request and per response, secret values HMAC-hashed.
        audit.file."file" = {
          description = "Audit log to ${auditLog}";
          options = {
            file_path = auditLog;
            mode = "0640";
          };
        };
      };
    };

    systemd.services.openbao = {
      after = [ "network-online.target" "openbao-cert-ensure.service" "openbao-aws-credentials.socket" ];
      wants = [ "network-online.target" "openbao-cert-ensure.service" "openbao-aws-credentials.socket" ];
      # Never give up: the unseal depends on step-ca, AWS and DNS, any of which
      # may still be coming up after a power cut.
      startLimitIntervalSec = 0;
      environment = {
        AWS_REGION = aws.region;
        AWS_SHARED_CREDENTIALS_FILE = "/dev/null";
        AWS_CONFIG_FILE = "/dev/null";
        AWS_CONTAINER_CREDENTIALS_FULL_URI = "http://127.0.0.1:${toString awsCredsPort}/credentials";
        AWS_EC2_METADATA_DISABLED = "true";
        HOME = "/var/lib/openbao";
      };
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "openbao";
        Group = "openbao";
        PrivateUsers = lib.mkForce false;
        RestartSec = 10;
        LimitNOFILE = 65536;
        ExecStartPre = [ "+${tlsSync}" ];
        ExecReload = lib.mkForce [
          "+${tlsSync}"
          "${pkgs.coreutils}/bin/kill -SIGHUP $MAINPID"
        ];
        # The audit log, and /var/log/openbao for it.
        ReadWritePaths = [ "/var/log/openbao" ];
      };
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/openbao 0700 openbao openbao -"
      "d /var/log/openbao 0750 openbao openbao -"
      "d /var/lib/openbao-bootstrap 0700 root root -"
    ];

    # --- Machine certificate ---------------------------------------------------
    systemd.services.openbao-cert-ensure = {
      description = "Make sure the OpenBao machine certificate is valid";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      before = [ "openbao.service" "step-ca-cert-renew.service" "vault-agent.service" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = certEnsure;
        Restart = "on-failure";
        RestartSec = 30;
      };
    };

    # Session credentials for the KMS seal, from the machine certificate.
    systemd.sockets.openbao-aws-credentials = {
      description = "AWS credentials for the OpenBao KMS seal (loopback)";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = "127.0.0.1:${toString awsCredsPort}";
        Accept = true;
        MaxConnections = 8;
      };
    };
    systemd.services."openbao-aws-credentials@" = {
      description = "AWS credentials for the OpenBao KMS seal (IAM Roles Anywhere)";
      serviceConfig = {
        ExecStart = awsCredsServe;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        RuntimeDirectory = "openbao-aws";
        RuntimeDirectoryPreserve = true;
        RuntimeDirectoryMode = "0700";
        TimeoutStartSec = 30;
      };
    };

    # step-ca-cert-renew restarts these after each renewal (every ~16 hours):
    # a reload, not a restart, so the server is not sealed and restarted for it.
    systemd.services.openbao-cert-reload = {
      description = "Reload OpenBao with the renewed machine certificate";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "openbao-cert-reload" ''
          if ${pkgs.systemd}/bin/systemctl is-active --quiet openbao.service; then
            ${pkgs.systemd}/bin/systemctl reload openbao.service
          fi
        '';
      };
    };
    aether.step-ca-cert = {
      enable = true;
      onRenew = [ "openbao-cert-reload.service" "vault-agent.service" ];
    };
    systemd.services.step-ca-cert-renew = {
      after = [ "openbao-cert-ensure.service" ];
      wants = [ "openbao-cert-ensure.service" ];
    };

    # --- Secrets for the local agents -------------------------------------------
    # vault-agent (osquery enroll secret) authenticates against this server with
    # the machine certificate. It is no dependency of OpenBao.
    aether.openbao-agent.enable = true;
    systemd.services.vault-agent = {
      after = [ "openbao.service" "openbao-cert-ensure.service" ];
      startLimitIntervalSec = 0;
    };
    aether.osquery-agent.enable = true;

    # --- Firewall ----------------------------------------------------------------
    # SSH comes from base.nix. 8201 (Raft) stays closed: there is one node.
    networking.firewall.allowedTCPPorts = [ vm.ports.https ];
    networking.firewall.extraCommands = lib.mkIf cfg.rehearsal ''
      # A copy of the live Raft data lists the live node as openbao-1; never
      # let it talk to the live cluster port.
      iptables -I OUTPUT -d ${vm.final_ip} -p tcp --dport ${toString vm.ports.cluster} -j REJECT
    '';
    networking.firewall.extraStopCommands = lib.mkIf cfg.rehearsal ''
      iptables -D OUTPUT -d ${vm.final_ip} -p tcp --dport ${toString vm.ports.cluster} -j REJECT || true
    '';

    # --- Audit log -----------------------------------------------------------------
    # Daily, 14 kept compressed. SIGHUP (reload) makes the audit device reopen
    # its file.
    services.logrotate.settings."${auditLog}" = {
      frequency = "daily";
      rotate = 14;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      postrotate = "${pkgs.systemd}/bin/systemctl reload openbao.service";
    };

    # The collector reads the audit file through the openbao group.
    systemd.services.opentelemetry-collector.serviceConfig = {
      SupplementaryGroups = [ "openbao" ];
      # Bound as on the Fedora guest: a collector restart is preferable to
      # starving OpenBao.
      MemoryMax = "384M";
    };
    systemd.services.opentelemetry-collector.environment.GOMEMLIMIT = "256MiB";
    aether.otel-agent.jsonFilelogs = lib.mkIf cfg.shipAudit {
      openbao_audit = {
        include = [ auditLog ];
        timestampField = "time";
        timestampLayoutType = "gotime";
        timestampLayout = "2006-01-02T15:04:05.999999999Z07:00";
        startAt = "end";
        resourceAttributes = { "log.source" = "openbao-audit"; };
      };
    };
  };
}
