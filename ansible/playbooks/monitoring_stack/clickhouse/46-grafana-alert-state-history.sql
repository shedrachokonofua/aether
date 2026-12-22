-- Historical Grafana Unified Alerting state transitions.
--
-- Fed from Grafana `[unified_alerting.state_history]` (`backend = multiple`,
-- `primary = annotations`, `secondaries = loki`) via the existing Loki push
-- receiver on monitoring-stack (`:3500` -> `otel.otel_logs`).
--
-- Preserves every alert instance transition (`Normal`, `Pending`, `Alerting`,
-- `NoData`, `Error`) with rule identity, fingerprint, labels, evaluated values,
-- and error text so investigators and dashboards can query firing history
-- directly without replaying rule SQL.
--
-- All materialized view expressions are strictly non-throwing so malformed
-- payloads can never break inserts into `otel.otel_logs`.
CREATE DATABASE IF NOT EXISTS otel;

CREATE TABLE IF NOT EXISTS otel.grafana_alert_state_history (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(3)),
    org_id UInt32 CODEC(ZSTD(3)),
    rule_uid LowCardinality(String) CODEC(ZSTD(3)),
    rule_id Int64 CODEC(ZSTD(3)),
    rule_title String CODEC(ZSTD(3)),
    folder_uid LowCardinality(String) CODEC(ZSTD(3)),
    group_name LowCardinality(String) CODEC(ZSTD(3)),
    fingerprint String CODEC(ZSTD(3)),
    previous_state LowCardinality(String) CODEC(ZSTD(3)),
    current_state LowCardinality(String) CODEC(ZSTD(3)),
    condition LowCardinality(String) CODEC(ZSTD(3)),
    dashboard_uid LowCardinality(String) CODEC(ZSTD(3)),
    panel_id Int64 CODEC(ZSTD(3)),
    error String CODEC(ZSTD(3)),
    labels Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    values_json String CODEC(ZSTD(3)),
    INDEX idx_fingerprint fingerprint TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_rule_uid rule_uid TYPE bloom_filter(0.01) GRANULARITY 1
) ENGINE = MergeTree()
PARTITION BY toDate(Timestamp)
ORDER BY (rule_uid, fingerprint, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY
SETTINGS index_granularity = 4096, ttl_only_drop_parts = 1, storage_policy = 'telemetry';

ALTER TABLE otel.grafana_alert_state_history MODIFY TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.grafana_alert_state_history_mv
TO otel.grafana_alert_state_history
AS
SELECT
    Timestamp,
    toUInt32OrZero(LogAttributes['orgID']) AS org_id,
    JSONExtractString(Body, 'ruleUID') AS rule_uid,
    JSONExtractInt(Body, 'ruleID') AS rule_id,
    JSONExtractString(Body, 'ruleTitle') AS rule_title,
    LogAttributes['folderUID'] AS folder_uid,
    LogAttributes['group'] AS group_name,
    JSONExtractString(Body, 'fingerprint') AS fingerprint,
    JSONExtractString(Body, 'previous') AS previous_state,
    JSONExtractString(Body, 'current') AS current_state,
    JSONExtractString(Body, 'condition') AS condition,
    JSONExtractString(Body, 'dashboardUID') AS dashboard_uid,
    JSONExtractInt(Body, 'panelID') AS panel_id,
    JSONExtractString(Body, 'error') AS error,
    CAST(
        JSONExtractKeysAndValues(Body, 'labels', 'String'),
        'Map(LowCardinality(String), String)'
    ) AS labels,
    JSONExtractRaw(Body, 'values') AS values_json
FROM otel.otel_logs
WHERE LogAttributes['from'] = 'state-history'
  AND JSONExtractString(Body, 'ruleUID') != '';
