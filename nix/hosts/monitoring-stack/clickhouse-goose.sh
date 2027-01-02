# shellcheck shell=bash
# The Nix wrapper fixes bundle, dataRoot, credential, port and the container
# commands. SSH supplies only a phase and the reviewed checksums/versions.
set -euo pipefail
umask 077
: "${bundle:?}" "${dataRoot:?}" "${credential:?}" "${port:?}"
export LC_ALL=C
# Consume the request before Podman can attach to SSH stdin.
if [[ $1 != observe && $1 != zeek-verify ]]; then
  read -r expected_cli expected_hash expected_version target
fi
exec < /dev/null
cd "$bundle"
# FD 9 is held by the NixOS activation guard across this exec.
exec 8< "$dataRoot"
flock -nx 8
history_file="$dataRoot/yuba-goose.sha256"
table=yuba_goose_version
migrations=(migrations/*.sql)
for i in "${!migrations[@]}"; do
  [[ ${migrations[i]} =~ ^migrations/([0-9]{3})_[a-z][a-z0-9_]*\.sql$ ]]
  (( 10#${BASH_REMATCH[1]} == 47 + i ))
done
[[ ${migrations[0]} == migrations/047_baseline.sql ]]
last_file=${migrations[-1]##*/}
last=$((10#${last_file%%_*}))
manifest=$(sha256sum "${migrations[@]}" checks/sample.sql | sha256sum | cut -d' ' -f1)
cli=$(goose -version)
cli=${cli##* }
[[ $cli =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]

# Status and version in Goose may *create* the history table. Observation uses
# only read-only queries, including before the first migration on an old host.
query() { ch --readonly 1 --format TSVRaw --query "$1"; }
observe_history() {
  current=0
  local exists rows line n f i=0
  exists=$(query "EXISTS TABLE default.$table")
  if [[ $exists == 1 ]]; then
    rows=$(query "SELECT version_id, is_applied FROM default.$table ORDER BY version_id")
    # Goose inserts an initial 0. Require a complete, unique, forward prefix.
    while IFS= read -r line; do
      if (( i == 0 )); then
        n=0
      else
        f=${migrations[i-1]##*/}
        n=$((10#${f%%_*}))
      fi
      [[ $line == "$n"$'\t'1 ]]
      current=$n
      ((++i))
    done <<< "$rows"
  else
    [[ $exists == 0 ]]
  fi

  # Keep only file hashes beside the data disk, independent of host rollback.
  # Goose stores version numbers but has no migration-content checksums. Seal
  # the candidate before up so an interrupted DDL can retry only identical SQL.
  if [[ -e $history_file ]]; then
    local count
    count=$(wc -l < "$history_file")
    (( count >= i - 1 && count <= ${#migrations[@]} && count > 0 ))
    sha256sum "${migrations[@]:0:count}" | cmp -s - "$history_file"
  else
    (( current == 0 ))
  fi
  if (( current == 0 )); then
    ch --readonly 1 --multiquery < migrations/047_baseline.sql > /dev/null
  fi
}

# Parse the candidate with the server distribution's own SQL formatter first.
# Only the reviewed forward forms used by this stack are permitted, and new
# tables and materialized views only by exact name. In particular, there is no
# arbitrary up/down, data rewrite or destructive DDL.
preflight() {
  goose -env none -dir migrations validate > /dev/null
  local f version state=none
  local exists
  exists=$(query 'EXISTS TABLE zeek.schema_migrations')
  if [[ $exists == 1 ]]; then
    state=$(query "SELECT multiIf(countIf(migration_id='001_ipv6_addresses')>0, 'complete',
      countIf(startsWith(migration_id,'001_ipv6_addresses:'))>0, 'unfinished', 'none') FROM zeek.schema_migrations")
  fi
  if [[ $state == unfinished ]]; then
    echo 'Resume 001_ipv6_addresses before Goose up' >&2
    exit 1
  fi
  for f in "${migrations[@]}"; do
    version=${f##*/}
    version=$((10#${version%%_*}))
    format_sql < "$f" | awk -v pending="$((version > current))" -v state="$state" '
      pending && /^ALTER TABLE zeek\.[a-z0-9_]+ \(MODIFY QUERY / &&
          $3 !~ /^zeek\.(arp_mv|dhcp_mv|ja4d_mv)$/ {
        # IPv4 columns until the owner migration, IPv6 columns after it.
        if (state == "complete" && tolower($0) ~ /ipv4/) refused = "IPv4"
        if (state == "none" && $0 ~ /toIPv6OrDefault/) refused = "IPv6"
        if (refused) {
          print "001_ipv6_addresses: " refused " projection refused for " $3 > "/dev/stderr"
          exit 1
        }
      }
      /^$/ || /^;$/ || /^SELECT throwIf\(/ || /^CREATE FUNCTION IF NOT EXISTS / { next }
      /^CREATE TABLE IF NOT EXISTS aether\.vigil_audit_arrivals \(/ { next }
      /^CREATE MATERIALIZED VIEW IF NOT EXISTS aether\.vigil_audit_arrivals_mv TO aether\.vigil_audit_arrivals AS SELECT / { next }
      $0 == "CREATE TABLE IF NOT EXISTS aether.cloudtrail_ingest (`Timestamp` DateTime64(9) CODEC(Delta(8), ZSTD(1)), `TraceId` String CODEC(ZSTD(1)), `SpanId` String CODEC(ZSTD(1)), `TraceFlags` UInt8, `SeverityText` LowCardinality(String) CODEC(ZSTD(1)), `SeverityNumber` UInt8, `ServiceName` LowCardinality(String) CODEC(ZSTD(1)), `Body` String CODEC(ZSTD(1)), `ResourceSchemaUrl` LowCardinality(String) CODEC(ZSTD(1)), `ResourceAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `ScopeSchemaUrl` LowCardinality(String) CODEC(ZSTD(1)), `ScopeName` String CODEC(ZSTD(1)), `ScopeVersion` LowCardinality(String) CODEC(ZSTD(1)), `ScopeAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `LogAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `EventName` String CODEC(ZSTD(1))) ENGINE = `Null`;" { next }
      $0 == "CREATE TABLE IF NOT EXISTS aether.cloudtrail_events (`Timestamp` DateTime64(9) CODEC(Delta(8), ZSTD(1)), `TraceId` String CODEC(ZSTD(1)), `SpanId` String CODEC(ZSTD(1)), `TraceFlags` UInt8, `SeverityText` LowCardinality(String) CODEC(ZSTD(1)), `SeverityNumber` UInt8, `ServiceName` LowCardinality(String) CODEC(ZSTD(1)), `Body` String CODEC(ZSTD(1)), `ResourceSchemaUrl` LowCardinality(String) CODEC(ZSTD(1)), `ResourceAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `ScopeSchemaUrl` LowCardinality(String) CODEC(ZSTD(1)), `ScopeName` String CODEC(ZSTD(1)), `ScopeVersion` LowCardinality(String) CODEC(ZSTD(1)), `ScopeAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `LogAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(1)), `EventName` String CODEC(ZSTD(1)), `event_id` String CODEC(ZSTD(1)), `event_time` String CODEC(ZSTD(1)), `event_name` LowCardinality(String) CODEC(ZSTD(1)), `event_source` LowCardinality(String) CODEC(ZSTD(1)), INDEX idx_event_time_bloom event_time TYPE bloom_filter(0.01) GRANULARITY 4) ENGINE = ReplacingMergeTree(Timestamp) PARTITION BY toYYYYMM(coalesce(parseDateTime64BestEffortOrNull(event_time, 3, \047UTC\047), Timestamp)) ORDER BY (event_id) SETTINGS index_granularity = 8192;" { next }
      $0 == "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_events_mv TO aether.cloudtrail_events AS SELECT Timestamp, TraceId, SpanId, TraceFlags, SeverityText, SeverityNumber, ServiceName, Body, ResourceSchemaUrl, ResourceAttributes, ScopeSchemaUrl, ScopeName, ScopeVersion, ScopeAttributes, LogAttributes, EventName, JSONExtractString(Body, \047event_id\047) AS event_id, JSONExtractString(Body, \047event_time\047) AS event_time, JSONExtractString(Body, \047event_name\047) AS event_name, JSONExtractString(Body, \047event_source\047) AS event_source FROM aether.cloudtrail_ingest WHERE (JSONExtractBool(Body, \047vigil_summary\047) = 0) AND (JSONType(Body, \047event_id\047) = \047String\047) AND (JSONExtractString(Body, \047event_id\047) != \047\047);" { next }
      $0 == "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_otel_fallback_mv TO otel.otel_logs AS SELECT Timestamp, TraceId, SpanId, TraceFlags, SeverityText, SeverityNumber, ServiceName, Body, ResourceSchemaUrl, ResourceAttributes, ScopeSchemaUrl, ScopeName, ScopeVersion, ScopeAttributes, LogAttributes, EventName FROM aether.cloudtrail_ingest WHERE (JSONExtractBool(Body, \047vigil_summary\047) != 0) OR (JSONType(Body, \047event_id\047) != \047String\047) OR (JSONExtractString(Body, \047event_id\047) = \047\047);" { next }
      $0 == "CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_arrivals_mv TO aether.vigil_audit_arrivals AS SELECT Timestamp, ResourceAttributes[\047provider\047] AS Provider, ResourceAttributes[\047collector\047] AS Collector, JSONExtractString(Body, \047event_id\047) AS EventId, Body FROM aether.cloudtrail_ingest WHERE (ServiceName = \047vigil\047) AND ((ResourceAttributes[\047provider\047]) IN (\047aws\047, \047gcp\047, \047oci\047)) AND ((ResourceAttributes[\047collector\047]) != \047\047) AND (JSONType(Body) = \047Object\047) AND (JSONType(Body, \047event_id\047) = \047String\047) AND (JSONExtractString(Body, \047event_id\047) != \047\047) AND (JSONExtractBool(Body, \047vigil_summary\047) = 0);" { next }
      /^ALTER TABLE [a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]* \(MODIFY QUERY SELECT / { if (!index($0, "), (")) next }
      /^ALTER TABLE (otel|aether|zeek|suricata|estate_updates)\.[a-z_][a-z0-9_]* \(MODIFY COMMENT \047[^\047;\\]+\047\);?$/ { next }
      /^ALTER TABLE (otel|aether|zeek|suricata|estate_updates)\.[a-z_][a-z0-9_]* MODIFY COMMENT \047[^\047;\\]+\047;?$/ { next }
      /^ALTER TABLE [a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]* \(ADD COLUMN IF NOT EXISTS / {
        gsub(/, \(ADD COLUMN IF NOT EXISTS /, "")
        if (!index($0, ", (")) next
      }
      /^CREATE OR REPLACE VIEW aether\.tailnet_attributed_conn AS SELECT [^;]+;?$/ {
        rest = substr($0, 8)
        if (rest !~ /(^|[^A-Za-z0-9_])(CREATE|DROP|TRUNCATE|DELETE|ALTER|INSERT|GRANT|REVOKE|SETTINGS|DEFINER|SQL SECURITY|UNION|FORMAT|INTO)([^A-Za-z0-9_]|$)/ &&
            tolower($0) !~ /[^a-z0-9_](url|remote|remotesecure|s3|file|hdfs|mysql|postgresql|jdbc|odbc|executable|cluster|input)\(/) next
      }
      { exit 1 }
    '
  done
}

run_goose() {
  local encoded url
  encoded=$(sed -n 's/^CLICKHOUSE_PASSWORD=//p' "$credential" | jq -Rr @uri)
  [[ -n $encoded && $encoded != *$'\n'* ]]
  url="clickhouse://aether:$encoded@127.0.0.1:$port/default"
  if [[ $1 == status ]]; then
    url+='?readonly=1'
  fi
  GOOSE_DRIVER=clickhouse GOOSE_DBSTRING="$url" \
    goose -env none -table "$table" -dir migrations -timeout 5m "$@"
}

# The last view can be newer than every event when status finishes. Give
# ingest a bounded window, retrying only the specific missing-row check.
# Print every failed attempt's ClickHouse error text to stderr before deciding
# whether to retry. Query errors, schema drift and mask failures stop immediately.
sample() {
  local delay result
  for delay in 0 1 2 4 8 15; do
    if (( delay )); then sleep "$delay"; fi
    if result=$(ch --readonly 1 --max_threads 1 --max_execution_time 15 --max_rows_to_read 100000 \
        --multiquery < checks/sample.sql 2>&1 > /dev/null); then
      return 0
    fi
    printf '%s\n' "$result" >&2
    [[ $result == *"DB::Exception: no post-migration "*" sample:"* ]] || return 1
  done
  return 1
}

observe_history
if [[ $1 == observe ]]; then
  printf 'v1 %s %s %s\n' "$cli" "$manifest" "$current"
  exit 0
fi
if [[ $1 == zeek-verify ]]; then
  (( current == last && last >= 53 ))
  result=$(run_goose status 2>&1)
  [[ $result != *Pending* && $result == *"$last_file"* ]]
  # A verified, unfinished owner migration resumes without a fresh sample.
  # Its table exchange can leave zeek.ssh empty, and route 1 sends every new
  # SSH event to the staging table, so fresh traffic alone cannot satisfy the
  # sample. The checksum check seals the stored progress to this exact
  # artifact. A complete migration and every other caller keep the sample.
  mid_migration=0
  if [[ $(query 'EXISTS TABLE zeek.schema_migrations') == 1 ]]; then
    rows=$(query "SELECT countIf(migration_id='001_ipv6_addresses'),
      countIf(startsWith(migration_id,'001_ipv6_addresses:')),
      countIf(checksum!='$ARTIFACT') FROM zeek.schema_migrations WHERE startsWith(migration_id,'001_ipv6_addresses')")
    read -r complete marks foreign <<< "$rows"
    if (( complete == 0 && marks > 0 && foreign == 0 )); then mid_migration=1; fi
  fi
  if (( mid_migration == 0 )); then
    if ! sample; then
      echo '001_ipv6_addresses: sample check failed. Run again after new events arrive.' >&2
      exit 1
    fi
  fi
  if (( mid_migration == 1 )) && [[ $2 == preflight ]]; then
    # Preflight promises to write nothing. It must not pass a gate that the
    # run behind it cannot use to qualify this mid-migration state.
    echo '001_ipv6_addresses: migration is unfinished. Run again without preflight to resume it.' >&2
    exit 1
  fi
  return 0
fi
[[ $cli == "$expected_cli" && $manifest == "$expected_hash" && $current == "$expected_version" && $last == "$target" ]]

case "$1" in
  up)
    (( current < last ))
    preflight
    sha256sum "${migrations[@]}" > "$history_file.new"
    mv -f "$history_file.new" "$history_file"
    run_goose up-to "$last" >&2
    observe_history
    ;;
  status)
    (( current == last ))
    result=$(run_goose status 2>&1)
    [[ $result != *Pending* && $result == *"$last_file"* ]]
    ;;
  sample)
    (( current == last ))
    sample
    ;;
  *) exit 2 ;;
esac
(( current == last ))
printf 'ok %d\n' "$current"
