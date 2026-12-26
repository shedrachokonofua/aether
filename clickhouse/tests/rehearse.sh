#!/usr/bin/env bash
# Run under the Aether Nix shell with the pinned pkgs.goose and flock on PATH.
# This harness only starts isolated loopback ClickHouse instances in a tmpdir.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle=$PWD
repo_bundle=$PWD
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

# Derive migration sequence numbers dynamically so adding forward migrations
# never leaves stale version assumptions in this harness.
repo_migrations=(migrations/*.sql)
last_file=${repo_migrations[-1]##*/}
last=$((10#${last_file%%_*}))
next=$((last + 1))
next_padded=$(printf '%03d' "$next")
expected_history_rows=$((${#repo_migrations[@]} + 1))
expected_versions="0"
for m in "${repo_migrations[@]}"; do
  mf=${m##*/}
  expected_versions+=",$((10#${mf%%_*}))"
done
expected_changed='aether.tailnet_attributed_conn,suricata.alert,suricata.alert_mv,suricata.http_mv,zeek.ssh_mv'

start_server() {
  local instance_dir=$1
  mkdir -p "$instance_dir"
  cd "$instance_dir"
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
  <storage_configuration><disks><telemetry><path>$instance_dir/telemetry/</path></telemetry></disks>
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
  export dataRoot="$instance_dir" credential="$instance_dir/clickhouse.env" port server_pid
  echo 'CLICKHOUSE_PASSWORD=fixture' > "$credential"
}

stop_server() {
  if [[ -n $server_pid ]]; then
    kill "$server_pid" 2>/dev/null || :
    wait "$server_pid" || :
    server_pid=
  fi
}

client() {
  kill -0 "$server_pid"
  CLICKHOUSE_PASSWORD=fixture clickhouse client --host=127.0.0.1 --port="$port" --user=aether "$@"
}

reconstruct_baseline() {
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
  ' > "$dataRoot/baseline.sql"
  client --multiquery < "$dataRoot/baseline.sql"
  ledger argos 001_initial 10-argos-schema.sql
  ledger estate_scan 001_initial 11-estate-scan-schema.sql
  ledger estate_scan 002_inventory 12-estate-scan-inventory.sql
  ledger estate_scan 003_service_observations 19-estate-scan-service-observations.sql
}

ledger() {
  local digest
  digest=$(sha256sum "$3" | cut -d' ' -f1)
  client -q "INSERT INTO $1.schema_migrations (migration_id,checksum) VALUES ('$2','$digest')"
}

catalog() {
  client -q "SELECT concat(database, '.', name), hex(SHA256(create_table_query))
             FROM system.tables
             WHERE database NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA', 'default')
             AND NOT startsWith(name, '.inner')
             ORDER BY 1"
}

export helper_script="$bundle/../nix/hosts/monitoring-stack/clickhouse-goose.sh"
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

insert_fresh_samples() {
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
SQL
}

verify_tailnet_attribution() {
  local mode=$1
  local base_ts='2026-12-24 12:00:00.000'
  local from_ts='2026-12-24 11:55:00.000'
  local to_ts='2026-12-24 12:05:00.000'
  client -q "TRUNCATE TABLE aether.tailnet_gateway_flows"
  client -q "TRUNCATE TABLE aether.tailnet_node_addresses"
  client -q "INSERT INTO aether.tailnet_node_addresses (Address, NodeId, NodeName, FirstSeen, LastSeen)
             VALUES ('100.101.102.103', 'n1', 'laptop.example.ts.net', '$base_ts', '$base_ts')"
  client --multiquery <<SQL
INSERT INTO aether.tailnet_gateway_flows (Timestamp, Gateway, InIf, Src, Dst, Proto, SPort, DPort) VALUES
(toDateTime64('$base_ts', 3) + INTERVAL 10 SECOND, 'gw', 'tsadmin0', '100.101.102.103', '10.0.5.7', 'tcp', 51514, 443),
(toDateTime64('$base_ts', 3) + INTERVAL 40 SECOND, 'gw', 'tsadmin0', '100.99.99.99', '10.0.5.7', 'tcp', 51514, 443),
(toDateTime64('$base_ts', 3) + INTERVAL 61 SECOND, 'gw', 'tsadmin0', '100.101.102.103', '10.0.5.8', 'tcp', 51515, 443),
(toDateTime64('$base_ts', 3) - INTERVAL 61 SECOND, 'gw', 'tsadmin0', '100.101.102.103', '10.0.5.9', 'tcp', 51516, 443),
(toDateTime64('$base_ts', 3) + INTERVAL 5 SECOND, 'gw', 'tsadmin0', '100.101.102.103', 'fe80::7a8d:afff:fe1e:4b63', 'tcp', 51517, 443);
SQL
  if [[ $mode == ipv4 ]]; then
    client -q "TRUNCATE TABLE zeek.conn"
    client --multiquery <<SQL
INSERT INTO zeek.conn (Timestamp, uid, id_orig_h, id_orig_p, id_resp_h, id_resp_p, proto, service, duration, orig_bytes, resp_bytes, conn_state, history, orig_pkts, resp_pkts, IngestedAt) VALUES
('$base_ts', 'in-window', '10.0.2.2', 51514, '10.0.5.7', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'too-late', '10.0.2.2', 51515, '10.0.5.8', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'too-early', '10.0.2.2', 51516, '10.0.5.9', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'non-gw-src', '10.0.5.18', 51514, '10.0.5.7', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts');
SELECT throwIf(count() != 1, 'ipv4 tailnet attribution count')
FROM aether.tailnet_attributed_conn(from = toDateTime64('$from_ts', 3), to = toDateTime64('$to_ts', 3));
SELECT throwIf(
  countIf(uid = 'in-window' AND TailnetSrc = '100.101.102.103' AND Device = 'laptop.example.ts.net'
          AND NodeId = 'n1' AND id_resp_h = '10.0.5.7' AND GatewaySkewMs = 10000) != 1,
  'ipv4 tailnet attribution fields')
FROM aether.tailnet_attributed_conn(from = toDateTime64('$from_ts', 3), to = toDateTime64('$to_ts', 3));
SQL
  else
    client --multiquery <<SQL
DROP TABLE IF EXISTS zeek.conn_hourly;
DROP TABLE zeek.conn;
CREATE TABLE zeek.conn (
  Timestamp DateTime64(9), uid String, id_orig_h IPv6, id_orig_p UInt16, id_resp_h IPv6, id_resp_p UInt16,
  proto LowCardinality(String), service LowCardinality(String), duration Float64,
  orig_bytes UInt64, resp_bytes UInt64, conn_state LowCardinality(String), history String,
  orig_pkts UInt64, resp_pkts UInt64, IngestedAt DateTime64(3, 'UTC')
) ENGINE = MergeTree() ORDER BY (Timestamp, id_orig_h);
INSERT INTO zeek.conn (Timestamp, uid, id_orig_h, id_orig_p, id_resp_h, id_resp_p, proto, service, duration, orig_bytes, resp_bytes, conn_state, history, orig_pkts, resp_pkts, IngestedAt) VALUES
('$base_ts', 'in-window', '::ffff:10.0.2.2', 51514, '::ffff:10.0.5.7', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'too-late', '::ffff:10.0.2.2', 51515, '::ffff:10.0.5.8', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'too-early', '::ffff:10.0.2.2', 51516, '::ffff:10.0.5.9', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'native-v6', '::ffff:10.0.2.2', 51517, 'fe80::7a8d:afff:fe1e:4b63', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts'),
('$base_ts', 'non-gw-src', 'fe80::1', 51514, '::ffff:10.0.5.7', 443, 'tcp', 'ssl', 1.0, 10, 20, 'SF', 'ShADadFf', 2, 2, '$base_ts');
SELECT throwIf(count() != 2, 'ipv6 tailnet attribution count')
FROM aether.tailnet_attributed_conn(from = toDateTime64('$from_ts', 3), to = toDateTime64('$to_ts', 3));
SELECT throwIf(
  countIf(uid = 'in-window' AND TailnetSrc = '100.101.102.103' AND Device = 'laptop.example.ts.net'
          AND NodeId = 'n1' AND id_resp_h = '10.0.5.7' AND GatewaySkewMs = 10000) != 1
  OR countIf(uid = 'native-v6' AND id_resp_h = 'fe80::7a8d:afff:fe1e:4b63' AND GatewaySkewMs = 5000) != 1,
  'ipv6 tailnet attribution fields')
FROM aether.tailnet_attributed_conn(from = toDateTime64('$from_ts', 3), to = toDateTime64('$to_ts', 3));
SQL
  fi
}

# --- Phase 1: Fresh baseline adoption (0 -> last) ---
start_server "$tmp/fresh"
echo "Disposable ClickHouse $(client -q 'SELECT version()'), $(goose -version)"
echo "Integrated sequence: $expected_versions (final=$last, temp_successor=$next)"
reconstruct_baseline
echo 'Additive catalog reconstructed from 01–47.'
export bundle
reject helper observe
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql
observation=$(helper observe)
echo "$observation"
read -r protocol cli digest current <<< "$observation"
[[ $protocol == v1 && $digest =~ ^[0-9a-f]{64}$ && $current == 0 ]]
[[ $(client -q 'EXISTS TABLE default.yuba_goose_version') == 0 ]]
echo 'Baseline guard rejects missing history. Observe made no version table.'
reject helper up <<< "$cli $digest $((last - 2)) $last"
reject helper up <<< "$cli bad-hash 0 $last"
[[ $(client -q 'EXISTS TABLE default.yuba_goose_version') == 0 ]]

# Preserve one real pre-migration row and the entire unrelated catalog.
catalog > "$dataRoot/before"
[[ $(wc -l < "$dataRoot/before") -eq 232 ]]
client -q "INSERT INTO suricata.ingest (Timestamp, LogAttributes)
           VALUES (now64(), map('event_type', 'alert', 'community_id', 'before'))"
client -q "INSERT INTO suricata.ingest (Timestamp, LogAttributes) VALUES (now64(), map('event_type', 'http'))"
client -q "INSERT INTO zeek.ingest (Timestamp, LogAttributes) VALUES (now64(), map('log.file.name', 'ssh.log', 'uid', 'before'))"
helper up <<< "$cli $digest 0 $last"
applied=$(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -)
echo "Applied versions $applied"
[[ $applied == "$expected_versions" ]]
check_nixos_fd=yes helper status <<< "$cli $digest $last $last"
[[ -f "$dataRoot/activation.lock" ]]
echo "NixOS activation lock retained through database helper."
: > "$dataRoot/sample-delays"
stub_delays=yes reject helper sample <<< "$cli $digest $last $last"
[[ $(paste -sd, "$dataRoot/sample-delays") == 1,2,4,8,15 ]]
echo "Historical rows alone failed the sample proof."
catalog > "$dataRoot/after"
[[ $(wc -l < "$dataRoot/after") -eq 232 ]]
changed=$(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$dataRoot/before" "$dataRoot/after" | paste -sd, -)
[[ $changed == "$expected_changed" ]]
[[ $(client -q "SELECT count() FROM suricata.alert WHERE community_id='before'
                  AND isNull(tx_id) AND xff='' AND http_url=''") == 1 ]]
echo "232 before and after, only $changed changed. Old alert preserved."

# Start verification before new events arrive. Insert in the following
# second because Goose timestamps have one-second resolution.
: > "$dataRoot/sample-delays"
(
  for _ in {1..100}; do
    [[ -s "$dataRoot/sample-delays" ]] && break
    sleep 0.1
  done
  [[ -s "$dataRoot/sample-delays" ]]
  sleep 1
  insert_fresh_samples
  client --multiquery <<'SQL'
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
helper sample <<< "$cli $digest $last $last"
wait "$ingest_pid"
echo 'Delayed fresh events verified without another migration attempt.'
echo 'Sample passed. Combined alert tx_id + HTTP + nested xff, HTTP masking, Zeek SSH and tailnet view check passed.'
reject helper up <<< "$cli $digest 0 $last"
reject helper up <<< "$cli $digest $last $last"
reject helper status <<< "$cli $digest $((last - 1)) $last"
reject helper sample <<< "$cli $digest $last $next"
[[ $(helper observe) == "v1 $cli $digest $last" ]]
[[ $(client -q 'SELECT count() FROM default.yuba_goose_version') == "$expected_history_rows" ]]
echo 'No replays. Stale plan, already-current up and mismatched probe targets rejected.'
exec 8< "$dataRoot"
flock -nx 8
reject helper observe
flock -u 8
echo 'Concurrent host lock blocked.'

verify_tailnet_attribution ipv4
echo 'Tailnet attribution verified on IPv4 schema (inside/outside 60s window, closest skew, non-gateway source).'

# Negative preflight controls and interrupted replacement recovery use a
# throwaway copy of the bundle with temporary successor migration $next_padded.
mkdir "$tmp/candidate"
cp -R "$bundle/migrations" "$bundle/checks" "$tmp/candidate/"
bundle="$tmp/candidate"
echo "SELECT throwIf(1, 'synthetic schema drift');" > "$bundle/checks/sample.sql"
read -r protocol cli digest current <<< "$(helper observe)"
: > "$dataRoot/sample-delays"
stub_delays=yes reject helper sample <<< "$cli $digest $last $last"
[[ ! -s "$dataRoot/sample-delays" ]]
cp "$repo_bundle/checks/sample.sql" "$bundle/checks/sample.sql"
echo 'Schema verification failure stopped immediately.'

for bad_sql in \
  "SELECT 1;" \
  "CREATE OR REPLACE VIEW aether.other_view AS SELECT 1;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS SELECT 1; DROP TABLE zeek.conn;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn (x String) AS SELECT 'a';" \
  "CREATE OR REPLACE MATERIALIZED VIEW aether.tailnet_attributed_conn TO aether.tailnet_flow_logs AS SELECT 1;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn DEFINER = aether SQL SECURITY DEFINER AS SELECT 1;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS SELECT 1 SETTINGS readonly = 0;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS SELECT 1 INTO OUTFILE '/dev/null';" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS SELECT 1 UNION ALL SELECT 2;" \
  "CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS SELECT * FROM url('http://example.test', 'CSV', 'x String');" \
  "CREATE OR REPLACE FUNCTION evil AS (x) -> x;" \
  "DROP TABLE zeek.conn;"
do
  printf '%s\n' "-- +goose NO TRANSACTION" "-- +goose Up" "$bad_sql" > "$bundle/migrations/${next_padded}_interruption.sql"
  read -r protocol cli digest current <<< "$(helper observe)"
  reject helper up <<< "$cli $digest $last $next"
  [[ $(client -q "SELECT max(version_id) FROM default.yuba_goose_version") == "$last" ]]
done
echo "All negative preflight forms rejected before Goose could record $next."

# Kill an actual Goose process in the gap between durable ClickHouse view
# replacement and its version insert. Repeat sleep(3) (the per-call maximum)
# so slower container client starts still catch the committed view reliably.
sed "s/AND replaceRegexpOne(toString(z.id_orig_h), '\^::ffff:', '') = '10.0.2.2'/AND replaceRegexpOne(toString(z.id_orig_h), '^::ffff:', '') = '10.0.2.2' AND z.uid != '__yuba_rehearsal__'/" \
  "$repo_bundle/migrations/052_tailnet_attributed_conn.sql" \
  > "$bundle/migrations/${next_padded}_interruption.sql"
printf "\nSELECT throwIf(sleep(3) != 0, 'fixture pause');\nSELECT throwIf(sleep(3) != 0, 'fixture pause');\nSELECT throwIf(sleep(3) != 0, 'fixture pause');\n" >> "$bundle/migrations/${next_padded}_interruption.sql"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == "$last" ]]
export next
# Invoked by the exported subprocess in helper().
# shellcheck disable=SC2329
goose() {
  if [[ $* == *" up-to $next" ]]; then
    command goose "$@" &
    local child=$!
    for _ in {1..100}; do
      if [[ $(client -q "SELECT count() FROM system.tables WHERE database='aether' AND name='tailnet_attributed_conn' AND position(create_table_query, '__yuba_rehearsal__') > 0") == 1 ]]; then
        kill -KILL "$child"
        wait "$child" || :
        touch "$dataRoot/interrupted"
        return 137
      fi
      command sleep 0.05
    done
    wait "$child"
    return
  fi
  command goose "$@"
}
export -f goose
reject helper up <<< "$cli $digest $last $next"
unset -f goose
if [[ ! -f $dataRoot/interrupted ]]; then
  echo "interruption window missed; helper output:" >&2
  cat "$dataRoot/rejected" >&2 || :
  exit 1
fi
[[ $(helper observe) == "v1 $cli $digest $last" ]] || { echo "observe after interruption did not stay at $last" >&2; exit 1; }
helper up <<< "$cli $digest $last $next"
helper status <<< "$cli $digest $next $next"
helper sample <<< "$cli $digest $next $next"
[[ $(client -q "SELECT count() FROM default.yuba_goose_version WHERE version_id=$next") == 1 ]]
echo "Killed Goose after committed view replacement. Version stayed at $last. Retry converged to $next once."
echo '-- unexpected change' >> "$bundle/migrations/${next_padded}_interruption.sql"
reject helper observe
echo 'Altered applied migration refused.'
echo '-- baseline tamper' >> "$bundle/migrations/047_baseline.sql"
reject helper observe
echo 'Altered baseline migration refused.'

# Verify IPv6 zeek.conn attribution after replacing zeek.conn with IPv6 columns.
verify_tailnet_attribution ipv6
echo 'Tailnet attribution verified on IPv6 schema (mapped IPv4, native IPv6, inside/outside 60s window).'
stop_server

# --- Phase 2: Upgrade from existing Goose history at 051 through all intervening versions ---
bundle="$repo_bundle"
start_server "$tmp/upgrade"
reconstruct_baseline
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql

mkdir -p "$tmp/v51_bundle/migrations" "$tmp/v51_bundle/checks"
for m in "$bundle"/migrations/04[7-9]_*.sql "$bundle"/migrations/05[0-1]_*.sql; do
  cp "$m" "$tmp/v51_bundle/migrations/"
done
awk '/-- Verify the tailnet attribution view/{skip=1} skip && /^$/{skip=0; next} !skip' "$bundle/checks/sample.sql" > "$tmp/v51_bundle/checks/sample.sql"

bundle="$tmp/v51_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 0 ]]
helper up <<< "$cli $digest 0 51"
[[ $(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -) == "0,47,48,49,50,51" ]]

# Upgrade to the full integrated repo bundle (051 -> last).
bundle="$repo_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 51 ]]
helper up <<< "$cli $digest 51 $last"
applied=$(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -)
[[ $applied == "$expected_versions" ]]
helper status <<< "$cli $digest $last $last"
sleep 1
insert_fresh_samples
helper sample <<< "$cli $digest $last $last"
verify_tailnet_attribution ipv4
verify_tailnet_attribution ipv6
echo "Upgrade from 051 converged to identical history ($expected_versions) and passed IPv4/IPv6 attribution."
