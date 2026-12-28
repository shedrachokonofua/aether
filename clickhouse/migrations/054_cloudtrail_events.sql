-- +goose NO TRANSACTION
-- +goose Up
-- CloudTrail landing table with one logical row per event_id.
-- The central exporter inserts into aether.cloudtrail_ingest (Null engine,
-- stores nothing). Two exact-complement materialized views route every row
-- either to aether.cloudtrail_events (non-summary rows with a non-empty string
-- event_id) or back to otel.otel_logs (summaries and rows with no usable
-- event_id), so nothing is dropped and nothing is written twice. A third view
-- records arrivals directly into aether.vigil_audit_arrivals once per landing
-- record because kept rows never enter otel.otel_logs (so 053 does not also
-- count them). No historical rows are copied, and no aether.vigil_summaries
-- table is created.
CREATE TABLE IF NOT EXISTS aether.cloudtrail_ingest (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    TraceId String CODEC(ZSTD(1)),
    SpanId String CODEC(ZSTD(1)),
    TraceFlags UInt8,
    SeverityText LowCardinality(String) CODEC(ZSTD(1)),
    SeverityNumber UInt8,
    ServiceName LowCardinality(String) CODEC(ZSTD(1)),
    Body String CODEC(ZSTD(1)),
    ResourceSchemaUrl LowCardinality(String) CODEC(ZSTD(1)),
    ResourceAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    ScopeSchemaUrl LowCardinality(String) CODEC(ZSTD(1)),
    ScopeName String CODEC(ZSTD(1)),
    ScopeVersion LowCardinality(String) CODEC(ZSTD(1)),
    ScopeAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    LogAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    EventName String CODEC(ZSTD(1))
)
ENGINE = Null;

CREATE TABLE IF NOT EXISTS aether.cloudtrail_events (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    TraceId String CODEC(ZSTD(1)),
    SpanId String CODEC(ZSTD(1)),
    TraceFlags UInt8,
    SeverityText LowCardinality(String) CODEC(ZSTD(1)),
    SeverityNumber UInt8,
    ServiceName LowCardinality(String) CODEC(ZSTD(1)),
    Body String CODEC(ZSTD(1)),
    ResourceSchemaUrl LowCardinality(String) CODEC(ZSTD(1)),
    ResourceAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    ScopeSchemaUrl LowCardinality(String) CODEC(ZSTD(1)),
    ScopeName String CODEC(ZSTD(1)),
    ScopeVersion LowCardinality(String) CODEC(ZSTD(1)),
    ScopeAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    LogAttributes Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    EventName String CODEC(ZSTD(1)),
    event_id String CODEC(ZSTD(1)),
    event_time String CODEC(ZSTD(1)),
    event_name LowCardinality(String) CODEC(ZSTD(1)),
    event_source LowCardinality(String) CODEC(ZSTD(1)),
    INDEX idx_event_time_bloom event_time TYPE bloom_filter(0.01) GRANULARITY 4
)
ENGINE = ReplacingMergeTree(Timestamp)
PARTITION BY toYYYYMM(coalesce(parseDateTime64BestEffortOrNull(event_time, 3, 'UTC'), Timestamp))
ORDER BY (event_id)
SETTINGS index_granularity = 8192;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_events_mv
TO aether.cloudtrail_events AS
SELECT
    Timestamp,
    TraceId,
    SpanId,
    TraceFlags,
    SeverityText,
    SeverityNumber,
    ServiceName,
    Body,
    ResourceSchemaUrl,
    ResourceAttributes,
    ScopeSchemaUrl,
    ScopeName,
    ScopeVersion,
    ScopeAttributes,
    LogAttributes,
    EventName,
    JSONExtractString(Body, 'event_id') AS event_id,
    JSONExtractString(Body, 'event_time') AS event_time,
    JSONExtractString(Body, 'event_name') AS event_name,
    JSONExtractString(Body, 'event_source') AS event_source
FROM aether.cloudtrail_ingest
WHERE JSONExtractBool(Body, 'vigil_summary') = 0
  AND JSONType(Body, 'event_id') = 'String'
  AND JSONExtractString(Body, 'event_id') != '';

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_otel_fallback_mv
TO otel.otel_logs AS
SELECT
    Timestamp,
    TraceId,
    SpanId,
    TraceFlags,
    SeverityText,
    SeverityNumber,
    ServiceName,
    Body,
    ResourceSchemaUrl,
    ResourceAttributes,
    ScopeSchemaUrl,
    ScopeName,
    ScopeVersion,
    ScopeAttributes,
    LogAttributes,
    EventName
FROM aether.cloudtrail_ingest
WHERE JSONExtractBool(Body, 'vigil_summary') != 0
   OR JSONType(Body, 'event_id') != 'String'
   OR JSONExtractString(Body, 'event_id') = '';

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.cloudtrail_arrivals_mv
TO aether.vigil_audit_arrivals AS
SELECT
    Timestamp,
    ResourceAttributes['provider'] AS Provider,
    ResourceAttributes['collector'] AS Collector,
    JSONExtractString(Body, 'event_id') AS EventId,
    Body
FROM aether.cloudtrail_ingest
WHERE ServiceName = 'vigil'
  AND ResourceAttributes['provider'] IN ('aws', 'gcp', 'oci')
  AND ResourceAttributes['collector'] != ''
  AND JSONType(Body) = 'Object'
  AND JSONType(Body, 'event_id') = 'String'
  AND JSONExtractString(Body, 'event_id') != ''
  AND JSONExtractBool(Body, 'vigil_summary') = 0;
