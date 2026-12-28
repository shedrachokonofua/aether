#!/usr/bin/env bash
# Run under the Aether Nix shell with the pinned pkgs.goose and flock on PATH.
# This harness only starts isolated loopback ClickHouse instances in a tmpdir.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle=$PWD
repo_bundle=$PWD
pinned=$(sed -n 's/.*clickhouse-server:\([0-9.]*\)@sha256:.*/\1/p' ../nix/hosts/monitoring-stack/clickhouse.nix)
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
previous=$((last - 1))
next=$((last + 1))
last_padded=$(printf '%03d' "$last")
next_padded=$(printf '%03d' "$next")
expected_history_rows=$((${#repo_migrations[@]} + 1))
expected_versions="0"
for m in "${repo_migrations[@]}"; do
  mf=${m##*/}
  expected_versions+=",$((10#${mf%%_*}))"
done
expected_changed='aether.cloudtrail_arrivals_mv,aether.cloudtrail_events,aether.cloudtrail_events_mv,aether.cloudtrail_ingest,aether.cloudtrail_otel_fallback_mv,aether.k8s_flows_ztunnel_mv,aether.tailnet_attributed_conn,aether.vigil_audit_arrivals,aether.vigil_audit_arrivals_mv,suricata.alert,suricata.alert_mv,suricata.http_mv,zeek.ssh_mv'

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
  cd "$repo_bundle"
}

ledger() {
  local digest
  digest=$(sha256sum "$repo_bundle/$3" | cut -d' ' -f1)
  client -q "INSERT INTO $1.schema_migrations (migration_id,checksum) VALUES ('$2','$digest')"
}

reconstruct_baseline() {
  cd "$repo_bundle"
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

# One Vigil record as it arrives in otel.otel_logs. Arguments: provider,
# collector, Body, then optionally Timestamp and ServiceName. Hex carries the
# Body so that no client escaping changes its bytes.
hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
insert_vigil_record() {
  client -q "INSERT INTO otel.otel_logs (Timestamp, ServiceName, ResourceAttributes, Body)
             SELECT {ts:DateTime64(9)}, {service:String},
                    map('provider', {provider:String}, 'collector', {collector:String}), unhex({body:String})" \
    --param_provider="$1" --param_collector="$2" --param_body="$(hex "$3")" \
    --param_ts="${4:-$(client -q 'SELECT now64(9)')}" --param_service="${5:-vigil}"
}

insert_cloudtrail_ingest_record() {
  client -q "INSERT INTO aether.cloudtrail_ingest (Timestamp, ServiceName, ResourceAttributes, Body)
             SELECT {ts:DateTime64(9)}, {service:String},
                    map('provider', {provider:String}, 'collector', {collector:String}), unhex({body:String})" \
    --param_provider="$1" --param_collector="$2" --param_body="$(hex "$3")" \
    --param_ts="${4:-$(client -q 'SELECT now64(9)')}" --param_service="${5:-vigil}"
}

insert_fresh_samples() {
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

# One ztunnel "connection complete" line, as the central collector stores it.
tunnel='info access connection complete src.workload="web-0" src.namespace="demo" dst.addr=10.244.1.5:15008 dst.hbone_addr=10.244.1.5:5432 dst.workload="db-0" dst.namespace="demo" direction="inbound" bytes_sent=10 bytes_recv=20'
log_line() {
  local body=$1 namespace=${2:-istio-system} service=${3:-synthetic-mesh-proxy}
  client --param_body="${body//\\/\\\\}" --param_namespace="$namespace" --param_service="$service" -q "
    INSERT INTO otel.otel_logs (Timestamp, ServiceName, Body, ResourceAttributes)
    SELECT now64(9), {service:String}, {body:String},
           map('k8s.namespace.name', {namespace:String}, 'k8s.daemonset.name', 'ztunnel')"
}
ztunnel_flows() {
  client -q "SELECT SrcNamespace, DstNamespace, DPort, sum(Flows), sum(BytesSent), sum(BytesRecv)
             FROM aether.k8s_flows WHERE Source = 'ztunnel'
             GROUP BY SrcNamespace, DstNamespace, DPort ORDER BY ALL"
}
flow_cases() {
  log_line "$tunnel"
  log_line "${tunnel/dst.hbone_addr=10.244.1.5:5432 /}"
  log_line "${tunnel/direction=\"inbound\"/direction=\"outbound\"}"
  log_line "$tunnel" other-system
  log_line "${tunnel/src.namespace=\"demo\"/src.namespace=\"\"}"
  log_line "${tunnel/dst.namespace=\"demo\" /}"
  [[ $(ztunnel_flows) == $'demo\tdemo\t5432\t1\t10\t20' ]]
  # A view that throws would reject the source log insert.
  local bad=${tunnel//demo/malformed}
  bad=${bad/:5432/:99999999999999999999}
  bad=${bad/bytes_sent=10/bytes_sent=99999999999999999999999999}
  log_line "${bad/bytes_recv=20/bytes_recv=many}"
  [[ $(client -q "SELECT count() FROM otel.otel_logs WHERE position(Body, 'malformed') > 0") == 1 ]]
  [[ $(client -q "SELECT sum(Flows) FROM aether.k8s_flows WHERE SrcNamespace = 'malformed'") == 1 ]]
  echo "Inbound tunnel line: 1 flow, port 5432, 10/20 bytes. Rejected cases added none. Malformed numbers kept the log insert."
}

# --- Phase 1: Fresh baseline adoption (0 -> last) ---
start_server "$tmp/fresh"
echo "Integrated sequence: $expected_versions (final=$last, temp_successor=$next)"
reconstruct_baseline
echo 'Additive catalog reconstructed from 01–47.'
export bundle
reject helper observe
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql
observation=$(helper observe)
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
[[ $(wc -l < "$dataRoot/after") -eq 239 ]]
changed=$(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$dataRoot/before" "$dataRoot/after" | paste -sd, -)
[[ $changed == "$expected_changed" ]]
[[ $(client -q "SELECT count() FROM suricata.alert WHERE community_id='before'
                  AND isNull(tx_id) AND xff='' AND http_url=''") == 1 ]]
echo "232 before, 239 after, only $changed changed. Old alert preserved."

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
  insert_vigil_record aws aws.cloudtrail '{"event_id":"sample"}'
) &
ingest_pid=$!
helper sample <<< "$cli $digest $last $last"
wait "$ingest_pid"
echo 'Delayed fresh events verified without another migration attempt.'
echo 'Sample passed. Combined alert tx_id + HTTP + nested xff, HTTP masking, Zeek SSH, tailnet view, Vigil arrival and negative controls passed.'
flow_cases

# Two deliveries of one late event per provider. Each delivery keeps the exact
# event time and Body and gets its own arrival time.
late=$(client -q "SELECT concat(toString(now() - INTERVAL 20 MINUTE), '.123456789')")
body=$'{"event_id":"example-1", "actor":"caf\\u00e9 ☁",\n\t"path":"a\\\\b"}  '
for _ in first second; do
  insert_vigil_record aws aws.cloudtrail "$body" "$late"
  insert_vigil_record gcp gcp.audit "$body" "$late"
  insert_vigil_record oci oci.audit "$body" "$late"
done
client -q "SELECT Provider, Collector, count(), uniqExact(ArrivedAt),
             countIf(Timestamp = {ts:DateTime64(9)} AND hex(Body) = upper({body:String})),
             countIf(ArrivedAt > Timestamp + INTERVAL 19 MINUTE)
           FROM aether.vigil_audit_arrivals WHERE EventId = 'example-1'
           GROUP BY Provider, Collector ORDER BY Provider" \
  --param_ts="$late" --param_body="$(hex "$body")" > "$dataRoot/fidelity"
printf '%s\t%s\t2\t2\t2\t2\n' aws aws.cloudtrail gcp gcp.audit oci oci.audit | diff - "$dataRoot/fidelity"
echo 'AWS, GCP and OCI: two copies kept two arrival times, the exact nanosecond event time and Body.'

# Rejected and malformed records reach otel.otel_logs and add no arrival.
arrivals() { client -q 'SELECT count() FROM aether.vigil_audit_arrivals'; }
logs() { client -q 'SELECT count() FROM otel.otel_logs'; }
arrivals_before=$(arrivals) logs_before=$(logs) rejected=0
reject_record() {
  insert_vigil_record "$@"
  ((++rejected))
}
for body in '{"event_id":"x","vigil_summary":true}' '{"vigil_summary":true}' '{"event_id":7}' \
    '{"event_id":""}' '{"event_id":null}' '{"event_id":["x"]}' '{"other":"x"}' '["event_id"]' \
    '' 'not json' '{"event_id":' $'{"event_id":\xff' "$(printf '%.0s[' {1..5000})"; do
  reject_record aws aws.cloudtrail "$body"
done
reject_record aws '' '{"event_id":"x"}'
reject_record azure azure.audit '{"event_id":"x"}'
reject_record '' aws.cloudtrail '{"event_id":"x"}'
reject_record aws aws.cloudtrail '{"event_id":"x"}' '' other
client -q "INSERT INTO otel.otel_logs (Timestamp, ServiceName, Body) VALUES (now64(9), 'vigil', '{\"event_id\":\"x\"}')"
((++rejected))
[[ $(arrivals) == "$arrivals_before" && $(logs) == $((logs_before + rejected)) ]]
echo "$rejected rejected or malformed records inserted without error and added no arrival."

# Retention follows ArrivedAt, not the provider event time.
client -q "INSERT INTO aether.vigil_audit_arrivals (Timestamp, ArrivedAt, Provider, Collector, EventId)
           VALUES (now64(9), now64(3) - INTERVAL 8 DAY, 'aws', 'ttl', 'expired'),
                  (now64(9) - INTERVAL 30 DAY, now64(3), 'aws', 'ttl', 'old-event')"
client -q 'OPTIMIZE TABLE aether.vigil_audit_arrivals FINAL'
[[ $(client -q "SELECT arrayStringConcat(groupArray(EventId), ',') FROM aether.vigil_audit_arrivals WHERE Collector = 'ttl'") == old-event ]]
echo 'TTL removed the row that arrived 8 days ago and kept the old event that arrived now.'

# CloudTrail landing table (054): exact-complement routing, FINAL dedupe,
# event_time partitioning, single arrival per landing record, and no
# aether.vigil_summaries table.
[[ $(client -q 'EXISTS TABLE aether.vigil_summaries') == 0 ]]
echo 'Confirmed no aether.vigil_summaries table exists.'

ct_logs_before=$(logs)
ct_arrivals_before=$(arrivals)
ct_kept_body='{"event_id":"ct-kept-1","event_time":"2026-12-20T10:00:00.000Z","event_name":"AssumeRole","event_source":"sts.amazonaws.com","raw":{"userAgent":"vigil_summary-scanner/1.0"}}'
insert_cloudtrail_ingest_record aws aws.cloudtrail "$ct_kept_body" '2026-12-20 10:05:00.000000000'
client -q "SELECT throwIf(count() != 1, 'kept audit row missing from cloudtrail_events FINAL')
           FROM aether.cloudtrail_events FINAL
           WHERE event_id = 'ct-kept-1'
             AND event_time = '2026-12-20T10:00:00.000Z'
             AND event_name = 'AssumeRole'
             AND event_source = 'sts.amazonaws.com'
             AND hex(Body) = upper({body:String})" \
  --param_body="$(hex "$ct_kept_body")"
[[ $(logs) == "$ct_logs_before" ]]
[[ $(client -q "SELECT count() FROM aether.vigil_audit_arrivals WHERE EventId = 'ct-kept-1'") == 1 ]]
[[ $(arrivals) == $((ct_arrivals_before + 1)) ]]
echo 'CloudTrail kept audit row (with vigil_summary in user agent): 1 row in cloudtrail_events FINAL, 0 in otel.otel_logs, 1 in vigil_audit_arrivals.'

ct_logs_before=$(logs)
ct_arrivals_before=$(arrivals)
insert_cloudtrail_ingest_record aws aws.cloudtrail '{"vigil_summary":true,"collector":"aws.cloudtrail","event_id":"ct-summary-1"}' '2026-12-20 10:06:00.000000000'
[[ $(client -q "SELECT count() FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-summary-1'") == 0 ]]
[[ $(logs) == $((ct_logs_before + 1)) ]]
[[ $(client -q "SELECT count() FROM otel.otel_logs WHERE position(Body, 'ct-summary-1') > 0") == 1 ]]
[[ $(arrivals) == "$ct_arrivals_before" ]]
echo 'CloudTrail summary row: landed only in otel.otel_logs (0 in cloudtrail_events, 0 in vigil_audit_arrivals).'

ct_logs_before=$(logs)
ct_arrivals_before=$(arrivals)
ct_events_before=$(client -q 'SELECT count() FROM aether.cloudtrail_events FINAL')
for bad_ct_body in \
  '{"event_id":"","event_name":"EmptyId","event_source":"iam.amazonaws.com"}' \
  '{"event_id":42,"event_name":"NumId","event_source":"iam.amazonaws.com"}' \
  '{"other":"missing-id"}' \
  '["not-an-object"]' \
  '{not-json'; do
  insert_cloudtrail_ingest_record aws aws.cloudtrail "$bad_ct_body" '2026-12-20 10:07:00.000000000'
done
[[ $(client -q 'SELECT count() FROM aether.cloudtrail_events FINAL') == "$ct_events_before" ]]
[[ $(logs) == $((ct_logs_before + 5)) ]]
[[ $(arrivals) == "$ct_arrivals_before" ]]
echo 'CloudTrail empty, non-string, missing, non-object, and malformed event_id rows: landed only in otel.otel_logs.'

ct_logs_before=$(logs)
ct_arrivals_before=$(arrivals)
insert_cloudtrail_ingest_record aws aws.cloudtrail '{"event_id":"ct-dup-1","event_time":"2026-12-20T11:00:00.000Z","event_name":"OldName","event_source":"iam.amazonaws.com"}' '2026-12-20 11:00:00.000000000'
insert_cloudtrail_ingest_record aws aws.cloudtrail '{"event_id":"ct-dup-1","event_time":"2026-12-20T11:00:00.000Z","event_name":"NewName","event_source":"iam.amazonaws.com"}' '2026-12-20 11:05:00.000000000'
[[ $(client -q "SELECT count() FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-dup-1'") == 1 ]]
[[ $(client -q "SELECT event_name FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-dup-1'") == NewName ]]
[[ $(logs) == "$ct_logs_before" ]]
[[ $(client -q "SELECT count() FROM aether.vigil_audit_arrivals WHERE EventId = 'ct-dup-1'") == 2 ]]
[[ $(arrivals) == $((ct_arrivals_before + 2)) ]]
echo 'CloudTrail repeated event_id: FINAL collapsed 2 landing rows to 1 row (newest Timestamp won), 0 in otel.otel_logs, 2 arrival rows.'

ct_logs_before=$(logs)
insert_cloudtrail_ingest_record aws aws.cloudtrail '{"event_id":"ct-oct-1","event_time":"2026-10-06T12:00:00.000Z","event_name":"GetCallerIdentity","event_source":"sts.amazonaws.com"}' '2026-12-28 00:00:00.000000000'
insert_cloudtrail_ingest_record aws aws.cloudtrail '{"event_id":"ct-fallback-ts","event_time":"not-a-date","event_name":"GetCallerIdentity","event_source":"sts.amazonaws.com"}' '2026-11-15 00:00:00.000000000'
[[ $(client -q "SELECT _partition_id FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-oct-1'") == 202610 ]]
[[ $(client -q "SELECT _partition_id FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-fallback-ts'") == 202611 ]]
[[ $(logs) == "$ct_logs_before" ]]
echo 'CloudTrail partitioning: October event_time landed in partition 202610; unparseable event_time fell back to Timestamp partition 202611.'

ct_logs_before=$(logs)
ct_arrivals_before=$(arrivals)
insert_cloudtrail_ingest_record tailscale tailscale.audit '{"event_id":"ct-other-provider-1","event_time":"2026-12-20T12:00:00.000Z","event_name":"device.added","event_source":"tailscale"}' '2026-12-20 12:00:00.000000000'
[[ $(client -q "SELECT count() FROM aether.cloudtrail_events FINAL WHERE event_id = 'ct-other-provider-1'") == 1 ]]
[[ $(logs) == "$ct_logs_before" ]]
[[ $(arrivals) == "$ct_arrivals_before" ]]
echo 'CloudTrail non-arrival provider row: landed in cloudtrail_events only (0 in otel.otel_logs, 0 in vigil_audit_arrivals).'

reject helper up <<< "$cli $digest 0 $last"
reject helper up <<< "$cli $digest $last $last"
reject helper status <<< "$cli $digest $previous $last"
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
cp -R "$repo_bundle/migrations" "$repo_bundle/checks" "$tmp/candidate/"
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
  "CREATE TABLE IF NOT EXISTS aether.other (x UInt8) ENGINE = Memory;" \
  "CREATE TABLE IF NOT EXISTS aether.vigil_audit_arrivals_copy (x UInt8) ENGINE = Memory;" \
  "CREATE TABLE aether.vigil_audit_arrivals (x UInt8) ENGINE = Memory;" \
  "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.other_mv TO aether.vigil_audit_arrivals AS SELECT Body FROM otel.otel_logs;" \
  "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.vigil_audit_arrivals_mv TO aether.other AS SELECT Body FROM otel.otel_logs;" \
  "CREATE TABLE IF NOT EXISTS aether.cloudtrail_ingest (Timestamp DateTime64(9)) ENGINE = Null;" \
  "CREATE TABLE IF NOT EXISTS aether.cloudtrail_events (event_id String) ENGINE = ReplacingMergeTree ORDER BY (event_id);" \
  "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_events_mv TO aether.cloudtrail_events AS SELECT Body FROM aether.cloudtrail_ingest;" \
  "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_otel_fallback_mv TO otel.otel_logs AS SELECT Body FROM aether.cloudtrail_ingest;" \
  "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_arrivals_mv TO aether.vigil_audit_arrivals AS SELECT Body FROM aether.cloudtrail_ingest;" \
  "DROP TABLE aether.vigil_audit_arrivals;" \
  "DROP VIEW aether.vigil_audit_arrivals_mv;" \
  "DROP TABLE zeek.conn;"
do
  printf '%s\n' "-- +goose NO TRANSACTION" "-- +goose Up" "$bad_sql" > "$bundle/migrations/${next_padded}_interruption.sql"
  read -r protocol cli digest current <<< "$(helper observe)"
  reject helper up <<< "$cli $digest $last $next"
  [[ $(helper observe) == "v1 $cli $digest $last" ]]
  [[ $(client -q "SELECT max(version_id) FROM default.yuba_goose_version") == "$last" ]]
  echo "Preflight refused: ${bad_sql%% AS SELECT*}"
done
[[ $(client -q "SELECT arrayStringConcat(arraySort(groupArray(name)), ',') FROM system.tables
                  WHERE database = 'aether' AND (name LIKE 'other%' OR name LIKE 'vigil%')") == \
    vigil_audit_arrivals,vigil_audit_arrivals_mv ]]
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
cp "$repo_bundle/migrations/055_ztunnel_flow_view.sql" "$tmp/ztunnel-before-alter.sql"
echo '-- unexpected change' >> "$bundle/migrations/055_ztunnel_flow_view.sql"
reject helper observe
cp "$tmp/ztunnel-before-alter.sql" "$bundle/migrations/055_ztunnel_flow_view.sql"
echo 'Altered applied ztunnel migration refused.'

# Verify IPv6 zeek.conn attribution after replacing zeek.conn with IPv6 columns.
verify_tailnet_attribution ipv6
echo 'Tailnet attribution verified on IPv6 schema (mapped IPv4, native IPv6, inside/outside 60s window).'
stop_server

# --- Phase 2: Upgrade from 051 -> 052 -> last ---
bundle="$repo_bundle"
start_server "$tmp/upgrade"
reconstruct_baseline
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql

mkdir -p "$tmp/v51_bundle/migrations" "$tmp/v51_bundle/checks"
for m in "$repo_bundle"/migrations/04[7-9]_*.sql "$repo_bundle"/migrations/05[0-1]_*.sql; do
  cp "$m" "$tmp/v51_bundle/migrations/"
done
awk '/-- Verify the tailnet attribution view/{skip=1} skip && /^$/{skip=0; next} /^SELECT throwIf\(count\(\) != 6, .unexpected Vigil arrival column types.\)/{exit} !skip' \
  "$repo_bundle/checks/sample.sql" > "$tmp/v51_bundle/checks/sample.sql"

bundle="$tmp/v51_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 0 ]]
helper up <<< "$cli $digest 0 51"
[[ $(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -) == "0,47,48,49,50,51" ]]

mkdir -p "$tmp/v52_bundle/migrations" "$tmp/v52_bundle/checks"
for m in "$repo_bundle"/migrations/04[7-9]_*.sql "$repo_bundle"/migrations/05[0-2]_*.sql; do
  cp "$m" "$tmp/v52_bundle/migrations/"
done
awk '/^SELECT throwIf\(count\(\) != 6, .unexpected Vigil arrival column types.\)/{exit} {print}' \
  "$repo_bundle/checks/sample.sql" > "$tmp/v52_bundle/checks/sample.sql"

bundle="$tmp/v52_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 51 ]]
helper up <<< "$cli $digest 51 52"
[[ $(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -) == "0,47,48,49,50,51,52" ]]

insert_vigil_record aws aws.cloudtrail '{"event_id":"before-migration"}'
catalog > "$dataRoot/before"

mkdir -p "$tmp/v53_bundle/migrations" "$tmp/v53_bundle/checks"
for m in "$repo_bundle"/migrations/04[7-9]_*.sql "$repo_bundle"/migrations/05[0-3]_*.sql; do
  cp "$m" "$tmp/v53_bundle/migrations/"
done
# Sample for the 053 endpoint: keep through the Vigil arrival check.
awk '/no post-migration Vigil audit arrival sample/{print; exit} {print}' \
  "$repo_bundle/checks/sample.sql" > "$tmp/v53_bundle/checks/sample.sql"

bundle="$tmp/v53_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 52 ]]
helper up <<< "$cli $digest 52 53"
helper status <<< "$cli $digest 53 53"
catalog > "$dataRoot/after_v53"
[[ $(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$dataRoot/before" "$dataRoot/after_v53" | paste -sd, -) == \
    'aether.vigil_audit_arrivals,aether.vigil_audit_arrivals_mv' ]]
[[ $(client -q 'SELECT count() FROM aether.vigil_audit_arrivals') == 0 ]]
echo "Upgrade 051 -> 52 -> 53 converged. Two new arrival objects, no backfill."

# Upgrade from 053 to 054 (CloudTrail) with a 054-ending bundle.
mkdir -p "$tmp/v54_bundle/migrations" "$tmp/v54_bundle/checks"
for m in "$repo_bundle"/migrations/04[7-9]_*.sql "$repo_bundle"/migrations/05[0-4]_*.sql; do
  cp "$m" "$tmp/v54_bundle/migrations/"
done
cp "$repo_bundle/checks/sample.sql" "$tmp/v54_bundle/checks/sample.sql"

bundle="$tmp/v54_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == 53 ]]
helper up <<< "$cli $digest 53 $previous"
helper status <<< "$cli $digest $previous $previous"
catalog > "$dataRoot/after_v54"
[[ $(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$dataRoot/after_v53" "$dataRoot/after_v54" | paste -sd, -) == \
    'aether.cloudtrail_arrivals_mv,aether.cloudtrail_events,aether.cloudtrail_events_mv,aether.cloudtrail_ingest,aether.cloudtrail_otel_fallback_mv' ]]
[[ $(client -q 'SELECT count() FROM aether.cloudtrail_events FINAL') == 0 ]]
echo "Upgrade 051 -> 52 -> 53 -> $previous converged. Five new CloudTrail objects, no backfill."

# The view at 054 misses the inbound tunnel line.
log_line "$tunnel"
[[ $(client -q "SELECT count() FROM otel.otel_logs WHERE ServiceName = 'synthetic-mesh-proxy'") == 1 ]]
[[ -z $(ztunnel_flows) ]]
echo 'The view at 054 misses the inbound tunnel line.'

# Upgrade from 054 to 055 (ztunnel view) with the full repo bundle. $last is 055.
bundle="$repo_bundle"
read -r protocol cli digest current <<< "$(helper observe)"
[[ $current == "$previous" ]]
helper up <<< "$cli $digest $previous $last"
helper status <<< "$cli $digest $last $last"
catalog > "$dataRoot/after"
[[ $(awk 'NR == FNR {a[$1]=$2; next} a[$1] != $2 {print $1}' "$dataRoot/after_v54" "$dataRoot/after" | paste -sd, -) == \
    'aether.k8s_flows_ztunnel_mv' ]]
versions=$(client -q 'SELECT version_id FROM default.yuba_goose_version ORDER BY version_id' | paste -sd, -)
[[ $versions == "$expected_versions" ]]
echo "Upgrade 051 -> 52 -> 53 -> $previous -> $last converged. History $versions. Only aether.k8s_flows_ztunnel_mv changed at $last."
flow_cases
# An interrupted up repeats the ALTER. It must converge on the same catalog.
client --multiquery < migrations/055_ztunnel_flow_view.sql
catalog | cmp - "$dataRoot/after"
echo 'Interrupted ztunnel ALTER repeat converged to the same catalog.'

# A repeat finds nothing to apply, and the file itself is safe to run again.
reject helper up <<< "$cli $digest $last $last"
client --multiquery < "migrations/${last_padded}_ztunnel_flow_view.sql"
[[ $(helper observe) == "v1 $cli $digest $last" ]]
catalog | cmp - "$dataRoot/after"
echo 'Repeat: no replay, no catalog change.'

# Every other sample is fresh, but the only arrival predates the migration.
sleep 2
insert_fresh_samples
client -q "INSERT INTO aether.vigil_audit_arrivals (ArrivedAt, Provider, Collector, EventId)
           VALUES (now64(3) - INTERVAL 1 HOUR, 'aws', 'aws.cloudtrail', 'before-migration')"
reject client --readonly 1 --multiquery < checks/sample.sql
[[ $(< "$dataRoot/rejected") == *'no post-migration Vigil audit arrival sample'* ]]
insert_vigil_record oci oci.audit '{"event_id":"after-migration"}'
helper sample <<< "$cli $digest $last $last"
echo 'An arrival from before the migration did not satisfy the sample. A new one did.'

verify_tailnet_attribution ipv4
verify_tailnet_attribution ipv6
echo "Upgrade from 051 -> 52 -> 53 -> $previous -> $last passed IPv4/IPv6 attribution."

# A table with another retention must not pass the schema check.
client -q 'ALTER TABLE aether.vigil_audit_arrivals MODIFY TTL toDateTime(ArrivedAt) + INTERVAL 8 DAY'
reject client --readonly 1 --multiquery < checks/sample.sql
[[ $(< "$dataRoot/rejected") == *'Vigil arrival table, TTL or view no longer matches the migration'* ]]
echo 'Sample check refused an 8 day TTL.'
