# ClickHouse: the single telemetry store.
#
# The official image, 26.8 LTS (server 26.8.55.16, tag@index digest; VM 1003
# ran 26.6.1.1193). While a rollback to 26.6 must stay possible, config.d
# aether-telemetry-storage.xml keeps new parts in a format 26.6 reads
# (packed_skip_index_max_bytes, auto_statistics_types). Same entrypoint, same users_xml admin identity (`aether`,
# created by the entrypoint from CLICKHOUSE_USER/CLICKHOUSE_PASSWORD), same
# config.d and users.d files (each added to the store as its own file, so
# unrelated playbook edits do not change or restart this unit), same container
# paths. Host network instead of the pod: every consumer on this host reached
# it on localhost before and still does.
#
# Schema and access: the repo's SQL is mounted as /docker-entrypoint-initdb.d
# only when rehearsal is true (the entrypoint runs it on an empty data
# directory). On existing production data nothing runs at start and initdb is
# not mounted. clickhouse-reconcile.service updates access only, on demand.
# Yuba invokes Goose separately after host activation. A host rollback cannot
# reverse database changes or a WAL written by a different service.
{ config, lib, pkgs, facts, ... }:

let
  rehearsal = config.aether.monitoring-stack.rehearsal;
  vm = facts.vm;
  ports = vm.monitoring_stack.ports;

  playbook = ../../../ansible/playbooks/monitoring_stack;
  # Canonical schema SQL. The playbook reads the same directory.
  schema = ../../../clickhouse;
  sql = name: "${schema}/${name}";

  image = "docker.io/clickhouse/clickhouse-server:26.8.55.16@sha256:b183a9a48a572846da889d789c63645de57a3ee78b3bc2df72c723a42e2d3227";

  dataRoot = "/var/lib/telemetry";
  defaultDisk = "${dataRoot}/clickhouse-default"; # -> /var/lib/clickhouse (disk `default`)
  telemetryDisk = "${dataRoot}/clickhouse"; # -> same path (disk `telemetry`)

  # Rehearsal only, on an empty database. Keep the 01–47 snapshot distinct
  # from forward migrations and sample checks, even on the first boot.
  initdb = pkgs.runCommandLocal "clickhouse-initdb" { } ''
    mkdir -p $out
    cp ${schema}/[0-9][0-9]-*.sql $out/
    cp ${legacyHistory} $out/zz-legacy-history.sql
  '';

  tenants = (builtins.fromJSON (builtins.readFile (pkgs.runCommandLocal "tenants-json"
    { nativeBuildInputs = [ pkgs.yq-go ]; }
    "yq -o=json ${../../../config/tenants.yml} > $out"))).tenants;

  kv = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} }}{{ end }}'';
  hash = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} | sha256Hex }}{{ end }}'';
  # ", sha256_hash BY '<previous>'" only while a rotation is in progress.
  prevHash = field: ''{{ with secret "kv/data/aether/monitoring-stack" }}{{ if .Data.data.${field}_prev }}, sha256_hash BY '{{ .Data.data.${field}_prev | sha256Hex }}'{{ end }}{{ end }}'';

  # Concurrent queries per reader user. Grafana's alert scheduler runs every
  # rule of a group at the same tick (Infrastructure - Kubernetes has 28 rules
  # on a 1m interval, Services 24, Security 22, Hosts 21, Network 20), all as
  # grafana_readonly. At 8, ClickHouse answered the rest with
  # TOO_MANY_SIMULTANEOUS_QUERIES ("Current: 8, maximum: 8"): 4961 such
  # errors in the 48h to 2026-12-05 in Grafana's logs, every one of them at 8.
  # grafana_readonly holds both grafana_readonly_role and staff_reader_role
  # (and agent_reader/staff users hold staff_reader_role), and both carry the
  # limit, so both use this one value; with different values the later role
  # would win. Each query stays capped at 2 GB and the host has about 18 GB,
  # but alert queries read a few MB; the server-wide max_concurrent_queries
  # (not set here, default 100) still bounds the total.
  readerConcurrentQueries = 32;

  grafanaDatabases = [ "zeek" "suricata" "argos" "network" "estate_scan" "estate_updates" "metatron" "otel" "aether" ];
  otelTables = [ "otel_logs" "otel_traces" "otel_metrics_gauge" "otel_metrics_sum" "otel_metrics_histogram" "otel_metrics_exponential_histogram" "otel_metrics_summary" "hyperdx_sessions" ];

  # site.yml "Reconcile Grafana ClickHouse read-only access", then
  # clickhouse-access/otel-access.sql.j2, argos/clickhouse-access.sql.j2 and
  # estate_scan/clickhouse-access.sql.j2, in that order. __DEFAULT_GRANTEE__
  # is filled in by the reconcile script, as the playbook's check of whether
  # the `default` user exists.
  accessSql = ''
    CREATE ROLE OR REPLACE grafana_readonly_role SETTINGS
      readonly = 1,
      max_execution_time = 30 MIN 1 MAX 60 CHANGEABLE_IN_READONLY,
      max_memory_usage = 2000000000,
      max_threads = 4,
      max_concurrent_queries_for_user = ${toString readerConcurrentQueries},
      max_rows_to_read = 2000000000,
      max_bytes_to_read = 100000000000,
      max_result_rows = 200000,
      result_overflow_mode = 'throw';
    ${lib.concatMapStrings (db: ''
    GRANT SELECT ON ${db}.* TO grafana_readonly_role;
    GRANT SHOW DATABASES ON ${db}.* TO grafana_readonly_role;
    GRANT SHOW TABLES ON ${db}.* TO grafana_readonly_role;
    GRANT SHOW COLUMNS ON ${db}.* TO grafana_readonly_role;
    '') grafanaDatabases}
    -- dictGet is its own privilege; SELECT on the database does not cover it.
    GRANT dictGet ON network.identity TO grafana_readonly_role;
    GRANT dictGet ON metatron.* TO grafana_readonly_role;
    -- Explicit least-privilege view grants for Grafana (covered by otel.* too).
    GRANT SELECT ON otel.profile_coverage_census_minute TO grafana_readonly_role;
    GRANT SELECT ON otel.k8s_entity_events TO grafana_readonly_role;
    GRANT SELECT ON otel.k8s_entity_intervals TO grafana_readonly_role;
    CREATE USER IF NOT EXISTS grafana_readonly
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_grafana_readonly_password"}'
      HOST LOCAL, IP '10.0.2.2' GRANTEES NONE;
    ALTER USER grafana_readonly
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_grafana_readonly_password"}'${prevHash "clickhouse_grafana_readonly_password"}
      HOST LOCAL, IP '10.0.2.2' GRANTEES NONE;
    GRANT grafana_readonly_role TO grafana_readonly;
    ALTER USER grafana_readonly DEFAULT ROLE grafana_readonly_role;

    CREATE ROLE IF NOT EXISTS staff_reader_role;
    GRANT SELECT ON otel.* TO staff_reader_role;
    GRANT SELECT ON aether.* TO staff_reader_role;
    CREATE SETTINGS PROFILE OR REPLACE staff_reader_profile SETTINGS
        readonly = 1 READONLY,
        max_execution_time = 60 MIN 1 MAX 60 CHANGEABLE_IN_READONLY,
        max_memory_usage = 2000000000 READONLY,
        max_concurrent_queries_for_user = ${toString readerConcurrentQueries} READONLY
    TO staff_reader_role;

    CREATE ROLE IF NOT EXISTS hyperdx_reader_role;
    ${lib.concatMapStrings (db: ''
    GRANT SELECT ON ${db}.* TO hyperdx_reader_role;
    GRANT SHOW DATABASES ON ${db}.* TO hyperdx_reader_role;
    GRANT SHOW TABLES ON ${db}.* TO hyperdx_reader_role;
    GRANT SHOW COLUMNS ON ${db}.* TO hyperdx_reader_role;
    '') grafanaDatabases}
    -- dictGet is its own privilege; SELECT on the database does not cover it.
    GRANT dictGet ON network.identity TO hyperdx_reader_role;
    GRANT dictGet ON metatron.* TO hyperdx_reader_role;
    -- HyperDX queries system.data_skipping_indices to use ClickHouse skip indices.
    GRANT SELECT ON system.data_skipping_indices TO hyperdx_reader_role;
    -- One query may read at most 5 GB (uncompressed, as read_bytes counts it).
    -- Agents reach this user through ClickStack's MCP; in the day to
    -- 2026-12-23 19:00Z 3.5% of its queries read more and made up 68% of its
    -- bytes, on the disk that host shares with etcd. No Grafana rule uses it.
    CREATE SETTINGS PROFILE OR REPLACE hyperdx_reader_profile SETTINGS
        readonly = 2 READONLY,
        max_execution_time = 60 MIN 1 MAX 120,
        max_memory_usage = 4000000000 READONLY,
        max_threads = 4 READONLY,
        max_concurrent_queries_for_user = 8 READONLY,
        max_bytes_to_read = 5000000000 READONLY
    TO hyperdx_reader_role;

    ${lib.concatMapStrings ({ user, field, hosts }: ''
    CREATE USER IF NOT EXISTS ${user} IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" field}' HOST ${hosts};
    ALTER USER ${user} IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" field}'${prevHash field} HOST ${hosts} GRANTEES NONE;
    ${if user == "hyperdx_reader" then ''
    REVOKE staff_reader_role FROM ${user};
    GRANT hyperdx_reader_role TO ${user};
    ALTER USER ${user} DEFAULT ROLE hyperdx_reader_role;
    '' else if user == "grafana_readonly" then ''
    GRANT staff_reader_role TO ${user};
    ALTER USER ${user} DEFAULT ROLE grafana_readonly_role, staff_reader_role;
    '' else ''
    GRANT staff_reader_role TO ${user};
    ALTER USER ${user} DEFAULT ROLE staff_reader_role;
    ''}'') [
      { user = "grafana_readonly"; field = "clickhouse_grafana_readonly_password"; hosts = "LOCAL, IP '10.0.2.2'"; }
      { user = "hyperdx_reader"; field = "clickhouse_hyperdx_password"; hosts = "IP '10.0.2.2'"; }
      { user = "agent_reader"; field = "clickhouse_agent_reader_password"; hosts = "LOCAL, IP '10.0.2.2'"; }
    ]}
    ${lib.concatMapStrings (db: ''
    GRANT SELECT ON ${db}.* TO agent_reader;
    '') [ "zeek" "suricata" "network" "estate_updates" "metatron" ]}
    -- dictGet is its own privilege; SELECT on the database does not cover it.
    GRANT dictGet ON network.identity TO staff_reader_role;
    GRANT dictGet ON network.identity TO agent_reader;
    GRANT SELECT ON metatron.* TO staff_reader_role;
    GRANT dictGet ON metatron.* TO staff_reader_role;
    GRANT dictGet ON metatron.* TO agent_reader;

    ${lib.concatMapStrings (t: ''
    CREATE ROW POLICY OR REPLACE staff_rows ON otel.${t}
    FOR SELECT USING 1 TO staff_reader_role, metatron_service_role, grafana_readonly, hyperdx_reader, agent_reader, aether__DEFAULT_GRANTEE__;
    '') otelTables}

    -- Raw profiles live in restricted otel_private.otel_profiles outside all
    -- otel.* reader grants. Keep any legacy otel.otel_profiles table closed to
    -- non-admin readers; Grafana reads the sanitized workload and kubelet
    -- aggregates through SQL SECURITY DEFINER views.
    DROP ROW POLICY IF EXISTS profile_readers ON otel.otel_profiles;
    CREATE ROW POLICY OR REPLACE profile_private ON otel.otel_profiles
    AS RESTRICTIVE FOR SELECT USING 0 TO ALL EXCEPT aether;

    CREATE ROLE IF NOT EXISTS profiles_admin_reader_role;
    GRANT SELECT, SHOW TABLES, SHOW COLUMNS ON otel_private.otel_profiles TO profiles_admin_reader_role;
    GRANT SELECT, SHOW TABLES, SHOW COLUMNS ON otel_private.otel_profile_cpu_by_workload_1m TO profiles_admin_reader_role;
    GRANT SELECT, SHOW TABLES, SHOW COLUMNS ON otel_private.otel_profile_fleet_stacks_5m TO profiles_admin_reader_role;
    GRANT SHOW DATABASES ON otel_private.* TO profiles_admin_reader_role;
    CREATE SETTINGS PROFILE OR REPLACE profiles_admin_reader_profile SETTINGS
        readonly = 1 READONLY,
        max_execution_time = 60 MIN 1 MAX 60 CHANGEABLE_IN_READONLY,
        max_memory_usage = 2000000000 READONLY,
        max_threads = 4 READONLY,
        max_concurrent_queries_for_user = 4 READONLY,
        max_result_rows = 200000 READONLY,
        result_overflow_mode = 'throw' READONLY
    TO profiles_admin_reader_role;
    CREATE ROW POLICY OR REPLACE otel_private_profiles_restrict ON otel_private.otel_profiles
    AS RESTRICTIVE FOR SELECT USING 0 TO ALL EXCEPT profiles_admin_reader_role, aether;
    CREATE ROW POLICY OR REPLACE otel_private_profiles_allow_admin ON otel_private.otel_profiles
    FOR SELECT USING 1 TO profiles_admin_reader_role, aether;
    CREATE ROW POLICY OR REPLACE otel_private_profiles_1m_restrict ON otel_private.otel_profile_cpu_by_workload_1m
    AS RESTRICTIVE FOR SELECT USING 0 TO ALL EXCEPT profiles_admin_reader_role, aether;
    CREATE ROW POLICY OR REPLACE otel_private_profiles_1m_allow_admin ON otel_private.otel_profile_cpu_by_workload_1m
    FOR SELECT USING 1 TO profiles_admin_reader_role, aether;
    CREATE ROW POLICY OR REPLACE otel_private_stacks_5m_restrict ON otel_private.otel_profile_fleet_stacks_5m
    AS RESTRICTIVE FOR SELECT USING 0 TO ALL EXCEPT profiles_admin_reader_role, aether;
    CREATE ROW POLICY OR REPLACE otel_private_stacks_5m_allow_admin ON otel_private.otel_profile_fleet_stacks_5m
    FOR SELECT USING 1 TO profiles_admin_reader_role, aether;

    -- Explicit least-privilege writer for OTel profiles collectors (loopback
    -- kubelet pprof and private mTLS continuous ingress). INSERT + SHOW COLUMNS
    -- on otel_private.otel_profiles (+ INSERT on its 1m MV target) only; no
    -- SELECT, DDL, or otel.* access.
    CREATE ROLE OR REPLACE otel_profiles_writer_role SETTINGS
      readonly = 0,
      max_execution_time = 60,
      max_memory_usage = 1000000000,
      max_threads = 2,
      max_concurrent_queries_for_user = 8;
    GRANT INSERT ON otel_private.otel_profiles TO otel_profiles_writer_role;
    GRANT INSERT ON otel_private.otel_profile_cpu_by_workload_1m TO otel_profiles_writer_role;
    GRANT INSERT ON otel_private.otel_profile_fleet_stacks_5m TO otel_profiles_writer_role;
    GRANT SHOW COLUMNS ON otel_private.otel_profiles TO otel_profiles_writer_role;
    CREATE USER IF NOT EXISTS otel_profiles_writer
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_profiles_writer_password"}'
      HOST LOCAL GRANTEES NONE;
    ALTER USER otel_profiles_writer
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_profiles_writer_password"}'
      HOST LOCAL GRANTEES NONE;
    GRANT otel_profiles_writer_role TO otel_profiles_writer;
    ALTER USER otel_profiles_writer DEFAULT ROLE otel_profiles_writer_role;

    -- Least-privilege read-only telemetry identity for build-stack's adaptive
    -- slot controller (10.0.2.18 -> :8123). Only neo CPU PSI and talos-neo
    -- etcd WAL fsync histograms are visible; zero access to other tables or
    -- metrics.
    CREATE ROLE OR REPLACE build_stack_metrics_reader_role;
    CREATE SETTINGS PROFILE OR REPLACE build_stack_metrics_reader_profile SETTINGS
        readonly = 1 READONLY,
        max_execution_time = 10 READONLY,
        max_memory_usage = 500000000 READONLY,
        max_threads = 2 READONLY,
        max_concurrent_queries_for_user = 4 READONLY,
        max_bytes_to_read = 500000000 READONLY,
        max_result_rows = 1000 READONLY,
        result_overflow_mode = 'throw' READONLY
    TO build_stack_metrics_reader_role;
    GRANT SELECT ON otel.otel_metrics_sum TO build_stack_metrics_reader_role;
    GRANT SELECT ON otel.otel_metrics_histogram TO build_stack_metrics_reader_role;
    CREATE ROW POLICY OR REPLACE build_stack_metrics_reader_sum_rows ON otel.otel_metrics_sum
    FOR SELECT USING ServiceName = 'proxmox-hosts-node'
      AND MetricName = 'node_pressure_cpu_waiting_seconds_total'
      AND ResourceAttributes['service.instance.id'] = '192.168.2.205:9100'
    TO build_stack_metrics_reader_role;
    CREATE ROW POLICY OR REPLACE build_stack_metrics_reader_hist_rows ON otel.otel_metrics_histogram
    FOR SELECT USING ServiceName = 'etcd'
      AND MetricName = 'etcd_disk_wal_fsync_duration_seconds'
      AND Attributes['node'] = 'talos-neo'
    TO build_stack_metrics_reader_role;
    CREATE USER IF NOT EXISTS build_stack_metrics_reader
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_build_stack_metrics_reader_password"}'
      HOST IP '${vm.build_stack.ip}' GRANTEES NONE;
    ALTER USER build_stack_metrics_reader
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_build_stack_metrics_reader_password"}'
      HOST IP '${vm.build_stack.ip}' GRANTEES NONE;
    GRANT build_stack_metrics_reader_role TO build_stack_metrics_reader;
    ALTER USER build_stack_metrics_reader DEFAULT ROLE build_stack_metrics_reader_role;
    CREATE QUOTA OR REPLACE build_stack_metrics_reader_quota
    FOR INTERVAL 1 HOUR MAX queries = 1200, execution_time = 600
    TO build_stack_metrics_reader;

    ${lib.concatMapStrings (tenant: let name = tenant.name; in ''
    CREATE ROLE OR REPLACE tenant_${name}_role;
    -- Only the raw tables that carry tenant row policies (otelTables). A wildcard
    -- grant on otel.* also exposed every other otel table in full (e.g. the
    -- openbao_audit and dns_querylog_minute rollups, which have no row policy).
    ${lib.concatMapStrings (t: "GRANT SELECT ON otel.${t} TO tenant_${name}_role;\n") otelTables}    CREATE USER IF NOT EXISTS tenant_${name} IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_tenant_password_${name}"}' HOST IP '10.0.2.2';
    ALTER USER tenant_${name} IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "clickhouse_tenant_password_${name}"}' HOST IP '10.0.2.2' GRANTEES NONE;
    GRANT tenant_${name}_role TO tenant_${name};
    ALTER USER tenant_${name} DEFAULT ROLE tenant_${name}_role;
    CREATE SETTINGS PROFILE OR REPLACE tenant_${name}_profile SETTINGS
        readonly = 1 READONLY,
        max_execution_time = 60 MIN 1 MAX 60 CHANGEABLE_IN_READONLY,
        max_memory_usage = 2000000000 READONLY,
        max_concurrent_queries_for_user = 4 READONLY,
        max_result_rows = 100000 READONLY,
        result_overflow_mode = 'throw' READONLY
    TO tenant_${name}_role;
    CREATE QUOTA OR REPLACE tenant_${name}_quota
    FOR INTERVAL 1 HOUR MAX queries = 3600, execution_time = 1800
    TO tenant_${name};
    ${lib.concatMapStrings (t: ''
    CREATE ROW POLICY OR REPLACE tenant_${name}_rows ON otel.${t}
    FOR SELECT USING ResourceAttributes['service.namespace'] = '${name}'${
      if builtins.elem t [ "otel_logs" "hyperdx_sessions" ] then " OR startsWith(ServiceName, 'vc-${name}/')"
      else if lib.hasPrefix "otel_metrics_" t then " OR Attributes['service_namespace'] = '${name}'"
      else ""}
    TO tenant_${name}_role;
    '') otelTables}'') tenants}

    CREATE ROLE OR REPLACE argos_detector_role SETTINGS
      readonly = 0,
      max_execution_time = 60,
      max_memory_usage = 2000000000,
      max_threads = 4,
      max_concurrent_queries_for_user = 2,
      max_rows_to_read = 100000000,
      max_bytes_to_read = 5000000000,
      max_result_rows = 100000,
      result_overflow_mode = 'throw';
    GRANT SELECT ON zeek.conn TO argos_detector_role;
    GRANT SELECT ON argos.schema_migrations TO argos_detector_role;
    GRANT SELECT ON argos.detector_checkpoint_history TO argos_detector_role;
    GRANT SELECT ON argos.detector_checkpoint_current TO argos_detector_role;
    GRANT SELECT ON argos.detector_runs_current TO argos_detector_role;
    GRANT CREATE TEMPORARY TABLE ON *.* TO argos_detector_role;
    GRANT INSERT ON argos.detector_checkpoint_history TO argos_detector_role;
    GRANT INSERT ON argos.detector_runs TO argos_detector_role;
    GRANT INSERT ON argos.network_pair_features TO argos_detector_role;
    GRANT INSERT ON argos.findings TO argos_detector_role;
    GRANT INSERT ON argos.finding_evidence TO argos_detector_role;
    CREATE USER OR REPLACE argos
      IDENTIFIED WITH sha256_hash BY '${hash "argos" "clickhouse_password"}'
      HOST IP '127.0.0.1', '::1', '${vm.monitoring_stack.ip}' GRANTEES NONE;
    GRANT argos_detector_role TO argos;
    ALTER USER argos DEFAULT ROLE argos_detector_role;

    CREATE ROLE OR REPLACE estate_scan_writer_role SETTINGS
      readonly = 0,
      max_execution_time = 60,
      max_memory_usage = 1000000000,
      max_threads = 2,
      max_concurrent_queries_for_user = 4,
      max_rows_to_read = 10000000,
      max_bytes_to_read = 1000000000,
      max_result_rows = 100000,
      result_overflow_mode = 'throw';
    ${lib.concatMapStrings (t: ''
    GRANT INSERT ON estate_scan.${t} TO estate_scan_writer_role;
    '') [ "scan_runs" "assets" "service_observations" "findings" "stage_artifacts" "probe_aggregates" "inventory_observations" "inventory_names" ]}
    GRANT INSERT ON metatron.crypto_posture TO estate_scan_writer_role;
    ${lib.concatMapStrings (t: ''
    GRANT SELECT ON estate_scan.${t} TO estate_scan_writer_role;
    '') [ "schema_migrations" "scan_runs" "assets" "service_observations" "findings" "stage_artifacts" "inventory_observations" "inventory_names" ]}
    -- The view runs with the caller's rights, so it needs its base table too.
    GRANT SELECT ON network.address_declared_current TO estate_scan_writer_role;
    GRANT SELECT ON network.address_declared TO estate_scan_writer_role;
    CREATE USER OR REPLACE estate_scan
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "estate_scan_clickhouse_password"}'
      HOST IP '${vm.estate_scanner.ip}' GRANTEES NONE;
    GRANT estate_scan_writer_role TO estate_scan;
    ALTER USER estate_scan DEFAULT ROLE estate_scan_writer_role;

    CREATE ROLE OR REPLACE metatron_service_role SETTINGS
      readonly = 0,
      max_execution_time = 60,
      max_memory_usage = 2000000000,
      max_threads = 4,
      max_concurrent_queries_for_user = 24,
      max_rows_to_read = 2000000000,
      max_bytes_to_read = 50000000000,
      max_result_rows = 200000,
      result_overflow_mode = 'throw';
    ${lib.concatMapStrings (db: ''
    GRANT SELECT ON ${db}.* TO metatron_service_role;
    GRANT SHOW DATABASES ON ${db}.* TO metatron_service_role;
    GRANT SHOW TABLES ON ${db}.* TO metatron_service_role;
    GRANT SHOW COLUMNS ON ${db}.* TO metatron_service_role;
    '') [ "zeek" "suricata" "network" "otel" "aether" "argos" "estate_scan" "estate_updates" "metatron" ]}
    -- Explicit least-privilege IAST telemetry grants (covered by otel.* too;
    -- NEVER grant otel_private.* directly — otel.profile_trace_stacks is a
    -- sanitized SQL SECURITY DEFINER view over otel_private.otel_profiles).
    GRANT SELECT ON otel.otel_traces TO metatron_service_role;
    GRANT SELECT ON otel.profile_trace_stacks TO metatron_service_role;
    GRANT dictGet ON network.identity TO metatron_service_role;
    GRANT dictGet ON metatron.* TO metatron_service_role;
    GRANT INSERT ON metatron.* TO metatron_service_role;
    GRANT TRUNCATE ON metatron.* TO metatron_service_role;
    GRANT SYSTEM RELOAD DICTIONARY ON *.* TO metatron_service_role;
    GRANT INSERT ON estate_updates.* TO metatron_service_role;
    GRANT INSERT ON estate_scan.scan_runs TO metatron_service_role;
    GRANT INSERT ON estate_scan.assets TO metatron_service_role;
    GRANT INSERT ON estate_scan.service_observations TO metatron_service_role;
    GRANT CREATE TEMPORARY TABLE ON *.* TO metatron_service_role;
    ${lib.concatMapStrings (t: ''
    CREATE ROW POLICY OR REPLACE metatron_rows ON otel.${t}
    FOR SELECT USING 1 TO metatron_service_role;
    '') otelTables}
    CREATE USER OR REPLACE metatron
      IDENTIFIED WITH sha256_hash BY '${hash "monitoring-stack" "metatron_clickhouse_password"}'
      -- CUTOVER: remove vm.nix_builder.ip after VM 1033 retires.
      HOST IP '127.0.0.1', '::1', '10.0.2.2', '${vm.monitoring_stack.ip}', '${vm.nix_builder.ip}', '${vm.build_stack.ip}', '10.0.3.0/24', '10.244.0.0/16' GRANTEES NONE;
    GRANT metatron_service_role TO metatron;
    ALTER USER metatron DEFAULT ROLE metatron_service_role;
  '';

  # The original migration harness recorded these after its SQL ran.
  # Seed only empty rehearsals. Goose 047 verifies the five original hashes
  # on existing installations and never writes to either historical ledger.
  ledgers = [
    { db = "argos"; id = "001_initial"; file = "10-argos-schema.sql"; milestone = "A"; }
    { db = "estate_scan"; id = "001_initial"; file = "11-estate-scan-schema.sql"; milestone = "phase0"; }
    { db = "estate_scan"; id = "002_inventory"; file = "12-estate-scan-inventory.sql"; milestone = "phase2-inventory"; }
    { db = "estate_scan"; id = "003_service_observations"; file = "19-estate-scan-service-observations.sql"; milestone = "service-history"; }
    { db = "estate_scan"; id = "004_drop_legacy_services"; file = "40-estate-scan-drop-legacy-services.sql"; milestone = "drop-legacy-services"; }
  ];
  legacyHistory = pkgs.writeText "clickhouse-legacy-history.sql"
    (lib.concatMapStrings (l: ''
      INSERT INTO ${l.db}.schema_migrations (migration_id, checksum, applied_at, milestone)
      VALUES ('${l.id}', '${builtins.hashFile "sha256" (sql l.file)}', now64(3), '${l.milestone}');
    '') ledgers);

  # Pin both the CLI and SQL to the activated closure. Never add migrations
  # to the Quadlet mounts or a boot/restart hook.
  gooseBundle = lib.fileset.toSource {
    root = schema;
    fileset = lib.fileset.unions [ (schema + "/migrations") (schema + "/checks") ];
  };
  migrationRunner = pkgs.writeShellApplication {
    name = "yuba-clickhouse-goose";
    runtimeInputs = with pkgs; [ goose podman coreutils util-linux gawk gnused jq diffutils ];
    text = ''
      bundle=${gooseBundle}
      dataRoot=${dataRoot}
      credential=/run/secrets/clickhouse.env
      port=9000
      ch() { podman exec -i clickhouse clickhouse-client --user aether "$@"; }
      format_sql() { podman exec -i clickhouse clickhouse format --multiquery --oneline; }
    '' + builtins.readFile ./clickhouse-goose.sh;
  };

  zeekMigration = pkgs.writeShellApplication {
    name = "zeek-ipv6";
    runtimeInputs = with pkgs; [ goose podman python3 coreutils util-linux gnused jq diffutils ];
    text = ''
      production=yes
      hostRoot=
      bundle=${gooseBundle}
      sourceDir=${../../../clickhouse/zeek-ipv6}
      runner=${./clickhouse-zeek-ipv6.sh}
      gooseHelper=${./clickhouse-goose.sh}
      dataRoot=${dataRoot}
      credential=/run/secrets/clickhouse.env
      port=9000
      pin=${(builtins.head (builtins.match ".*metatron_image_digest += \"(sha256:[a-f0-9]+)\".*" (builtins.readFile ../../../tofu/k8s-apps/metatron_release.tf)))}
      export credential port
    '' + builtins.readFile ./clickhouse-zeek-ipv6.sh;
  };

  reconcile = pkgs.writeShellApplication {
    name = "clickhouse-reconcile";
    runtimeInputs = [ pkgs.podman pkgs.curl pkgs.gnused pkgs.coreutils ];
    text = ''
      ch() { podman exec -i clickhouse clickhouse-client --user aether "$@"; }

      for _ in $(seq 60); do
        [ "$(curl -fsS http://127.0.0.1:${toString ports.clickhouse}/ping || true)" = "Ok." ] && break
        sleep 5
      done

      # Access: Grafana, telemetry readers and tenants, Argos, estate_scan.
      default_grantee=""
      if [ "$(ch --format TSVRaw --query "SELECT count() FROM system.users WHERE name = 'default'")" = 1 ]; then
        default_grantee=", default"
      fi
      sed "s/__DEFAULT_GRANTEE__/$default_grantee/" /run/secrets/clickhouse-access.sql | ch --multiquery
    '';
  };

  # Logs the cap the running server uses, so it can be checked in ClickStack
  # Logs without a reader grant. Only the server's own answer is printed.
  memoryReadback = pkgs.writeShellApplication {
    name = "clickhouse-memory-readback";
    runtimeInputs = [ pkgs.podman ];
    text = ''
      name=max_server_memory_usage
      if value=$(podman exec clickhouse clickhouse-client --user aether --format TSVRaw \
        --query "SELECT value FROM system.server_settings WHERE name = '$name'") && [[ $value =~ ^[0-9]+$ ]]; then
        echo "clickhouse_effective_setting name=$name value=$value"
      else
        echo "readback of $name failed: the running ClickHouse server gave no number" >&2
        exit 1
      fi
    '';
  };

  waitForSecret = file: pkgs.writeShellScript "wait-for-${baseNameOf file}" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s ${file} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "${file} not rendered by vault-agent" >&2
    exit 1
  '';

  # ExecStartPost, so that clickhouse.service counts as started only when the
  # server answers: the deploy probe asks once, right after activation.
  # timeout(1) bounds the elapsed time, however long each request takes.
  waitForPing = pkgs.writeShellScript "wait-for-clickhouse-ping" ''
    ${pkgs.coreutils}/bin/timeout 38 ${pkgs.runtimeShell} -c '
      until [ "$(${pkgs.curl}/bin/curl -fs --max-time 2 http://127.0.0.1:${toString ports.clickhouse}/ping)" = "Ok." ]; do
        ${pkgs.coreutils}/bin/sleep 1
      done
    ' && exit 0
    echo "ClickHouse did not answer /ping on port ${toString ports.clickhouse} within 38 s" >&2
    exit 1
  '';

  # Refuse to start on the root disk after the switch: an absent data disk
  # would otherwise give an empty data directory, which the entrypoint
  # initialises as a fresh database.
  dataGuard = pkgs.writeShellScript "clickhouse-data-guard" ''
    ${pkgs.util-linux}/bin/mountpoint -q ${dataRoot} || { echo "${dataRoot} is not mounted" >&2; exit 1; }
    [ -d ${defaultDisk}/metadata ] || { echo "${defaultDisk} holds no ClickHouse data" >&2; exit 1; }
    [ -d ${telemetryDisk}/store ] || { echo "${telemetryDisk} holds no ClickHouse data" >&2; exit 1; }
  '';
in
{
  aether.openbao-agent = {
    enable = true;
    templates."clickhouse.env" = {
      contents = ''
        CLICKHOUSE_USER=aether
        CLICKHOUSE_PASSWORD=${kv "monitoring-stack" "clickhouse_password"}
        CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1
      '';
      perms = "0400";
      # No restart hook: a ClickHouse restart is an ingest outage. A new admin
      # password applies at the next restart, as under the playbook.
    };
    templates."clickhouse-access.sql" = {
      contents = accessSql;
      perms = "0400";
    };
  };

  systemd.tmpfiles.rules = lib.mkIf rehearsal [
    "d ${dataRoot} 0755 root root -"
    "d ${defaultDisk} 0750 101 101 -"
    "d ${telemetryDisk} 0750 101 101 -"
  ];

  virtualisation.quadlet.containers.clickhouse = {
    autoStart = true;
    containerConfig = {
      inherit image;
      name = "clickhouse";
      environmentFiles = [ "/run/secrets/clickhouse.env" ];
      volumes = [
        "${defaultDisk}:/var/lib/clickhouse"
        "${telemetryDisk}:${telemetryDisk}"
        "${playbook + "/clickhouse-config.d/aether-system-logs.xml"}:/etc/clickhouse-server/config.d/aether-system-logs.xml:ro"
        "${playbook + "/clickhouse-config.d/aether-telemetry-storage.xml"}:/etc/clickhouse-server/config.d/aether-telemetry-storage.xml:ro"
        "${playbook + "/clickhouse-users.d/aether-default-profile.xml"}:/etc/clickhouse-server/users.d/aether-default-profile.xml:ro"
      ] ++ lib.optional rehearsal "${initdb}:/docker-entrypoint-initdb.d:ro";
      # Wait 120s for a clean ClickHouse shutdown before SIGKILL (the first
      # deploy still stops the previously running container with its 10s limit).
      stopTimeout = 120;
      # What the rootless pod inherited on VM 1003.
      ulimits = [ "nofile=524288:524288" ];
      podmanArgs = [ "--network=host" ];
    };
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = "30s";
      TimeoutStartSec = "300s";
      # Longer than containerConfig.stopTimeout (120s) so podman finishes first.
      TimeoutStopSec = "150s";
      ExecStartPre = [ "${waitForSecret "/run/secrets/clickhouse.env"}" ] ++ lib.optional (!rehearsal) "${dataGuard}";
      # "-": a timeout must not fail ClickHouse. Restarting a large database
      # that starts slowly would loop. The deploy probe still gates the deploy.
      ExecStartPost = [ "-${waitForPing}" ];
    };
    unitConfig = {
      Description = "ClickHouse";
      After = [ "vault-agent.service" ];
      Wants = [ "vault-agent.service" ];
      StartLimitIntervalSec = 0;
    } // lib.optionalAttrs (!rehearsal) {
      RequiresMountsFor = [ dataRoot ];
    };
  };

  systemd.services.clickhouse-reconcile = {
    description = "Reconcile ClickHouse access (on demand only)";
    after = [ "clickhouse.service" "vault-agent.service" ];
    requires = [ "clickhouse.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${reconcile}/bin/clickhouse-reconcile";
    };
  };

  systemd.services.clickhouse-memory-readback = {
    description = "Log the running ClickHouse server memory cap";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${memoryReadback}/bin/clickhouse-memory-readback";
      TimeoutStartSec = "60s";
    };
  };

  # The timer, not clickhouse.service, starts the readback: a failed query must
  # not fail ClickHouse or the host activation. partOf and wantedBy restart the
  # timer with ClickHouse, so OnActiveSec reads the value soon after each start.
  systemd.timers.clickhouse-memory-readback = {
    wantedBy = [ "timers.target" "clickhouse.service" ];
    partOf = [ "clickhouse.service" ];
    timerConfig = {
      OnActiveSec = "1min";
      OnCalendar = "*:0/10";
    };
  };

  environment.systemPackages = [ reconcile migrationRunner zeekMigration ];
}
