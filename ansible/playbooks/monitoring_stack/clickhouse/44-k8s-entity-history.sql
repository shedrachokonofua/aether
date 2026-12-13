-- Historical Kubernetes entity lifecycle events and validity intervals.
--
-- Fed from OTel Collector k8s_cluster entity events in otel.otel_logs
-- (ServiceName = 'k8s-cluster' AND LogAttributes['otel.entity.type'] != '').
-- Preserves immutable entity IDs and [first_seen, deleted_at] intervals so
-- as-of lookups remain accurate across pod deletion, scaling, and IP reuse.
-- All materialized views use strictly non-throwing functions so inserts into
-- otel.otel_logs can never fail.
CREATE DATABASE IF NOT EXISTS otel;

CREATE TABLE IF NOT EXISTS otel.k8s_entity_events (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(3)),
    entity_id String CODEC(ZSTD(3)),
    entity_type LowCardinality(String) CODEC(ZSTD(3)),
    event_type LowCardinality(String) CODEC(ZSTD(3)),
    k8s_cluster LowCardinality(String) CODEC(ZSTD(3)),
    k8s_namespace LowCardinality(String) CODEC(ZSTD(3)),
    k8s_node LowCardinality(String) CODEC(ZSTD(3)),
    k8s_pod_uid String CODEC(ZSTD(3)),
    k8s_pod_name String CODEC(ZSTD(3)),
    k8s_pod_ip String CODEC(ZSTD(3)),
    owner_kind LowCardinality(String) CODEC(ZSTD(3)),
    owner_name String CODEC(ZSTD(3)),
    container_id String CODEC(ZSTD(3)),
    image_name String CODEC(ZSTD(3)),
    image_tag String CODEC(ZSTD(3)),
    INDEX idx_pod_uid k8s_pod_uid TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_pod_ip k8s_pod_ip TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_container_id container_id TYPE bloom_filter(0.01) GRANULARITY 1
) ENGINE = MergeTree()
PARTITION BY toDate(Timestamp)
ORDER BY (entity_type, entity_id, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS index_granularity = 4096, ttl_only_drop_parts = 1, storage_policy = 'telemetry';

ALTER TABLE otel.k8s_entity_events MODIFY TTL toDateTime(Timestamp) + INTERVAL 30 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.k8s_entity_events_mv
TO otel.k8s_entity_events
AS
WITH
    LogAttributes['otel.entity.id'] AS raw_entity_id,
    LogAttributes['otel.entity.attributes'] AS raw_entity_attrs,
    coalesce(
        nullIf(ResourceAttributes['k8s.pod.uid'], ''),
        nullIf(LogAttributes['k8s.pod.uid'], ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.pod.uid'), ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.pod.uid'), ''),
        ''
    ) AS pod_uid,
    replaceRegexpOne(
        coalesce(
            nullIf(ResourceAttributes['container.id'], ''),
            nullIf(LogAttributes['container.id'], ''),
            nullIf(JSONExtractString(raw_entity_id, 'container.id'), ''),
            nullIf(JSONExtractString(raw_entity_attrs, 'container.id'), ''),
            ''
        ),
        '^[a-zA-Z0-9._-]+://',
        ''
    ) AS norm_container_id,
    coalesce(
        nullIf(ResourceAttributes['k8s.deployment.name'], ''),
        nullIf(LogAttributes['k8s.deployment.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.deployment.name'), ''),
        ''
    ) AS dep_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.statefulset.name'], ''),
        nullIf(LogAttributes['k8s.statefulset.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.statefulset.name'), ''),
        ''
    ) AS sts_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.daemonset.name'], ''),
        nullIf(LogAttributes['k8s.daemonset.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.daemonset.name'), ''),
        ''
    ) AS ds_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.cronjob.name'], ''),
        nullIf(LogAttributes['k8s.cronjob.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.cronjob.name'), ''),
        ''
    ) AS cj_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.job.name'], ''),
        nullIf(LogAttributes['k8s.job.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.job.name'), ''),
        ''
    ) AS job_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.replicaset.name'], ''),
        nullIf(LogAttributes['k8s.replicaset.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.replicaset.name'), ''),
        ''
    ) AS rs_name,
    coalesce(
        nullIf(LogAttributes['k8s.owner.kind'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.owner.kind'), ''),
        ''
    ) AS explicit_owner_kind,
    coalesce(
        nullIf(LogAttributes['k8s.owner.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.owner.name'), ''),
        ''
    ) AS explicit_owner_name
SELECT
    Timestamp,
    coalesce(
        nullIf(pod_uid, ''),
        nullIf(norm_container_id, ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.node.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.namespace.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.deployment.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.replicaset.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.statefulset.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.daemonset.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.job.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.cronjob.uid'), ''),
        nullIf(JSONExtractString(raw_entity_id, 'k8s.hpa.uid'), ''),
        nullIf(raw_entity_id, ''),
        nullIf(LogAttributes['entity.id'], ''),
        ''
    ) AS entity_id,
    LogAttributes['otel.entity.type'] AS entity_type,
    coalesce(
        nullIf(LogAttributes['otel.entity.event.type'], ''),
        nullIf(EventName, ''),
        'entity_state'
    ) AS event_type,
    coalesce(
        nullIf(ResourceAttributes['k8s.cluster.name'], ''),
        nullIf(LogAttributes['k8s.cluster.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.cluster.name'), ''),
        ''
    ) AS k8s_cluster,
    coalesce(
        nullIf(ResourceAttributes['k8s.namespace.name'], ''),
        nullIf(LogAttributes['k8s.namespace.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.namespace.name'), ''),
        ''
    ) AS k8s_namespace,
    coalesce(
        nullIf(ResourceAttributes['k8s.node.name'], ''),
        nullIf(LogAttributes['k8s.node.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.node.name'), ''),
        ''
    ) AS k8s_node,
    pod_uid AS k8s_pod_uid,
    coalesce(
        nullIf(ResourceAttributes['k8s.pod.name'], ''),
        nullIf(LogAttributes['k8s.pod.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.pod.name'), ''),
        ''
    ) AS k8s_pod_name,
    coalesce(
        nullIf(ResourceAttributes['k8s.pod.ip'], ''),
        nullIf(LogAttributes['k8s.pod.ip'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.pod.ip'), ''),
        ''
    ) AS k8s_pod_ip,
    multiIf(
        explicit_owner_kind != '', explicit_owner_kind,
        dep_name != '', 'Deployment',
        sts_name != '', 'StatefulSet',
        ds_name != '', 'DaemonSet',
        cj_name != '', 'CronJob',
        job_name != '', 'Job',
        rs_name != '', 'ReplicaSet',
        ''
    ) AS owner_kind,
    coalesce(
        nullIf(explicit_owner_name, ''),
        nullIf(dep_name, ''),
        nullIf(sts_name, ''),
        nullIf(ds_name, ''),
        nullIf(cj_name, ''),
        nullIf(job_name, ''),
        nullIf(rs_name, ''),
        ''
    ) AS owner_name,
    norm_container_id AS container_id,
    coalesce(
        nullIf(ResourceAttributes['container.image.name'], ''),
        nullIf(LogAttributes['container.image.name'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'container.image.name'), ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.container.image.name'), ''),
        ''
    ) AS image_name,
    coalesce(
        nullIf(ResourceAttributes['container.image.tag'], ''),
        nullIf(LogAttributes['container.image.tag'], ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'container.image.tag'), ''),
        nullIf(JSONExtractString(raw_entity_attrs, 'k8s.container.image.tag'), ''),
        ''
    ) AS image_tag
FROM otel.otel_logs
WHERE ServiceName = 'k8s-cluster'
  AND LogAttributes['otel.entity.type'] != '';

-- AggregatingMergeTree state table keyed by immutable (entity_type, entity_id).
-- Uses argMaxIf(..., col != '') so sparse entity_delete events never erase the
-- entity's last known IP, namespace, node, owner, or image metadata.
CREATE TABLE IF NOT EXISTS otel.k8s_entity_intervals_state (
    entity_type LowCardinality(String) CODEC(ZSTD(3)),
    entity_id String CODEC(ZSTD(3)),
    last_event_type AggregateFunction(argMax, String, DateTime64(9)),
    k8s_cluster AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    k8s_namespace AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    k8s_node AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    k8s_pod_uid AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    k8s_pod_name AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    k8s_pod_ip AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    owner_kind AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    owner_name AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    container_id AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    image_name AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    image_tag AggregateFunction(argMaxIf, String, DateTime64(9), UInt8),
    first_seen SimpleAggregateFunction(min, DateTime64(9)),
    last_seen SimpleAggregateFunction(max, DateTime64(9)),
    deleted_at_raw AggregateFunction(minIf, DateTime64(9), UInt8),
    delete_event_count SimpleAggregateFunction(sum, UInt64),
    event_count SimpleAggregateFunction(sum, UInt64)
) ENGINE = AggregatingMergeTree()
ORDER BY (entity_type, entity_id)
TTL toDateTime(last_seen) + INTERVAL 30 DAY
SETTINGS index_granularity = 4096, ttl_only_drop_parts = 1, storage_policy = 'telemetry';

ALTER TABLE otel.k8s_entity_intervals_state MODIFY TTL toDateTime(last_seen) + INTERVAL 30 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.k8s_entity_intervals_mv
TO otel.k8s_entity_intervals_state
AS
SELECT
    entity_type,
    entity_id,
    argMaxState(toString(event_type), Timestamp) AS last_event_type,
    argMaxIfState(toString(k8s_cluster), Timestamp, k8s_cluster != '') AS k8s_cluster,
    argMaxIfState(toString(k8s_namespace), Timestamp, k8s_namespace != '') AS k8s_namespace,
    argMaxIfState(toString(k8s_node), Timestamp, k8s_node != '') AS k8s_node,
    argMaxIfState(k8s_pod_uid, Timestamp, k8s_pod_uid != '') AS k8s_pod_uid,
    argMaxIfState(k8s_pod_name, Timestamp, k8s_pod_name != '') AS k8s_pod_name,
    argMaxIfState(k8s_pod_ip, Timestamp, k8s_pod_ip != '') AS k8s_pod_ip,
    argMaxIfState(toString(owner_kind), Timestamp, owner_kind != '') AS owner_kind,
    argMaxIfState(owner_name, Timestamp, owner_name != '') AS owner_name,
    argMaxIfState(container_id, Timestamp, container_id != '') AS container_id,
    argMaxIfState(image_name, Timestamp, image_name != '') AS image_name,
    argMaxIfState(image_tag, Timestamp, image_tag != '') AS image_tag,
    min(Timestamp) AS first_seen,
    max(Timestamp) AS last_seen,
    minIfState(Timestamp, event_type = 'entity_delete') AS deleted_at_raw,
    countIf(event_type = 'entity_delete') AS delete_event_count,
    count() AS event_count
FROM otel.k8s_entity_events
WHERE entity_id != ''
GROUP BY entity_type, entity_id;

-- Read view for historical as-of lookups across pod deletion, scaling, and IP reuse.
-- Example as-of IP lookup at timestamp T:
--   SELECT * FROM otel.k8s_entity_intervals
--   WHERE entity_type = 'k8s.pod' AND k8s_pod_ip = '10.244.1.23'
--     AND first_seen <= T AND (deleted_at IS NULL OR deleted_at >= T);
CREATE OR REPLACE VIEW otel.k8s_entity_intervals
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    entity_id,
    entity_type,
    argMaxMerge(last_event_type) AS event_type,
    argMaxIfMerge(k8s_cluster) AS k8s_cluster,
    argMaxIfMerge(k8s_namespace) AS k8s_namespace,
    argMaxIfMerge(k8s_node) AS k8s_node,
    argMaxIfMerge(k8s_pod_uid) AS k8s_pod_uid,
    argMaxIfMerge(k8s_pod_name) AS k8s_pod_name,
    argMaxIfMerge(k8s_pod_ip) AS k8s_pod_ip,
    argMaxIfMerge(owner_kind) AS owner_kind,
    argMaxIfMerge(owner_name) AS owner_name,
    argMaxIfMerge(container_id) AS container_id,
    argMaxIfMerge(image_name) AS image_name,
    argMaxIfMerge(image_tag) AS image_tag,
    min(first_seen) AS first_seen,
    max(last_seen) AS last_seen,
    if(sum(delete_event_count) > 0, minIfMerge(deleted_at_raw), CAST(NULL, 'Nullable(DateTime64(9))')) AS deleted_at,
    sum(event_count) AS event_count
FROM otel.k8s_entity_intervals_state
GROUP BY entity_type, entity_id;
