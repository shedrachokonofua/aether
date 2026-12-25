-- Counter rows and "last seen" heartbeats the minute-by-minute alert rules
-- read, kept at insert time (2026-12-08, ClickHouse read-volume work, after
-- 36-alert-metric-slices.sql and 37-alert-log-hits.sql).
--
-- The counter-increase rules compute, per series, the sum of the positive
-- steps (a drop counts as a reset) over their window. On
-- otel.otel_metrics_{sum,gauge} (ordered by ServiceName, MetricName,
-- toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix) each evaluation
-- read the whole current hour (or more) of the metric with both full maps.
-- The counter tables below hold the same rows (one row per raw row, nothing
-- aggregated) for the metrics those rules read, ordered by (MetricName,
-- TimeUnix). Attributes stays whole, because the rules group series by the
-- whole map; ResourceAttributes keeps only service.instance.id, the one key
-- the rules group by. So a rule keeps its SQL and only changes its FROM, and
-- returns the same rows for any window boundary, while it
--   * filters on ServiceName/MetricName values a view keeps, with
--     predicates that imply the view's extra per-metric predicates, and
--   * reads no ResourceAttributes key other than service.instance.id.
-- When a rule gains a metric or a key, add it here first (and backfill).
--
-- Rules reading these tables (tofu/home/kubernetes/grafana/alerting/rules/):
--   alert_counters_sum
--     infra-k8s.yml       container-memcg-oom-loop (30 min),
--                         k8s-container-restart-loop (1 h),
--                         talos-clocksource-regression (1 h),
--                         talos-node-memory-psi-high (2 min),
--                         cnpg-wal-archiving-failing (30 min)
--     infra-hosts.yml     host-high-cpu (5 min query range)
--     infra-security.yml  netpol-denials (15 min),
--                         tetragon-untrusted-activity (12 h)
--     network.yml         rotating-proxy-no-traffic (6 h)
--   alert_counters_gauge
--     network.yml         network-switch-port-errors (15 min)
--   alert_metric_heartbeat
--     infra-security.yml  tetragon-pipeline-dead (15 min),
--                         trivy-scanner-dead (24 h)
--   alert_log_heartbeat
--     infra-security.yml  home-gateway-logs-stale (6 h)
--
-- The views run on every insert into the raw tables and use only
-- non-throwing functions (map lookups, mapFilter, bitAnd, comparisons,
-- min/max/count, toStartOfMinute): a failing view would fail the ingest
-- insert. In both counter views, bitAnd(Flags, 1) = 0 drops OTLP
-- NoRecordedValue staleness markers (Flags bit 1, Value=0) that the collector
-- writes when a scrape omits a series, because the rules treat any drop as a
-- counter reset. This file drops and recreates both counter views on each
-- apply, so definition changes take effect on redeploy. The views see only
-- rows inserted after they exist. Rows inserted before creation or during the
-- DROP/CREATE gap are covered by the backfill at the end of this file. Daily
-- partitions, as in 36, so an insert block spreading over many days cannot hit
-- max_partitions_per_insert_block; with ttl_only_drop_parts a day's parts go
-- once all their rows pass the TTL.
CREATE DATABASE IF NOT EXISTS aether;

-- Longest window reading this table: 12 h (tetragon-untrusted-activity).
CREATE TABLE IF NOT EXISTS aether.alert_counters_sum (
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    ResourceAttributes Map(LowCardinality(String), String) COMMENT 'service.instance.id only' CODEC(ZSTD(1)),
    Attributes Map(LowCardinality(String), String) COMMENT 'whole map: the rules group series by it' CODEC(ZSTD(1)),
    StartTimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    TimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    Value Float64 CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toDate(TimeUnix)
ORDER BY (MetricName, TimeUnix)
TTL toDateTime(TimeUnix) + INTERVAL 13 HOUR
SETTINGS ttl_only_drop_parts = 1, index_granularity = 1024;

-- Per-metric predicates are the rules' own: node_cpu_seconds_total keeps the
-- modes its two rules read (system/user from node-exporter for
-- talos-clocksource-regression, idle from proxmox-hosts-node for
-- host-high-cpu), hubble_drop_total keeps the POLICY_DENIED rows every
-- netpol-denials branch filters on, from every ServiceName (that rule has no
-- ServiceName filter). Every other metric keeps all of its real rows.
-- bitAnd(Flags, 1) = 0 drops OTLP NoRecordedValue staleness markers (Flags bit
-- 1, Value=0) across all branches because the rules treat any drop as a
-- counter reset. This file drops and recreates the view on each apply so a
-- definition change takes effect on redeploy. Rows inserted during the
-- DROP/CREATE gap are covered by the backfill at the end of this file.
DROP VIEW IF EXISTS aether.alert_counters_sum_mv;

CREATE MATERIALIZED VIEW aether.alert_counters_sum_mv
TO aether.alert_counters_sum AS
SELECT
    ServiceName,
    MetricName,
    mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
    Attributes,
    StartTimeUnix,
    TimeUnix,
    Value
FROM otel.otel_metrics_sum
WHERE (
       (ServiceName = 'kubelet-cadvisor' AND MetricName = 'container_oom_events_total')
    OR (ServiceName = 'kube-state-metrics' AND MetricName = 'kube_pod_container_status_restarts_total')
    OR (ServiceName = 'node-exporter' AND MetricName = 'node_cpu_seconds_total' AND Attributes['mode'] IN ('system', 'user'))
    OR (ServiceName = 'proxmox-hosts-node' AND MetricName = 'node_cpu_seconds_total' AND Attributes['mode'] = 'idle')
    OR (ServiceName = 'node-exporter' AND MetricName = 'node_pressure_memory_stalled_seconds_total')
    OR (ServiceName = 'cnpg' AND MetricName = 'cnpg_pg_stat_archiver_failed_count')
    OR (MetricName = 'hubble_drop_total' AND Attributes['reason'] = 'POLICY_DENIED')
    OR (ServiceName = 'tetragon' AND MetricName = 'tetragon_policy_events_total')
    OR (ServiceName = 'rotating-proxy' AND MetricName IN ('haproxy_backend_sessions_total', 'haproxy_backend_bytes_out_total'))
)
  AND bitAnd(Flags, 1) = 0;

-- qss-exporter exposes its port error counters as gauges
-- (network-switch-port-errors). Longest window: 15 min.
CREATE TABLE IF NOT EXISTS aether.alert_counters_gauge (
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    ResourceAttributes Map(LowCardinality(String), String) COMMENT 'service.instance.id only' CODEC(ZSTD(1)),
    Attributes Map(LowCardinality(String), String) COMMENT 'whole map: the rules group series by it' CODEC(ZSTD(1)),
    StartTimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    TimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    Value Float64 CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toDate(TimeUnix)
ORDER BY (MetricName, TimeUnix)
TTL toDateTime(TimeUnix) + INTERVAL 1 HOUR
SETTINGS ttl_only_drop_parts = 1, index_granularity = 1024;

-- Replaced on each apply and drops missing samples (see header).
DROP VIEW IF EXISTS aether.alert_counters_gauge_mv;

CREATE MATERIALIZED VIEW aether.alert_counters_gauge_mv
TO aether.alert_counters_gauge AS
SELECT
    ServiceName,
    MetricName,
    mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
    Attributes,
    StartTimeUnix,
    TimeUnix,
    Value
FROM otel.otel_metrics_gauge
WHERE ServiceName = 'qss-exporter' AND MetricName IN ('qss_port_fcs_errors', 'qss_port_receive_errors')
  AND bitAnd(Flags, 1) = 0;

-- "Has this metric gone quiet" rules only need the newest sample time in
-- their window. Each insert block adds one row per (source table,
-- ServiceName, MetricName, minute) with that minute's newest TimeUnix. A
-- window "TimeUnix >= X" holds a raw row iff some minute row has
-- MaxTimeUnix >= X, and then max(TimeUnix) over the window equals
-- max(MaxTimeUnix) over those minute rows, so a rule that tests count() = 0
-- and max(TimeUnix) gives the same answer reading MaxTimeUnix (its count()
-- counts minute rows, and is 0 exactly when the raw count is). Longest
-- window: 24 h (trivy-scanner-dead).
CREATE TABLE IF NOT EXISTS aether.alert_metric_heartbeat (
    Source LowCardinality(String) COMMENT 'raw table: sum or gauge',
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    Minute DateTime,
    MaxTimeUnix DateTime64(9),
    Rows UInt64
)
ENGINE = MergeTree
PARTITION BY toDate(Minute)
ORDER BY (MetricName, ServiceName, MaxTimeUnix)
TTL Minute + INTERVAL 25 HOUR
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_metric_heartbeat_sum_mv
TO aether.alert_metric_heartbeat AS
SELECT
    'sum' AS Source,
    ServiceName,
    MetricName,
    toStartOfMinute(toDateTime(TimeUnix)) AS Minute,
    max(TimeUnix) AS MaxTimeUnix,
    count() AS Rows
FROM otel.otel_metrics_sum
WHERE ServiceName = 'tetragon' AND MetricName = 'tetragon_events_total'
GROUP BY ServiceName, MetricName, Minute;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_metric_heartbeat_gauge_mv
TO aether.alert_metric_heartbeat AS
SELECT
    'gauge' AS Source,
    ServiceName,
    MetricName,
    toStartOfMinute(toDateTime(TimeUnix)) AS Minute,
    max(TimeUnix) AS MaxTimeUnix,
    count() AS Rows
FROM otel.otel_metrics_gauge
WHERE ServiceName = 'trivy-operator' AND MetricName = 'trivy_image_vulnerabilities'
GROUP BY ServiceName, MetricName, Minute;

-- The same for log sources: one row per (ServiceName, minute) per insert
-- block with that minute's newest Timestamp. Longest window: 6 h
-- (home-gateway-logs-stale).
CREATE TABLE IF NOT EXISTS aether.alert_log_heartbeat (
    ServiceName LowCardinality(String),
    Minute DateTime,
    MaxTimestamp DateTime64(9),
    Rows UInt64
)
ENGINE = MergeTree
PARTITION BY toDate(Minute)
ORDER BY (ServiceName, MaxTimestamp)
TTL Minute + INTERVAL 7 HOUR
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_log_heartbeat_mv
TO aether.alert_log_heartbeat AS
SELECT
    ServiceName,
    toStartOfMinute(toDateTime(Timestamp)) AS Minute,
    max(Timestamp) AS MaxTimestamp,
    count() AS Rows
FROM otel.otel_logs
WHERE ServiceName = 'home-gateway-stack'
GROUP BY ServiceName, Minute;

-- One-time backfill, run by hand once right after the views above exist and
-- before the rules switch to these tables. The views only see rows inserted
-- after they were created, so this copies the rows before that, per metric
-- bounded by the longest window that reads it plus margin. The upper bound
-- is the view's creation time: rows stamped before it but inserted after it
-- (seconds of scrape-to-insert lag) land twice. A duplicated counter sample
-- adds a zero step (arrayDifference of equal neighbours), so no increase
-- changes; a duplicated heartbeat row changes no max() and no count() = 0.
--
-- INSERT INTO aether.alert_counters_sum
-- SELECT * FROM (
-- SELECT
--     ServiceName,
--     MetricName,
--     mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
--     Attributes,
--     StartTimeUnix,
--     TimeUnix,
--     Value
-- FROM otel.otel_metrics_sum
-- WHERE (
--        (ServiceName = 'kubelet-cadvisor' AND MetricName = 'container_oom_events_total')
--     OR (ServiceName = 'kube-state-metrics' AND MetricName = 'kube_pod_container_status_restarts_total')
--     OR (ServiceName = 'node-exporter' AND MetricName = 'node_cpu_seconds_total' AND Attributes['mode'] IN ('system', 'user'))
--     OR (ServiceName = 'proxmox-hosts-node' AND MetricName = 'node_cpu_seconds_total' AND Attributes['mode'] = 'idle')
--     OR (ServiceName = 'node-exporter' AND MetricName = 'node_pressure_memory_stalled_seconds_total')
--     OR (ServiceName = 'cnpg' AND MetricName = 'cnpg_pg_stat_archiver_failed_count')
--     OR (MetricName = 'hubble_drop_total' AND Attributes['reason'] = 'POLICY_DENIED')
--     OR (ServiceName = 'tetragon' AND MetricName = 'tetragon_policy_events_total')
--     OR (ServiceName = 'rotating-proxy' AND MetricName IN ('haproxy_backend_sessions_total', 'haproxy_backend_bytes_out_total'))
-- )
--   AND bitAnd(Flags, 1) = 0
-- )
-- WHERE TimeUnix > now() - INTERVAL 13 HOUR
--   AND (MetricName = 'tetragon_policy_events_total'
--        OR (TimeUnix > now() - INTERVAL 7 HOUR
--            AND (MetricName IN ('haproxy_backend_sessions_total', 'haproxy_backend_bytes_out_total')
--                 OR TimeUnix > now() - INTERVAL 2 HOUR)))
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_counters_sum_mv')
-- SETTINGS max_threads = 4;
--
-- INSERT INTO aether.alert_counters_gauge
-- SELECT * FROM (
-- SELECT
--     ServiceName,
--     MetricName,
--     mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
--     Attributes,
--     StartTimeUnix,
--     TimeUnix,
--     Value
-- FROM otel.otel_metrics_gauge
-- WHERE ServiceName = 'qss-exporter' AND MetricName IN ('qss_port_fcs_errors', 'qss_port_receive_errors')
--   AND bitAnd(Flags, 1) = 0
-- )
-- WHERE TimeUnix > now() - INTERVAL 1 HOUR
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_counters_gauge_mv');
--
-- INSERT INTO aether.alert_metric_heartbeat
-- SELECT * FROM (
-- SELECT 'sum' AS Source, ServiceName, MetricName, toStartOfMinute(toDateTime(TimeUnix)) AS Minute,
--        max(TimeUnix) AS MaxTimeUnix, count() AS Rows
-- FROM otel.otel_metrics_sum
-- WHERE ServiceName = 'tetragon' AND MetricName = 'tetragon_events_total'
--   AND TimeUnix > now() - INTERVAL 1 HOUR
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_metric_heartbeat_sum_mv')
-- GROUP BY ServiceName, MetricName, Minute
-- UNION ALL
-- SELECT 'gauge' AS Source, ServiceName, MetricName, toStartOfMinute(toDateTime(TimeUnix)) AS Minute,
--        max(TimeUnix) AS MaxTimeUnix, count() AS Rows
-- FROM otel.otel_metrics_gauge
-- WHERE ServiceName = 'trivy-operator' AND MetricName = 'trivy_image_vulnerabilities'
--   AND TimeUnix > now() - INTERVAL 25 HOUR
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_metric_heartbeat_gauge_mv')
-- GROUP BY ServiceName, MetricName, Minute
-- );
--
-- INSERT INTO aether.alert_log_heartbeat
-- SELECT ServiceName, toStartOfMinute(toDateTime(Timestamp)) AS Minute, max(Timestamp) AS MaxTimestamp, count() AS Rows
-- FROM otel.otel_logs
-- WHERE ServiceName = 'home-gateway-stack'
--   AND Timestamp > now() - INTERVAL 7 HOUR
--   AND Timestamp < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_log_heartbeat_mv')
-- GROUP BY ServiceName, Minute;
