# Fleet (osquery manager) with its MySQL and Redis, carried over from
# ansible/playbooks/monitoring_stack/fleet.yml as it is. Self-contained: remove
# the import in default.nix (and kv/aether/monitoring-stack-fleet in tofu) to
# drop it.
#
# Images, tag@digest:
#   fleetdm/fleet v4.96.0  (VM 1003: v4.75.0; single-arch manifest, as published)
#   mysql 8.4.13           8.4 LTS, since 2026-12-05 (from 8.0.46, past end of
#                          life). The newest MySQL Fleet supports: Fleet tests
#                          8.0.44, 8.4.8 and 9.5.0 and calls 9.6+ incompatible.
#                          Accounts use caching_sha2_password (8.4 disables
#                          mysql_native_password). No in-place rollback to 8.0:
#                          restore /var/lib/telemetry/backups/fleet-mysql-pre-8.4-*.sql.
#   redis 7.4.12           index digest of the 2026-11-24 rebuild of 7.4.12
# Fleet's migrations (`fleet prepare db`) have no down path: a rollback is a
# restore of a MySQL dump taken before the upgrade.
# On VM 1003 they share a pod (Fleet on 8084 -> 8080, MySQL and Redis on the
# pod's localhost). Here they use the host network: Fleet listens on 8084
# directly, MySQL and Redis only on 127.0.0.1.
#
# State: /var/lib/fleet/mysql (4.8 GB on VM 1003, volume fleet_mysql_storage)
# and /var/lib/fleet/redis (empty), moved at the switch.
#
# fleet-configure.service is the playbook's API configuration (admin setup,
# enroll secret, file-integrity options, policies, scheduled queries, failing
# policy webhook) and runs after every Fleet start. Not carried: the
# playbook's break-glass recoveries (MySQL root reset with --skip-grant-tables,
# clearing mdm_config_assets after a server key rotation); both stay manual.
{ config, lib, pkgs, facts, ... }:

let
  vm = facts.vm;
  port = vm.monitoring_stack.ports.fleet;
  fleetImage = "docker.io/fleetdm/fleet:v4.96.0@sha256:43462c4d02d7fb147c876eef17d2a0fabb5eb9801e14a13fa0bbf2d4d28042d2";
  kv = field: ''{{ with secret "kv/data/aether/monitoring-stack-fleet" }}{{ .Data.data.${field} }}{{ end }}'';
  ntfyKv = field: ''{{ with secret "kv/data/aether/monitoring-stack-ntfy" }}{{ .Data.data.${field} }}{{ end }}'';

  service = { Restart = "on-failure"; RestartSec = "5"; };

  waitFor = files: pkgs.writeShellScript "wait-for-fleet-secrets" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      ok=1
      for f in ${lib.concatStringsSep " " files}; do [ -s "$f" ] || ok=0; done
      [ "$ok" = 1 ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "Fleet secrets not rendered by vault-agent" >&2
    exit 1
  '';

  fleetEnv = {
    FLEET_MYSQL_ADDRESS = "127.0.0.1:3306";
    FLEET_MYSQL_DATABASE = "fleet";
    FLEET_MYSQL_USERNAME = "fleet";
    FLEET_REDIS_ADDRESS = "127.0.0.1:6379";
  };

  policies = [
    {
      name = "ssh-permit-root-login-disabled";
      description = "SSH root password login is not explicitly enabled";
      query = "SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM augeas WHERE node LIKE '/files/etc/ssh/sshd_config%' AND label = 'PermitRootLogin' AND value = 'yes');";
      platform = "linux";
      critical = false;
    }
    {
      name = "no-world-readable-ssh-private-keys";
      description = "SSH private keys are not world-readable";
      query = "SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM file WHERE (path LIKE '/home/%/.ssh/id_%' OR path LIKE '/root/.ssh/id_%') AND path NOT LIKE '%.pub' AND mode NOT IN ('0600','0400'));";
      platform = "linux";
      critical = false;
    }
    {
      name = "osquery-fim-active";
      description = "osquery file integrity monitoring is active";
      query = "SELECT 1 FROM osquery_events WHERE name = 'file_events' AND active = 1;";
      platform = "linux";
      critical = false;
    }
  ];

  query = name: description: q: interval: logging: {
    inherit name description interval logging;
    query = q;
    platform = "linux";
    observer_can_run = false;
  };
  queries = [
    (query "lab-baseline-listening-ports" "Hourly listening socket inventory" "SELECT * FROM listening_ports;" 3600 "snapshot")
    (query "lab-baseline-users" "Daily local user inventory" "SELECT * FROM users;" 86400 "snapshot")
    (query "lab-baseline-rpm-packages" "Daily RPM package inventory" "SELECT * FROM rpm_packages;" 86400 "snapshot")
    (query "lab-baseline-deb-packages" "Daily Debian package inventory" "SELECT * FROM deb_packages;" 86400 "snapshot")
    (query "lab-baseline-crontab" "Daily cron inventory" "SELECT * FROM crontab;" 86400 "snapshot")
    (query "lab-baseline-authorized-keys" "Daily SSH authorized key inventory" "SELECT * FROM authorized_keys;" 86400 "snapshot")
    (query "lab-baseline-file-events" "Differential file integrity events" "SELECT * FROM file_events;" 300 "differential")
  ];

  agentOptions = {
    agent_options.config = {
      options = { disable_events = false; enable_file_events = true; };
      file_paths = {
        etc = [ "/etc/%%" ];
        ssh = [ "/root/.ssh/%%" "/home/%/.ssh/%%" "/Users/%/.ssh/%%" ];
        localbin = [ "/usr/local/bin/%%" ];
        credentials = [
          "/root/.aws/%%"
          "/home/%/.aws/%%"
          "/Users/%/.aws/%%"
          "/root/.kube/%%"
          "/home/%/.kube/%%"
          "/Users/%/.kube/%%"
          "/home/%/.aether-toolbox/%%"
          "/Users/%/.aether-toolbox/%%"
          "/home/%/.config/sops/%%"
          "/Users/%/.config/sops/%%"
          "/root/.docker/config.json"
          "/home/%/.docker/config.json"
          "/Users/%/.docker/config.json"
          "/home/%/.git-credentials"
          "/Users/%/.git-credentials"
          "/home/%/.netrc"
          "/Users/%/.netrc"
        ];
      };
    };
  };

  configure = pkgs.writeShellApplication {
    name = "fleet-configure";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.podman pkgs.coreutils ];
    text = ''
      # shellcheck disable=SC1091
      . /run/secrets/fleet-admin.env
      api="http://127.0.0.1:${toString port}"

      # Reconcile the MySQL credentials from the declared secrets. Same
      # passwords, always with caching_sha2_password: MySQL 8.4 disables
      # mysql_native_password, which every account used until 2026-12-05.
      podman exec -e MYSQL_PWD="$MYSQL_ROOT_PASSWORD" fleet_mysql mysql -h 127.0.0.1 -u root --protocol=tcp -e \
        "CREATE DATABASE IF NOT EXISTS fleet; CREATE USER IF NOT EXISTS 'fleet'@'%' IDENTIFIED WITH caching_sha2_password BY '$MYSQL_PASSWORD'; ALTER USER 'fleet'@'%' IDENTIFIED WITH caching_sha2_password BY '$MYSQL_PASSWORD'; ALTER USER 'root'@'%' IDENTIFIED WITH caching_sha2_password BY '$MYSQL_ROOT_PASSWORD'; ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '$MYSQL_ROOT_PASSWORD'; GRANT ALL PRIVILEGES ON fleet.* TO 'fleet'@'%'; FLUSH PRIVILEGES;"

      for _ in $(seq 60); do
        curl -fsS "$api/healthz" >/dev/null && break
        sleep 5
      done

      # First run only; answers 404/422/500 once set up (the playbook accepts those).
      status=$(jq -n --arg e "$ADMIN_EMAIL" --arg n "$ADMIN_NAME" --arg p "$ADMIN_PASSWORD" \
        '{admin:{email:$e,name:$n,password:$p},org_info:{org_name:"Aether"},server_url:"https://fleet.home.shdr.ch"}' \
        | curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data @- "$api/api/v1/setup")
      if [ "$status" = 422 ]; then echo "Fleet setup validation failed" >&2; exit 1; fi

      token=$(jq -n --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" '{email:$e,password:$p}' \
        | curl -fsS -X POST -H 'Content-Type: application/json' --data @- "$api/api/v1/fleet/login" | jq -r .token)
      call() {
        curl -fsS -X "$1" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' --data @- "$api$2" >/dev/null
      }

      jq -n --arg s "$ENROLL_SECRET" '{spec:{secrets:[{secret:$s}]}}' | call POST /api/v1/fleet/spec/enroll_secret
      call PATCH /api/v1/fleet/config < ${pkgs.writeText "fleet-agent-options.json" (builtins.toJSON agentOptions)}
      call POST /api/v1/fleet/spec/policies < ${pkgs.writeText "fleet-policies.json" (builtins.toJSON { specs = policies; })}
      call POST /api/v1/fleet/spec/queries < ${pkgs.writeText "fleet-queries.json" (builtins.toJSON { specs = queries; })}

      ids=$(curl -fsS -H "Authorization: Bearer $token" "$api/api/v1/fleet/global/policies" \
        | jq -c '[.policies[] | select(.name as $n | ${builtins.toJSON (map (p: p.name) policies)} | index($n)) | .id]')
      if [ "$(echo "$ids" | jq length)" != ${toString (builtins.length policies)} ]; then
        echo "expected ${toString (builtins.length policies)} managed Fleet policies, got $ids" >&2
        exit 1
      fi
      jq -n --argjson ids "$ids" --arg auth "$NTFY_FLEET_AUTH_B64" '{webhook_settings:{failing_policies_webhook:{
          enable_failing_policies_webhook:true,
          destination_url:("http://${vm.notifications_stack.ip}:${toString vm.notifications_stack.ports.ntfy}/security?auth=" + $auth),
          policy_ids:$ids, host_batch_size:0}}}' | call PATCH /api/v1/fleet/config
      echo "fleet configured"
    '';
  };
in
{
  aether.openbao-agent.templates = {
    "fleet-mysql.env" = {
      contents = ''
        MYSQL_ROOT_PASSWORD=${kv "mysql_root_password"}
        MYSQL_DATABASE=fleet
        MYSQL_USER=fleet
        MYSQL_PASSWORD=${kv "mysql_password"}
      '';
      perms = "0400";
    };
    "fleet.env" = {
      contents = ''
        FLEET_MYSQL_PASSWORD=${kv "mysql_password"}
        FLEET_SERVER_PRIVATE_KEY=${kv "server_private_key"}
      '';
      perms = "0400";
      restartServices = [ "fleet.service" ];
    };
    # Shell-sourced by fleet-configure; values are single-quoted.
    "fleet-admin.env" = {
      contents = ''
        MYSQL_ROOT_PASSWORD='${kv "mysql_root_password"}'
        MYSQL_PASSWORD='${kv "mysql_password"}'
        ADMIN_EMAIL='${kv "admin_email"}'
        ADMIN_NAME='${kv "admin_name"}'
        ADMIN_PASSWORD='${kv "admin_password"}'
        ENROLL_SECRET='${kv "enroll_secret"}'
        NTFY_FLEET_AUTH_B64='${ntfyKv "ntfy_fleet_auth_b64"}'
      '';
      perms = "0400";
      restartServices = [ "fleet-configure.service" ];
    };
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/fleet 0755 root root -"
    # The images' mysql and redis users.
    "d /var/lib/fleet/mysql 0750 999 999 -"
    "d /var/lib/fleet/redis 0750 999 999 -"
  ];

  virtualisation.quadlet.containers.fleet-mysql = {
    autoStart = true;
    containerConfig = {
      image = "docker.io/library/mysql:8.4.13@sha256:dda33f32f0a2dce4cdbf3ffc3ea4db2a99d8f3fa4f22ad41986995f5b9fa46e5";
      name = "fleet_mysql";
      environmentFiles = [ "/run/secrets/fleet-mysql.env" ];
      volumes = [ "/var/lib/fleet/mysql:/var/lib/mysql" ];
      exec = "--sql-mode= --bind-address=127.0.0.1 --mysqlx-bind-address=127.0.0.1";
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service // { ExecStartPre = [ "${waitFor [ "/run/secrets/fleet-mysql.env" ]}" ]; };
    unitConfig = {
      Description = "Fleet MySQL";
      After = [ "vault-agent.service" ];
      Wants = [ "vault-agent.service" ];
      StartLimitIntervalSec = 0;
    };
  };

  virtualisation.quadlet.containers.fleet-redis = {
    autoStart = true;
    containerConfig = {
      image = "docker.io/library/redis:7.4.12@sha256:6b645a37f49b0546582468706b32e71a8b7fbb5ba4583d0f9e27a8004716b738";
      name = "fleet_redis";
      volumes = [ "/var/lib/fleet/redis:/data" ];
      exec = "redis-server --bind 127.0.0.1 --protected-mode yes";
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service;
    unitConfig.Description = "Fleet Redis";
  };

  virtualisation.quadlet.containers.fleet = {
    autoStart = true;
    containerConfig = {
      image = fleetImage;
      name = "fleet";
      environments = fleetEnv // {
        FLEET_SERVER_ADDRESS = "0.0.0.0:${toString port}";
        FLEET_SERVER_TLS = "false";
        FLEET_LOGGING_JSON = "true";
      };
      environmentFiles = [ "/run/secrets/fleet.env" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = service // {
      ExecStartPre = [
        "${waitFor [ "/run/secrets/fleet.env" ]}"
        # The playbook's `fleet prepare db` (idempotent schema migrations).
        "${pkgs.podman}/bin/podman run --rm --network=host --env-file /run/secrets/fleet.env ${lib.concatStrings (lib.mapAttrsToList (k: v: "-e ${k}=${v} ") fleetEnv)}${fleetImage} fleet prepare db"
      ];
    };
    unitConfig = {
      Description = "Fleet";
      After = [ "vault-agent.service" "fleet-mysql.service" "fleet-redis.service" ];
      Wants = [ "vault-agent.service" "fleet-mysql.service" "fleet-redis.service" ];
      StartLimitIntervalSec = 0;
    };
  };

  systemd.services.fleet-configure = {
    description = "Fleet API configuration (fleet.yml)";
    wantedBy = [ "fleet.service" ];
    after = [ "fleet.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${configure}/bin/fleet-configure";
      Restart = "on-failure";
      RestartSec = "30s";
    };
    unitConfig.StartLimitIntervalSec = 0;
  };
}
