-- =============================================================================
-- zeek.conn.sensor: which Zeek sensor saw the connection
-- =============================================================================
-- ids-stack runs two Zeek sensors (nix/hosts/oracle/ids-stack/zeek.nix):
--   ids-stack-ens19  the VyOS mirror
--   ids-stack-span   the rack switch's mirror of port 1, the GigaHub uplink
-- Both ship to zeek.ingest with ResourceAttributes['zeek.sensor']. The column
-- keeps them apart in zeek.conn, so a flow both sensors see (same
-- community_id) can be counted once and the overlap measured.
--
-- Rows written before this column existed all came from the VyOS mirror,
-- hence the default.
--
-- This file owns conn_mv's query from here on (it was in
-- 28-metatron-zeek-pqc-enrichment.sql): change it here.

ALTER TABLE zeek.conn
    ADD COLUMN IF NOT EXISTS sensor LowCardinality(String) DEFAULT 'ids-stack-ens19';

ALTER TABLE zeek.conn_mv MODIFY QUERY
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    LogAttributes['proto'] AS proto,
    LogAttributes['service'] AS service,
    toFloat64OrZero(LogAttributes['duration']) AS duration,
    toUInt64OrZero(LogAttributes['orig_bytes']) AS orig_bytes,
    toUInt64OrZero(LogAttributes['resp_bytes']) AS resp_bytes,
    LogAttributes['conn_state'] AS conn_state,
    LogAttributes['history'] AS history,
    toUInt64OrZero(LogAttributes['orig_pkts']) AS orig_pkts,
    toUInt64OrZero(LogAttributes['resp_pkts']) AS resp_pkts,
    now64(3) AS IngestedAt,
    LogAttributes['community_id'] AS community_id,
    if(ResourceAttributes['zeek.sensor'] != '', ResourceAttributes['zeek.sensor'], 'ids-stack-ens19') AS sensor
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%conn.log';
