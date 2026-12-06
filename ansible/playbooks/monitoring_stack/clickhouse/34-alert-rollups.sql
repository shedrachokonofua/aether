-- Small tables kept current at insert time so alert rules stop re-scanning
-- raw data every minute (2026-12-06, ClickHouse read-volume work). Each one
-- answers exactly the question its rule asks; the rule SQL keeps its logic.

-- (a) Last sighting per observation stream, for network-observations-stale
-- and network-observation-stream-stale (network.yml). network.observations is
-- ordered by (source_type, observation_id) with no time index, so "when was
-- this stream last seen" read the whole timestamp column (~200 MB) per run.
-- Deduplication in the ReplacingMergeTree cannot move a max(timestamp): no
-- observation_id carries two timestamps (checked 2026-12-06).
CREATE TABLE IF NOT EXISTS network.observation_last_seen (
    source_type LowCardinality(String),
    last_seen SimpleAggregateFunction(max, DateTime64(3)),
    rows SimpleAggregateFunction(sum, UInt64)
)
ENGINE = AggregatingMergeTree
ORDER BY source_type;

CREATE MATERIALIZED VIEW IF NOT EXISTS network.observation_last_seen_mv
TO network.observation_last_seen AS
SELECT source_type, max(timestamp) AS last_seen, count() AS rows
FROM network.observations
GROUP BY source_type;

-- (c) DNS query-log lines per resolver and minute, for dns-querylog-stale
-- (network.yml). The predicate is the rule's own. 7 days kept; the rule
-- needs the last hour.
CREATE TABLE IF NOT EXISTS otel.dns_querylog_minute (
    minute DateTime,
    ServiceName LowCardinality(String),
    n UInt64
)
ENGINE = SummingMergeTree
ORDER BY (ServiceName, minute)
TTL minute + INTERVAL 7 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.dns_querylog_minute_mv
TO otel.dns_querylog_minute AS
SELECT toStartOfMinute(Timestamp) AS minute, ServiceName, count() AS n
FROM otel.otel_logs
WHERE ServiceName IN ('adguard', 'adguard-secondary', 'rama')
  AND ((ServiceName IN ('adguard', 'adguard-secondary') AND ResourceAttributes['log.source'] = 'technitium_querylog')
       OR (ServiceName = 'rama' AND positionCaseInsensitive(Body, 'questionName') > 0))
GROUP BY minute, ServiceName;
