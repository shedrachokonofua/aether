-- +goose NO TRANSACTION
-- +goose Up
-- !220 + !224. Ship one alert projection. Nested alert.xff is distinct
-- from the HTTP event's top-level xff. HTTP/2 alerts may have no xff.
-- Existing rows keep their defaults. No historical URL backfill.
ALTER TABLE suricata.alert
    ADD COLUMN IF NOT EXISTS tx_id Nullable(UInt64),
    ADD COLUMN IF NOT EXISTS http_url String DEFAULT '' TTL Timestamp + INTERVAL 30 DAY,
    ADD COLUMN IF NOT EXISTS http_hostname String DEFAULT '',
    ADD COLUMN IF NOT EXISTS http_http_method LowCardinality(String) DEFAULT '',
    ADD COLUMN IF NOT EXISTS tx_guessed Bool DEFAULT false,
    ADD COLUMN IF NOT EXISTS xff String DEFAULT '';

ALTER TABLE suricata.alert_mv MODIFY QUERY
SELECT
    Timestamp,
    toUInt64OrZero(LogAttributes['flow_id']) AS flow_id,
    toIPv4OrDefault(LogAttributes['src_ip']) AS src_ip,
    toUInt16OrZero(LogAttributes['src_port']) AS src_port,
    toIPv4OrDefault(LogAttributes['dest_ip']) AS dest_ip,
    toUInt16OrZero(LogAttributes['dest_port']) AS dest_port,
    LogAttributes['proto'] AS proto,
    LogAttributes['app_proto'] AS app_proto,
    JSONExtractString(LogAttributes['alert'], 'action') AS alert_action,
    JSONExtractUInt(LogAttributes['alert'], 'gid') AS alert_gid,
    JSONExtractUInt(LogAttributes['alert'], 'signature_id') AS alert_signature_id,
    JSONExtractUInt(LogAttributes['alert'], 'rev') AS alert_rev,
    JSONExtractString(LogAttributes['alert'], 'signature') AS alert_signature,
    JSONExtractString(LogAttributes['alert'], 'category') AS alert_category,
    toUInt8(JSONExtractUInt(LogAttributes['alert'], 'severity')) AS alert_severity,
    LogAttributes['in_iface'] AS in_iface,
    JSONExtract(LogAttributes['vlan'], 'Array(UInt16)') AS vlan,
    LogAttributes['community_id'] AS community_id,
    toUInt64OrNull(LogAttributes['tx_id']) AS tx_id,
    mask_http_target(
        JSONExtractString(LogAttributes['http'], 'http_method'),
        JSONExtractString(LogAttributes['http'], 'protocol'),
        JSONExtractString(LogAttributes['http'], 'url')
    ) AS http_url,
    mask_http_target(
        JSONExtractString(LogAttributes['http'], 'http_method'),
        JSONExtractString(LogAttributes['http'], 'protocol'),
        JSONExtractString(LogAttributes['http'], 'hostname')
    ) AS http_hostname,
    mask_http_method(JSONExtractString(LogAttributes['http'], 'http_method')) AS http_http_method,
    LogAttributes['tx_guessed'] = 'true' AS tx_guessed,
    JSONExtractString(LogAttributes['alert'], 'xff') AS xff
FROM suricata.ingest
WHERE LogAttributes['event_type'] = 'alert';
