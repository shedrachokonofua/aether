-- +goose NO TRANSACTION
-- +goose Up
-- !275. Mask only future HTTP events, using the raw method and protocol.
ALTER TABLE suricata.http_mv MODIFY QUERY
SELECT
    Timestamp,
    toUInt64OrZero(LogAttributes['flow_id']) AS flow_id,
    toIPv4OrDefault(LogAttributes['src_ip']) AS src_ip,
    toUInt16OrZero(LogAttributes['src_port']) AS src_port,
    toIPv4OrDefault(LogAttributes['dest_ip']) AS dest_ip,
    toUInt16OrZero(LogAttributes['dest_port']) AS dest_port,
    LogAttributes['proto'] AS proto,
    mask_http_target(
        JSONExtractString(LogAttributes['http'], 'http_method'),
        JSONExtractString(LogAttributes['http'], 'protocol'),
        JSONExtractString(LogAttributes['http'], 'hostname')
    ) AS http_hostname,
    mask_http_target(
        JSONExtractString(LogAttributes['http'], 'http_method'),
        JSONExtractString(LogAttributes['http'], 'protocol'),
        JSONExtractString(LogAttributes['http'], 'url')
    ) AS http_url,
    mask_web_text(JSONExtractString(LogAttributes['http'], 'http_user_agent')) AS http_http_user_agent,
    JSONExtractString(LogAttributes['http'], 'http_content_type') AS http_http_content_type,
    mask_http_method(JSONExtractString(LogAttributes['http'], 'http_method')) AS http_http_method,
    mask_http_protocol(JSONExtractString(LogAttributes['http'], 'protocol')) AS http_protocol,
    toUInt16(JSONExtractUInt(LogAttributes['http'], 'status')) AS http_status,
    JSONExtractUInt(LogAttributes['http'], 'length') AS http_length,
    JSONExtractUInt(LogAttributes['http'], 'request_body_len') AS http_request_body_len,
    JSONExtractUInt(LogAttributes['http'], 'response_body_len') AS http_response_body_len,
    LogAttributes['in_iface'] AS in_iface
FROM suricata.ingest
WHERE LogAttributes['event_type'] = 'http';
