-- +goose NO TRANSACTION
-- +goose Up
-- Arrival timestamps for qualifying AWS, GCP, and OCI Vigil cloud audit events.
--
-- otel.otel_logs is partitioned and ordered by event Timestamp, so a cloud
-- audit record delivered 20 minutes late misses a 10-minute event-time alert
-- window. This table stores both the original provider event Timestamp and the
-- ClickHouse ArrivedAt default timestamp so the eight AWS/GCP/OCI rules in
-- tofu/k8s-platform/grafana_assets/alerting/rules/cloud-audit.yml can match
-- events from the last 24 hours whose first arrival falls within the last
-- 20 minutes.
--
-- Contract: vigil-arrival-v1 (so/vigil docs/schema.md).
--   - Identity: (Provider, Collector, EventId). Two different collectors that
--     observe the same provider event produce separate identities.
--   - Engine: MergeTree (never ReplacingMergeTree) so duplicate arrivals keep
--     separate ArrivedAt timestamps and merge timing never decides first arrival.
--   - Retention: 7 days after ArrivedAt; ttl_only_drop_parts drops whole daily
--     partitions once every row in the partition expires. Delayed events older
--     than 24 hours remain searchable in otel.otel_logs for 120 days.
--   - No storage_policy override (matches 37-alert-log-hits.sql): uses the
--     default policy on both monitoring-stack and isolated test servers.
--   - No backfill: rows already in otel.otel_logs do not enter this table.
--
-- The materialized view runs synchronously on every insert into otel.otel_logs
-- and uses only non-throwing expressions (map lookup, equality, IN, JSONType,
-- JSONExtractString, JSONExtractBool) so malformed or unrelated log records
-- never interrupt ingestion.
CREATE TABLE IF NOT EXISTS aether.vigil_audit_arrivals (
    Timestamp DateTime64(9) COMMENT 'Provider event timestamp from otel.otel_logs' CODEC(Delta(8), ZSTD(1)),
    ArrivedAt DateTime64(3) DEFAULT now64(3) COMMENT 'ClickHouse arrival timestamp (UTC)' CODEC(Delta(8), ZSTD(1)),
    Provider LowCardinality(String) COMMENT 'Cloud provider from ResourceAttributes[provider]' CODEC(ZSTD(1)),
    Collector LowCardinality(String) COMMENT 'Vigil collector from ResourceAttributes[collector]' CODEC(ZSTD(1)),
    EventId String COMMENT 'Audit envelope event_id from JSON Body' CODEC(ZSTD(1)),
    Body String COMMENT 'Original Vigil JSON Body from otel.otel_logs' CODEC(ZSTD(1)),
    INDEX idx_event_id EventId TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_timestamp Timestamp TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(ArrivedAt)
ORDER BY (Provider, ArrivedAt, Collector, EventId)
TTL toDateTime(ArrivedAt) + INTERVAL 7 DAY
SETTINGS ttl_only_drop_parts = 1;

-- Omit ArrivedAt so ClickHouse fills it from the table DEFAULT now64(3).
-- Columns match target table fields by alias name.
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.vigil_audit_arrivals_mv
TO aether.vigil_audit_arrivals AS
SELECT
    Timestamp,
    ResourceAttributes['provider'] AS Provider,
    ResourceAttributes['collector'] AS Collector,
    JSONExtractString(Body, 'event_id') AS EventId,
    Body
FROM otel.otel_logs
WHERE ServiceName = 'vigil'
  AND ResourceAttributes['provider'] IN ('aws', 'gcp', 'oci')
  AND ResourceAttributes['collector'] != ''
  AND JSONType(Body, 'event_id') = 'String'
  AND JSONExtractString(Body, 'event_id') != ''
  AND NOT JSONExtractBool(Body, 'vigil_summary');
