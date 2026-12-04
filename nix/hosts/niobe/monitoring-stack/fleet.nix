# Fleet (osquery manager) with its MySQL and Redis, carried over from
# ansible/playbooks/monitoring_stack/fleet.yml as it is. Self-contained: remove
# the import in default.nix (and kv/aether/monitoring-stack-fleet in tofu) to
# drop it.
#
# The images VM 1003 runs, by digest:
#   fleetdm/fleet v4.75.0   image ID 7cebf9688f93 (nixpkgs has 4.76.1: an upgrade)
#   mysql 8.0.46            image ID 6cd09145362d (nixos-25.11: 8.0.44)
#   redis 7.4.12            image ID bb8953020f65 (nixos-25.11: 8.2)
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
  fleetImage = "docker.io/fleetdm/fleet@sha256:c4753af1a616e592b75bdd814cbaa5cfb1783ff267caf7213ceac15f58f5c556";
  kv = field: ''{{ with secret "kv/data/aether/monitoring-stack-fleet" }}{{ .Data.data.${field} }}{{ end }}'';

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
        ssh = [ "/root/.ssh/%%" "/home/%/.ssh/%%" ];
        localbin = [ "/usr/local/bin/%%" ];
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

      # Reconcile the MySQL credentials from the declared secrets.
      podman exec -e MYSQL_PWD="$MYSQL_ROOT_PASSWORD" fleet_mysql mysql -h 127.0.0.1 -u root --protocol=tcp -e \
        "CREATE DATABASE IF NOT EXISTS fleet; CREATE USER IF NOT EXISTS 'fleet'@'%' IDENTIFIED BY '$MYSQL_PASSWORD'; ALTER USER 'fleet'@'%' IDENTIFIED BY '$MYSQL_PASSWORD'; GRANT ALL PRIVILEGES ON fleet.* TO 'fleet'@'%'; FLUSH PRIVILEGES;"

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
      jq -n --argjson ids "$ids" '{webhook_settings:{failing_policies_webhook:{
          enable_failing_policies_webhook:true,
          destination_url:"http://${vm.notifications_stack.ip}:${toString vm.notifications_stack.ports.ntfy}/security",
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
      '';
      perms = "0400";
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
      image = "docker.io/library/mysql@sha256:62fb722c78b24245ddff1796a0fcee4a49cc5b87e0aaaf20c92d1da9e0a2497b";
      name = "fleet_mysql";
      environmentFiles = [ "/run/secrets/fleet-mysql.env" ];
      volumes = [ "/var/lib/fleet/mysql:/var/lib/mysql" ];
      exec = "--default-authentication-plugin=mysql_native_password --sql-mode= --bind-address=127.0.0.1 --mysqlx-bind-address=127.0.0.1";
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
      image = "docker.io/library/redis@sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446";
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
