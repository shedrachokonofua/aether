SELECT if(
  -- All 14 backfills recorded (12 event tables, 2 hourly): the copy is done.
  -- A resume then only restores TTL, drops migration-only tables and writes
  -- ledger rows, so it requires the scratch allowance only. The caller
  -- replaces the token below with the recorded backfill count, or with 0
  -- before the ledger exists and for preflight.
  __BACKFILLS__ >= 14,
  1073741824,
  ceil(1.2 * (2 * sum(ifNull(total_bytes,0)) + 48 * sum(ifNull(total_rows,0)) + 1073741824)))
FROM system.tables WHERE database='zeek' AND engine IN ('MergeTree','SummingMergeTree')
AND (replaceRegexpOne(name,'_ipv4$','') IN ('conn','conn_long','ssh','mdns','ssdp','vpn_tunnel','notice','weird','dns','http','ssl','files') OR startsWith(name,'.inner_id.'))
