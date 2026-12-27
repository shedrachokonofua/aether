# Checks pg_lattice 0.2.0 on a restored copy of Pop's data. Runs three times on one data directory: `old` on the image in
# production, `new` on the image under test, `back` on the image in production again. Prints counts only, never data.
set -euo pipefail
phase=$1 W=${WORK:-/work}
fail() { echo "[$phase] FAILED: $*"; exit 1; }
trap 'fail "line $LINENO"' ERR; set -E
case $phase in new) test -e "$W/done.old" ;; back) test -e "$W/done.new" ;; esac || fail 'the phase before did not finish'
export PGDATA=$W/pgdata PGHOST=$W/sock PGUSER=postgres PGDATABASE=postgres PGOPTIONS='-c client_min_messages=warning'
q() { psql -XqAt -v ON_ERROR_STOP=1 -v VERBOSITY=terse "$@"; }
say() { echo "[$phase] $*"; }
now() { date +%s; }
umask 077; mkdir -p "$PGHOST"; [ -z "${ROLLBACK-}" ] || printf '%s\n' "$ROLLBACK" > "$W/rollback.sql"
if [ "$phase" = old ]; then
  # Only what reads and writes need. Nothing that runs jobs, streams or calls out: this is a copy of live data.
  cat > "$W/pg.conf" <<CONF
listen_addresses = ''
unix_socket_directories = '$PGHOST'
shared_preload_libraries = '${PRELOAD-pg_trickle,pg_cedar,pg_lattice,pg_loro}'
cluster_name = 'pop-lattice-test'
archive_mode = off
wal_level = logical
max_worker_processes = 64
max_replication_slots = 64
max_connections = 100
restore_command = 'cp $W/%f %p'
recovery_target = immediate
recovery_target_action = promote
logging_collector = off
dynamic_shared_memory_type = mmap
shared_buffers = 512MB
CONF
  echo 'local all all trust' > "$W/hba.conf"
  : > "$PGDATA/postgresql.auto.conf"; chmod 700 "$PGDATA"
  [ -z "${RECOVER-1}" ] || touch "$PGDATA/recovery.signal"
fi
t=$(now)
pg_ctl -l "$W/log" -t 900 -o "-c config_file=$W/pg.conf -c hba_file=$W/hba.conf ${PG_OPTS-}" -w start >/dev/null || { grep -E 'FATAL|PANIC|ERROR' "$W/log" | tail -5; exit 1; }
trap 'rc=$?; pg_ctl -m fast -w stop >/dev/null || rc=1; exit $rc' EXIT
until [ "$(q -c 'select pg_is_in_recovery()')" = f ]; do sleep 1; done
[ "$(q -c 'show cluster_name')" = pop-lattice-test ]
say "started in $(( $(now) - t )) s, $(q -c 'show server_version')"
all=$(q -c "select datname from pg_database where datallowconn order by 1")
apps=; for d in $all; do [ "$(q -d "$d" -c "select to_regclass('app.records') is not null")" = t ] && apps="$apps $d"; done
say "databases: $(wc -w <<<"$all" | tr -d ' '), with records: $(wc -w <<<"$apps" | tr -d ' ')"

versions() { for d in $all; do q -d "$d" -c "select coalesce((select extversion from pg_extension where extname='pg_lattice'),'none')"; done | sort | uniq -c | awk '{printf "%s in %s databases; ",$2,$1}'; }
# Every record, as one number per database. Any change to any record changes it.
sums() { for d in $apps; do echo "$d $(q -d "$d" -c "select count(*)||' '||coalesce(sum(hashtextextended(r::text,0)::numeric),0) from app.records r")"; done; }
same_records() { sums > "$W/sums.$1"; cmp -s "$W/sums.first" "$W/sums.$1" && say "records unchanged ($1)" || { say "RECORDS DIFFER ($1)"; exit 1; }; }

prepare() { # what to ask, taken from the records themselves
  q -d "$1" <<'SQL'
create schema lt;
create table lt.visitor as select rolname::text as name from pg_roles where rolname like 'pv\_%' and has_table_privilege(rolname,'app.records','select') order by 1 limit 1;
create table lt.cases as
 with v as (select owner,collection,key as field,jsonb_typeof(value) as t,value from app.records,jsonb_each(data)
            where jsonb_typeof(value) in ('string','number','boolean') and key ~ '^[a-zA-Z0-9_-]{1,64}$' and octet_length(value::text)<=1000),
 c as (select owner,collection,field,t,value,count(*) n from v group by 1,2,3,4,5),
 r as (select *,row_number() over (partition by collection,field,t order by n desc,md5(value::text)) a,row_number() over (partition by collection,field,t order by n,md5(value::text)) b from c)
 select row_number() over () as id,owner,collection,field,t,value from r where a<=2 or b<=1;
create table lt.res(phase text,how text,id bigint,n bigint,h text);
create function lt.fn(t text) returns text language sql immutable as $f$ select 'lattice.'||case t when 'string' then 'extract_text' when 'number' then 'extract_float8' else 'extract_bool' end $f$;
create function lt.val(t text,f text,j text) returns text language sql immutable as $f$ select format('%s(%s,%L::text[])',lt.fn(t),j,'{"'||f||'"}') $f$;
create function lt.covers(c text,t text,f text) returns text language sql immutable as $f$
 select format('collection=%L AND ',c)||case t when 'string' then format('octet_length(%s)<=1024',lt.val(t,f,'data')) else lt.val(t,f,'data')||' IS NOT NULL' end $f$;
-- Pop's own filter, and with `how`=lattice the extra conditions Pop adds so that an index can serve it.
create function lt.query(c lt.cases,how text) returns text language sql stable as $f$
 select format('SELECT id,rev,data,created_at FROM app.records WHERE collection=%L AND data @> %L::jsonb',c.collection,x)||
  case how when 'lattice' then ' AND '||lt.covers(c.collection,c.t,c.field)||format(' AND %s=%s',lt.val(c.t,c.field,'data'),lt.val(c.t,c.field,format('%L::jsonb',x))) else '' end
 from (select jsonb_build_object(c.field,c.value)::text x) _ $f$;
create function lt.run(p text,how text,only_indexed boolean default false) returns bigint language plpgsql as $f$
declare c lt.cases; vis text := (select name from lt.visitor); a bigint; b text; k bigint := 0; plan text; hit bigint := 0; line text; ask text;
begin
 if vis is null then raise 'no visitor role'; end if;
 for c in select * from lt.cases order by id loop
  ask := lt.query(c,how);
  perform set_config('pop.claims',jsonb_build_object('sub',c.owner)::text,true);
  execute format('set local role %I',vis);
  execute format('select count(*),md5(coalesce(string_agg(id||rev||data::text,chr(10) order by id),'''')) from (%s) _',ask) into a,b;
  execute format('select md5(coalesce(string_agg(id,chr(10)),'''')||%L) from (%s order by created_at desc,id limit 20) _',b,ask) into b;
  if only_indexed then
   plan := ''; for line in execute 'explain '||ask||' order by created_at desc,id limit 20' loop plan := plan||line; end loop;
   if plan like '% by\_%' then hit := hit+1; end if;
  end if;
  reset role;
  insert into lt.res values (p,how,c.id,a,b); k := k+1;
 end loop;
 return case when only_indexed then hit else k end;
end $f$;
SQL
  # Pop grants these to visitors when it builds an index. Needed earlier here, to compare before and after.
  q -d "$1" -c "select format('grant usage on schema lattice to %1\$I; grant execute on function lattice.extract_text(jsonb,text[]),lattice.extract_float8(jsonb,text[]),lattice.extract_bool(jsonb,text[]) to %1\$I',name) from lt.visitor" | q -d "$1"
}
ask() { # every case both ways, against what production answered at the start
  local t n=0 bad=0 d; t=$(now)
  for d in $apps; do for how in plain lattice; do
    k=$(q -d "$d" -c "select lt.run('$1','$how')"); n=$((n+k)); done
    k=$(q -d "$d" -c "select count(*) from lt.res r join lt.res f on f.phase='old' and f.how='plain' and f.id=r.id where r.phase='$1' and (r.n,r.h) is distinct from (f.n,f.h)"); bad=$((bad+k))
  done
  say "$1: $n reads as visitors, $bad differ, $(( $(now) - t )) s"; [ "$bad" = 0 ] && [ "$n" -gt 0 ] || fail "$bad of $n reads differ"
}
write() { # a visitor inserts, changes and deletes a copy of a record under the indexes; nothing is kept
  local d n=0
  for d in $apps; do
    q -d "$d" <<'SQL' >/dev/null
begin;
do $f$ declare r app.records; c text; vis text := (select name from lt.visitor); k int;
begin
 for c in select distinct collection from app.records loop
  select * into r from app.records where collection=c limit 1;
  perform set_config('pop.claims',jsonb_build_object('sub',r.owner)::text,true);
  execute format('set local role %I',vis);
  insert into app.records(collection,id,data) values (c,'lattice-test',r.data);
  update app.records set data=data||'{"lattice_test":1}',rev=rev+1 where collection=c and id='lattice-test'; get diagnostics k = row_count;
  if k<>1 then raise 'update reached % rows',k; end if;
  delete from app.records where collection=c and id='lattice-test'; get diagnostics k = row_count;
  if k<>1 then raise 'delete reached % rows',k; end if;
  reset role;
 end loop;
end $f$;
rollback;
SQL
    n=$((n+1)); done
  say "visitor writes work in $n databases"
}

case $phase in
old)
  sums > "$W/sums.first"; say "records: $(awk '{n+=$2} END {print n+0}' "$W/sums.first"), size: $(q -c 'select pg_size_pretty(sum(pg_database_size(oid))) from pg_database'), pg_lattice $(versions)"
  for d in $apps; do prepare "$d"; done
  ask old; write ;;
new)
  say "pg_lattice $(versions)"; same_records image; ask new-image-old-sql
  t=$(now); n=0 # the loop from the runbook
  for d in $all; do [ "$(q -d "$d" -c "select extversion from pg_extension where extname='pg_lattice'")" = 0.1.0 ] || continue
    q -d "$d" -c "set lock_timeout='5s'" -c "alter extension pg_lattice update to '0.2.0'"; n=$((n+1)); done
  say "updated $n databases in $(( $(now) - t )) s: $(versions)"
  same_records updated; ask updated
  t=$(now); built=0
  for d in $apps; do # the statements of Pop's index builder
    q -d "$d" -c "select format('CREATE INDEX CONCURRENTLY by_lt_%s ON app.records(owner,(%s),created_at DESC,id) WHERE %s;',row_number() over (),lt.val(t,field,'data'),lt.covers(collection,t,field)) from (select collection,t,field from lt.cases group by 1,2,3 order by count(*) desc,1,2,3 limit ${INDEXES:-12}) _" > "$W/build.sql"
    q -d "$d" -f "$W/build.sql"; q -d "$d" -c 'analyze app.records'
    k=$(q -d "$d" -c "select count(*) from pg_index i join pg_class c on c.oid=indexrelid where relname like 'by\_lt\_%' and indisvalid and indisready"); built=$((built+k))
    [ "$k" = "$(wc -l < "$W/build.sql" | tr -d ' ')" ] || fail "an index was not built"
  done
  say "built $built indexes in $(( $(now) - t )) s"; [ "$built" -gt 0 ] || fail "nothing to index"
  ask indexed
  hit=0; for d in $apps; do k=$(PGOPTIONS="$PGOPTIONS -c enable_seqscan=off -c enable_bitmapscan=off" q -d "$d" -c "select lt.run('forced','lattice',true)"); hit=$((hit+k)); done
  bad=0; for d in $apps; do k=$(q -d "$d" -c "select count(*) from lt.res r join lt.res f on f.phase='old' and f.how='plain' and f.id=r.id where r.phase='forced' and (r.n,r.h) is distinct from (f.n,f.h)"); bad=$((bad+k)); done
  say "forced onto indexes: $hit reads used a new index, $bad differ"; [ "$hit" -gt 0 ] && [ "$bad" = 0 ] || fail 'reads through the indexes'

  write; same_records written
  for d in $apps; do pg_amcheck -d "$d" --install-missing --heapallindexed -r app.records >/dev/null; done; say "indexes match their tables (pg_amcheck)"
  n=0; for d in $all; do [ "$(q -d "$d" -c "select extversion from pg_extension where extname='pg_lattice'")" = 0.2.0 ] || continue
    q -d "$d" -f "$W/rollback.sql"; n=$((n+1)); done
  say "rolled back $n databases: $(versions)"; ask rolled-back ;;
back)
  say "pg_lattice $(versions)"; same_records back; ask back; write
  ;;
esac
bad=$(grep -cE 'PANIC|terminated by signal' "$W/log" || true); say "crashes in the log: $bad"; [ "$bad" = 0 ] || fail crashes
pg_ctl -m fast -w stop >/dev/null; trap - EXIT; touch "$W/done.$phase"
[ "$phase" != back ] || { rm -rf "$PGDATA"; say PASSED; }
