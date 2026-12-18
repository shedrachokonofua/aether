# Keycloak (NixOS LXC on oracle): single sign-on for the whole estate.
#
# Replaces the Fedora container CT 1023, which ran the upstream 26.6.4
# tarball on its embedded H2 file database (db=dev-file). This guest runs the
# same release through the NixOS module, on a local PostgreSQL.
#
# Keycloak is reached only through Caddy on the home gateway (auth.shdr.ch,
# internal and public; the public path blocks /admin and the master realm).
# Its issuer, keys, client secrets and user ids are data in the database, not
# configuration here: the move carries them over by a full CLI export of a
# stopped copy of the H2 database (keycloak-h2-export), an import into
# PostgreSQL (keycloak-import) and a row copy of what the export leaves out:
# sessions, events, revoked tokens (keycloak-carry-sessions).
#
# Secrets Flow:
# - tofu (random_password, SOPS) -> OpenBao kv/aether/keycloak -> vault-agent
#   -> /run/secrets/. The database password is also kept on disk
#   (/var/lib/keycloak-secrets, root 0600) so that single sign-on comes back
#   after a reboot even when OpenBao or the machine certificate is not
#   available yet; the database it unlocks is on the same disk.
#
# The container does not update or reboot itself (the Fedora one ran
# dnf-automatic with reboot=when-needed at 05:00).
{ config, lib, pkgs, modulesPath, facts, ... }:

let
  vm = facts.vm.keycloak;
  ports = vm.ports;
  homeGateway = facts.vm.home_gateway_stack.ip;

  # Build-time options, persisted by `kc.sh build` (the Fedora guest's
  # `kc.sh show-config` lists the same four as "Persisted").
  features = [
    "token-exchange:v1"
    "admin-fine-grained-authz:v1"
    "client-auth-federated:v1"
    "kubernetes-service-accounts:v1"
  ];

  logDir = "/var/log/keycloak";
  migrationDir = "/var/lib/keycloak-migration";
  dbPasswordKept = "/var/lib/keycloak-secrets/db-password";

  secret = field: ''{{ with secret "kv/data/aether/keycloak" }}{{ .Data.data.${field} }}{{ end }}'';

  pg = config.services.postgresql.package;

  # Exits 0 when the database already holds the realms. Keycloak must never
  # start on an empty database: it would create a new master realm with new
  # keys and a bootstrap admin, which is a different identity provider.
  realmsPresent = pkgs.writeShellScript "keycloak-realms-present" ''
    for _ in $(seq 1 60); do
      ${pg}/bin/pg_isready -q -h /run/postgresql && break
      sleep 1
    done
    out=$(${pkgs.util-linux}/bin/runuser -u postgres -- \
      ${pg}/bin/psql -d keycloak -tAc "SELECT 1 FROM realm WHERE name = 'aether'" 2>/dev/null || true)
    [ "$out" = "1" ]
  '';

  featureList = lib.concatStringsSep "," features;

  # The same release, built for one database vendor, for the one-off
  # migration commands below. Nothing runs these as a service.
  kcFor = name: conf: config.services.keycloak.package.override {
    confFile = pkgs.writeText "keycloak-${name}.conf" conf;
  };
  keycloakH2 = kcFor "h2" ''
    db=dev-file
    features=${featureList}
    hostname=https://auth.shdr.ch
  '';
  keycloakPg = kcFor "postgres" ''
    db=postgres
    features=${featureList}
    hostname=https://auth.shdr.ch
  '';

  # Sets up a throwaway KC_HOME_DIR for a build, as the service unit does.
  kcHome = build: ''
    home=$(mktemp -d)
    trap 'rm -rf "$home"' EXIT
    mkdir -p "$home/conf" "$home/data"
    ln -s ${build}/lib "$home/lib"
    ln -s ${build}/providers "$home/providers"
    ln -s ${build}/themes "$home/themes"
    install -m 0600 ${build}/conf/keycloak.conf "$home/conf/keycloak.conf"
    export KC_HOME_DIR=$home KC_CONF_DIR=$home/conf
    export JAVA_OPTS_KC_HEAP="-Xms256m -Xmx1024m"
  '';

  # keycloak-h2-export <dir with keycloakdb.mv.db> <output dir>
  # Full export (realms, clients with secrets, keys, users with credentials)
  # of a COPY of the Fedora guest's H2 database. Nothing may be running
  # against that copy.
  h2Export = pkgs.writeShellApplication {
    name = "keycloak-h2-export";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      umask 077 # the export holds private keys, client secrets and password hashes
      src=$(realpath "$1")
      out=$2
      [ -f "$src/keycloakdb.mv.db" ] || { echo "no keycloakdb.mv.db in $src" >&2; exit 1; }
      [ ! -e "$out" ] || [ -z "$(ls -A "$out")" ] || { echo "$out is not empty" >&2; exit 1; }
      mkdir -p "$out"
      ${kcHome keycloakH2}
      ${keycloakH2}/bin/kc.sh export --optimized \
        --db-url "jdbc:h2:file:$src/keycloakdb;NON_KEYWORDS=VALUE" \
        --dir "$out" --users realm_file
      ls -l "$out"
    '';
  };

  # keycloak-import <export dir>
  # Imports a full export into the local PostgreSQL database, which must not
  # hold the realms yet (keycloakPostgreSQLInit has created it empty). Keycloak
  # must be stopped. No bootstrap admin is created: the master realm, with
  # its admin user, comes from the export.
  kcImport = pkgs.writeShellApplication {
    name = "keycloak-import";
    runtimeInputs = [ pkgs.coreutils pkgs.systemd ];
    text = ''
      umask 077
      dir=$(realpath "$1")
      ls "$dir"/master-realm.json "$dir"/aether-realm.json >/dev/null
      if systemctl is-active --quiet keycloak.service; then
        echo "stop keycloak.service first" >&2; exit 1
      fi
      if ${realmsPresent}; then
        echo "the database already holds the realms; refusing to import" >&2; exit 1
      fi
      systemctl start keycloak-db-password.service keycloakPostgreSQLInit.service
      ${kcHome keycloakPg}
      unset KC_BOOTSTRAP_ADMIN_USERNAME KC_BOOTSTRAP_ADMIN_PASSWORD
      KC_DB_PASSWORD=$(cat ${dbPasswordKept})
      export KC_DB_PASSWORD KC_DB_USERNAME=keycloak KC_DB_URL_HOST=localhost KC_DB_URL_DATABASE=keycloak
      ${keycloakPg}/bin/kc.sh import --optimized --dir "$dir" --override false
    '';
  };

  # keycloak-carry-sessions <dir with keycloakdb.mv.db>
  # Copies what a realm export leaves out (Keycloak documents: persisted
  # sessions, user and admin events, revoked tokens) row for row from the H2
  # copy into PostgreSQL, after the import and with Keycloak stopped. Realm,
  # user and client ids are preserved by the import, so these rows stay valid:
  # online and offline sessions (refresh and offline tokens) keep working.
  # H2_USER/H2_PASSWORD: the H2 database's credentials; dev-file sets none
  # (empty worked in the rehearsal on nix-builder, 2026-12-04).
  carrySessions = pkgs.writeShellApplication {
    name = "keycloak-carry-sessions";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.util-linux pkgs.systemd pg pkgs.jre_headless ];
    text = ''
      src=$(realpath "$1")
      [ -f "$src/keycloakdb.mv.db" ] || { echo "no keycloakdb.mv.db in $src" >&2; exit 1; }
      if systemctl is-active --quiet keycloak.service; then
        echo "stop keycloak.service first" >&2; exit 1
      fi
      h2jar=$(find ${keycloakH2}/lib/lib/main -name 'com.h2database.h2-*.jar' | head -n1)
      umask 077
      work=$(mktemp -d)
      chmod 0711 "$work" # psql reads the files as postgres
      trap 'rm -rf "$work"' EXIT
      psqlk() { runuser -u postgres -- psql -d keycloak -v ON_ERROR_STOP=1 "$@"; }
      for t in offline_user_session offline_client_session revoked_token event_entity admin_event_entity; do
        cols=$(psqlk -tAc "SELECT string_agg(column_name, ',' ORDER BY ordinal_position) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = '$t'")
        [ -n "$cols" ] || { echo "$t: not in PostgreSQL" >&2; exit 1; }
        have=$(psqlk -tAc "SELECT count(*) FROM $t")
        [ "$have" = "0" ] || { echo "$t: already has $have rows, not copying" >&2; exit 1; }
        java -cp "$h2jar" org.h2.tools.Shell \
          -url "jdbc:h2:file:$src/keycloakdb;NON_KEYWORDS=VALUE;ACCESS_MODE_DATA=r" \
          -user "''${H2_USER:-}" -password "''${H2_PASSWORD:-}" \
          -sql "CALL CSVWRITE('$work/$t.csv', 'SELECT ''${cols^^} FROM ''${t^^}', 'charset=UTF-8')" >/dev/null
        chown postgres "$work/$t.csv"
        psqlk -c "\\copy $t ($cols) FROM '$work/$t.csv' WITH (FORMAT csv, HEADER true)"
        echo "$t: $(psqlk -tAc "SELECT count(*) FROM $t") rows"
      done
    '';
  };
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
    ../../modules/openbao-agent.nix
  ];

  networking.hostName = lib.mkOverride 10 vm.name;
  networking.nameservers = [ vm.gateway ];
  services.resolved.settings.Resolve.FallbackDNS = [ ];

  # The machine certificate is pushed in by the provisioning playbook
  # (ansible/playbooks/keycloak/provision_nixos_lxc.yml); this keeps it
  # renewed. Reissue after a long outage: task configure:keycloak-cert.
  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };

  aether.openbao-agent = {
    enable = true;
    templates."keycloak-db-password" = {
      contents = secret "db_password";
      noNewline = true;
      perms = "0400";
    };
    # Not read by the running service. Kept for lost-admin recovery
    # (kc.sh bootstrap-admin) and an import into an empty database.
    templates."keycloak-bootstrap-admin.env" = {
      contents = ''
        KC_BOOTSTRAP_ADMIN_USERNAME=${secret "bootstrap_admin_user"}
        KC_BOOTSTRAP_ADMIN_PASSWORD=${secret "bootstrap_admin_password"}
      '';
      perms = "0400";
    };
  };

  # vault-agent renders a few seconds after it starts; this waits for the
  # password and keeps a copy for boots without OpenBao.
  systemd.services.keycloak-db-password = {
    description = "Keycloak database password from OpenBao, kept for offline boots";
    wantedBy = [ "multi-user.target" ];
    after = [ "vault-agent.service" ];
    wants = [ "vault-agent.service" ];
    before = [ "keycloakPostgreSQLInit.service" "keycloak.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "keycloak-secrets";
      StateDirectoryMode = "0700";
    };
    script = ''
      rendered=/run/secrets/keycloak-db-password
      kept=${dbPasswordKept}
      for _ in $(seq 1 120); do
        [ -s "$rendered" ] && break
        sleep 1
      done
      if [ -s "$rendered" ]; then
        install -m 0600 "$rendered" "$kept.new"
        mv "$kept.new" "$kept"
      elif [ -s "$kept" ]; then
        echo "OpenBao has not rendered the password; using the kept copy"
      else
        echo "no database password: vault-agent has not rendered it and none is kept" >&2
        exit 1
      fi
    '';
  };

  # --- PostgreSQL -------------------------------------------------------------
  services.postgresql = {
    enable = true;
    # The version Keycloak 26.6 is tested against.
    package = pkgs.postgresql_18;
    enableTCPIP = false; # Keycloak connects over loopback TCP; no remote access
  };

  # Daily logical dump at 01:30, before the 02:00 PBS job that backs up the
  # whole container (vzdump "all", job pbs-backup). PBS keeps the history.
  services.postgresqlBackup = {
    enable = true;
    databases = [ "keycloak" ];
    startAt = "*-*-* 01:30:00";
    location = "/var/backup/postgresql";
    compression = "zstd";
  };

  # --- Keycloak ---------------------------------------------------------------
  users.users.keycloak = {
    isSystemUser = true;
    group = "keycloak";
  };
  users.groups.keycloak = { };

  # The role and database, with the password, exactly as the 25.11 module's
  # keycloakPostgreSQLInit made them (same unit name: keycloak-import starts
  # it). The 26.11 module creates a local database only for a Unix-socket
  # connection with peer authentication (ensureUsers, no password); this
  # guest keeps the loopback TCP connection and password the migration was
  # rehearsed with, so it declares the database itself (createLocally off).
  systemd.services.keycloakPostgreSQLInit = {
    after = [ "postgresql.target" "keycloak-db-password.service" ];
    requires = [ "keycloak-db-password.service" ];
    before = [ "keycloak.service" ];
    bindsTo = [ "postgresql.target" ];
    path = [ pg ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "postgres";
      Group = "postgres";
      LoadCredential = [ "db_password:${dbPasswordKept}" ];
    };
    script = ''
      set -o errexit -o pipefail -o nounset -o errtrace
      shopt -s inherit_errexit

      create_role="$(mktemp)"
      trap 'rm -f "$create_role"' EXIT

      # Single quotes doubled, as SQL string constants need.
      db_password="$(<"$CREDENTIALS_DIRECTORY/db_password")"
      db_password="''${db_password//\'/\'\'}"

      echo "CREATE ROLE keycloak WITH LOGIN PASSWORD '$db_password' CREATEDB" > "$create_role"
      psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='keycloak'" | grep -q 1 || psql -tA --file="$create_role"
      psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'keycloak'" | grep -q 1 || psql -tAc 'CREATE DATABASE "keycloak" OWNER "keycloak"'
    '';
    enableStrictShellChecks = true;
  };

  # Keep upgrades deliberate and take a database backup before activation.
  assertions = [{
    assertion = config.services.keycloak.package.version == "26.8.3";
    message = "Keycloak is ${config.services.keycloak.package.version}; this host is pinned to 26.8.3";
  }];

  services.keycloak = {
    # Drop this override when nixos-26.11 packages the security release.
    package = pkgs.keycloak.overrideAttrs (final: _: {
      version = "26.8.3";
      src = pkgs.fetchzip {
        url = "https://github.com/keycloak/keycloak/releases/download/${final.version}/keycloak-${final.version}.zip";
        hash = "sha256-v/3bse/bIo58lh3h78HAy04I9vMhn0fTlKY2LYyp0Fg=";
      };
    });
    enable = true;
    database = {
      type = "postgresql";
      createLocally = false;
      host = "localhost";
      port = config.services.postgresql.settings.port;
      name = "keycloak";
      username = "keycloak";
      useSSL = false;
      passwordFile = dbPasswordKept;
    };
    settings = {
      # As on the Fedora guest (ansible/playbooks/keycloak/templates/keycloak.conf.j2).
      hostname = "https://auth.shdr.ch";
      hostname-strict = false;
      hostname-backchannel-dynamic = false;
      proxy-headers = "xforwarded";
      # Honour X-Forwarded-* only from Caddy on the home gateway (the only
      # address the firewall below admits). A request that reaches the
      # port from anywhere else cannot choose the client IP in the logs.
      proxy-trusted-addresses = homeGateway;
      http-enabled = true;
      http-host = "0.0.0.0";
      http-port = ports.http;
      https-port = ports.https; # no certificate: nothing listens there
      http-relative-path = "/";
      health-enabled = true;
      metrics-enabled = true;
      cache = "local";
      features = featureList;
      # keycloak.log feeds the "Keycloak Login Failure Burst" alert
      # (ServiceName = 'keycloak', log.file.name = 'keycloak.log').
      log = "console,file";
      log-file = "${logDir}/keycloak.log";
      log-level = "INFO";
      # Realm events (tofu/home/keycloak_events.tf) reach keycloak.log and
      # the journal through the jboss-logging listener, category
      # org.keycloak.events. Successes are DEBUG by default, below the INFO
      # root level, so a LOGIN would never be written; raise them to INFO.
      spi-events-listener--jboss-logging--success-level = "info";
      spi-events-listener--jboss-logging--error-level = "warn";
    };
  };

  systemd.services.keycloak = {
    after = [ "keycloak-db-password.service" "keycloakPostgreSQLInit.service" "postgresql.target" ];
    wants = [ "keycloak-db-password.service" ];
    bindsTo = [ "keycloakPostgreSQLInit.service" "postgresql.target" ];
    environment.JAVA_OPTS_KC_HEAP = "-Xms512m -Xmx1536m";
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      # A static user, so the log directory can be shared with the collector.
      DynamicUser = lib.mkForce false;
      LogsDirectory = "keycloak";
      LogsDirectoryMode = "0750";
      ExecCondition = "+${realmsPresent}";
      Restart = "on-failure";
      RestartSec = "10";
      TimeoutStartSec = "5min";
      # The export/import helpers run kc.sh as root and leave a root-owned
      # /tmp/vertx-cache behind, which the service then cannot write
      # (AccessDeniedException on the 2026-12-05 rehearsal).
      PrivateTmp = true;
    };
  };

  # Group-readable log files, whatever umask Keycloak runs with; the
  # collector reads them as a member of the keycloak group.
  systemd.tmpfiles.rules = [
    "d ${logDir} 0750 keycloak keycloak -"
    "a+ ${logDir} - - - - default:user::rw-,default:group::r--,default:other::---,default:mask::r--"
    "d ${migrationDir} 0700 root root -" # exports hold keys and secrets
    "d /var/backup/postgresql 0700 postgres postgres -"
  ];
  systemd.services.opentelemetry-collector.serviceConfig.SupplementaryGroups = [ "keycloak" ];

  environment.systemPackages = [ h2Export kcImport carrySessions ];

  # --- Telemetry ----------------------------------------------------------------
  aether.otel-agent.filelog.patterns = [ "/var/log/*.log" "${logDir}/*.log" ];
  aether.otel-agent.prometheusScrapeConfigs = [
    { job_name = "keycloak"; targets = [ "localhost:${toString ports.management}" ]; }
  ];

  # --- Firewall -------------------------------------------------------------------
  # HTTP from Caddy on the home gateway only. The management port (health,
  # metrics) stays local: the collector scrapes it over loopback.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s ${homeGateway} --dport ${toString ports.http} -j nixos-fw-accept
  '';
}
