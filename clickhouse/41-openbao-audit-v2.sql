-- OpenBao audit v2 with full caller identity, remote address, namespace, and
-- mount attribution at insert time (SG-M5).
--
-- Supplements otel.openbao_audit (35-openbao-audit.sql, kept untouched for
-- existing Grafana alert rules) so Metatron / NDR identity investigations can
-- query actor identity, client IP, policies, and mount type directly without
-- scanning raw otel.otel_logs JSON bodies. Non-throwing functions only: a
-- failing materialized view would fail the otel_logs insert.
CREATE TABLE IF NOT EXISTS otel.openbao_audit_v2 (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    type LowCardinality(String),
    error String,
    auth_display_name LowCardinality(String),
    auth_entity_id String,
    auth_common_name LowCardinality(String),
    auth_policies Array(String),
    token_policies Array(String),
    remote_address String,
    operation LowCardinality(String),
    path String,
    namespace_path LowCardinality(String),
    mount_type LowCardinality(String)
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Timestamp, auth_display_name, path)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.openbao_audit_v2_mv
TO otel.openbao_audit_v2 AS
SELECT
    Timestamp,
    JSONExtractString(Body, 'type') AS type,
    JSONExtractString(Body, 'error') AS error,
    JSONExtractString(Body, 'auth', 'display_name') AS auth_display_name,
    JSONExtractString(Body, 'auth', 'entity_id') AS auth_entity_id,
    JSONExtractString(Body, 'auth', 'metadata', 'common_name') AS auth_common_name,
    JSONExtract(Body, 'auth', 'policies', 'Array(String)') AS auth_policies,
    JSONExtract(Body, 'auth', 'token_policies', 'Array(String)') AS token_policies,
    JSONExtractString(Body, 'request', 'remote_address') AS remote_address,
    JSONExtractString(Body, 'request', 'operation') AS operation,
    JSONExtractString(Body, 'request', 'path') AS path,
    JSONExtractString(Body, 'request', 'namespace', 'path') AS namespace_path,
    if(
        JSONExtractString(Body, 'response', 'mount_type') != '',
        JSONExtractString(Body, 'response', 'mount_type'),
        JSONExtractString(Body, 'request', 'mount_type')
    ) AS mount_type
FROM otel.otel_logs
WHERE ResourceAttributes['log.source'] = 'openbao-audit';
