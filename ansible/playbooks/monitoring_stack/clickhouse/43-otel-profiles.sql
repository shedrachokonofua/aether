-- Collector Contrib v0.167.0 clickhouseexporter/internal/sqltemplates/profiles_table.sql
-- Raw profiles live in the restricted `otel_private` database outside all
-- `otel.*` reader grants. Grafana and dashboards read only the sanitized
-- aggregate views below.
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
-- Explicitly separates Kata hypervisor host processes (cloud-hypervisor,
-- containerd-shim-kata-v2, virtiofsd), matched pods, unmatched containers,
-- and ordinary host processes while preserving every existing column.
CREATE OR REPLACE VIEW otel.profile_cpu_by_workload
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    coalesce(nullIf(ResourceAttributes['k8s.node.name'], ''), nullIf(ResourceAttributes['host.name'], ''), 'unknown') AS node,
    ResourceAttributes['k8s.cluster.name'] AS cluster,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        ResourceAttributes['k8s.namespace.name']
    ) AS k8s_namespace,
    multiIf(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
            concat('kata-hypervisor/', ResourceAttributes['process.executable.name']),
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '',
            coalesce(
                nullIf(ResourceAttributes['k8s.deployment.name'], ''),
                nullIf(ResourceAttributes['k8s.statefulset.name'], ''),
                nullIf(ResourceAttributes['k8s.daemonset.name'], ''),
                nullIf(ResourceAttributes['k8s.cronjob.name'], ''),
                nullIf(ResourceAttributes['k8s.job.name'], ''),
                nullIf(ResourceAttributes['k8s.replicaset.name'], ''),
                nullIf(ServiceName, ''),
                'unknown'
            ),
        ResourceAttributes['container.id'] != '' OR ResourceAttributes['aether.profile.scope'] = 'unmatched_container',
            'unmatched_container',
        coalesce(nullIf(ServiceName, ''), 'host')
    ) AS workload,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        coalesce(nullIf(ResourceAttributes['k8s.container.name'], ''), nullIf(ResourceAttributes['container.name'], ''), '')
    ) AS container,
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
    estimated_cpu_ns / 1e9 AS estimated_cpu_seconds,
    multiIf(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'), 'kata_hypervisor',
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '', 'pod',
        ResourceAttributes['container.id'] != '' OR ResourceAttributes['aether.profile.scope'] = 'unmatched_container', 'unmatched_container',
        'host'
    ) AS profile_scope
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
    sample_source,
    profile_scope;

-- Least-privilege per-minute coverage census view for Grafana/operator checks.
-- Exposes only bounded identity keys, profile_scope, sample counts, and link
-- counts; never projects raw FunctionNames, FileNames, Addresses, LineNumbers,
-- MappingFileNames, ProfileAttributes, or SampleAttributes.
CREATE OR REPLACE VIEW otel.profile_coverage_census_minute
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    coalesce(nullIf(ResourceAttributes['k8s.node.name'], ''), nullIf(ResourceAttributes['host.name'], ''), 'unknown') AS node,
    ResourceAttributes['k8s.cluster.name'] AS cluster,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        ResourceAttributes['k8s.namespace.name']
    ) AS k8s_namespace,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        ResourceAttributes['k8s.pod.uid']
    ) AS k8s_pod_uid,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        replaceRegexpOne(ResourceAttributes['container.id'], '^[a-zA-Z0-9._-]+://', '')
    ) AS container_id,
    multiIf(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'), 'kata_hypervisor',
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '', 'pod',
        ResourceAttributes['container.id'] != '' OR ResourceAttributes['aether.profile.scope'] = 'unmatched_container', 'unmatched_container',
        'host'
    ) AS profile_scope,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, toUInt64(length(TimestampsUnixNano)),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), toUInt64(length(Values)),
        toUInt64(0)
    ))) AS sample_count,
    count() AS profile_rows,
    countIf(TraceId != '' AND TraceId != '00000000000000000000000000000000') AS trace_linked_rows,
    countIf(SpanId != '' AND SpanId != '0000000000000000') AS span_linked_rows,
    countIf(
        TraceId != '' AND TraceId != '00000000000000000000000000000000'
        AND SpanId != '' AND SpanId != '0000000000000000'
    ) AS exact_linked_rows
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
    k8s_pod_uid,
    container_id,
    profile_scope;

-- 1-minute SummingMergeTree rollup table + Materialized View for fast long-range
-- CPU queries without full-scanning 7 days of raw otel_private.otel_profiles.
-- otel.profile_cpu_by_workload continues reading raw profiles so historical
-- pre-MV rows remain visible with zero gap.
CREATE TABLE IF NOT EXISTS otel_private.otel_profile_cpu_by_workload_1m (
    bucket DateTime CODEC(Delta, ZSTD(3)),
    node LowCardinality(String) CODEC(ZSTD(3)),
    cluster LowCardinality(String) CODEC(ZSTD(3)),
    k8s_namespace LowCardinality(String) CODEC(ZSTD(3)),
    workload LowCardinality(String) CODEC(ZSTD(3)),
    container LowCardinality(String) CODEC(ZSTD(3)),
    service_name LowCardinality(String) CODEC(ZSTD(3)),
    service_namespace LowCardinality(String) CODEC(ZSTD(3)),
    deployment_environment LowCardinality(String) CODEC(ZSTD(3)),
    sample_source LowCardinality(String) CODEC(ZSTD(3)),
    profile_scope LowCardinality(String) CODEC(ZSTD(3)),
    sample_count UInt64 CODEC(ZSTD(3)),
    profile_rows UInt64 CODEC(ZSTD(3)),
    trace_linked_rows UInt64 CODEC(ZSTD(3)),
    span_linked_rows UInt64 CODEC(ZSTD(3)),
    exact_linked_rows UInt64 CODEC(ZSTD(3)),
    estimated_cpu_ns UInt64 CODEC(ZSTD(3))
) ENGINE = SummingMergeTree((
    sample_count,
    profile_rows,
    trace_linked_rows,
    span_linked_rows,
    exact_linked_rows,
    estimated_cpu_ns
))
PARTITION BY toDate(bucket)
ORDER BY (
    node,
    bucket,
    k8s_namespace,
    workload,
    container,
    service_name,
    service_namespace,
    deployment_environment,
    cluster,
    sample_source,
    profile_scope
)
TTL bucket + INTERVAL 14 DAY
SETTINGS index_granularity = 4096, ttl_only_drop_parts = 1, storage_policy = 'telemetry';

ALTER TABLE otel_private.otel_profile_cpu_by_workload_1m MODIFY TTL bucket + INTERVAL 14 DAY;

DROP VIEW IF EXISTS otel_private.otel_profile_cpu_by_workload_1m_mv;

CREATE MATERIALIZED VIEW otel_private.otel_profile_cpu_by_workload_1m_mv
TO otel_private.otel_profile_cpu_by_workload_1m
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    coalesce(nullIf(ResourceAttributes['k8s.node.name'], ''), nullIf(ResourceAttributes['host.name'], ''), 'unknown') AS node,
    ResourceAttributes['k8s.cluster.name'] AS cluster,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        ResourceAttributes['k8s.namespace.name']
    ) AS k8s_namespace,
    multiIf(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
            concat('kata-hypervisor/', ResourceAttributes['process.executable.name']),
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '',
            coalesce(
                nullIf(ResourceAttributes['k8s.deployment.name'], ''),
                nullIf(ResourceAttributes['k8s.statefulset.name'], ''),
                nullIf(ResourceAttributes['k8s.daemonset.name'], ''),
                nullIf(ResourceAttributes['k8s.cronjob.name'], ''),
                nullIf(ResourceAttributes['k8s.job.name'], ''),
                nullIf(ResourceAttributes['k8s.replicaset.name'], ''),
                nullIf(ServiceName, ''),
                'unknown'
            ),
        ResourceAttributes['container.id'] != '' OR ResourceAttributes['aether.profile.scope'] = 'unmatched_container',
            'unmatched_container',
        coalesce(nullIf(ServiceName, ''), 'host')
    ) AS workload,
    if(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        coalesce(nullIf(ResourceAttributes['k8s.container.name'], ''), nullIf(ResourceAttributes['container.name'], ''), '')
    ) AS container,
    ServiceName AS service_name,
    ResourceAttributes['service.namespace'] AS service_namespace,
    ResourceAttributes['deployment.environment.name'] AS deployment_environment,
    multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, 'ebpf',
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), 'pprof',
        'other'
    ) AS sample_source,
    multiIf(
        ResourceAttributes['process.executable.name'] IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'), 'kata_hypervisor',
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '', 'pod',
        ResourceAttributes['container.id'] != '' OR ResourceAttributes['aether.profile.scope'] = 'unmatched_container', 'unmatched_container',
        'host'
    ) AS profile_scope,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, toUInt64(length(TimestampsUnixNano)),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), toUInt64(length(Values)),
        toUInt64(0)
    ))) AS sample_count,
    count() AS profile_rows,
    countIf(TraceId != '' AND TraceId != '00000000000000000000000000000000') AS trace_linked_rows,
    countIf(SpanId != '' AND SpanId != '0000000000000000') AS span_linked_rows,
    countIf(
        TraceId != '' AND TraceId != '00000000000000000000000000000000'
        AND SpanId != '' AND SpanId != '0000000000000000'
    ) AS exact_linked_rows,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0,
            toUInt64(length(TimestampsUnixNano)) * toUInt64(Period),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values),
            toUInt64(arraySum(v -> if(v > 0, v, toInt64(0)), Values)),
        toUInt64(0)
    ))) AS estimated_cpu_ns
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
    sample_source,
    profile_scope;

-- A fixed classification of host kubelet samples. Each sample contributes
-- to exactly one category. Never project frame, thread or process strings.
CREATE OR REPLACE VIEW otel.profile_kubelet_cpu
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    ResourceAttributes['k8s.node.name'] AS node,
    multiIf(
        arrayExists(f -> position(f, 'cadvisor/manager.(*containerData).housekeeping') > 0, FunctionNames),
        if(arrayExists(f -> position(f, 'cgroups.openFile') > 0 OR position(f, 'cgroups.OpenFile') > 0, FunctionNames),
            'Housekeeping / open cgroup files', 'Other housekeeping'),
        'Other or unresolved'
    ) AS activity,
    sum(length(TimestampsUnixNano)) AS samples,
    sum(length(TimestampsUnixNano) * toUInt64(Period)) / 1e9 AS cpu_seconds
FROM otel_private.otel_profiles
WHERE SampleType = 'samples' AND SampleUnit = 'count'
    AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
    AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0
    AND ResourceAttributes['process.executable.name'] = 'kubelet'
    AND ResourceAttributes['k8s.namespace.name'] = ''
    AND ResourceAttributes['k8s.node.name'] != ''
GROUP BY bucket, node, activity;

-- The profiler records leaf first. Project only fixed operation labels in
-- caller-first order. No frame string, file, address or process ID may pass
-- through. Collapse adjacent repeated categories and retain unmatched samples.
CREATE OR REPLACE VIEW otel.profile_kubelet_paths
DEFINER = aether
SQL SECURITY DEFINER
AS
WITH arrayCompact(arrayFilter(x -> x != '', arrayMap(f -> multiIf(
    position(f, 'cadvisor/manager.(*containerData).housekeeping') > 0, 'cAdvisor housekeeping',
    position(f, 'cadvisor/manager.(*containerData).updateStats') > 0, 'Update statistics',
    position(f, 'cadvisor/container/') > 0 AND position(f, 'GetStats') > 0, 'Collect container stats',
    position(f, 'cgroups/fs2.') > 0 AND position(f, 'GetStats') > 0, 'Read cgroup v2 stats',
    position(f, 'cgroups.OpenFile') > 0 OR position(f, 'cgroups.openFile') > 0, 'Open cgroup file',
    position(f, 'kubelet/pleg.') > 0, 'Pod lifecycle',
    position(f, 'kubelet.(*Kubelet).syncPod') > 0, 'Sync pod',
    position(f, 'kubelet/prober.') > 0, 'Health probes',
    position(f, 'kubelet/stats.') > 0, 'Kubelet stats',
    position(f, 'kubelet/volumemanager') > 0, 'Volumes',
    position(f, 'net/http.') > 0, 'HTTP',
    position(f, 'grpc.') > 0, 'gRPC',
    position(f, 'runtime.gc') > 0, 'Garbage collection',
    position(f, 'runtime.mallocgc') > 0, 'Allocate memory',
    position(f, 'runtime.schedule') > 0, 'Schedule goroutines',
    position(f, 'sys_readlink') > 0 OR position(f, 'os.readlink') > 0, 'Read symlink',
    position(f, 'sys_openat') > 0 OR position(f, 'do_filp_open') > 0, 'Open file',
    position(f, 'sys_newfstatat') > 0 OR position(f, 'sys_statx') > 0, 'File metadata',
    position(f, 'vfs_read') > 0, 'Read file',
    position(f, 'vfs_write') > 0, 'Write file',
    position(f, 'path_walk') > 0 OR position(f, 'walk_component') > 0, 'Walk path',
    position(f, 'lookup_fast') > 0 OR position(f, 'lookup_slow') > 0 OR position(f, 'd_lookup') > 0, 'Lookup directory entry',
    position(f, 'security_inode') > 0 OR position(f, 'security_file') > 0, 'Access check',
    position(f, 'kernfs_') > 0, 'Kernel filesystem',
    ''
), arrayReverse(FunctionNames)))) AS operations
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    ResourceAttributes['k8s.node.name'] AS node,
    if(empty(operations), ['Other or unresolved'], operations) AS call_path,
    sum(length(TimestampsUnixNano) * toUInt64(Period)) AS cpu_ns
FROM otel_private.otel_profiles
WHERE SampleType = 'samples' AND SampleUnit = 'count'
    AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
    AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0
    AND ResourceAttributes['process.executable.name'] = 'kubelet'
    AND ResourceAttributes['k8s.namespace.name'] = ''
    AND ResourceAttributes['k8s.node.name'] != ''
GROUP BY bucket, node, call_path;

-- Fleet-wide symbolicated CPU call-path view for Org 1 (grafana_readonly)
-- Grafana flamegraph panels across all profiled Talos nodes, VMs, and K8s
-- workloads. Tenant roles hold explicit grants only on raw otelTables and
-- cannot read views in otel.*. Projects bounded caller-first symbol paths
-- (max depth 48) with mapping basename fallback for stripped binaries; omits
-- FileNames, Addresses, LineNumbers, and Profile/SampleAttributes.
CREATE OR REPLACE VIEW otel.profile_fleet_stacks
DEFINER = aether
SQL SECURITY DEFINER
AS
WITH
    ResourceAttributes['process.executable.name'] AS exe,
    arrayCompact(arraySlice(
        arrayMap(
            (f, m) -> if(
                f != '',
                f,
                if(m != '', concat('[', replaceRegexpOne(m, '^.*/', ''), ']'), '[unresolved]')
            ),
            arrayReverse(FunctionNames),
            arrayReverse(MappingFileNames)
        ),
        1,
        48
    )) AS frames
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    coalesce(nullIf(ResourceAttributes['k8s.node.name'], ''), nullIf(ResourceAttributes['host.name'], ''), 'unknown') AS node,
    if(
        exe IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
        '',
        ResourceAttributes['k8s.namespace.name']
    ) AS k8s_namespace,
    multiIf(
        exe IN ('cloud-hypervisor', 'containerd-shim-kata-v2', 'virtiofsd'),
            concat('kata-hypervisor/', exe),
        ResourceAttributes['k8s.pod.uid'] != '' OR ResourceAttributes['k8s.namespace.name'] != '',
            coalesce(
                nullIf(ResourceAttributes['k8s.deployment.name'], ''),
                nullIf(ResourceAttributes['k8s.statefulset.name'], ''),
                nullIf(ResourceAttributes['k8s.daemonset.name'], ''),
                nullIf(ResourceAttributes['k8s.cronjob.name'], ''),
                nullIf(ResourceAttributes['k8s.job.name'], ''),
                nullIf(ResourceAttributes['k8s.replicaset.name'], ''),
                nullIf(ServiceName, ''),
                nullIf(exe, ''),
                'unknown'
            ),
        coalesce(nullIf(ServiceName, ''), nullIf(exe, ''), 'kernel/host')
    ) AS workload,
    ServiceName AS service_name,
    exe AS executable,
    TraceId AS trace_id,
    if(empty(frames), ['[unresolved]'], frames) AS call_path,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0, toUInt64(length(TimestampsUnixNano)),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values), toUInt64(length(Values)),
        toUInt64(0)
    ))) AS samples,
    toUInt64(sum(multiIf(
        SampleType = 'samples' AND SampleUnit = 'count' AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
            AND empty(Values) AND notEmpty(TimestampsUnixNano) AND Period > 0,
            toUInt64(length(TimestampsUnixNano)) * toUInt64(Period),
        SampleType = 'cpu' AND SampleUnit = 'nanoseconds' AND notEmpty(Values),
            toUInt64(arraySum(v -> if(v > 0, v, toInt64(0)), Values)),
        toUInt64(0)
    ))) AS cpu_ns
FROM otel_private.otel_profiles
WHERE
    (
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
    )
    AND notEmpty(FunctionNames)
GROUP BY
    bucket,
    node,
    k8s_namespace,
    workload,
    service_name,
    executable,
    trace_id,
    call_path;
