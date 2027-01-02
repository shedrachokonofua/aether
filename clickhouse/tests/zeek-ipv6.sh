# shellcheck shell=bash
# Sourced by rehearse.sh. All destructive operations stay inside its temp tree.
[[ ${ZEEK_IPV6_TEST_CLICKHOUSE_DISPOSABLE:-} == 1 ]] || exit 1
: "${tmp:?}" "${repo_bundle:?}" "${last:?}" "${next:?}" "${next_padded:?}" "${helper_script:?}"

# The production generation guard, on a temp host tree. A fake podman records
# whether the command got past the guard to the database.
# The guard check runs in a subshell so that its variables stay local.
# shellcheck disable=SC2030,SC2031
verify_generation_guard() (
  host="$tmp/host" runner="${helper_script%/*}/clickhouse-zeek-ipv6.sh"
  mkdir -p "$host"/{bin,data,run/lock,run/nixos,nix/var/nix/profiles,new/sw/bin,old/sw/bin}
  ln -s "$runner" "$host/new/sw/bin/zeek-ipv6"
  printf '#!%s\ntouch %q\nexit 1\n' "$BASH" "$host/database" > "$host/bin/podman"
  chmod +x "$host/bin/podman"
  export PATH="$host/bin:$PATH" production=yes hostRoot="$host" bundle="$repo_bundle" dataRoot="$host/data"
  export sourceDir="$repo_bundle/zeek-ipv6" gooseHelper="$helper_script" runner credential="$host/none" port=1 pin=fixture
  sha=$(cat "$sourceDir"/*.py "$sourceDir"/*.sql "$runner" "$gooseHelper" | sha256sum | cut -d' ' -f1)
  # Arguments: expected result, current system, system profile, booted system.
  check() {
    ln -sfn "$host/$2" "$host/run/current-system"
    ln -sfn "$host/$3" "$host/nix/var/nix/profiles/system"
    ln -sfn "$host/$4" "$host/run/booted-system"
    rm -f "$host/database"
    if bash "$runner" preflight "$sha" "$pin" > "$host/out" 2>&1; then echo 'guard fixture must not succeed' >&2; exit 1; fi
    if [[ $1 == accept ]]; then
      [[ -e $host/database ]] && ! grep -q 'Stale generation' "$host/out"
    else
      [[ ! -e $host/database ]] && grep -q 'Stale generation' "$host/out"
    fi || { echo "generation guard: expected $1 for $2 $3 $4" >&2; cat "$host/out" >&2; exit 1; }
  }
  check accept new new old   # activated and promoted, not yet booted
  check refuse new old old   # active system is not the profile
  check refuse old old old   # the command is not the one in the active system
)
verify_generation_guard

# The host log. The production report() sends each line to the real logger. The
# shim only adds options that print the message and need no journal.
verify_report_transport() (
  dir="$tmp/logger" real=$(command -v logger)
  mkdir -p "$dir/bin"
  printf '#!%s\nexec %q --socket-errors off --no-act --stderr "$@"\n' "$BASH" "$real" > "$dir/bin/logger"
  chmod +x "$dir/bin/logger"
  export PATH="$dir/bin:$PATH" PYTHONPATH="$repo_bundle/zeek-ipv6" PYTHONDONTWRITEBYTECODE=1 ARTIFACT JOURNAL=1
  ARTIFACT=$(printf '%064d' 0)
  # The originals and rows lines with 12-digit counts for all tables, then the
  # originals line again through the same logger arguments without the size.
  python3 - "$dir" <<'PY'
import json, subprocess, sys
import migrate

big = 10**12 - 1
counts = {t: {"copied": big, "late": big, "total": big} for t in migrate.TABLES}
snapshot = {t: [big, big, big] for t in migrate.TABLES}
send = subprocess.run


def capture(name):
    def run(args, **kwargs):
        if name == "control":
            at = args.index("--size")
            args = args[:at] + args[at + 2 :]
        with open(f"{sys.argv[1]}/{name}", "w") as out:
            return send(args, stderr=out, **kwargs)

    migrate.subprocess.run = run


for name in ("originals", "control"):
    capture(name)
    migrate.report("originals", retained_tables=migrate.TABLES, snapshot=snapshot, counts=counts)
capture("rows")
migrate.report("rows", counts=counts, snapshot={t: big for t in migrate.TABLES})
PY
  logged() { sed -n 's/^.*ZEEK_IPV6_REPORT //p' "$dir/$1"; }
  for name in originals rows; do
    logged "$name" | jq -e --arg kind "$name" \
      '.kind == $kind and (.counts | length) == 12 and ([.counts[].total] | unique) == [999999999999]' > /dev/null
  done
  [[ -n $(logged control) ]]
  if logged control | jq -e . > /dev/null 2>&1; then echo 'control: a cut line must not parse' >&2; exit 1; fi
  # A line over the limit stops the command and writes nothing.
  if python3 -c 'import migrate; migrate.report("rows", filler="x" * migrate.LINE_LIMIT)' > "$dir/out" 2> "$dir/err"; then
    echo 'a line over the logger limit must fail' >&2; exit 1
  fi
  [[ ! -s $dir/out ]]
  grep -q 'line not written' "$dir/err"
  if grep -q ZEEK_IPV6_REPORT "$dir/err"; then echo 'a long line reached the logger' >&2; exit 1; fi
)
verify_report_transport
start_server "$tmp/zeek"
: "${dataRoot:?}"
export bundle=$repo_bundle
reconstruct_baseline
ledger estate_scan 004_drop_legacy_services 40-estate-scan-drop-legacy-services.sql
read -r _ cli digest current <<< "$(helper observe)"
helper up <<< "$cli $digest $current $last"
helper status <<< "$cli $digest $last $last"
export sourceDir="$repo_bundle/zeek-ipv6" gooseHelper="$helper_script" runner="${helper_script%/*}/clickhouse-zeek-ipv6.sh"
export pin=fixture
sha=$(cat "$sourceDir"/*.py "$sourceDir"/*.sql "$runner" "$gooseHelper" | sha256sum | cut -d' ' -f1)
run() { bash "$runner" "${1:-run}" "$sha" "$pin"; }
assert() {
  local got
  got=$(client -q "$2")
  [[ $got == "$1" ]] || { echo "$3: expected $1, got $got" >&2; exit 1; }
}
kill_at() {
  local code=0
  KILL_AT=$1 run || code=$?
  [[ $code == 137 ]] || { echo "expected SIGKILL at $1, got $code" >&2; exit 1; }
}
kinds() { sed -n 's/^ZEEK_IPV6_REPORT //p' "$1" | jq -r .kind | sort | paste -sd' '; }
line() { sed -n 's/^ZEEK_IPV6_REPORT //p' "$1" | jq -c "select(.kind==\"$2\")"; }
client -q 'CREATE TABLE zeek.marker_guard (v UInt8) ENGINE=Memory; INSERT INTO zeek.marker_guard VALUES (1)'
ZEEK_IPV6_TEST_CLICKHOUSE_DISPOSABLE=0 reject run
assert 1 'SELECT sum(v) FROM zeek.marker_guard' marker
assert 0 'EXISTS TABLE zeek.schema_migrations' ledger
# Wait for the first whole second after the Goose version timestamp.
client -q 'SELECT sleepEachRow(1) FROM numbers(1)'
insert_fresh_samples
insert_vigil_record aws aws.cloudtrail '{"event_id":"sample"}'
# Preflight and a disk refusal change nothing.
state() {
  client -q "SELECT name, uuid, engine_full, create_table_query FROM system.tables WHERE database='zeek' ORDER BY name"
  client -q 'EXISTS TABLE zeek.schema_migrations'
  client -q 'SELECT * FROM default.yuba_goose_version ORDER BY version_id, tstamp'
  sha256sum < "$dataRoot/yuba-goose.sha256"
}
state > "$tmp/state"
run preflight > "$tmp/preflight"
cat "$tmp/preflight"
state | diff "$tmp/state" -
assert 0 'EXISTS TABLE zeek.schema_migrations' ledger
[[ $(kinds "$tmp/preflight") == 'disk preflight' ]]
line "$tmp/preflight" disk | jq -e '.status == "ok" and .required_bytes > 0 and .free_bytes >= .required_bytes' > /dev/null
line "$tmp/preflight" preflight | jq -e '.status == "ok" and .completed == false' > /dev/null
# The server reserves all free space on its default disk. A reload keeps the
# last value when the setting goes away, so the fixture sets it back to 0.
mkdir -p "$tmp/zeek/server.d"
keep_free() {
  printf '%s\n' '<clickhouse><storage_configuration><disks><default>' \
    "<keep_free_space_bytes>$1</keep_free_space_bytes>" \
    '</default></disks></storage_configuration></clickhouse>' > "$tmp/zeek/server.d/low-disk.xml"
  client -q 'SYSTEM RELOAD CONFIG'
}
reserve_all_free_space() {
  keep_free 1000000000000000000
  assert 0 "SELECT free_space FROM system.disks WHERE name='default'" 'low disk fixture'
}
reserve_all_free_space
for mode in preflight run; do
  if run "$mode" > "$tmp/low-disk" 2>&1; then echo "$mode must refuse a full disk" >&2; exit 1; fi
  cat "$tmp/low-disk"
  [[ $(kinds "$tmp/low-disk") == refusal ]]
  line "$tmp/low-disk" refusal |
    jq -e '.status == "error" and .reason == "disk" and .free_bytes < .required_bytes' > /dev/null
  state | diff "$tmp/state" -
done
keep_free 0
assert 1 "SELECT free_space > 0 FROM system.disks WHERE name='default'" 'disk fixture removed'
mkdir "$tmp/forward"
cp -r migrations checks "$tmp/forward/"
forward="$tmp/forward/migrations/${next_padded}_fixture.sql"
projection() {
  printf '%s\n' '-- +goose NO TRANSACTION' '-- +goose Up' "ALTER TABLE zeek.http_mv MODIFY QUERY SELECT Timestamp,
  toIPv${1}OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,toIPv${1}OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
  mask_web_text(LogAttributes['uri']) AS uri FROM zeek.ingest WHERE LogAttributes['log.file.name']='http.log';" > "$forward"
}
refuse() {
  local bundle="$tmp/forward" hash
  read -r _ _ hash _ <<< "$(helper observe)"
  reject helper up <<< "$cli $hash $last $next"
  grep -q 001_ipv6_addresses "$dataRoot/rejected"
  cmp "$tmp/seal" "$dataRoot/yuba-goose.sha256"
  assert "$last" 'SELECT max(version_id) FROM default.yuba_goose_version' guard
}
# Before the first ledger record the columns are still IPv4.
cp "$dataRoot/yuba-goose.sha256" "$tmp/seal"
projection 6
refuse
assert 0 'EXISTS TABLE zeek.schema_migrations' ledger
# The IPv4 form passes preflight. The server then rejects the unknown column,
# so nothing changes.
projection 4
sed -i "s/FROM zeek.ingest/, no_such_column FROM zeek.ingest/" "$forward"
read -r _ _ hash _ <<< "$(bundle="$tmp/forward" helper observe)"
if bundle="$tmp/forward" helper up <<< "$cli $hash $last $next" > "$tmp/accepted" 2>&1; then
  echo 'expected the server to reject the IPv4 fixture' >&2; exit 1
fi
grep -q no_such_column "$tmp/accepted"
if grep -q 'projection refused' "$tmp/accepted"; then echo 'IPv4 form refused before the migration' >&2; exit 1; fi
assert "$last" 'SELECT max(version_id) FROM default.yuba_goose_version' guard
cp "$tmp/seal" "$dataRoot/yuba-goose.sha256"
# Row expiry. The server removes a row that is past its TTL.
expiry_rows() {
  client --multiquery <<SQL
INSERT INTO zeek.ssh (Timestamp,uid) VALUES ($1,'$3');
INSERT INTO zeek.conn_hourly (hour,id_orig_h,connections) VALUES ($2,'192.0.2.99',1);
INSERT INTO zeek.dns_hourly (hour,query,queries) VALUES ($2,'$3.test',1);
SQL
}
optimize() {
  for t in "$@"; do client -q "OPTIMIZE TABLE zeek.$t FINAL"; done
}
client -q "INSERT INTO zeek.ssh (Timestamp,uid) VALUES (now(),'kept')"
expiry_rows 'now()-INTERVAL 91 DAY' 'now()-INTERVAL 366 DAY' expired
optimize ssh conn_hourly dns_hourly
client -q "SELECT count() FROM zeek.ssh WHERE uid='expired'" | grep -qx 0
kill_at before
assert 0 'EXISTS TABLE zeek.schema_migrations' ledger
assert 0 "SELECT count() FROM system.columns WHERE database='zeek' AND name IN ('migration_route','stored_at')" before
hour=$(client -q "SELECT toStartOfHour(now()-INTERVAL 1 HOUR)")
block() {
  client -q "INSERT INTO zeek.ingest (Timestamp,LogAttributes) SELECT toDateTime('$hour'),map(
    'log.file.name',file,'uid','$1','id.orig_h','192.0.2.8','id.resp_h','192.0.2.1','query','fixture.test',
    'orig_bytes','$2','resp_bytes','30','sensor','ids-stack-ens19') FROM (SELECT arrayJoin(['conn.log','dns.log']) AS file)"
}
client -q "INSERT INTO zeek.ingest(Timestamp,LogAttributes) VALUES (now(),map('uid','loss-control','log.file.name','weird.log','id.orig_h','fd00::10'))"
assert 1 "SELECT count() FROM zeek.weird WHERE id_orig_h=toIPv4('0.0.0.0')" ipv4-loss-control
block before 10
assert 1 'SELECT sum(queries) FROM zeek.dns_hourly' old-dns-hourly-sum
client --multiquery <<SQL
INSERT INTO zeek.dhcp (Timestamp,mac) VALUES (now(),'78:8d:af:1e:4b:63');
INSERT INTO zeek.conn (Timestamp,uid,proto,id_orig_p,id_resp_p,community_id) VALUES
(now(),'matched','icmp',134,133,'1:n3aRzqk8yoqQVM4M1GlQnX070E0='),
(now(),'miss','icmp',134,133,'1:no-match'),(now(),'legit','tcp',134,133,'1:no-match');
SQL
reject bash "$runner" run stale "$pin"
kill_at hourly-conn
projection 4
refuse
kill_at cutover
block late 25
kill_at stage
client -q "INSERT INTO zeek.ingest(Timestamp,LogAttributes) VALUES (now(),map('uid','stage','log.file.name','conn.log','id.orig_h','fe80::7','id.resp_h','ff02::1'))"
# These rows pass their TTL after the migration counts them. They go into the
# original tables, so they come before the exchange.
expiry=$(client -q 'SELECT toUnixTimestamp(now()+INTERVAL 45 SECOND)')
expiry_rows "toDateTime($expiry)-INTERVAL 90 DAY" "toDateTime($expiry)-INTERVAL 365 DAY" aging
# An interruption immediately after the SSH table exchange. The destination
# is empty and route 1 sends new SSH events to the staging table, so the
# Goose sample alone can never pass. A preflight must still write nothing.
kill_at exchange-ssh
assert 0 'SELECT count() FROM zeek.ssh' 'ssh exchanged empty'
state > "$tmp/mid-exchange"
reject run preflight
grep -q 'migration is unfinished' "$dataRoot/rejected"
state | diff "$tmp/mid-exchange" -
kill_at snapshot
while [[ $(client -q "SELECT toUnixTimestamp(now())>$expiry") == 0 ]]; do sleep 2; done
optimize ssh_ipv4 conn_hourly_ipv4 dns_hourly_ipv4
aged="hour<now()-INTERVAL 364 DAY"
got=$(client -q "SELECT concat(toString((SELECT count() FROM zeek.ssh_ipv4 WHERE uid='aging')),',',
  toString((SELECT count() FROM zeek.conn_hourly_ipv4 WHERE $aged)),',',toString((SELECT count() FROM zeek.dns_hourly_ipv4 WHERE query='aging.test')))")
[[ $got == 1,1,1 ]] || { echo "rows expired during the migration: $got" >&2; exit 1; }
# The resume after the SSH exchange needs no fresh SSH sample: sealed,
# unfinished progress is the qualification. The next kill proves that the
# resume ran the migration. The 'resume' event below lands in the staging
# table under route 1 and joins the migrated rows later.
client -q "INSERT INTO zeek.ingest(Timestamp,LogAttributes) VALUES (now(),map('uid','resume','log.file.name','ssh.log','id.orig_h','fd00::7','id.resp_h','fd00::8'))"
kill_at move-conn
assert 0 "SELECT count() FROM zeek.schema_migrations WHERE migration_id='001_ipv6_addresses:backfill:conn'" move
client -q "INSERT INTO zeek.ingest(Timestamp,ResourceAttributes,LogAttributes) SELECT now(),map('zeek.sensor','ids-stack-ens20'),map('uid','native','log.file.name',concat(file,'.log'),
 'id.orig_h','fd00::10','id.resp_h','fd00::20','uri','/api?apikey=FAKEKEY123&page=2','method','GET','sensor','ids-stack-ens20')
 FROM (SELECT arrayJoin(['conn','conn_long','ssh','mdns','ssdp','wireguard','notice','weird','dns','http','ssl','files']) file)"
kill_at verified
# A lost row that has not expired still stops completion.
client -q "DELETE FROM zeek.ssh WHERE uid='kept'"
reject run
grep -q 'row mismatch' "$dataRoot/rejected"
assert 0 "SELECT count() FROM zeek.schema_migrations WHERE migration_id IN ('001_ipv6_addresses','001_ipv6_addresses:verified')" loss
client -q "INSERT INTO zeek.ssh SELECT * REPLACE (toIPv6(id_orig_h) AS id_orig_h,toIPv6(id_resp_h) AS id_resp_h),0
  FROM zeek.ssh_ipv4 WHERE uid='kept'"
for h in conn_hourly dns_hourly; do
  if [[ $h == conn_hourly ]]; then
    key=id_orig_h value='toIPv6(id_orig_h)' old=toIPv4 new=toIPv6 name=192.0.2.99
  else
    key=query value=query old=toString new=toString name=aging.test
  fi
  client -q "DELETE FROM zeek.${h}_data WHERE $key=$new('$name') AND $aged"
  reject run
  grep -q "hourly mismatch\|$h" "$dataRoot/rejected"
  assert 0 "SELECT count() FROM zeek.schema_migrations WHERE migration_id IN ('001_ipv6_addresses','001_ipv6_addresses:verified')" "loss-$h"
  client -q "INSERT INTO zeek.${h}_data SELECT * REPLACE ($value AS $key),0,0 FROM zeek.${h}_ipv4 WHERE $key=$old('$name') AND $aged"
done
# The counts are recorded, then row expiry returns. A kill between the two
# must not count the rows again.
KILL_AT=retention run > "$tmp/first" && { echo 'expected SIGKILL at retention' >&2; exit 1; }
# After ":verified" no copy remains. Compare the resume refusal with both
# disk.sql estimates. A fixed reservation cannot keep a shared CI volume
# between the two prices while other jobs write to it.
estimate() {
  local sql
  sql=$(sed "s/__BACKFILLS__/$1/; s/;$//" "$sourceDir/disk.sql")
  client -q "SELECT ($sql)"
}
recorded_backfills=$(client -q "SELECT countIf(startsWith(migration_id,'001_ipv6_addresses:backfill:')) FROM zeek.schema_migrations")
[[ $recorded_backfills == 14 ]] || { echo "after :verified all 14 backfills must be recorded, got $recorded_backfills" >&2; exit 1; }
full_copy=$(estimate 0)
remaining=$(estimate "$recorded_backfills")
(( full_copy > remaining )) || { echo "the two disk prices must differ: $full_copy, $remaining" >&2; exit 1; }
state > "$tmp/verified-state"
reserve_all_free_space
reject run preflight
grep -q 'migration is unfinished' "$dataRoot/rejected"
state | diff "$tmp/verified-state" -
reject run
cat "$dataRoot/rejected"
[[ $(kinds "$dataRoot/rejected") == refusal ]]
line "$dataRoot/rejected" refusal | jq -e --argjson remaining "$remaining" --argjson full "$full_copy" '
  .status == "error" and .reason == "disk" and .free_bytes == 0
  and .required_bytes == $remaining and .required_bytes < $full' > /dev/null
state | diff "$tmp/verified-state" -
keep_free 0
echo "Resume requires $remaining bytes after $recorded_backfills backfills, below the full copy estimate of $full_copy."
# The resume restores expiry and drops the migration-only copies. A kill here
# leaves the ledger incomplete, and the next resume finishes.
kill_at cleanup
assert 0 "SELECT count() FROM zeek.schema_migrations WHERE migration_id='001_ipv6_addresses'" 'incomplete after cleanup'
assert 0 "SELECT count() FROM system.tables WHERE database='zeek' AND (name='ipv6_census' OR endsWith(name,'_snapshot'))" 'census and snapshots dropped'
# A kill after the completion record, before the completion line.
KILL_AT=complete run > "$tmp/killed" && { echo 'expected SIGKILL at complete' >&2; exit 1; }
[[ $(kinds "$tmp/killed") == '' ]] || { echo "killed run lines: $(kinds "$tmp/killed")" >&2; exit 1; }
assert 1 "SELECT count() FROM zeek.schema_migrations WHERE migration_id='001_ipv6_addresses'" completed
[[ $(kinds "$tmp/first") == 'dns_hourly history hourly_counts old_addresses originals recovery rows' ]] ||
  { echo "first run lines: $(kinds "$tmp/first")" >&2; exit 1; }
line "$tmp/first" recovery | jq -e '.candidates > 0 and .recovered > 0 and .recovered + .unmatched == .candidates' > /dev/null
first_run_id=$(line "$tmp/first" rows | jq -r .run_id)
stamp=$(client -q 'SELECT groupArray((migration_id,applied_at)) FROM (SELECT * FROM zeek.schema_migrations ORDER BY migration_id)')
run > "$tmp/repeat"
[[ $(kinds "$tmp/repeat") == 'completion completion external ingest kept pairs readers repeat schema tailnet types' ]] ||
  { echo "repeat lines: $(kinds "$tmp/repeat")" >&2; exit 1; }
# No full clock hour has started since the cutover.
for kind in pairs kept ingest; do
  line "$tmp/repeat" "$kind" | jq -e '.status=="empty" and .hour_start==null and .hour_end==null' > /dev/null
done
line "$tmp/repeat" external | jq -e '.local_as_external==0 and .global_returned==2 and .live_local_returned==0' > /dev/null
line "$tmp/repeat" readers | jq -e --arg sha "$(sha256sum "$sourceDir/media_device_cross_zone.sql" | cut -d' ' -f1)" \
  '.rule_uid=="media-device-cross-zone" and .sql_sha256==$sha and .rows_returned>=0 and .query_error==null' > /dev/null
[[ $(line "$tmp/repeat" repeat | jq -r .first_run_id) == "$first_run_id" ]]
# The first report is complete under first_run_id: the count lines that the
# first run printed, plus the completion line that a later run restores, with
# the cutover_at of that later run.
second_run_id=$(line "$tmp/repeat" repeat | jq -r .second_run_id)
line "$tmp/repeat" completion | jq -se --arg first "$first_run_id" --arg second "$second_run_id" \
  '(map(.run_id) | sort) == ([$first,$second] | sort) and (map(.cutover_at) | unique | length) == 1' > /dev/null
[[ $(sed -n 's/^ZEEK_IPV6_REPORT //p' "$tmp/first" "$tmp/repeat" |
  jq -r --arg first "$first_run_id" 'select(.run_id==$first) | .kind' | sort | paste -sd' ') \
  == 'completion dns_hourly history hourly_counts old_addresses originals recovery rows' ]]
assert "$stamp" 'SELECT groupArray((migration_id,applied_at)) FROM (SELECT * FROM zeek.schema_migrations ORDER BY migration_id)' repeat
for t in conn conn_long ssh mdns ssdp vpn_tunnel notice weird dns http ssl files; do
  assert 1 "SELECT count() FROM zeek.$t WHERE id_orig_h=toIPv6('fd00::10') AND id_resp_h=toIPv6('fd00::20')" "$t native pair"
done
assert 1 "SELECT count() FROM zeek.conn WHERE uid='native' AND sensor='ids-stack-ens20'" sensor
assert 1 "SELECT count() FROM zeek.conn WHERE uid='late' AND sensor='ids-stack-ens19' AND id_orig_h=toIPv6('192.0.2.8')" late
assert 1 "SELECT count() FROM zeek.dns WHERE uid='native'" mdns-excluded
assert 1 "SELECT count() FROM zeek.http WHERE method='GET' AND uri='/api?apikey=<redacted>&page=2'" mask
assert 1 "SELECT count() FROM zeek.conn WHERE uid='stage' AND id_orig_h=toIPv6('fe80::7')" stage
assert 1 "SELECT count() FROM zeek.conn WHERE uid='matched' AND id_orig_h=toIPv6('fe80::7a8d:afff:fe1e:4b63') AND id_resp_h=toIPv6('ff02::1')" recovery
assert 1 "SELECT count() FROM zeek.conn WHERE uid='miss' AND id_orig_h=toIPv6('::') AND id_resp_h=toIPv6('::')" unknown
assert 1 "SELECT count() FROM zeek.conn WHERE uid='legit' AND id_orig_h=toIPv6('::ffff:0.0.0.0')" legitimate
cut="(SELECT applied_at FROM zeek.schema_migrations WHERE migration_id='001_ipv6_addresses:cutover')"
assert '1,10,30,1,25,30,2' "SELECT arrayStringConcat([sumIf(connections,stored_at<$cut),sumIf(bytes_sent,stored_at<$cut),sumIf(bytes_received,stored_at<$cut),sumIf(connections,stored_at>=$cut),sumIf(bytes_sent,stored_at>=$cut),sumIf(bytes_received,stored_at>=$cut),sum(unique_destinations)],',') FROM zeek.conn_hourly WHERE hour='$hour'" split
assert '1,1,2' "SELECT arrayStringConcat([sumIf(queries,stored_at<$cut),sumIf(queries,stored_at>=$cut),sum(unique_clients)],',') FROM zeek.dns_hourly WHERE hour='$hour'" dns
assert 2 'SELECT sum(queries) FROM zeek.dns_hourly_ipv4' drained
assert 5 'SELECT sum(connections) FROM zeek.conn_hourly_ipv4' drained
# Compare all stored block metrics, independently of the migration snapshots.
for spec in 'conn id_orig_h connections,bytes_sent,bytes_received,unique_destinations' 'dns query queries,unique_clients'; do
  read -r t key fields <<< "$spec"
  oldkey=$key
  [[ $t != conn ]] || oldkey='toIPv6(id_orig_h)'
  sums="sum(${fields//,/),sum(})"
  client -q "SELECT hour,$oldkey,$sums FROM zeek.${t}_hourly_ipv4 WHERE hour>now()-INTERVAL 364 DAY GROUP BY 1,2 ORDER BY 1,2" > "$tmp/old"
  client -q "SELECT hour,$key,$sums FROM zeek.${t}_hourly WHERE migration_source=0 AND hour>now()-INTERVAL 364 DAY GROUP BY 1,2 ORDER BY 1,2" > "$tmp/copied"
  diff -u "$tmp/old" "$tmp/copied"
done
verify_tailnet_attribution migrated
# Row expiry is active again on every table that the migration paused.
assert 1 "SELECT count() FROM zeek.ssh WHERE uid='kept'" kept
# The new hourly views write to a named table, which OPTIMIZE must address.
optimize ssh conn_hourly_data dns_hourly_data
assert 0 "SELECT count() FROM zeek.ssh WHERE uid='aging'" restored
assert 0 "SELECT count() FROM zeek.conn_hourly WHERE hour<now()-INTERVAL 365 DAY" restored-conn-hourly
assert 0 "SELECT count() FROM zeek.dns_hourly WHERE query='aging.test'" restored-dns-hourly
assert 0 "SELECT count() FROM system.tables WHERE database='zeek' AND engine LIKE '%MergeTree'
  AND (startsWith(name,'.inner') OR endsWith(name,'_data') OR has(['conn','conn_long','ssh','mdns','ssdp','vpn_tunnel','notice','weird','dns','http','ssl','files'],replaceRegexpOne(name,'_(ipv4|stage)$','')))
  AND position(create_table_query,' TTL ')=0" ttl
# Completion drops the migration-only telemetry copies. The ledger and the
# retained _ipv4 originals keep their own lifecycle.
assert 0 "SELECT count() FROM system.tables WHERE database='zeek' AND (name='ipv6_census' OR endsWith(name,'_snapshot') OR endsWith(name,'_building') OR endsWith(name,'_copy'))" cleanup
assert 1 'EXISTS TABLE zeek.schema_migrations' 'ledger kept'
assert 12 "SELECT count() FROM system.tables WHERE database='zeek' AND has(['conn','conn_long','ssh','mdns','ssdp','vpn_tunnel','notice','weird','dns','http','ssl','files'],replaceRegexpOne(name,'_ipv4$','')) AND endsWith(name,'_ipv4')" 'retained originals'
# The normal sample gate is unchanged for a completed migration: it fails
# while the newest SSH row predates Goose 051 and passes after a fresh event.
client -q 'TRUNCATE TABLE zeek.ssh'
reject run
grep -q 'sample check failed' "$dataRoot/rejected"
client -q "INSERT INTO zeek.ingest(Timestamp,LogAttributes) VALUES (now(),map('uid','after','log.file.name','ssh.log','id.orig_h','fd00::9'))"
run > "$tmp/after-repeat"
assert 1 "SELECT count() FROM zeek.ssh WHERE uid='after'" 'normal gate passes with a fresh sample'
refuse
projection 6
bundle="$tmp/forward"
read -r _ _ digest _ <<< "$(helper observe)"
helper up <<< "$cli $digest $last $next"
helper status <<< "$cli $digest $next $next"
echo 'Zeek IPv6 migration and recovery passed.'
