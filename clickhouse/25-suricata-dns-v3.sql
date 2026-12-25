-- Suricata 8.0 logs DNS in EVE v3 (queries[] instead of a top-level
-- rrname/rrtype). The 07 init script only runs on an empty database, so the
-- monitoring stack's reconcile applies this to the running view. Idempotent;
-- the SELECT must stay identical to suricata.dns_mv in
-- 07-suricata-materialized-views.sql. It reads both v2 and v3, so it can be
-- applied before the ids-stack moves to 8.0.
ALTER TABLE suricata.dns_mv MODIFY QUERY
SELECT
    Timestamp,
    toUInt64OrZero(LogAttributes['flow_id']) AS flow_id,
    toIPv4OrDefault(LogAttributes['src_ip']) AS src_ip,
    toUInt16OrZero(LogAttributes['src_port']) AS src_port,
    toIPv4OrDefault(LogAttributes['dest_ip']) AS dest_ip,
    toUInt16OrZero(LogAttributes['dest_port']) AS dest_port,
    LogAttributes['proto'] AS proto,
    JSONExtractString(LogAttributes['dns'], 'type') AS dns_type,
    toUInt16(JSONExtractUInt(LogAttributes['dns'], 'id')) AS dns_id,
    if(JSONHas(LogAttributes['dns'], 'queries'),
       JSONExtractString(LogAttributes['dns'], 'queries', 1, 'rrname'),
       JSONExtractString(LogAttributes['dns'], 'rrname')) AS dns_rrname,
    if(JSONHas(LogAttributes['dns'], 'queries'),
       JSONExtractString(LogAttributes['dns'], 'queries', 1, 'rrtype'),
       JSONExtractString(LogAttributes['dns'], 'rrtype')) AS dns_rrtype,
    JSONExtractString(LogAttributes['dns'], 'rcode') AS dns_rcode,
    if(JSONHas(LogAttributes['dns'], 'answers'),
       JSONExtractString(LogAttributes['dns'], 'answers', 1, 'rdata'),
       JSONExtractString(LogAttributes['dns'], 'rdata')) AS dns_rdata,
    toUInt32(if(JSONHas(LogAttributes['dns'], 'answers'),
       JSONExtractUInt(LogAttributes['dns'], 'answers', 1, 'ttl'),
       JSONExtractUInt(LogAttributes['dns'], 'ttl'))) AS dns_ttl,
    LogAttributes['in_iface'] AS in_iface
FROM suricata.ingest
WHERE LogAttributes['event_type'] = 'dns';
