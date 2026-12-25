#!/usr/bin/env bash
# Run under the Aether Nix shell with the pinned pkgs.goose and flock on PATH.
# This harness only starts an isolated loopback ClickHouse in a fresh tmpdir.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle=$PWD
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
cd "$tmp"
port=$((20000 + RANDOM))
# Restrict client configuration and all server storage to the disposable tree.
export HOME="$tmp" CLICKHOUSE_WATCHDOG_ENABLE=0
unset CLICKHOUSE_HOST CLICKHOUSE_PORT CLICKHOUSE_USER CLICKHOUSE_PASSWORD CLICKHOUSE_DATABASE
cat > server.xml <<XML
<clickhouse>
  <logger><level>warning</level><console>true</console></logger>
  <path>$tmp/data/</path>
  <tmp_path>$tmp/tmp/</tmp_path>
  <user_files_path>$tmp/files/</user_files_path>
  <user_scripts_path>$tmp/scripts/</user_scripts_path>
  <user_defined_path>$tmp/udf/</user_defined_path>
  <access_control_path>$tmp/access/</access_control_path>
  <format_schema_path>$tmp/schema/</format_schema_path>
  <listen_host>127.0.0.1</listen_host>
  <tcp_port>$port</tcp_port>
  <max_server_memory_usage>1073741824</max_server_memory_usage>
  <storage_configuration><disks><telemetry><path>$tmp/telemetry/</path></telemetry></disks>
    <policies><telemetry><volumes><main><disk>telemetry</disk></main></volumes></telemetry></policies>
  </storage_configuration>
  <query_log><database>system</database><table>query_log</table></query_log>
  <text_log><database>system</database><table>text_log</table><level>warning</level></text_log>
  <error_log><database>system</database><table>error_log</table></error_log>
  <profiles><default><max_threads>2</max_threads></default></profiles>
  <users>
    <aether>
      <password>fixture</password><networks><ip>127.0.0.1</ip></networks>
      <profile>default</profile><quota>default</quota><access_management>1</access_management>
    </aether>
  </users>
  <quotas><default/></quotas>
</clickhouse>
XML
clickhouse server --config-file="$tmp/server.xml" >server.log 2>&1 &
server_pid=$!
client() {
  kill -0 "$server_pid"
  CLICKHOUSE_PASSWORD=fixture clickhouse client --host=127.0.0.1 --port="$port" --user=aether "$@"
}
for _ in {1..80}; do
  kill -0 "$server_pid" 2>/dev/null || break
  if [[ $(client -q "SELECT path FROM system.disks WHERE name = 'default'" 2>/dev/null || :) == "$tmp/data/" ]]; then
    break
  fi
  sleep 0.25
done
if ! kill -0 "$server_pid" 2>/dev/null ||
    [[ $(client -q "SELECT path FROM system.disks WHERE name = 'default'") != "$tmp/data/" ]]; then
  tail -30 server.log >&2
  exit 1
fi
echo "Disposable ClickHouse $(client -q 'SELECT version()'), $(goose -version)"
cd "$bundle"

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
' > "$tmp/baseline.sql"
client --multiquery < "$tmp/baseline.sql"
echo 'Additive catalog reconstructed from 01–47.'
ledger() {
  local digest
  digest=$(sha256sum "$3" | cut -d' ' -f1)
  client -q "INSERT INTO $1.schema_migrations (migration_id,checksum) VALUES ('$2','$digest')"
}
ledger argos 001_initial 10-argos-schema.sql
ledger estate_scan 001_initial 11-estate-scan-schema.sql
ledger estate_scan 002_inventory 12-estate-scan-inventory.sql
ledger estate_scan 003_service_observations 19-estate-scan-service-observations.sql

# Exercise the exact Nix-installed protocol with a local server instead of
# Podman and a disposable loopback account instead of real host credentials.
export helper_script="$bundle/../nix/hosts/monitoring-stack/clickhouse-goose.sh"
export dataRoot="$tmp" credential="$tmp/clickhouse.env" bundle port server_pid
echo 'CLICKHOUSE_PASSWORD=fixture' > "$credential"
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
  if "$@" > "$tmp/rejected" 2>&1; then
    echo "unexpected success: $*" >&2
    exit 1
  fi
}
reject helper observe
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql
observation=$(helper observe)
echo "$observation"
read -r protocol cli digest current <<< "$observation"
[[ $protocol == v1 && $digest =~ ^[0-9a-f]{64}$ && $current == 0 ]]
[[ $(client -q 'EXISTS TABLE default.yuba_goose_version') == 0 ]]
echo 'Baseline guard rejects missing history. Observe made no version table.'
reject helper up <<< "$cli $digest 49 51"
reject helper up <<< "$cli bad-hash 0 51"
[[ $(client -q 'EXISTS TABLE default.yuba_goose_version') == 0 ]]

# Preserve one real pre-migration row and the entire unrelated catalog.
catalog() {
  client -q "SELECT concat(database, '.', name), hex(SHA256(create_table_query))
             FROM system.tables
             WHERE database NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA', 'default')
             AND NOT startsWith(name, '.inner')
             ORDER BY 1"
}
catalog > "$tmp/before"
[[ $(wc -l < "$tmp/before") -eq 232 ]]
client -q "INSERT INTO suricata.ingest (Timestamp, LogAttributes)
           VALUES (now64(), map('event_type', 'alert', 'community_id', 'before'))"
client -q "INSERT INTO suricata.ingest (Timestamp, LogAttributes) VALUES (now64(), map('event_type', 'http'))"
client -q "INSERT INTO zeek.ingest (Timestamp, LogAttributes) VALUES (now64(), map('log.file.name', 'ssh.log', 'uid', 'before'))"
helper up <<< "$cli $digest 0 51"
echo "Applied versions $(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -)"
check_nixos_fd=yes helper status <<< "$cli $digest 51 51"
[[ -f "$dataRoot/activation.lock" ]]
echo "NixOS activation lock retained through database helper."
: > "$tmp/sample-delays"
stub_delays=yes reject helper sample <<< "$cli $digest 51 51"
[[ $(paste -sd, "$tmp/sample-delays") == 1,2,4,8,15 ]]
echo "Historical rows alone failed the sample proof."
catalog > "$tmp/after"
[[ $(wc -l < "$tmp/after") -eq 232 ]]
changed=$(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$tmp/before" "$tmp/after" | paste -sd, -)
[[ $changed == 'suricata.alert,suricata.alert_mv,suricata.http_mv,zeek.ssh_mv' ]]
[[ $(client -q "SELECT count() FROM suricata.alert WHERE community_id='before'
                  AND isNull(tx_id) AND xff='' AND http_url=''") == 1 ]]
echo "232 before and after, only $changed changed. Old alert preserved."

# Start verification before new events arrive. Insert in the following
# second because Goose timestamps have one-second resolution.
: > "$tmp/sample-delays"
(
  for _ in {1..100}; do
    [[ -s "$tmp/sample-delays" ]] && break
    sleep 0.1
  done
  [[ -s "$tmp/sample-delays" ]]
  sleep 1
  # Synthetic inputs cross the actual materialized views and the exact masking
  # functions. Include a rotated Zeek SSH log and a near miss.
  client --multiquery <<'SQL'
INSERT INTO suricata.ingest (Timestamp, LogAttributes) VALUES
(now64(), map('event_type', 'alert', 'tx_id', '703', 'tx_guessed', 'true',
  'community_id', 'sample', 'http', '{"hostname":"host.example","url":"/a?token=sample","http_method":"GET","protocol":"HTTP/1.1"}',
  'alert', '{"xff":"192.0.2.4","signature":"sample","signature_id":27,"severity":1}', 'xff', 'wrong-field')),
(now64(), map('event_type', 'alert', 'alert', '{"signature_id":28}')),
(now64(), map('event_type', 'http', 'http', '{"hostname":"host.example","url":"/b?key=sample","http_method":"POST","protocol":"HTTP/2","http_user_agent":"https://name:test@example.test"}'));

INSERT INTO zeek.ingest (Timestamp, LogAttributes) VALUES
(now64(), map('log.file.name', 'ssh.2026-12-24-12-00-00.log', 'uid', 'rotated', 'hasshServer', 'fallback')),
(now64(), map('log.file.name', 'ssh.log', 'uid', 'current', 'hassh_server', 'preferred')),
(now64(), map('log.file.name', 'notssh.log', 'uid', 'wrong'));

SELECT throwIf(count() != 1, 'HTTP or xff lost')
FROM suricata.alert WHERE tx_id = 703 AND tx_guessed
  AND http_url = '/a?token=<redacted>' AND http_hostname = 'host.example'
  AND http_http_method = 'GET' AND xff = '192.0.2.4'
  AND community_id = 'sample' AND alert_signature_id = 27 AND alert_signature = 'sample';

SELECT throwIf(count() != 1, 'absent alert metadata')
FROM suricata.alert WHERE alert_signature_id = 28 AND isNull(tx_id) AND xff = '' AND http_url = '';

SELECT throwIf(count() != 1, 'HTTP masking')
FROM suricata.http WHERE http_url = '/b?key=<redacted>'
  AND http_http_user_agent = 'https://<redacted>@example.test' AND http_protocol = 'HTTP/2';

SELECT throwIf(count() != 2 OR countIf(uid = 'rotated' AND hassh_server = 'fallback') != 1 OR
  countIf(uid = 'current' AND hassh_server = 'preferred') != 1, 'rotated SSH files')
FROM zeek.ssh WHERE uid != 'before';
SQL
) &
ingest_pid=$!
helper sample <<< "$cli $digest 51 51"
wait "$ingest_pid"
echo 'Delayed fresh events verified without another migration attempt.'
echo 'Sample passed. Combined alert tx_id + HTTP + nested xff, HTTP masking, Zeek SSH and negative controls passed.'
reject helper up <<< "$cli $digest 0 51"
reject helper up <<< "$cli $digest 51 51"
reject helper status <<< "$cli $digest 50 51"
reject helper sample <<< "$cli $digest 51 52"
[[ $(helper observe) == "v1 $cli $digest 51" ]]
[[ $(client -q 'SELECT count() FROM default.yuba_goose_version') == 6 ]]
echo 'No replays. Stale plan, already-current up and mismatched probe targets rejected.'
exec 8< "$dataRoot"
flock -nx 8
reject helper observe
flock -u 8
echo 'Concurrent host lock blocked.'

# Kill an actual Goose process in the gap between durable ClickHouse DDL and
# its version insert. Only this throwaway copy contains migration 52.
mkdir "$tmp/candidate"
cp -R migrations checks "$tmp/candidate/"
bundle="$tmp/candidate"
# Only an empty sample may be retried. A schema or masking error is final.
echo "SELECT throwIf(1, 'synthetic schema drift');" > "$bundle/checks/sample.sql"
read -r protocol cli digest current <<< "$(helper observe)"
: > "$tmp/sample-delays"
stub_delays=yes reject helper sample <<< "$cli $digest 51 51"
[[ ! -s "$tmp/sample-delays" ]]
cp checks/sample.sql "$bundle/checks/sample.sql"
echo 'Schema verification failure stopped immediately.'
# Unsupported statement forms fail before Goose can create any version.
cat > "$bundle/migrations/052_interruption.sql" <<'SQL'
-- +goose NO TRANSACTION
-- +goose Up
SELECT 1;
SQL
read -r protocol cli digest current <<< "$(helper observe)"
reject helper up <<< "$cli $digest 51 52"
[[ $(client -q "SELECT max(version_id) FROM default.yuba_goose_version") == 51 ]]
cat > "$bundle/migrations/052_interruption.sql" <<'SQL'
-- +goose NO TRANSACTION
-- +goose Up
ALTER TABLE suricata.alert ADD COLUMN IF NOT EXISTS yuba_fixture UInt8;
SELECT throwIf(sleep(2) != 0, 'fixture pause');
SQL
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 51 ]]
# Invoked by the exported subprocess in helper().
# shellcheck disable=SC2329
goose() {
  if [[ $* == *' up-to 52' ]]; then
    command goose "$@" &
    local child=$!
    for _ in {1..30}; do
      if [[ $(client -q "SELECT count() FROM system.columns WHERE database='suricata' AND table='alert' AND name='yuba_fixture'") == 1 ]]; then
        kill -KILL "$child"
        wait "$child" || :
        touch "$dataRoot/interrupted"
        return 137
      fi
      sleep 0.05
    done
    wait "$child"
    return
  fi
  command goose "$@"
}
export -f goose
reject helper up <<< "$cli $digest 51 52"
unset -f goose
[[ -f $tmp/interrupted ]]
[[ $(helper observe) == "v1 $cli $digest 51" ]]
helper up <<< "$cli $digest 51 52"
helper status <<< "$cli $digest 52 52"
helper sample <<< "$cli $digest 52 52"
[[ $(client -q 'SELECT count() FROM default.yuba_goose_version WHERE version_id=52') == 1 ]]
echo 'Killed Goose after committed test DDL. Version stayed at 51. Retry converged to 52 once.'
echo '-- unexpected change' >> "$bundle/migrations/052_interruption.sql"
reject helper observe
echo 'Altered applied migration refused.'
