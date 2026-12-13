-- Collector Contrib v0.167.0 clickhouseexporter/internal/sqltemplates/profiles_table.sql
-- Raw profiles live in the restricted `otel_private` database outside all
-- `otel.*` reader grants. Grafana and dashboards read only the sanitized
-- aggregate view `otel.profile_cpu_by_workload` below.
CREATE DATABASE IF NOT EXISTS otel;
CREATE DATABASE IF NOT EXISTS otel_private;

CREATE TABLE IF NOT EXISTS otel_private.otel_profiles (
    Timestamp DateTime64(9) CODEC(Delta, ZSTD(3)),
    ProfileId String CODEC(ZSTD(3)),
    SampleType LowCardinality(String) CODEC(ZSTD(3)),
    SampleUnit LowCardinality(String) CODEC(ZSTD(3)),
    ServiceName LowCardinality(String) CODEC(ZSTD(3)),
    ResourceAttributes Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    ScopeName String CODEC(ZSTD(3)),
    ScopeVersion String CODEC(ZSTD(3)),
    ProfileAttributes Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    SampleAttributes Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    StackHash UInt64 CODEC(ZSTD(3)),
    Addresses Array(UInt64) CODEC(ZSTD(3)),
    FunctionNames Array(LowCardinality(String)) CODEC(ZSTD(3)),
    FileNames Array(LowCardinality(String)) CODEC(ZSTD(3)),
    LineNumbers Array(Int32) CODEC(ZSTD(3)),
    MappingFileNames Array(LowCardinality(String)) CODEC(ZSTD(3)),
    Values Array(Int64) CODEC(ZSTD(3)),
    TimestampsUnixNano Array(UInt64) CODEC(ZSTD(3)),
    DurationNano UInt64 CODEC(ZSTD(3)),
    Period Int64 CODEC(ZSTD(3)),
    PeriodType LowCardinality(String) CODEC(ZSTD(3)),
    PeriodUnit LowCardinality(String) CODEC(ZSTD(3)),
    TraceId String CODEC(ZSTD(3)),
    SpanId String CODEC(ZSTD(3)),
    `__otel_materialized_k8s.cluster.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.cluster.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.container.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.container.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.deployment.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.deployment.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.namespace.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.namespace.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.node.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.node.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.pod.name` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.name'] CODEC(ZSTD(3)),
    `__otel_materialized_k8s.pod.uid` LowCardinality(String) MATERIALIZED ResourceAttributes['k8s.pod.uid'] CODEC(ZSTD(3)),
    `__otel_materialized_deployment.environment.name` LowCardinality(String) MATERIALIZED ResourceAttributes['deployment.environment.name'] CODEC(ZSTD(3)),
    `__otel_materialized_service.namespace` LowCardinality(String) MATERIALIZED ResourceAttributes['service.namespace'] CODEC(ZSTD(3)),
    `__otel_materialized_service.instance.id` LowCardinality(String) MATERIALIZED ResourceAttributes['service.instance.id'] CODEC(ZSTD(3)),
    INDEX idx_profile_id ProfileId TYPE bloom_filter(0.001) GRANULARITY 1,
    INDEX idx_trace_id TraceId TYPE bloom_filter(0.001) GRANULARITY 1,
    INDEX idx_res_attr_key mapKeys(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_res_attr_value mapValues(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1
) ENGINE = MergeTree()
PARTITION BY toDate(Timestamp)
ORDER BY (ServiceName, SampleType, toDateTime(Timestamp))
TTL toDateTime(Timestamp) + INTERVAL 7 DAY
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1, storage_policy = 'telemetry';

ALTER TABLE otel_private.otel_profiles MODIFY TTL toDateTime(Timestamp) + INTERVAL 7 DAY;

-- Sanitized per-minute CPU aggregate for Grafana and dashboards.
-- Exposes only bounded workload/node identity and estimated CPU metrics; omits
-- raw stack frames, symbols, addresses, file paths, attributes, and IDs.
-- Supports both eBPF sampled profiles (TimestampsUnixNano * Period) and
-- pprof CPU nanosecond profiles (sum of positive Values) while excluding
-- pprof's parallel samples/count profile to avoid double counting.
CREATE OR REPLACE VIEW otel.profile_cpu_by_workload
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    coalesce(nullIf(ResourceAttributes['k8s.node.name'], ''), nullIf(ResourceAttributes['host.name'], ''), 'unknown') AS node,
    ResourceAttributes['k8s.cluster.name'] AS cluster,
    ResourceAttributes['k8s.namespace.name'] AS k8s_namespace,
    coalesce(
        nullIf(ResourceAttributes['k8s.deployment.name'], ''),
        nullIf(ResourceAttributes['k8s.statefulset.name'], ''),
        nullIf(ResourceAttributes['k8s.daemonset.name'], ''),
        nullIf(ResourceAttributes['k8s.cronjob.name'], ''),
        nullIf(ResourceAttributes['k8s.job.name'], ''),
        nullIf(ResourceAttributes['k8s.replicaset.name'], ''),
        nullIf(ServiceName, ''),
        'host'
    ) AS workload,
    coalesce(nullIf(ResourceAttributes['k8s.container.name'], ''), nullIf(ResourceAttributes['container.name'], ''), '') AS container,
    ServiceName AS service_name,
    ResourceAttributes['service.namespace'] AS service_namespace,
    ResourceAttributes['deployment.environment.name'] AS deployment_environment,
    multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, 'ebpf',
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), 'pprof',
        'other'
    ) AS sample_source,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, toUInt64(length(TimestampsUnixNano)),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), toUInt64(length(Values)),
        toUInt64(0)
    ))) AS sample_count,
    count() AS profile_rows,
    countIf(TraceId != '' AND TraceId != '00000000000000000000000000000000') AS trace_linked_rows,
    countIf(SpanId != '' AND SpanId != '0000000000000000') AS span_linked_rows,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0,
            toUInt64(length(TimestampsUnixNano)) * toUInt64(Period),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values),
            toUInt64(arraySum(v -> if(v > 0, v, toInt64(0)), Values)),
        toUInt64(0)
    ))) AS estimated_cpu_ns,
    estimated_cpu_ns / 1e9 AS estimated_cpu_seconds
FROM otel_private.otel_profiles
WHERE
    (
        SampleType = 'samples' AND SampleUnit = 'count'
        AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
        AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0
    )
    OR
    (
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds'
        AND notEmpty(Values)
    )
GROUP BY
    bucket,
    node,
    cluster,
    k8s_namespace,
    workload,
    container,
    service_name,
    service_namespace,
    deployment_environment,
    sample_source;
