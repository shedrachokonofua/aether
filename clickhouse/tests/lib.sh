# shellcheck shell=bash
# Disposable ClickHouse fixtures shared by rehearse.sh and the Zeek IPv6
# rehearsal (zeek-ipv6.sh). Source this from a `set -euo
# pipefail` script. It only starts isolated loopback instances in $tmp.
repo_bundle=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
pinned=$(sed -n 's/.*clickhouse-server:\([0-9.]*\)@sha256:.*/\1/p' "$repo_bundle/../nix/hosts/monitoring-stack/clickhouse.nix")
tmp=$(mktemp -d)
server_pid=
cleanup() {
  if [[ -n $server_pid ]]; then
    kill "$server_pid" 2>/dev/null || :
    wait "$server_pid" || :
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT

client() {
  kill -0 "$server_pid"
  CLICKHOUSE_PASSWORD=fixture clickhouse client --host=127.0.0.1 --port="$port" --user=aether "$@"
}

stop_server() {
  if [[ -n $server_pid ]]; then
    kill "$server_pid" 2>/dev/null || :
    wait "$server_pid" || :
    server_pid=
  fi
}

start_server() {
  local instance_dir=$1
  stop_server
  mkdir -p "$instance_dir"
  cd "$instance_dir" || exit
  port=$((20000 + RANDOM))
  # Restrict client configuration and all server storage to the disposable tree.
  export HOME="$instance_dir" CLICKHOUSE_WATCHDOG_ENABLE=0
  unset CLICKHOUSE_HOST CLICKHOUSE_PORT CLICKHOUSE_USER CLICKHOUSE_PASSWORD CLICKHOUSE_DATABASE
  cat > "$instance_dir/server.xml" <<XML
<clickhouse>
  <logger><level>warning</level><console>true</console></logger>
  <path>$instance_dir/data/</path>
  <tmp_path>$instance_dir/tmp/</tmp_path>
  <user_files_path>$instance_dir/files/</user_files_path>
  <user_scripts_path>$instance_dir/scripts/</user_scripts_path>
  <user_defined_path>$instance_dir/udf/</user_defined_path>
  <access_control_path>$instance_dir/access/</access_control_path>
  <format_schema_path>$instance_dir/schema/</format_schema_path>
  <listen_host>127.0.0.1</listen_host>
  <tcp_port>$port</tcp_port>
  <max_server_memory_usage>1073741824</max_server_memory_usage>
  <!-- Count only this server, not the other processes of a CI job container. -->
  <memory_worker_use_cgroup>0</memory_worker_use_cgroup>
  <storage_configuration><disks><telemetry><path>$instance_dir/telemetry/</path></telemetry></disks>
    <policies><telemetry><volumes><main><disk>telemetry</disk></main></volumes></telemetry></policies>
  </storage_configuration>
  <query_log><database>system</database><table>query_log</table></query_log>
  <text_log><database>system</database><table>text_log</table><level>warning</level></text_log>
  <error_log><database>system</database><table>error_log</table></error_log>
  <profiles><default><max_threads>2</max_threads></default></profiles>
  <users>
    <aether>
      <password>fixture</password>
      <networks><ip>127.0.0.1</ip></networks>
      <profile>default</profile>
      <quota>default</quota>
      <access_management>1</access_management>
    </aether>
  </users>
  <quotas><default/></quotas>
</clickhouse>
XML
  clickhouse server --config-file="$instance_dir/server.xml" >"$instance_dir/server.log" 2>&1 &
  server_pid=$!
  for _ in {1..120}; do
    kill -0 "$server_pid" 2>/dev/null || break
    if [[ $(client -q "SELECT path FROM system.disks WHERE name = 'default'" 2>/dev/null || :) == "$instance_dir/data/" ]]; then
      break
    fi
    sleep 0.25
  done
  if ! kill -0 "$server_pid" 2>/dev/null ||
      [[ $(client -q "SELECT path FROM system.disks WHERE name = 'default'") != "$instance_dir/data/" ]]; then
    tail -30 "$instance_dir/server.log" >&2
    exit 1
  fi
  local server_version
  server_version=$(client -q 'SELECT version()')
  echo "Disposable ClickHouse $server_version, $(goose -version)"
  if [[ $server_version != "$pinned" ]]; then
    echo "The rehearsal needs ClickHouse $pinned, the version clickhouse.nix pins." >&2
    exit 1
  fi
  export dataRoot="$instance_dir" credential="$instance_dir/clickhouse.env" port server_pid
  echo 'CLICKHOUSE_PASSWORD=fixture' > "$credential"
  cd "$repo_bundle" || exit
}

ledger() {
  local digest
  digest=$(sha256sum "$repo_bundle/$3" | cut -d' ' -f1)
  client -q "INSERT INTO $1.schema_migrations (migration_id,checksum) VALUES ('$2','$digest')"
}

reconstruct_baseline() {
  cd "$repo_bundle" || exit
  # Create the final 01–47 catalog on an empty server. Parse with ClickHouse,
  # omit grants, rewrites, TTL changes, retired objects and backfills. Load
  # dictionaries from this instance only, under the disposable local user.
  for file in [0-9][0-9]-*.sql; do
    clickhouse format --multiquery --oneline < "$file"
  done | awk -v port="$port" '
    /^$/ || /^;$/ || /^DROP / || /^INSERT / || /^GRANT / || /^ALTER USER / {next}
    /^CREATE (ROLE|USER|ROW POLICY) / || /^ALTER TABLE .* \(MODIFY TTL / {next}
    /^CREATE TABLE IF NOT EXISTS estate_scan\.services / {next}
    /^CREATE OR REPLACE (VIEW|DICTIONARY) / {
      sub(/^CREATE OR REPLACE VIEW /,"CREATE VIEW IF NOT EXISTS ")
      sub(/^CREATE OR REPLACE DICTIONARY /,"CREATE DICTIONARY IF NOT EXISTS ")
    }
    /^CREATE DICTIONARY / {
      if (!sub(/SOURCE\(CLICKHOUSE\(USER \047[a-z_]+\047 PASSWORD \047\[HIDDEN\]\047/,
          "SOURCE(CLICKHOUSE(HOST \047127.0.0.1\047 PORT " port " USER \047aether\047 PASSWORD \047fixture\047")) exit 2
    }
    /^CREATE (DATABASE|TABLE|MATERIALIZED VIEW|VIEW|DICTIONARY) / ||
    /^ALTER TABLE [a-z_]+\.[a-z_]+ \((ADD (COLUMN|INDEX) IF NOT EXISTS|MODIFY QUERY SELECT) / ||
    /^SYSTEM FLUSH LOGS;/ { print; next }
    { print "unsupported fixture statement: " substr($0,1,70) > "/dev/stderr"; exit 2 }
  ' > "$dataRoot/baseline.sql"
  client --multiquery < "$dataRoot/baseline.sql"
  ledger argos 001_initial 10-argos-schema.sql
  ledger estate_scan 001_initial 11-estate-scan-schema.sql
  ledger estate_scan 002_inventory 12-estate-scan-inventory.sql
  ledger estate_scan 003_service_observations 19-estate-scan-service-observations.sql
}

catalog() {
  client -q "SELECT concat(database, '.', name), hex(SHA256(create_table_query))
             FROM system.tables
             WHERE database NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA', 'default')
             AND NOT startsWith(name, '.inner')
             ORDER BY 1"
}

# Exercise the exact Nix-installed protocol with a local server instead of
# Podman and a disposable loopback account instead of real host credentials.
export helper_script="$repo_bundle/../nix/hosts/monitoring-stack/clickhouse-goose.sh"
export -f client
helper() {
  bash -eu -c '
    if [[ ${check_nixos_fd:-} == yes ]]; then
      exec 9>"$dataRoot/activation.lock"
      flock -nx 9
    fi
    ch() {
      if [[ ${check_nixos_fd:-} == yes ]] && flock -nx "$dataRoot/activation.lock" -c true; then
        echo "database helper released the NixOS lock" >&2
        exit 1
      fi
      client "$@"
    }
    format_sql() { clickhouse format --multiquery --oneline; }
    sleep() {
      echo "$1" >> "$dataRoot/sample-delays"
      if [[ ${stub_delays:-} != yes ]]; then command sleep "$1"; fi
    }
    source "$helper_script"
  ' fixture "$@"
}
reject() {
  if "$@" > "$dataRoot/rejected" 2>&1; then
    echo "unexpected success: $*" >&2
    exit 1
  fi
}
